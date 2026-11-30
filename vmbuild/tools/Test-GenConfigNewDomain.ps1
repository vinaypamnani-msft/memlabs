<#
.SYNOPSIS
    Verifies that new-domain authoring resolves proxy dependencies without replaying VM creation.
#>
[CmdletBinding()]
param([string] $RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$script:Assertions = 0

function Assert-True {
    param([bool] $Condition, [string] $Message)
    $script:Assertions++
    if (-not $Condition) { throw $Message }
}

function Import-TestFunction {
    param([string] $Path, [string] $Name)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count) { throw "$Path has parse errors: $($errors -join '; ')" }
    $definitions = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    if ($definitions.Count -ne 1) { throw "Expected one $Name definition, found $($definitions.Count)." }
    [scriptblock]::Create($definitions[0].Extent.Text)
}

$newDomainPath = Join-Path $RootPath 'common\Common.GenConfig.NewDomain.ps1'
$addVmPath = Join-Path $RootPath 'common\Common.GenConfig.AddVM.ps1'
foreach ($name in 'Select-NewDomainConfig', 'Get-NewMachineName', 'Get-NewSiteCode') {
    . (Import-TestFunction -Path $newDomainPath -Name $name)
}
foreach ($name in 'Add-NewVMForRole', 'Resolve-AvailableNewVmName', 'Get-NetworkForVM',
    'Test-ConfigNeedsProxy', 'Add-ProxyVMIfMissing') {
    . (Import-TestFunction -Path $addVmPath -Name $name)
}
. (Import-TestFunction -Path (Join-Path $RootPath 'common\Common.GenConfig.Existing.ps1') -Name 'New-UserConfig')
. (Import-TestFunction -Path (Join-Path $RootPath 'common\Common.GenConfig.Validation.ps1') -Name 'Get-TestResult')

function Write-Log {
    [CmdletBinding()]
    param($Message, [switch] $LogOnly, [switch] $Warning, [switch] $Failure)
}
function Get-List {
    [CmdletBinding()]
    param($Type, [Alias('Domain')] $DomainName)
}
function Get-VM {
    [CmdletBinding()]
    param($Name)
}
function Get-List2 { param($DeployConfig); @($DeployConfig.virtualMachines) }
function Get-ValidSubnets { '192.168.3.0' }
function Get-ValidDomainNames { @{ 'treyresearch.net' = 'TRY-' } }
function get-PrefixForDomain { param($Domain); 'TRY-' }
function Get-MemlabsVmStorageRoot { 'C:\fixture-vms' }
function Get-CMLatestBaselineVersion { '2509' }
function Get-CmVersionWithHintFallback { param($DomainDefaults, $FallbackVersion); $DomainDefaults.CMVersion }
function Select-Subnet { param($Config, $CurrentNetworkIsValid, $CurrentVM); '192.168.4.0' }
function Get-EligiblePushSites { param($Config, $Domain) }
function Test-VmNoInternetEligible { param($VM); $false }
function Test-VmIsLinux { param($VM); $VM.role -eq 'Proxy' }
function Set-SiteSystemPropertiesForOperatingSystem { param($VirtualMachine) }
function get-RoleForSitecode { param($ConfigToCheck, $SiteCode); 'Primary' }
function Clear-StaleValidationMessagesForVM {
    param($VmName)
    if ($script:FailProxyCleanup) { throw 'Fixture proxy helper failure.' }
}
function Set-DefaultLocaleForVM {
    param($ConfigToCheck, $VirtualMachine, [switch] $RequireAvailable)
    $VirtualMachine | Add-Member -NotePropertyName locale -NotePropertyValue 'en-US' -Force
}
function Select-Options {
    param($Rootproperty)
    $defaults = $Rootproperty.domainDefaults
    $defaults.DeploymentType = $script:Case.DeploymentType
    $defaults.DomainName = 'treyresearch.net'
    $defaults.Network = '192.168.3.0'
    $defaults.DefaultServerOS = 'Server 2025'
    $defaults.IncludeClients = $script:Case.IncludeClients
    $defaults.UseProxyForClients = $script:Case.ClientProxy
    $defaults.UseProxyForCM = $script:Case.CmProxy
}
function Add-ErrorMessage {
    param($Message, $Property, [switch] $Persist, [switch] $Warning)
    $script:Messages.Add([string] $Message)
}
function Test-Configuration {
    param($InputObject, [switch] $Fast)
    if ($script:ValidationSnapshots.Count -ge 5) { throw 'New-domain authoring kept retrying a failed validation.' }
    $script:ValidationSnapshots.Add(($InputObject | ConvertTo-Json -Depth 10 | ConvertFrom-Json))
    $failures = 0
    $warnings = 0
    $messages = @()
    if ((Test-ConfigNeedsProxy -ConfigToModify $InputObject) -and
        @($InputObject.virtualMachines | Where-Object { $_.role -eq 'Proxy' }).Count -eq 0) {
        $failures++
        $messages += 'Proxy-enabled clients have no Proxy VM.'
    }
    if (@($InputObject.virtualMachines | Where-Object { $_.role -eq 'DC' }).Count -gt 1) {
        $warnings++
        $messages += 'Multiple DC roles found.'
    }
    if ($script:Case.FailValidation) {
        $failures++
        $messages += 'Fixture validation failure for correction in the deployment menu.'
    }
    [pscustomobject]@{
        Valid = ($failures -eq 0 -and $warnings -eq 0)
        Failures = $failures
        Warnings = $warnings
        Message = $messages -join "`r`n"
    }
}

$tempDirectory = Join-Path ([IO.Path]::GetTempPath()) "MemLabs-GenConfigNewDomain-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $tempDirectory
$script:Common = [pscustomobject]@{ ConfigPath = $tempDirectory }
$script:FailProxyCleanup = $false
$cases = @(
    @{ DeploymentType = 'Primary Site only'; IncludeClients = $true; ClientProxy = $true; CmProxy = $false; ProxyCount = 1 },
    @{ DeploymentType = 'CAS and Primary'; IncludeClients = $true; ClientProxy = $true; CmProxy = $false; ProxyCount = 1 },
    @{ DeploymentType = 'No ConfigMgr'; IncludeClients = $true; ClientProxy = $true; CmProxy = $false; ProxyCount = 1 },
    @{ DeploymentType = 'Primary Site only'; IncludeClients = $false; ClientProxy = $false; CmProxy = $true; ProxyCount = 1 },
    @{ DeploymentType = 'No ConfigMgr'; IncludeClients = $false; ClientProxy = $true; CmProxy = $true; ProxyCount = 0 },
    @{ DeploymentType = 'Primary Site only'; IncludeClients = $true; ClientProxy = $false; CmProxy = $false; ProxyCount = 0; FailValidation = $true }
)

try {
    foreach ($script:Case in $cases) {
        $script:ValidationSnapshots = [Collections.Generic.List[object]]::new()
        $script:Messages = [Collections.Generic.List[string]]::new()
        $config = Select-NewDomainConfig
        $vms = @($config.virtualMachines)
        Write-Host "$($script:Case.DeploymentType): $($vms.vmName -join ', ')"
        $hasCm = $script:Case.DeploymentType -ne 'No ConfigMgr'
        $casCount = [int] ($script:Case.DeploymentType -eq 'CAS and Primary')
        $clientCount = if ($script:Case.IncludeClients) { 2 } else { 0 }

        Assert-True (@($vms | Where-Object { $_.role -eq 'DC' }).Count -eq 1) 'The wizard created more than one DC.'
        Assert-True (@($vms | Where-Object { $_.role -eq 'Primary' }).Count -eq [int] $hasCm) 'The wizard duplicated or lost the Primary.'
        Assert-True (@($vms | Where-Object { $_.role -eq 'CAS' }).Count -eq $casCount) 'The wizard duplicated or lost the CAS.'
        Assert-True (@($vms | Where-Object { $_.role -eq 'SiteSystem' }).Count -eq [int] $hasCm) 'The default DP/MP topology changed.'
        Assert-True (@($vms | Where-Object { $_.role -eq 'DomainMember' }).Count -eq $clientCount) 'The wizard duplicated or lost the requested clients.'
        Assert-True (@($vms | Where-Object { $_.role -eq 'Proxy' }).Count -eq $script:Case.ProxyCount) 'Proxy creation does not match the created VMs that opted in.'
        Assert-True ($vms.Count -eq (1 + 2 * [int] $hasCm + $casCount + $clientCount + $script:Case.ProxyCount)) 'Unexpected VMs were added.'
        Assert-True ($script:ValidationSnapshots.Count -eq 1) 'The wizard validated partial state or retried VM creation.'
        $validated = $script:ValidationSnapshots[0]
        Assert-True ($validated.virtualMachines.Count -eq $vms.Count -and
            $validated.vmOptions.domainName -eq 'treyresearch.net' -and
            $validated.vmOptions.prefix -eq 'TRY-' -and
            $validated.vmOptions.network -eq '192.168.3.0') 'Validation did not receive the completed target-domain configuration.'
        Assert-True (($script:Messages -join ';') -notlike '*clients have no Proxy*') 'Missing-proxy errors were emitted before dependencies were resolved.'
        if ($script:Case.FailValidation) {
            Assert-True (($script:Messages -join ';') -like '*Fixture validation failure*') 'A failed validation was hidden instead of being reported for correction.'
        }
    }

    $script:Case = $cases[0]
    $script:ValidationSnapshots.Clear()
    $script:Messages.Clear()
    $script:FailProxyCleanup = $true
    $proxyError = $null
    try { $null = Select-NewDomainConfig }
    catch { $proxyError = $_ }
    finally { $script:FailProxyCleanup = $false }
    Assert-True ($null -ne $proxyError -and $proxyError.Exception.Message -eq 'Fixture proxy helper failure.') 'Proxy-helper failures were swallowed.'
    Assert-True ($script:ValidationSnapshots.Count -eq 0) 'Authoring validated a configuration after its proxy helper failed.'

    $recovered = Select-NewDomainConfig
    Assert-True ($script:ValidationSnapshots.Count -eq 1) 'Authoring did not recover after the proxy-helper failure.'
    Assert-True ($recovered.virtualMachines.Count -eq 6 -and
        @($recovered.virtualMachines | Where-Object { $_.role -eq 'DC' }).Count -eq 1 -and
        @($recovered.virtualMachines | Where-Object { $_.role -eq 'Proxy' }).Count -eq 1) 'Recovery retained or duplicated VMs from the failed authoring attempt.'
}
finally {
    $savedDefaultsPath = Join-Path $tempDirectory '_domainDefaults.json'
    if (Test-Path -LiteralPath $savedDefaultsPath) { Remove-Item -LiteralPath $savedDefaultsPath -Force }
    Remove-Item -LiteralPath $tempDirectory -Force
}

Write-Host "PASS -- $script:Assertions new-domain authoring assertions."
