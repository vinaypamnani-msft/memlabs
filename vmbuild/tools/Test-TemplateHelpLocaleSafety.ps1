<#
.SYNOPSIS
    Exercises locale-neutral schema, guest principals, ACLs, and promotion diagnostics without live changes.
#>
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$modulePath = Join-Path $RootPath 'DSC\TemplateHelpDSC\TemplateHelpDSC.psm1'
$tokens = $null
$errors = $null
$moduleAst = [Management.Automation.Language.Parser]::ParseFile($modulePath, [ref]$tokens, [ref]$errors)
$parseErrors = @($errors | Where-Object { $_.ErrorId -ne 'ModuleNotFoundDuringParse' })
if ($parseErrors.Count) { throw "Module parse failed: $($parseErrors.Message -join '; ')" }
$script:Assertions = 0

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ("$Expected" -ne "$Actual") { throw "${Message}: expected '$Expected', got '$Actual'." }
    $script:Assertions++
    Write-Host "PASS $Message"
}

function Get-ResourceSetBody {
    param([string]$ClassName)
    $classes = @($moduleAst.FindAll({
                param($node)
                $node -is [Management.Automation.Language.TypeDefinitionAst] -and $node.Name -eq $ClassName
            }, $true))
    if ($classes.Count -ne 1) { throw "Expected one '$ClassName' class." }
    $methods = @($classes[0].Members | Where-Object {
            $_ -is [Management.Automation.Language.FunctionMemberAst] -and $_.Name -eq 'Set'
        })
    if ($methods.Count -ne 1) { throw "Expected one '$ClassName.Set' method." }
    return $methods[0].Body
}

function Get-Assignments {
    param([Management.Automation.Language.ScriptBlockAst]$Body, [string[]]$Names)
    $assignments = @($Body.FindAll({
                param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $Names -contains $node.Left.Extent.Text
            }, $true) | Sort-Object { $_.Extent.StartOffset })
    if ($assignments.Count -ne $Names.Count) { throw "Expected assignments for '$($Names -join ', ')'." }
    return [scriptblock]::Create(($assignments.Extent.Text -join [Environment]::NewLine))
}

$script:DomainLookups = [Collections.Generic.List[string]]::new()
function Get-ADForest {
    [CmdletBinding()]
    param()
    [pscustomobject]@{ RootDomain = 'forest.example' }
}
function Get-ADDomain {
    [CmdletBinding()]
    param([string]$Identity)
    $script:DomainLookups.Add($Identity)
    [pscustomobject]@{ DomainSID = [pscustomobject]@{ Value = 'S-1-5-21-111-222-333' } }
}

$schemaBody = Get-ResourceSetBody -ClassName 'WaitForExtendSchemaFile'
$schemaCode = Get-Assignments -Body $schemaBody -Names '$forestRootDomain', '$schemaAdminsSid'
. $schemaCode
Assert-Equal 'forest.example' ($script:DomainLookups -join ',') 'schema membership resolves the forest root, not an English group name'
Assert-Equal 'S-1-5-21-111-222-333-518' $schemaAdminsSid 'schema membership uses the forest-root account SID'

$script:AclCalls = [Collections.Generic.List[object]]::new()
$script:TakeownCalls = 0
function Write-Status { param([string]$Status) Write-Verbose $Status }
function icacls {
    $script:AclCalls.Add(@($args))
    'mock ACL output'
}
function takeown {
    $script:TakeownCalls++
    'mock ownership output'
}
function Out-File {
    [CmdletBinding()]
    param(
        [string]$FilePath,
        [switch]$Force,
        [switch]$Append,
        [Parameter(ValueFromPipeline)]$InputObject
    )
    process {
        Write-Verbose "Discarding mock output for $FilePath (force=$Force, append=$Append): $InputObject"
    }
}
$ntfsBody = Get-ResourceSetBody -ClassName 'AddNtfsPermissions'
& $ntfsBody.GetScriptBlock()
Assert-Equal 3 $script:AclCalls.Count 'all ACL operations are intercepted without filesystem changes'
Assert-Equal '*S-1-5-32-545:(M,RX)' $script:AclCalls[0][2] 'tools permissions use the built-in Users SID'
Assert-Equal '*S-1-5-32-545:F' $script:AclCalls[1][2] 'temporary-folder permissions use the built-in Users SID'
Assert-Equal '*S-1-5-32-544:F' $script:AclCalls[2][2] 'DSC-folder permissions use the built-in Administrators SID'
Assert-Equal 1 $script:TakeownCalls 'ownership preparation remains present and mocked'

$promotionBody = Get-ResourceSetBody -ClassName 'PromoteDomainController'
$propertyCalls = @($promotionBody.FindAll({
            param($node)
            $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
            $node.Expression.Extent.Text -eq '$searcher.PropertiesToLoad'
        }, $true) | Sort-Object { $_.Extent.StartOffset })
if (-not $propertyCalls.Count) { throw 'No LDAP property-load operations found.' }
$searcher = [pscustomobject]@{ PropertiesToLoad = [Collections.Generic.List[string]]::new() }
& ([scriptblock]::Create(($propertyCalls.Extent.Text -join [Environment]::NewLine)))
Assert-Equal $true $searcher.PropertiesToLoad.Contains('tokenGroups') 'LDAP requests token SIDs before evaluating translated group membership'
$groupCode = Get-Assignments -Body $promotionBody -Names '$groupSids', '$isDomainAdmin', '$isEnterpriseAdmin'
foreach ($case in @(
        @{ Name = 'translated administrator groups'; Sids = @('S-1-5-21-111-222-333-512', 'S-1-5-21-444-555-666-519'); Domain = $true; Enterprise = $true }
        @{ Name = 'ordinary domain group'; Sids = @('S-1-5-21-111-222-333-513'); Domain = $false; Enterprise = $false }
        @{ Name = 'empty token groups'; Sids = @(); Domain = $false; Enterprise = $false }
    )) {
    $tokenGroups = [Collections.Generic.List[object]]::new()
    foreach ($sidText in $case.Sids) {
        $sid = [Security.Principal.SecurityIdentifier]::new($sidText)
        $bytes = [byte[]]::new($sid.BinaryLength)
        $sid.GetBinaryForm($bytes, 0)
        $tokenGroups.Add($bytes)
    }
    $userResult = [pscustomobject]@{ Properties = @{ tokengroups = $tokenGroups } }
    $null = $userResult # Consumed dynamically by the extracted promotion assignments.
    . $groupCode
    Assert-Equal $case.Domain $isDomainAdmin "$($case.Name): domain-admin diagnostic"
    Assert-Equal $case.Enterprise $isEnterpriseAdmin "$($case.Name): enterprise-admin diagnostic"
}

function Get-SourceAst {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    $sourceAst = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "$Path has parser errors: $($errors.Message -join '; ')" }
    return $sourceAst
}

$guestAst = Get-SourceAst -Path (Join-Path $RootPath 'common\Common.ScriptBlocks.ps1')
$disableCommand = @($guestAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Disable-LocalUser'
        }, $true))
if ($disableCommand.Count -ne 1) { throw 'Cannot identify the pre-sysprep account operation.' }
$guestBlock = $disableCommand[0].Parent
while ($guestBlock -and $guestBlock -isnot [Management.Automation.Language.ScriptBlockExpressionAst]) {
    $guestBlock = $guestBlock.Parent
}
$disableStatements = @($guestBlock.ScriptBlock.EndBlock.Statements | Where-Object {
        $_.Extent.EndOffset -le $disableCommand[0].Extent.EndOffset
    })
$disableCode = [scriptblock]::Create(($disableStatements.Extent.Text -join "`n"))
& {
    function Get-LocalUser {
        [CmdletBinding()]
        param()
        $script:LocalAccounts
    }
    function Disable-LocalUser {
        [CmdletBinding()]
        param([Security.Principal.SecurityIdentifier]$SID)
        $script:DisabledSids.Add($SID.Value)
    }
    $rid500 = [Security.Principal.SecurityIdentifier]::new('S-1-5-21-111-222-333-500')
    $script:DisabledSids = [Collections.Generic.List[string]]::new()
    $script:LocalAccounts = @(
        [pscustomobject]@{ Name = 'RenamedRoot'; SID = $rid500 },
        [pscustomobject]@{
            Name = 'Administrator'
            SID = [Security.Principal.SecurityIdentifier]::new('S-1-5-21-111-222-333-1001')
        }
    )
    & $disableCode
    Assert-Equal $rid500.Value ($script:DisabledSids -join ',') 'sysprep disables RID 500, not the account with an English display name'
    $script:LocalAccounts = @()
    $script:DisabledSids.Clear()
    $rejected = $false
    try { & $disableCode }
    catch { $rejected = $_.Exception.Message -like '*RID-500*' }
    Assert-Equal $true $rejected 'missing RID-500 identity is reported rather than guessed'
    Assert-Equal 0 $script:DisabledSids.Count 'failed identity lookup does not disable another account'
}

$aclRule = @($guestAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq '$rule' -and
                $node.Right.Extent.Text -match 'FileSystemAccessRule' -and
                $node.Right.Extent.Text -match 'ReadAndExecute'
        }, $true))
if ($aclRule.Count -ne 1) { throw 'Cannot locate the DSC-shortcut read-access rule.' }
$aclStatements = @($aclRule[0].Parent.Statements | Where-Object {
        $_ -is [Management.Automation.Language.AssignmentStatementAst] -and
            $_.Left.Extent.Text -in @('$usersSid', '$rule') -and
            $_.Extent.EndOffset -le $aclRule[0].Extent.EndOffset
    })
$aclCode = [scriptblock]::Create(($aclStatements.Extent.Text -join "`n") + "`n`$rule")
$actualRule = & $aclCode
Assert-Equal $true ($actualRule.IdentityReference -is [Security.Principal.SecurityIdentifier]) 'DSC read access uses a SID without localized name lookup'
Assert-Equal 'S-1-5-32-545' $actualRule.IdentityReference.Value 'DSC read access remains scoped to the built-in Users group'
$allowedRights = [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor
    [Security.AccessControl.FileSystemRights]::Synchronize
Assert-Equal 0 ($actualRule.FileSystemRights -band (-bnot $allowedRights)) 'DSC read access gains no write or administrative permissions'

$phaseAst = Get-SourceAst -Path (Join-Path $RootPath 'common\Common.Phases.ps1')
$shareAssignment = @($phaseAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left.Extent.Text -eq '$shareScript'
        }, $true))
if ($shareAssignment.Count -ne 1) { throw 'Cannot locate the CM media share operation.' }
$shareBlock = $shareAssignment[0].Right.Find({
        param($node)
        $node -is [Management.Automation.Language.ScriptBlockExpressionAst]
    }, $true).ScriptBlock.GetScriptBlock()
& {
    function New-Item { [CmdletBinding()]param($Path, $ItemType, [switch]$Force) }
    function Copy-Item { [CmdletBinding()]param($Path, $Destination, [switch]$Force) }
    function Get-SmbShare { [CmdletBinding()]param($Name) }
    function Remove-SmbShare { [CmdletBinding()]param($Name, [switch]$Force) throw 'Unexpected share removal.' }
    function New-SmbShare {
        [CmdletBinding()]
        param($Name, $Path, [string[]]$ReadAccess)
        $script:ShareGrants.Add($ReadAccess[0])
        if ($script:ShareFallback -and $Path -eq 'C:\fixture\cm-media') { throw 'fixture read-only share unavailable' }
    }
    foreach ($fallback in @($false, $true)) {
        $script:ShareFallback = $fallback
        $script:ShareGrants = [Collections.Generic.List[string]]::new()
        $result = & $shareBlock -ShareName 'CMCB' -Root 'C:\fixture\cm-media'
        Assert-Equal $true ($result -like 'OK*') 'CM media sharing retains its direct and local-copy paths'
        foreach ($grant in $script:ShareGrants) {
            $actualSid = ([Security.Principal.NTAccount]::new($grant)).Translate(
                [Security.Principal.SecurityIdentifier]).Value
            Assert-Equal 'S-1-1-0' $actualSid 'CM media share grants the same world SID after target-local name resolution'
        }
    }
}

Write-Host "PASS -- $script:Assertions locale-safety assertions; no live identities, ACLs, or AD state changed."
