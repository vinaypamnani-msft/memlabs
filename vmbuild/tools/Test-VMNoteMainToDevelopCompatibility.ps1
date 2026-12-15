<#
.SYNOPSIS
    Exercises current-develop existing-domain logic against VM notes emitted by exact main.

.DESCRIPTION
    The producer functions are lifted from the pinned main Git object and run against an
    in-memory Hyper-V mock. Their serialized Notes JSON is then consumed by the functions
    in the current worktree.
#>
[CmdletBinding()]
param(
    [string] $RootPath,
    [string] $MainRevision = '6f165b5f2d370598d65bf7091c2537f101909dcf'
)

if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$repoRoot = Split-Path -Parent $RootPath
$configText = Get-Content -LiteralPath (Join-Path $RootPath 'common\Common.Config.ps1') -Raw
$script:Failures = 0
$script:ProducerVm = $null
$script:VmStore = @{}
$script:Inventory = @()
$script:LegacyNetbiosNames = @{}
$script:RecoveredCmOptions = @{}
$script:Common = [pscustomobject]@{ MemLabsVersion = '260829.0' }
$global:vm_List = @()

function Write-TestResult {
    param(
        [string] $State,
        [string] $What,
        [string] $Detail = ''
    )

    $color = switch ($State) {
        'PASS' { 'Green' }
        'XFAIL' { 'Yellow' }
        default { 'Red' }
    }
    Write-Host ("{0}  {1}" -f $State, $What) -ForegroundColor $color
    if ($Detail) { Write-Host "      $Detail" -ForegroundColor DarkGray }
}

function Assert-Equal {
    param($Expected, $Actual, [string] $What)

    if ("$Expected" -eq "$Actual") {
        Write-TestResult -State PASS -What $What
        return
    }
    $script:Failures++
    Write-TestResult -State FAIL -What $What -Detail "expected=[$Expected] actual=[$Actual]"
}

function Assert-True {
    param([bool] $Condition, [string] $What, [string] $Detail = '')

    if ($Condition) {
        Write-TestResult -State PASS -What $What
        return
    }
    $script:Failures++
    Write-TestResult -State FAIL -What $What -Detail $Detail
}

function Assert-ThrowsLike {
    param([scriptblock] $Action, [string] $Pattern, [string] $What)

    $message = $null
    try { & $Action } catch { $message = $_.Exception.Message }
    Assert-True ($message -like $Pattern) $What "actual=[$message]"
}

function Get-GitFileText {
    param([string] $Revision, [string] $Path)

    $lines = @(& git -C $repoRoot show "$Revision`:$Path")
    if ($LASTEXITCODE -ne 0 -or $lines.Count -eq 0) {
        throw "Could not read $Revision`:$Path"
    }
    return [string]::Join([Environment]::NewLine, $lines)
}

function Get-FunctionText {
    param([string] $Text, [string] $Name, [string] $Source)

    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { throw "$Source has $($errors.Count) parse error(s)." }
    $definitions = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    if ($definitions.Count -ne 1) { throw "Expected one $Name definition in $Source, found $($definitions.Count)." }
    return $definitions[0].Extent.Text
}

function Get-WorktreeFunctionText {
    param([string] $RelativePath, [string] $Name)

    $path = Join-Path $RootPath $RelativePath
    if (-not (Test-Path -LiteralPath $path)) { throw "Source file not found: $path" }
    return Get-FunctionText -Text ([IO.File]::ReadAllText($path)) -Name $Name -Source $path
}

$mainCommonText = Get-GitFileText -Revision $MainRevision -Path 'vmbuild/Common.ps1'
$mainNewVmNoteText = Get-FunctionText -Text $mainCommonText -Name New-VmNote -Source "$MainRevision`:vmbuild/Common.ps1"
$mainSetVmNoteText = Get-FunctionText -Text $mainCommonText -Name Set-VMNote -Source "$MainRevision`:vmbuild/Common.ps1"
$currentCommonText = [IO.File]::ReadAllText((Join-Path $RootPath 'Common.ps1'))
$currentNewVmNoteText = Get-FunctionText -Text $currentCommonText -Name New-VmNote -Source 'current:vmbuild/Common.ps1'
$currentSetVmNoteText = Get-FunctionText -Text $currentCommonText -Name Set-VMNote -Source 'current:vmbuild/Common.ps1'

function Invoke-MainNoteProducer {
    param(
        [Parameter(Mandatory)] [object] $DeployConfig,
        [Parameter(Mandatory)] [string] $VmName
    )

    $script:ProducerVm = [pscustomobject]@{ Name = $VmName; Notes = '' }
    Set-Variable -Name Common -Value ([pscustomobject]@{ MemLabsVersion = '260420.0' }) -Scope Local

    function Write-Log {
        param(
            $Message,
            [switch] $Failure,
            [switch] $LogOnly,
            [switch] $Verbose,
            [switch] $Warning
        )
    }

    function Get-VM2 {
        [CmdletBinding()]
        param([Parameter(Position = 0)][string] $Name, [switch] $Fallback)
        if ($script:ProducerVm -and $script:ProducerVm.Name -eq $Name) { return $script:ProducerVm }
        return $null
    }
    function Get-VMNote {
        param([string] $VMName)
        if ($script:ProducerVm -and $script:ProducerVm.Name -eq $VMName -and $script:ProducerVm.Notes -like '*lastUpdate*') {
            return $script:ProducerVm.Notes | ConvertFrom-Json
        }
        return $null
    }
    function Set-VM {
        [CmdletBinding()]
        param(
            [Parameter(ValueFromPipeline = $true)] $InputObject,
            [string] $Notes
        )
        process { $script:ProducerVm.Notes = $Notes }
    }

    . ([scriptblock]::Create($mainSetVmNoteText))
    . ([scriptblock]::Create($mainNewVmNoteText))

    New-VmNote -VmName $VmName -DeployConfig $DeployConfig -InProgress $true
    New-VmNote -VmName $VmName -DeployConfig $DeployConfig -Successful $true
    return [string]$script:ProducerVm.Notes
}

function Invoke-CurrentNoteProducer {
    param(
        [Parameter(Mandatory)] [object] $DeployConfig,
        [Parameter(Mandatory)] [string] $VmName
    )

    $script:ProducerVm = [pscustomobject]@{ Name = $VmName; Notes = '' }
    Set-Variable -Name Common -Value ([pscustomobject]@{ MemLabsVersion = 'current-test' }) -Scope Local
    function Write-Log { param($Message, [switch]$Failure, [switch]$LogOnly, [switch]$Verbose, [switch]$Warning) }
    function Get-VM2 {
        [CmdletBinding()]
        param([Parameter(Position = 0)][string] $Name, [switch] $Fallback)
        if ($script:ProducerVm -and $script:ProducerVm.Name -eq $Name) { return $script:ProducerVm }
        return $null
    }
    function Get-VMNote {
        param([string] $VMName)
        if ($script:ProducerVm -and $script:ProducerVm.Name -eq $VMName -and $script:ProducerVm.Notes -like '*lastUpdate*') {
            return $script:ProducerVm.Notes | ConvertFrom-Json
        }
        return $null
    }
    function Set-VM {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline = $true)] $InputObject, [string] $Notes)
        process { $script:ProducerVm.Notes = $Notes }
    }

    . ([scriptblock]::Create($currentSetVmNoteText))
    . ([scriptblock]::Create($currentNewVmNoteText))
    New-VmNote -VmName $VmName -DeployConfig $DeployConfig -Successful $true
    return [string]$script:ProducerVm.Notes
}

function Write-Log {
    param(
        $Message,
        [switch] $Failure,
        [switch] $LogOnly,
        [switch] $Verbose,
        [switch] $Warning,
        [switch] $Information
    )
}
function Get-VM2 {
    [CmdletBinding()]
    param([Parameter(Position = 0)][string] $Name, [switch] $Fallback)
    return $script:VmStore[$Name]
}
function Get-List {
    param([string] $Type, [string] $DomainName, [switch] $SmartUpdate)
    if ($DomainName) { return @($script:Inventory | Where-Object { $_.domain -eq $DomainName }) }
    return @($script:Inventory)
}
function get-PrefixForDomain {
    param([string] $Domain)
    return [string](@($script:Inventory | Where-Object { $_.domain -eq $Domain } | Select-Object -First 1)[0].prefix)
}
function Get-MemlabsVmStorageRoot { return 'E:\VirtualMachines' }
function Get-CMLatestBaselineVersion { return '2509' }
function Invoke-VmCommand {
    param([string] $VmName, [string] $VmDomainName, [scriptblock] $ScriptBlock, [switch] $SuppressLog)
    return [pscustomobject]@{ ScriptBlockOutput = $script:LegacyNetbiosNames[$VmDomainName] }
}
function Get-CmOptionsFromSiteServerBackup {
    param([string] $VmName, [string] $DomainName)
    return $script:RecoveredCmOptions[$DomainName]
}
function Set-VMNote {
    param([string] $vmName, [object] $vmNote)
}

. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'Common.ps1' -Name Get-VMNote)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'Common.ps1' -Name Get-DomainNetbiosName)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'Common.ps1' -Name Test-VmPhase1Incomplete)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'common\Common.Config.ps1' -Name Test-SiteSystemClientOperatingSystem)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'common\Common.Config.ps1' -Name Get-TopLevelSiteServer)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'common\Common.Config.ps1' -Name Get-ConfigCmOptions)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'common\Common.Config.ps1' -Name Sync-ExistingHierarchyOptionsToDeployConfig)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'common\Common.Config.ps1' -Name Update-VMFromHyperV)))
. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'common\Common.GenConfig.Existing.ps1' -Name New-UserConfig)))

function Convert-MainNoteToInventory {
    param([string] $RawNote)

    $note = $RawNote | ConvertFrom-Json
    $id = [guid]::NewGuid()
    $vm = [pscustomobject]@{
        Name  = [string]$note.vmName
        Id    = $id
        vmID  = $id
        State = 'Running'
        Notes = $RawNote
    }
    $projection = [pscustomobject]@{
        vmName          = $vm.Name
        vmId            = $id
        memoryGB        = 0
        memoryStartupGB = 4
        diskUsedGB      = 0
        Memory          = '4GB'
    }
    $global:vm_List = @($projection)
    Update-VMFromHyperV -vm $vm -vmObject $projection -vmNoteObject $note
    $script:VmStore[$vm.Name] = $vm
    return $projection
}

function New-DcDeployConfig {
    param(
        [string] $Domain = 'nocm.com',
        [string] $NetBios = 'nocm',
        [string] $Prefix = 'NOC-',
        [string] $DeploymentType = 'No ConfigMgr'
    )

    return [pscustomobject]@{
        vmOptions       = [pscustomobject]@{
            prefix = $Prefix; domainName = $Domain; domainNetBiosName = $NetBios
            adminName = 'admin2'; network = '10.220.201.0'
        }
        domainDefaults  = [pscustomobject]@{
            DeploymentType = $DeploymentType; CMVersion = '2403'; DomainName = $Domain
            Network = '10.220.201.0'; DefaultClientOS = 'Windows 11 Latest'
            DefaultServerOS = 'Server 2022'; DefaultSqlVersion = 'Sql Server 2022'
            UseDynamicMemory = $true; IncludeClients = $false; IncludeSSMSOnNONSQL = $false
        }
        virtualMachines = @([pscustomobject]@{
                vmName = "$Prefix`DC1"; role = 'DC'; operatingSystem = 'Server 2022'
                memory = '4GB'; virtualProcs = 2; tpmEnabled = $false; InstallCA = $true
                ForestTrust = 'NONE'; dynamicMinRam = '1GB'
                thisParams = [pscustomobject]@{ MustNotPersist = $true }
                SQLAO = [pscustomobject]@{ MustNotPersist = $true }
            })
    }
}

function Add-PrimaryToDeployConfig {
    param([object] $Config)
    $Config.domainDefaults.DeploymentType = 'Primary Site only'
    $Config.virtualMachines += [pscustomobject]@{
        vmName = "$($Config.vmOptions.prefix)PS1SITE"; role = 'Primary'; siteCode = 'PS1'
        operatingSystem = 'Server 2022'; memory = '12GB'; virtualProcs = 8
        sqlVersion = 'SQL Server 2019'; sqlInstanceName = 'MSSQLSERVER'; sqlPort = '1433'
        cmInstallDir = 'E:\ConfigMgr'; additionalDisks = [pscustomobject]@{ E = '250GB' }
    }
    $Config | Add-Member -NotePropertyName cmOptions -NotePropertyValue ([pscustomobject]@{
            Version = '2403'; Install = $true; PrePopulateObjects = $true; UsePKI = $true
        }) -Force
}

Write-Host "engine  : $($PSVersionTable.PSVersion)"
Write-Host "main    : $MainRevision"
Write-Host "develop : $((git -C $repoRoot rev-parse HEAD).Trim())"
Write-Host ''

$nocmDeploy = New-DcDeployConfig
$nocmDcName = [string]$nocmDeploy.virtualMachines[0].vmName
$nocmRaw = Invoke-MainNoteProducer -DeployConfig $nocmDeploy -VmName $nocmDcName
$nocmNote = $nocmRaw | ConvertFrom-Json

Assert-True ($nocmRaw -like '*lastUpdate*') 'main writer emits the lastUpdate recognition marker'
Assert-Equal '260420.0' $nocmNote.memLabsDeployVersion 'main writer emits its deployment version'
Assert-Equal $false ([bool]$nocmNote.inProgress) 'successful main note clears inProgress'
Assert-Equal $true ([bool]$nocmNote.success) 'successful main note records success'
Assert-Equal 'DC' $nocmNote.role 'main note preserves role'
Assert-Equal 'nocm.com' $nocmNote.domain 'main note preserves domain'
Assert-Equal '10.220.201.0' $nocmNote.network 'main note preserves deployed network'
Assert-Equal 'No ConfigMgr' $nocmNote.domainDefaults.DeploymentType 'main DC note preserves domain defaults'
Assert-Equal $false ($null -ne $nocmNote.PSObject.Properties['domainNetBiosName']) 'main note omits modern domainNetBiosName metadata'
Assert-Equal $false ($null -ne $nocmNote.PSObject.Properties['lastPhaseComplete']) 'main note omits modern phase-completion metadata'
Assert-Equal $false ($null -ne $nocmNote.PSObject.Properties['thisParams']) 'main writer excludes generated thisParams'
Assert-Equal $false ($null -ne $nocmNote.PSObject.Properties['SQLAO']) 'main writer excludes generated SQLAO metadata'

$nocmProjection = Convert-MainNoteToInventory -RawNote $nocmRaw
$script:LegacyNetbiosNames['nocm.com'] = 'nocm'
Assert-Equal 'DC' $nocmProjection.role 'develop hydrates the main role'
Assert-Equal 'nocm.com' $nocmProjection.domain 'develop hydrates the main domain'
Assert-Equal 'Server 2022' $nocmProjection.OperatingSystem 'develop maps deployedOS to OperatingSystem'
Assert-Equal $true ([bool]$nocmProjection.vmBuild) 'develop recognizes the main note as MemLabs-managed'
$blankProjection = [pscustomobject]@{ vmName = 'BLANK-TEST'; vmId = [guid]::NewGuid(); Memory = '4GB' }
Update-VMFromHyperV -vm ([pscustomobject]@{ Name = 'BLANK-TEST'; State = 'Off'; vmID = $blankProjection.vmId }) `
    -vmObject $blankProjection -vmNoteObject ([pscustomobject]@{ role = 'DomainMember'; blankSetting = '' })
Assert-True ($blankProjection.blankSetting -is [string]) 'blank VM-note property remains a string instead of coercing to integer zero'
Assert-Equal '' $blankProjection.blankSetting 'blank VM-note property remains blank'

$readBack = Get-VMNote -VMName $nocmDcName
Assert-True ($null -ne $readBack) 'develop Get-VMNote admits the exact-main note'

$withoutMarker = $nocmRaw | ConvertFrom-Json
$withoutMarker.PSObject.Properties.Remove('lastUpdate')
$script:VmStore[$nocmDcName].Notes = $withoutMarker | ConvertTo-Json -Compress
Assert-Equal $false ([bool](Get-VMNote -VMName $nocmDcName)) 'missing lastUpdate control is rejected'
$script:VmStore[$nocmDcName].Notes = $nocmRaw

$legacyState = Test-VmPhase1Incomplete -VmName $nocmDcName
Assert-Equal $false ([bool]$legacyState.Incomplete) 'older main note without phase stamp is never destructively rebuilt'
Assert-True ($legacyState.Reason -like 'built by older build*') 'legacy safety decision reports its version basis' $legacyState.Reason

$script:Inventory = @($nocmProjection)
$script:LegacyNetbiosNames['nocm.com'] = 'nocm'
$nocmExisting = New-UserConfig -Domain 'nocm.com' -Subnet '10.220.202.0'
Assert-Equal 'nocm' $nocmExisting.vmOptions.domainNetBiosName 'ordinary DNS label reconstructs the expected NetBIOS name'
Assert-Equal 'NOC-' $nocmExisting.vmOptions.prefix 'existing-domain config preserves prefix'
Assert-Equal 'admin2' $nocmExisting.vmOptions.adminName 'existing-domain config preserves admin account'
Assert-Equal '10.220.202.0' $nocmExisting.vmOptions.network 'new VM may target a second subnet'
Assert-Equal 'No ConfigMgr' $nocmExisting.domainDefaults.DeploymentType 'existing-domain config preserves No ConfigMgr defaults'
Assert-Equal $false ($null -ne $nocmExisting.PSObject.Properties['cmOptions']) 'No ConfigMgr domain does not synthesize cmOptions'
Assert-Equal $true ([bool]$nocmExisting.pkiOptions.EnablePKI) 'NOCM CA is recovered from legacy InstallCA metadata'

$disjointDeploy = New-DcDeployConfig -Domain 'sandwich.lab' -NetBios 'TACO' -Prefix 'TAC-'
$disjointRaw = Invoke-MainNoteProducer -DeployConfig $disjointDeploy -VmName 'TAC-DC1'
$disjointProjection = Convert-MainNoteToInventory -RawNote $disjointRaw
$script:Inventory = @($disjointProjection)
$script:LegacyNetbiosNames['sandwich.lab'] = 'TACO'
$disjointExisting = New-UserConfig -Domain 'sandwich.lab' -Subnet '10.220.202.0'
Assert-Equal 'TACO' $disjointExisting.vmOptions.domainNetBiosName 'legacy disjoint NetBIOS name is recovered from the DC'

$legacyPkiDeploy = New-DcDeployConfig -Domain 'legacypki.lab' -NetBios 'LEGACY' -Prefix 'LPK-'
Add-PrimaryToDeployConfig -Config $legacyPkiDeploy
$legacyDcRaw = Invoke-MainNoteProducer -DeployConfig $legacyPkiDeploy -VmName 'LPK-DC1'
$legacyPrimaryRaw = Invoke-MainNoteProducer -DeployConfig $legacyPkiDeploy -VmName 'LPK-PS1SITE'
$legacyDcProjection = Convert-MainNoteToInventory -RawNote $legacyDcRaw
$legacyPrimaryProjection = Convert-MainNoteToInventory -RawNote $legacyPrimaryRaw
$script:Inventory = @($legacyDcProjection, $legacyPrimaryProjection)
$script:LegacyNetbiosNames['legacypki.lab'] = 'LEGACY'
$script:RecoveredCmOptions['legacypki.lab'] = [pscustomobject]@{
    Version = '2403'; Install = $true; PrePopulateObjects = $true; UsePKI = $true
}
$legacyPkiExisting = New-UserConfig -Domain 'legacypki.lab' -Subnet '10.220.202.0'
Assert-Equal $true ([bool]$legacyPkiExisting.pkiOptions.EnablePKI) 'legacy CA metadata reconstructs pkiOptions'
Assert-Equal $true ([bool]$legacyPkiExisting.cmOptions.UsePKI) 'legacy ConfigMgr PKI mode is recovered from the original guest config'
$legacyExpansionConfig = [pscustomobject]@{
    vmOptions       = [pscustomobject]@{ domainName = 'legacypki.lab' }
    virtualMachines = @([pscustomobject]@{ vmName = 'LPK-MEM1'; role = 'DomainMember' })
}
Assert-Equal $true ([bool](Get-ConfigCmOptions -Config $legacyExpansionConfig).UsePKI) 'deploy-time resolver recovers authoritative legacy ConfigMgr PKI mode'

$existingHierarchy = @(
    [pscustomobject]@{
        vmName = 'LPK-CS1SITE'; role = 'CAS'; siteCode = 'CS1'; domain = 'legacypki.lab'
        cmOptions = [pscustomobject]@{ Version = '2403'; Install = $true; PrePopulateObjects = $true; UsePKI = $true }
    }
    [pscustomobject]@{
        vmName = 'LPK-PS1SITE'; role = 'Primary'; siteCode = 'PS1'; parentSiteCode = 'CS1'; domain = 'legacypki.lab'
    }
    [pscustomobject]@{
        vmName = 'LPK-DC1'; role = 'DC'; domain = 'legacypki.lab'; InstallCA = $true
    }
)
$secondaryExpansion = [pscustomobject]@{
    vmOptions = [pscustomobject]@{ domainName = 'legacypki.lab' }
    cmOptions = [pscustomobject]@{ Version = '2509'; Install = $true; UsePKI = $false }
    pkiOptions = [pscustomobject]@{ EnablePKI = $false; IssuingCAVM = ''; UseOfflineRoot = $false; OfflineRootCAVM = '' }
    virtualMachines = @(
        [pscustomobject]@{ vmName = 'LPK-SS1SITE'; role = 'Secondary'; siteCode = 'SS1'; parentSiteCode = 'PS1' }
        [pscustomobject]@{ vmName = 'LPK-PS1SITE'; role = 'Primary'; siteCode = 'PS1'; parentSiteCode = 'CS1'; hidden = $true }
    )
}
$null = Sync-ExistingHierarchyOptionsToDeployConfig -Config $secondaryExpansion -ExistingVMs $existingHierarchy
Assert-Equal '2403' $secondaryExpansion.cmOptions.Version 'existing hierarchy version overrides a stale follow-on fixture target'
Assert-Equal $true ([bool]$secondaryExpansion.cmOptions.UsePKI) 'existing hierarchy PKI mode overrides stale follow-on eHTTP'
Assert-Equal $true ([bool]$secondaryExpansion.pkiOptions.EnablePKI) 'existing hierarchy restores PKI deployment metadata'
Assert-Equal 'LPK-DC1' $secondaryExpansion.pkiOptions.IssuingCAVM 'existing hierarchy restores the issuing CA reference'
Assert-Equal $true ([bool]$secondaryExpansion.virtualMachines[0].cmOptions.UsePKI) 'new Secondary inherits authoritative hierarchy options'
Assert-Equal $true ([bool]$secondaryExpansion.virtualMachines[1].cmOptions.UsePKI) 'hidden parent Primary inherits authoritative hierarchy options'

$freshConfig = [pscustomobject]@{
    vmOptions = [pscustomobject]@{ domainName = 'fresh.test' }
    virtualMachines = @([pscustomobject]@{ vmName = 'FRE-DC1'; role = 'DC' })
}
Assert-Equal 0 @(Sync-ExistingHierarchyOptionsToDeployConfig -Config $freshConfig -ExistingVMs @()).Count `
    'fresh deployment accepts an empty existing inventory'
Assert-Equal 0 @(Sync-ExistingHierarchyOptionsToDeployConfig -Config $freshConfig -ExistingVMs $null).Count `
    'fresh deployment accepts a zero-output existing inventory represented as null'
Assert-True ($configText -match
    '(?s)\$refreshedVmInventoryResult\s*=\s*get-list.+?\[object\[\]\]\$refreshedVmInventory\s*=\s*@\(.+?\$null -ne \$_') `
    'live inventory producer normalizes zero-output refreshes to a typed empty array'

$unrelatedPrimary = [pscustomobject]@{
    vmName = 'LPK-NEWPS'; role = 'Primary'; siteCode = 'NEW'
    cmOptions = [pscustomobject]@{ Version = '2509'; Install = $true; UsePKI = $false }
}
$mixedExpansion = [pscustomobject]@{
    vmOptions = [pscustomobject]@{ domainName = 'legacypki.lab' }
    cmOptions = [pscustomobject]@{ Version = '2509'; Install = $true; UsePKI = $false }
    virtualMachines = @(
        [pscustomobject]@{ vmName = 'LPK-SS2SITE'; role = 'Secondary'; siteCode = 'SS2'; parentSiteCode = 'PS1' }
        $unrelatedPrimary
    )
}
$null = Sync-ExistingHierarchyOptionsToDeployConfig -Config $mixedExpansion -ExistingVMs $existingHierarchy
Assert-Equal '2403' $mixedExpansion.virtualMachines[0].cmOptions.Version 'existing child still receives its hierarchy options in a mixed deployment'
Assert-Equal '2509' $mixedExpansion.virtualMachines[1].cmOptions.Version 'new standalone hierarchy retains its own options'
Assert-Equal '2509' $mixedExpansion.cmOptions.Version 'existing hierarchy does not clobber mixed-deployment root options'

$conflictingTops = @(
    [pscustomobject]@{ vmName = 'LPK-CS1A'; role = 'CAS'; siteCode = 'CS1'; cmOptions = $existingHierarchy[0].cmOptions }
    [pscustomobject]@{ vmName = 'LPK-CS1B'; role = 'CAS'; siteCode = 'CS1'; cmOptions = $existingHierarchy[0].cmOptions }
)
Assert-ThrowsLike {
    Sync-ExistingHierarchyOptionsToDeployConfig -Config $secondaryExpansion -ExistingVMs $conflictingTops
} '*hierarchy ownership is ambiguous*' 'ambiguous existing hierarchy ownership fails closed'

$twoHierarchyConfig = [pscustomobject]@{
    vmOptions = [pscustomobject]@{ domainName = 'multihierarchy.test'; prefix = 'MUL-' }
    cmOptions = [pscustomobject]@{ Version = '2403'; UsePKI = $true }
    virtualMachines = @(
        [pscustomobject]@{
            vmName = 'MUL-CAS'; role = 'CAS'; siteCode = 'CAS'
            cmOptions = [pscustomobject]@{ Version = '2403'; UsePKI = $true }
            ExistingVM = $true; osdMetadataOnly = $true; osdValidate = $true; phase11Validate = $true; pkiReconfigure = $true
        }
        [pscustomobject]@{
            vmName = 'MUL-PRI'; role = 'Primary'; siteCode = 'PRI'
            cmOptions = [pscustomobject]@{ Version = '2509'; UsePKI = $false }
        }
    )
}
$casNote = (Invoke-CurrentNoteProducer -DeployConfig $twoHierarchyConfig -VmName 'MUL-CAS') | ConvertFrom-Json
$primaryNote = (Invoke-CurrentNoteProducer -DeployConfig $twoHierarchyConfig -VmName 'MUL-PRI') | ConvertFrom-Json
Assert-Equal '2403' $casNote.cmOptions.Version 'CAS note persists its own hierarchy options'
Assert-Equal $true ([bool]$casNote.cmOptions.UsePKI) 'CAS note persists its own PKI mode'
foreach ($runtimeProperty in @('ExistingVM', 'osdMetadataOnly', 'osdValidate', 'phase11Validate', 'pkiReconfigure')) {
    Assert-Equal $false ($null -ne $casNote.PSObject.Properties[$runtimeProperty]) `
        "current note excludes per-run routing property '$runtimeProperty'"
}
Assert-Equal '2509' $primaryNote.cmOptions.Version 'standalone Primary note persists its own hierarchy options'
Assert-Equal $false ([bool]$primaryNote.cmOptions.UsePKI) 'standalone Primary note does not inherit root PKI mode'

$script:RecoveredCmOptions['legacypki.lab'] = $null
Assert-ThrowsLike {
    Get-ConfigCmOptions -Config $legacyExpansionConfig
} '*no authoritative deployConfig backup was readable*' 'deploy-time ambiguous legacy ConfigMgr mode fails closed'
Assert-ThrowsLike {
    New-UserConfig -Domain 'legacypki.lab' -Subnet '10.220.202.0'
} '*no authoritative deployConfig backup was readable*' 'ambiguous legacy ConfigMgr mode fails closed'

. ([scriptblock]::Create((Get-WorktreeFunctionText -RelativePath 'common\Common.Config.ps1' -Name Add-RemoteSQLVMToDeployConfig)))
$script:RemoteSqlInventoryLookups = 0
function Get-VMFromList2 {
    param(
        [object] $DeployConfig,
        [string] $VmName,
        [switch] $SmartUpdate,
        [switch] $Global
    )
    $script:RemoteSqlInventoryLookups++
    return $null
}
function Add-ExistingVMToDeployConfig {
    param(
        [string] $VmName,
        [object] $ConfigToModify,
        [bool] $Hidden
    )
}
$freshReplicaConfig = [pscustomobject]@{
    virtualMachines = @(
        [pscustomobject]@{
            vmName = 'FRE-REP1'
            role = 'SiteSystem'
            replicaSqlServerVM = 'FRE-REP1'
        }
    )
}
Add-RemoteSQLVMToDeployConfig -VmName 'FRE-REP1' -ConfigToModify $freshReplicaConfig
Assert-Equal 0 $script:RemoteSqlInventoryLookups `
    'new replica SQL VM already in the config does not require a live Hyper-V inventory lookup'

Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "FAIL: $script:Failures unexpected result(s)." -ForegroundColor Red
    exit 1
}
Write-Host 'PASS: exact-main notes satisfy current-develop compatibility expectations.' -ForegroundColor Green
exit 0