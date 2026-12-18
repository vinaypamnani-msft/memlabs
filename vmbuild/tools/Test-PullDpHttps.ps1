[CmdletBinding()]
param([string]$RootPath, [string]$RepairScriptPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$path = Join-Path $RootPath 'DSC\phases\ScriptFunctions.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "$path has parse errors: $errors" }
function Import-TestFunction {
    param([string]$Name)
    $nodes = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))
    if ($nodes.Count -ne 1) { throw "Expected one '$Name' definition." }
    return [scriptblock]::Create($nodes[0].Extent.Text)
}
function Assert-Test {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
. (Import-TestFunction Get-MemLabsPullDpClientState)
. (Import-TestFunction Confirm-CMDistributionPointHttps)
. (Import-TestFunction Confirm-MemLabsPullDpHttpsClient)

$script:FullClient = $true
$script:HttpsState = 1
$script:PkiReady = 1
$script:AssignedSite = 'NOM'
$script:SetupRunning = $false
$script:InvokeFailure = $false
$script:Messages = @()
$script:ProviderReady = $false
$script:SetFailure = $false
$script:SetCalls = 0
$script:CopyCalls = 0
$script:CleanupCalls = 0
$script:Submission = 0
$script:FailPoll = $false
$script:BootstrapMode = $false
$script:ProcessReadFailure = $false
function Write-DscStatus { param($Message, [switch]$Failure, [switch]$Warning) $script:Messages += "$Message" }
function New-Object {
    param($ComObject, $ErrorAction)
    if ($ComObject -ne 'WindowsInstaller.Installer') { throw "Unexpected COM object: $ComObject" }
    $installer = [pscustomobject]@{}
    $installer | Add-Member ScriptMethod RelatedProducts {
        param($Family)
        if ($Family -ne '{252DA259-82CA-4177-B8D0-49C78937BA3E}') { throw 'Wrong MSI upgrade family.' }
        if ($script:FullClient) { return '{full-client-product}' }
    }
    return $installer
}
function Invoke-CimMethod {
    param($Namespace, $ClassName, $MethodName, $ErrorAction)
    Assert-Test ($Namespace -eq 'root\ccm' -and $ClassName -eq 'SMS_Client' -and $MethodName -eq 'GetAssignedSite') 'Wrong client assignment API.'
    [pscustomobject]@{ ReturnValue = 0; sSiteCode = $script:AssignedSite }
}
function Get-ItemProperty {
    param($LiteralPath, $ErrorAction)
    [pscustomobject]@{ HttpsState = $script:HttpsState; PKICertReady = $script:PkiReady }
}
function Get-CimInstance {
    param($ClassName, $Filter, $ErrorAction)
    Assert-Test ($ClassName -eq 'Win32_Process' -and $Filter -eq "Name='ccmsetup.exe'" -and $ErrorAction -eq 'Stop') 'Process probe is not fail-closed.'
    if ($script:ProcessReadFailure) { throw 'synthetic process enumeration failure' }
    if ($script:SetupRunning) { [pscustomobject]@{ ProcessId = 123 } }
}
function Invoke-Command {
    param($ComputerName, [object[]]$ArgumentList, $ScriptBlock, $ErrorAction)
    if ($script:InvokeFailure) { throw 'synthetic remoting failure' }
    if ($script:BootstrapMode -and $ArgumentList.Count -eq 3) {
        Assert-Test ($ArgumentList[1] -eq 'NOM' -and $ArgumentList[2] -eq 'mp.lab.test') 'Bootstrap lost site/HTTPS MP identity.'
        $script:FullClient = $true
        $script:HttpsState = 1
        $script:PkiReady = 1
        return [pscustomobject]@{ ExitCode = $script:Submission }
    }
    & $ScriptBlock @ArgumentList
}
function Get-MemLabsConfigMgrRoleHttpsState {
    param($ServerFQDN, $SiteCode, $Role)
    [pscustomobject]@{ Ready = $script:ProviderReady -or $Role -eq 'MP'; Detail = 'fixture provider state' }
}
function Set-CMDistributionPoint {
    [CmdletBinding()]
    param($SiteSystemServerName, $SiteCode, $ClientCommunicationType, $CertificatePath, [securestring]$CertificatePassword, [switch]$Force)
    $script:SetCalls++
    if ($script:SetFailure) { throw 'synthetic provider write failure' }
    Assert-Test ($ClientCommunicationType -eq 'Https' -and $SiteSystemServerName -eq 'source.lab.test' -and $SiteCode -eq 'NOM') 'Provider repair lost exact target/HTTPS.'
    $script:ProviderReady = $true
}
function Test-Path { param($LiteralPath, $PathType) return $true }
function Get-Content { param($LiteralPath, $ErrorAction) return 'synthetic-fixture-password' }
function Wait-CMRoleRegistered {
    param($RoleName, $ServerFQDN, $TimeoutSeconds, $PollSeconds, $Probe)
    if ($script:FailPoll) { return $null }
    & $Probe
}
function Get-CMSite { param($SiteCode, $ErrorAction) [pscustomobject]@{ Type = 2; ServerName = 'primary.lab.test' } }
function Get-CMManagementPoint { param($SiteCode, $ErrorAction) [pscustomobject]@{ NetworkOSPath = '\\mp.lab.test' } }
function New-Item { param($Path, $ItemType, $ErrorAction) }
function Copy-Item { param($Path, $Destination, [switch]$Recurse, [switch]$Force, $ErrorAction) $script:CopyCalls++ }
function Remove-Item { param($LiteralPath, [switch]$Recurse, [switch]$Force, $ErrorAction) $script:CleanupCalls++ }

$cases = 0
foreach ($case in @(
    @{ Full = $true; Ssl = 1; Pki = 1; Site = 'NOM'; Setup = $false; Expected = $true },
    @{ Full = $false; Ssl = 1; Pki = 1; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 0x100; Pki = 1; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 0x180; Pki = 1; Site = 'NOM'; Setup = $false; Expected = $true },
    @{ Full = $true; Ssl = 0x80; Pki = 1; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 0x40000001; Pki = 1; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 0x80000001L; Pki = 1; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 1; Pki = 0; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 1; Pki = -1; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 1; Pki = [uint32]::MaxValue; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 1; Pki = $null; Site = 'NOM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 1; Pki = 1; Site = 'DIM'; Setup = $false; Expected = $false },
    @{ Full = $true; Ssl = 1; Pki = 1; Site = 'NOM'; Setup = $true; Expected = $false }
)) {
    $script:FullClient = $case.Full; $script:HttpsState = $case.Ssl; $script:PkiReady = $case.Pki
    $script:AssignedSite = $case.Site; $script:SetupRunning = $case.Setup
    $state = Get-MemLabsPullDpClientState -ServerFQDN pull.lab.test -SiteCode NOM
    Assert-Test ($state.Ready -eq $case.Expected) "Wrong client preflight result: $($state.Detail)"
    $cases++
}
$script:SetupRunning = $false; $script:AssignedSite = 'NOM'
Assert-Test (-not (Confirm-CMDistributionPointHttps -ServerFQDN source.lab.test -SiteCode NOM -ReadOnly)) 'Read-only source was accepted as HTTPS.'
Assert-Test ($script:SetCalls -eq 0) 'Retained source was mutated.'
$script:SetFailure = $true
Assert-Test (-not (Confirm-CMDistributionPointHttps -ServerFQDN source.lab.test -SiteCode NOM)) 'Provider write error became success.'
$script:SetFailure = $false
Assert-Test (Confirm-CMDistributionPointHttps -ServerFQDN source.lab.test -SiteCode NOM) 'Source HTTPS repair failed.'
$writes = $script:SetCalls
Assert-Test (Confirm-CMDistributionPointHttps -ServerFQDN source.lab.test -SiteCode NOM) 'Correct source failed no-op.'
Assert-Test ($script:SetCalls -eq $writes) 'Correct source was rewritten.'
$cases += 4

$script:FullClient = $false
Assert-Test (-not (Confirm-MemLabsPullDpHttpsClient -ServerFQDN pull.lab.test -SiteCode NOM -ReadOnly)) 'Partial client became ready on retained target.'
Assert-Test ($script:CopyCalls -eq 0) 'Read-only client prerequisite staged setup.'
$script:BootstrapMode = $true
Assert-Test (Confirm-MemLabsPullDpHttpsClient -ServerFQDN pull.lab.test -SiteCode NOM) 'Full PKI client was not bootstrapped.'
Assert-Test ($script:CopyCalls -eq 1 -and $script:CleanupCalls -eq 1) 'Bootstrap source was not staged/cleaned exactly once.'
Assert-Test (Confirm-MemLabsPullDpHttpsClient -ServerFQDN pull.lab.test -SiteCode NOM) 'Correct full client failed no-op.'
Assert-Test ($script:CopyCalls -eq 1) 'Correct client was reinstalled.'
$script:FullClient = $false; $script:Submission = 1603
Assert-Test (-not (Confirm-MemLabsPullDpHttpsClient -ServerFQDN pull.lab.test -SiteCode NOM)) 'Failed setup became success.'
Assert-Test ($script:CleanupCalls -eq 1) 'Failed setup source was deleted while it could still be in use.'
$script:FullClient = $false; $script:Submission = 0; $script:FailPoll = $true
Assert-Test (-not (Confirm-MemLabsPullDpHttpsClient -ServerFQDN pull.lab.test -SiteCode NOM)) 'Unconverged client became success.'
$script:InvokeFailure = $true
Assert-Test (-not (Confirm-MemLabsPullDpHttpsClient -ServerFQDN pull.lab.test -SiteCode NOM)) 'Remoting error became client readiness.'
$cases += 6
$script:InvokeFailure = $false
$script:FullClient = $true; $script:HttpsState = 1; $script:PkiReady = 1
$script:ProcessReadFailure = $true
$caught = $null
try { $null = Get-MemLabsPullDpClientState -ServerFQDN pull.lab.test -SiteCode NOM } catch { $caught = $_ }
Assert-Test ($caught -and "$caught" -like '*process enumeration failure*') 'Unreadable process state became client readiness.'
$script:ProcessReadFailure = $false
$cases++

$bootstrap = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Confirm-MemLabsPullDpHttpsClient'
}, $true))[0]
$launcher = @($bootstrap.FindAll({
    param($node)
    $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-Command'
}, $true))[0]
$launcherBlock = @($launcher.CommandElements | Where-Object { $_ -is [Management.Automation.Language.ScriptBlockExpressionAst] })[0].ScriptBlock.GetScriptBlock()
& {
    param($Block)
    $script:LaunchCalls = 0
    $script:WaitMilliseconds = 0
    $script:WaitExpires = $false
    function Start-Process {
        param($FilePath, $ArgumentList, [switch]$PassThru, $ErrorAction)
        $script:LaunchCalls++
        Assert-Test ($ArgumentList -contains '/UsePKICert' -and $ArgumentList -contains '/mp:https://mp.lab.test' -and
            $ArgumentList -contains 'SMSMP=https://mp.lab.test' -and $ArgumentList -contains 'SMSSITECODE=NOM') 'Launcher lost PKI/HTTPS assignment arguments.'
        Assert-Test ($FilePath -eq "$env:windir\Temp\fixture-stage\ccmsetup.exe") 'Launcher is not using local staged source.'
        $process = [pscustomobject]@{ ExitCode = 0; Id = 123 }
        $process | Add-Member ScriptMethod WaitForExit {
            param($Milliseconds)
            $script:WaitMilliseconds = $Milliseconds
            return -not $script:WaitExpires
        }
        return $process
    }
    $result = & $Block fixture-stage NOM mp.lab.test
    Assert-Test ($result.ExitCode -eq 0 -and $script:LaunchCalls -eq 1 -and $script:WaitMilliseconds -eq 600000) 'Launcher did not use a bounded process wait.'
    foreach ($fault in @('active', 'unreadable', 'timeout')) {
        $script:SetupRunning = $fault -eq 'active'
        $script:ProcessReadFailure = $fault -eq 'unreadable'
        $script:WaitExpires = $fault -eq 'timeout'
        $before = $script:LaunchCalls
        $caught = $null
        try { $null = & $Block fixture-stage NOM mp.lab.test } catch { $caught = $_ }
        Assert-Test ($null -ne $caught) "Launcher accepted '$fault'."
        if ($fault -ne 'timeout') { Assert-Test ($script:LaunchCalls -eq $before) "Launcher started setup after '$fault'." }
    }
} $launcherBlock
$script:ProcessReadFailure = $false; $script:SetupRunning = $false
$cases += 4

$repairPath = $RepairScriptPath
if (-not $repairPath) { $repairPath = Join-Path $PSScriptRoot 'Repair-PullDpHttps.ps1' }
$repairAst = [Management.Automation.Language.Parser]::ParseFile($repairPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "$repairPath has parse errors: $errors" }
$repairAssignment = @($repairAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$repair'
}, $true))[0]
$repairBlock = @($repairAssignment.FindAll({
    param($node)
    $node -is [Management.Automation.Language.ScriptBlockExpressionAst]
}, $false))[0].ScriptBlock.GetScriptBlock()
& {
    param($Block)
    function Import-Module { param($Name, $ErrorAction) }
    function Get-PSDrive { param($Name, $PSProvider, $ErrorAction) [pscustomobject]@{ Name = $Name } }
    function Push-Location { param($Path) }
    function Pop-Location {}
    function Get-CMSite {
        param($SiteCode, $ErrorAction)
        $name = $env:COMPUTERNAME
        if ($script:RepairFault -eq 'owner') { $name = 'other-primary' }
        [pscustomobject]@{ Type = 2; ServerName = $name }
    }
    function Get-WmiObject {
        param($Namespace, $Class, $Filter, $ErrorAction)
        if ($script:RepairFault -eq 'read') { throw 'synthetic role read error' }
        $source = '\\source.lab.test\'
        if ($script:RepairFault -eq 'wrong-source') { $source = '\\other-source.lab.test\' }
        $values = @($source)
        if ($script:RepairFault -eq 'multiple-sources') { $values += '\\other-source.lab.test\' }
        $flag = 1
        if ($script:RepairFault -eq 'not-pull') { $flag = 0 }
        $pull = [pscustomobject]@{
            NALPath = '\\pull.lab.test\'
            Props = @([pscustomobject]@{ PropertyName = 'IsPullDP'; Value = $flag })
            PropLists = @([pscustomobject]@{ PropertyListName = 'SourceDistributionPoints'; Values = $values })
        }
        $pull | Add-Member ScriptMethod Get {}
        if ($script:RepairFault -ne 'missing-pull') { $pull }
        if ($script:RepairFault -eq 'duplicate-pull') { $pull }
        if ($script:RepairFault -ne 'missing-source') { [pscustomobject]@{ NALPath = '\\source.lab.test\' } }
    }
    function Confirm-CMDistributionPointHttps {
        param($ServerFQDN, $SiteCode, [switch]$ReadOnly)
        if (-not $ReadOnly) { $script:RepairMutations++ }
        return $true
    }
    function Confirm-MemLabsPullDpHttpsClient {
        param($ServerFQDN, $SiteCode, [switch]$ReadOnly)
        if (-not $ReadOnly) { $script:RepairMutations++ }
        return $true
    }
    function Get-MemLabsPullDpClientState { param($ServerFQDN, $SiteCode) [pscustomobject]@{ Ready = $true } }
    $oldModulePath = $env:SMS_ADMIN_UI_PATH
    $env:SMS_ADMIN_UI_PATH = 'synthetic-module-path'
    try {
        foreach ($fault in @('owner', 'read', 'missing-pull', 'duplicate-pull', 'missing-source', 'wrong-source', 'multiple-sources', 'not-pull', 'none')) {
            $script:RepairFault = $fault
            $script:RepairMutations = 0
            $caught = $null
            $result = $null
            try { $result = & $Block $env:COMPUTERNAME NOM pull.lab.test source.lab.test ' ' } catch { $caught = $_ }
            if ($fault -eq 'none') {
                if ($caught) { throw $caught }
                Assert-Test ($result.Status -eq 'PKI preflight verified' -and $result.ContentTransfersVerified -eq $false -and $script:RepairMutations -eq 2) 'Valid repair lost explicit preflight-only output.'
                $script:RepairMutations = 0
                $null = & $Block $env:COMPUTERNAME NOM pull.lab.test source.lab.test ' ' $true
                Assert-Test ($script:RepairMutations -eq 0) 'Independent postcondition attempted mutation.'
            }
            else {
                Assert-Test ($null -ne $caught -and $script:RepairMutations -eq 0) "Invalid '$fault' repair input mutated a guest."
            }
        }
    }
    finally { $env:SMS_ADMIN_UI_PATH = $oldModulePath }
} $repairBlock
$cases += 9

$coordinatorPath = Join-Path $PSScriptRoot 'Invoke-MemLabsLiveOperation.ps1'
$coordinatorAst = [Management.Automation.Language.Parser]::ParseFile($coordinatorPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "$coordinatorPath has parse errors: $errors" }
$requiredCallbackGuards = @($coordinatorAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.IfStatementAst] -and
        ($node.Clauses[0].Item1.Extent.Text -eq '$Mode -ne ''Observe'' -and -not $Postcondition' -or
         $node.Clauses[0].Item1.Extent.Text -eq '$Mode -ne ''Observe'' -and -not $FailureDiagnostics')
}, $true))
Assert-Test ($requiredCallbackGuards.Count -eq 2) 'Coordinator required-callback guards changed; update the boundary fixture.'
$fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) "MemLabs-PullDpHttps-Test-$([guid]::NewGuid().ToString('N'))"
try {
    $fixtureTools = Join-Path $fixtureRoot 'vmbuild\tools'
    $null = Microsoft.PowerShell.Management\New-Item -Path $fixtureTools -ItemType Directory -Force
    $fixtureCoordinator = Join-Path $fixtureTools 'Invoke-MemLabsLiveOperation.ps1'
    $fixtureText = @'
param($Mode, $Intent, $Target, $Operation, $Postcondition, $FailureDiagnostics, [switch]$IncludeOperationOutput)
'@ + [Environment]::NewLine + (($requiredCallbackGuards | ForEach-Object { $_.Extent.Text }) -join [Environment]::NewLine) + @'

$order = [Collections.Generic.List[string]]::new()
try {
    if ($Mode -ne 'Mutate' -or @($Target).Count -ne 3 -or
        $Target -notcontains 'site-vm' -or $Target -notcontains 'pull' -or $Target -notcontains 'source') {
        throw 'Invalid mutation classification or exact lease targets.'
    }
    $order.Add('Operation')
    $output = @(& $Operation 3>$null 4>$null 5>$null 6>$null)
    $order.Add('Postcondition')
    $postconditionOutput = @(& $Postcondition $output 3>$null 4>$null 5>$null 6>$null)
    if ($postconditionOutput.Count -ne 1 -or $postconditionOutput[0] -isnot [bool] -or -not $postconditionOutput[0]) {
        throw 'Postcondition did not return exactly True.'
    }
    [pscustomobject]@{ Order = @($order); OperationOutput = $output }
}
catch {
    $order.Add('FailureDiagnostics')
    $null = @(& $FailureDiagnostics 3>$null 4>$null 5>$null 6>$null)
    throw 'generic coordinator failure without an inner exception'
}
'@
    [IO.File]::WriteAllText($fixtureCoordinator, $fixtureText)
    & {
        param($Tool, $FixtureRoot)
        $hostProbe = [pscustomobject]@{ Fault = ''; Modes = [Collections.Generic.List[bool]]::new() }
        function Invoke-Command {
            param($VMName, [pscredential]$Credential, $ScriptBlock, [object[]]$ArgumentList, $ErrorAction)
            Assert-Test ($VMName -eq 'site-vm' -and $ArgumentList[1] -eq 'NOM' -and
                $ArgumentList[2] -eq 'pull.lab.test' -and $ArgumentList[3] -eq 'source.lab.test') 'Host callback escaped exact repair targets.'
            $readOnly = $ArgumentList.Count -eq 6 -and $ArgumentList[5] -eq $true
            $hostProbe.Modes.Add($readOnly)
            if (-not $readOnly -and $hostProbe.Fault -eq 'operation') {
                throw 'retained setup source: \\pull\admin$\Temp\fixture-stage'
            }
            if ($readOnly -and $hostProbe.Fault -eq 'readback') { throw 'client readback unavailable' }
            if ($readOnly -and $hostProbe.Fault -eq 'shape') { return [pscustomobject]@{ Status = 'wrong shape' } }
            [pscustomobject]@{ Status = 'PKI preflight verified'; ContentTransfersVerified = $false }
        }
        $credential = [pscredential]::new('synthetic-fixture-user', [securestring]::new())
        foreach ($fault in @('none', 'operation', 'readback', 'shape')) {
            $hostProbe.Fault = $fault
            $hostProbe.Modes.Clear()
            $caught = $null
            $result = $null
            try {
                $result = & $Tool -MemLabsRoot $FixtureRoot -SiteServerVmName site-vm -SiteCode NOM -PullDpFqdn pull.lab.test -SourceDpFqdn source.lab.test -Credential $credential -Confirm:$false
            }
            catch { $caught = $_ }
            if ($fault -eq 'none') {
                if ($caught) { throw $caught }
                Assert-Test (($result.Order -join ',') -eq 'Operation,Postcondition' -and
                    ($hostProbe.Modes -join ',') -eq 'False,True') "Host repair/postcondition ordering or read-only boundary changed: order='$($result.Order -join ',')' modes='$($hostProbe.Modes -join ',')'."
            }
            else {
                Assert-Test ($null -ne $caught -and "$caught" -like '*generic coordinator failure*') "Host '$fault' did not preserve coordinator correlation."
                Assert-Test (@($hostProbe.Modes | Where-Object { -not $_ }).Count -eq 1 -and
                    $hostProbe.Modes[$hostProbe.Modes.Count - 1]) "Host '$fault' diagnostic callback attempted mutation."
                if ($fault -eq 'operation') {
                    Assert-Test ("$caught" -like '*retained setup source*fixture-stage*' -and
                        $null -ne $caught.Exception.InnerException) 'Coordinator suppression discarded original error or retained staging path.'
                }
                elseif ($fault -eq 'readback') { Assert-Test ("$caught" -like '*client readback unavailable*') 'Postcondition/diagnostic error was lost.' }
                else { Assert-Test ("$caught" -like '*unexpected result*') 'False postcondition lost its failure reason.' }
            }
        }
    } $repairPath $fixtureRoot
}
finally {
    if ([IO.Directory]::Exists($fixtureRoot)) { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fixtureRoot -Recurse -Force }
}
$cases += 4
Write-Host "Pull DP HTTPS regression tests passed ($cases cases)."
