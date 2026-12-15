<#
.SYNOPSIS
    Guards ConfigMgr version aliases and selectable baseline media revisions.

.DESCRIPTION
    Reproduces the modern GenConfig shape that carries cmOptions at the config
    root, on the top-level site server, and on other site-role VMs. Run under
    both PowerShell 7 and Windows PowerShell 5.1.
#>
[CmdletBinding()]
param (
    [string] $RootPath
)

if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }

$script:Failures = 0
$script:LatestBaselineCalls = 0

function Assert-Equal {
    param ($Expected, $Actual, [string] $What)

    $passed = "$Expected" -eq "$Actual"
    if (-not $passed) { $script:Failures++ }
    $color = if ($passed) { 'Green' } else { 'Red' }
    Write-Host ('{0}  {1}' -f $(if ($passed) { 'PASS' } else { 'FAIL' }), $What) -ForegroundColor $color
    if (-not $passed) {
        Write-Host "      expected: $Expected" -ForegroundColor Red
        Write-Host "      actual:   $Actual" -ForegroundColor Red
    }
}

function Import-TestFunction {
    param (
        [Parameter(Mandatory = $true)] [string] $Path,
        [Parameter(Mandatory = $true)] [string] $Name
    )

    $errors = $null
    $tokens = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if (@($errors).Count -ne 0) {
        throw "$Path has $(@($errors).Count) parse error(s)"
    }
    $definition = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    if ($definition.Count -ne 1) {
        throw "Expected one $Name definition in $Path, found $($definition.Count)"
    }
    return [scriptblock]::Create($definition[0].Extent.Text)
}

function Get-CMLatestBaselineVersion {
    $script:LatestBaselineCalls++
    return '2509'
}

$sourcePath = Join-Path $RootPath 'common\Common.Config.ps1'
if (-not (Test-Path -LiteralPath $sourcePath)) {
    Write-Host "SETUP FAIL: source not found at $sourcePath" -ForegroundColor Red
    exit 2
}
. (Import-TestFunction -Path $sourcePath -Name 'Resolve-CmVersionAlias')
. (Import-TestFunction -Path $sourcePath -Name 'Get-CmVersionWithHintFallback')
. (Import-TestFunction -Path $sourcePath -Name 'Resolve-VmCmOptions')
. (Import-TestFunction -Path $sourcePath -Name 'Resolve-ConfigCmVersionAliases')

Write-Host "engine : $($PSVersionTable.PSVersion)"
Write-Host "source : $sourcePath"
Write-Host ''

Assert-Equal '2509' (Resolve-CmVersionAlias -Version 'current-branch') 'current-branch resolves to latest baseline'
Assert-Equal '2603' (Resolve-CmVersionAlias -Version '2603') 'explicit version passes through unchanged'
Assert-Equal 1 $script:LatestBaselineCalls 'direct alias resolution reads latest baseline once'
$script:LatestBaselineCalls = 0

$actualOptions = [pscustomobject]@{ Version = '2509' }
$versionHint = [pscustomobject]@{ CMVersion = '2603' }
Assert-Equal '2509' (Get-CmVersionWithHintFallback -CmOptions $actualOptions -DomainDefaults $versionHint -FallbackVersion 'current-branch') 'actual cmOptions wins over domain-default hint'
Assert-Equal '2603' (Get-CmVersionWithHintFallback -DomainDefaults $versionHint -FallbackVersion 'current-branch') 'domain-default hint seeds a missing actual version'
Assert-Equal 'current-branch' (Get-CmVersionWithHintFallback -FallbackVersion 'current-branch') 'fallback is used only when actual and hint are missing'

$config = [pscustomobject]@{
    cmOptions       = [pscustomobject]@{ Version = 'current-branch' }
    virtualMachines = @(
        [pscustomobject]@{
            vmName    = 'PS1SITE'
            role      = 'Primary'
            cmOptions = [pscustomobject]@{ Version = 'current-branch' }
        },
        [pscustomobject]@{
            vmName    = 'PS1DPMP1'
            role      = 'SiteSystem'
            cmOptions = [pscustomobject]@{ Version = 'current-branch' }
        },
        [pscustomobject]@{
            vmName    = 'PS2SITE'
            role      = 'Primary'
            cmOptions = [pscustomobject]@{ Version = '2603' }
        }
    )
}

Resolve-ConfigCmVersionAliases -Config $config

Assert-Equal '2509' $config.cmOptions.Version 'root current-branch alias resolves to latest baseline'
Assert-Equal '2509' $config.virtualMachines[0].cmOptions.Version 'top-level site-server alias resolves to latest baseline'
Assert-Equal '2509' $config.virtualMachines[1].cmOptions.Version 'resolved site-role copy resolves to latest baseline'
Assert-Equal '2603' $config.virtualMachines[2].cmOptions.Version 'explicit target version is preserved'
Assert-Equal 1 $script:LatestBaselineCalls 'latest baseline is resolved once for all copies'

$script:LatestBaselineCalls = 0
$explicitConfig = [pscustomobject]@{
    cmOptions       = [pscustomobject]@{ Version = '2603' }
    virtualMachines = @()
}
Resolve-ConfigCmVersionAliases -Config $explicitConfig
Assert-Equal 0 $script:LatestBaselineCalls 'explicit-only config does not resolve an unused alias'

$emptyConfig = [pscustomobject]@{ virtualMachines = @() }
Resolve-ConfigCmVersionAliases -Config $emptyConfig
Assert-Equal 0 $script:LatestBaselineCalls 'config without cmOptions is a safe no-op'

$validationPath = Join-Path $RootPath 'common\Common.Validation.Functional.ps1'
$validationText = Get-Content -LiteralPath $validationPath -Raw
$resolveCall = 'Resolve-CmVersionAlias -Version ([string]$releaseOptions.version)'
$argumentValue = '$tftpProbeText, $effectiveCmVersion, $consoleHelperSource, $providerQueryDefinition `'
Assert-Equal 1 ([regex]::Matches($validationText, [regex]::Escape($resolveCall))).Count 'Phase 11 independently resolves the configured version'
Assert-Equal 1 ([regex]::Matches($validationText, [regex]::Escape($argumentValue))).Count 'Phase 11 passes the concrete version to the guest probe'

$rdcPath = Join-Path $RootPath 'common\Common.RdcMan.ps1'
. (Import-TestFunction -Path $rdcPath -Name 'Get-RDCManCmVersionForVM')
$primaryOptions = [pscustomobject]@{ Version = '2503' }
$displayPrimary = [pscustomobject]@{ vmName = 'PS1SITE'; role = 'Primary'; siteCode = 'PS1'; cmOptions = $primaryOptions }
$displaySiteSystem = [pscustomobject]@{ vmName = 'PS1DPMP1'; role = 'SiteSystem'; siteCode = 'PS1' }
$displayConfig = [pscustomobject]@{ virtualMachines = @($displayPrimary, $displaySiteSystem) }
Assert-Equal 'CM2503' (Get-RDCManCmVersionForVM -VM $displayPrimary -Config $displayConfig -DomainDefaults $versionHint) 'connection label uses actual top-level cmOptions over hint'
Assert-Equal 'CM2503' (Get-RDCManCmVersionForVM -VM $displaySiteSystem -Config $displayConfig -DomainDefaults $versionHint) 'connection label inherits actual hierarchy version over hint'
$missingPrimary = [pscustomobject]@{ vmName = 'PS2SITE'; role = 'Primary'; siteCode = 'PS2' }
$missingConfig = [pscustomobject]@{ virtualMachines = @($missingPrimary) }
Assert-Equal 'CM2603' (Get-RDCManCmVersionForVM -VM $missingPrimary -Config $missingConfig -DomainDefaults $versionHint) 'connection label uses hint only when actual cmOptions is missing'

$addVmText = Get-Content -LiteralPath (Join-Path $RootPath 'common\Common.GenConfig.AddVM.ps1') -Raw
$cmMenuText = Get-Content -LiteralPath (Join-Path $RootPath 'common\Common.GenConfig.CmMenus.ps1') -Raw
$newDomainText = Get-Content -LiteralPath (Join-Path $RootPath 'common\Common.GenConfig.NewDomain.ps1') -Raw
Assert-Equal 1 ([regex]::Matches($addVmText, [regex]::Escape('Get-CmVersionWithHintFallback -DomainDefaults $ConfigToModify.domainDefaults'))).Count 'new top-level VM consumes version hint only while creating missing cmOptions'
Assert-Equal 1 ([regex]::Matches($cmMenuText, [regex]::Escape('Get-CmVersionWithHintFallback -DomainDefaults $Global:Config.domainDefaults'))).Count 'lazy CM menu initialization consumes hint only when cmOptions is missing'
Assert-Equal 0 ([regex]::Matches($newDomainText, [regex]::Escape('$newConfig.cmOptions.version = $newconfig.domainDefaults.CMVersion'))).Count 'new-domain wizard never overwrites actual cmOptions from a hint'

& {
    $Common = [pscustomobject]@{
        OfflineMode = $false
        AzureFilesPath = 'C:\MediaRevisionTest'
        Supported = [pscustomobject]@{ CMVersions = @('2609-SR2', '2609-SR1', '2609') }
        Colors = [pscustomobject]@{ GenConfigTip = 'DarkGray' }
        AzureFileList = [pscustomobject]@{
            CMVersions = @(
                [pscustomobject]@{
                    baselineVersion = '2609'; mediaVersion = '2609-SR1'; withdrawn = $true
                    versions = @('2609-SR1'); filename = 'CM\ConfigMgr_2609.iso'
                },
                [pscustomobject]@{
                    baselineVersion = '2609'; mediaVersion = '2609-SR2'
                    versions = @('2609', '2609-SR2'); filename = 'CM\ConfigMgr_2609_SR2.iso'
                }
            )
        }
    }
    foreach ($name in @('Get-CMVersions', 'Get-CMBaselineVersion', 'Get-CMLatestBaselineVersion', 'Get-CMLatestVersion')) {
        . (Import-TestFunction -Path (Join-Path $RootPath 'Common.ps1') -Name $name)
    }
    . (Import-TestFunction -Path (Join-Path $RootPath 'common\Common.Phases.ps1') -Name 'Get-CmIsoPathForVersion')
    . (Import-TestFunction -Path (Join-Path $RootPath 'common\Common.GenConfig.CmMenus.ps1') -Name 'Get-CMVersionMenu')
    function Write-Log { param($Message, [switch]$LogOnly) }
    function write-host2 { param($ForegroundColor, $Object, [switch]$NoNewLine) }
    function Get-ConfigCmOptions { param($Config) return $Config.cmOptions }
    $observed = @{}
    function Get-Menu2 {
        param($MenuName, $Prompt, $optionArray, $CurrentValue, [switch]$Test, [switch]$split)
        $observed.Choices = @($optionArray)
        $observed.Current = $CurrentValue
        return 'ESCAPE'
    }
    $previousCommon = Get-Variable -Name Common -Scope Global -ErrorAction SilentlyContinue
    $previousConfig = Get-Variable -Name Config -Scope Global -ErrorAction SilentlyContinue
    $previousCommonValue = if ($previousCommon) { $previousCommon.Value } else { $null }
    $previousConfigValue = if ($previousConfig) { $previousConfig.Value } else { $null }
    try {
        $Global:Common = $Common
        $Global:Config = [pscustomobject]@{ cmOptions = [pscustomobject]@{ OfflineSCP = $false } }
        Assert-Equal '2609-SR2' (Get-CMLatestBaselineVersion) 'latest baseline ignores withdrawn media even when listed first'
        Assert-Equal '2609-SR2' (Get-CMLatestVersion) 'latest version defaults to the current media revision'
        Assert-Equal '2609-SR2' (Resolve-CmVersionAlias -Version 'current-branch') 'current-branch resolves to the current media revision'
        $revisionCatalog = $Common.AzureFileList.CMVersions
        $Common.AzureFileList.CMVersions = @([pscustomobject]@{ baselineVersion = '2509'; versions = @('2509') })
        Assert-Equal '2509' (Get-CMLatestBaselineVersion) 'legacy catalogs without media revisions preserve their baseline default'
        $Common.AzureFileList.CMVersions = $revisionCatalog
        Assert-Equal (Join-Path $Common.AzureFilesPath 'CM\ConfigMgr_2609_SR2.iso') `
            (Get-CmIsoPathForVersion -CmVersion '2609') 'legacy 2609 selects the SR2 ISO'
        Assert-Equal (Join-Path $Common.AzureFilesPath 'CM\ConfigMgr_2609.iso') `
            (Get-CmIsoPathForVersion -CmVersion '2609-SR1') 'explicit SR1 selects the preserved ISO'
        foreach ($offline in @($false, $true)) {
            $Global:Config.cmOptions.OfflineSCP = $offline
            Get-CMVersionMenu -property ([pscustomobject]@{ Version = '2609' }) -name Version -CurrentValue '2609'
            Assert-Equal 2 $observed.Choices.Count "revision menu has no duplicate legacy alias (OfflineSCP=$offline)"
            Assert-Equal $true (($observed.Choices -join ';') -match '2609-SR1.*withdrawn') "revision menu identifies withdrawn SR1 (OfflineSCP=$offline)"
            Assert-Equal $true (($observed.Choices -join ';') -match '2609-SR2.*current') "revision menu identifies current SR2 (OfflineSCP=$offline)"
            Assert-Equal '2609-SR2' $observed.Current "legacy selection highlights current media (OfflineSCP=$offline)"
        }
        $Common.OfflineMode = $true
        function Test-Path { param($Path) return $Path -like '*ConfigMgr_2609_SR2.iso' }
        $available = @(Get-CMVersions)
        Assert-Equal $true ($available -contains '2609-SR2') 'missing SR1 cache does not hide cached SR2'
        Assert-Equal $false ($available -contains '2609-SR1') 'uncached SR1 is not offered in host offline mode'
    }
    finally {
        if ($previousCommon) { $Global:Common = $previousCommonValue } else { Remove-Variable -Name Common -Scope Global }
        if ($previousConfig) { $Global:Config = $previousConfigValue } else { Remove-Variable -Name Config -Scope Global }
    }
}

$installPath = Join-Path $RootPath 'DSC\phases\InstallAndUpdateSCCM.ps1'
$installAst = [System.Management.Automation.Language.Parser]::ParseFile($installPath, [ref]$null, [ref]$null)
$updateDecision = @($installAst.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and
        $_.Clauses[0].Item1.Extent.Text -like '*cmDownloadVersion.baselineVersion*'
    })
if ($updateDecision.Count -ne 1) { throw 'Expected one baseline-versus-update decision in InstallAndUpdateSCCM.ps1.' }
$decisionScript = [scriptblock]::Create('$UpdateRequired = $false' + "`n" + $updateDecision[0].Extent.Text + "`n" + '$UpdateRequired')
foreach ($version in @('2609-SR1', '2609-SR2', '2703')) {
    $cmo = [pscustomobject]@{ version = $version; InstallSCP = $true; OfflineSCP = $false }
    $ThisVM = [pscustomobject]@{ thisParams = [pscustomobject]@{ cmDownloadVersion = [pscustomobject]@{ baselineVersion = '2609' } } }
    Assert-Equal ($version -eq '2703') (& $decisionScript) `
        "$($cmo.version) requests an in-console update only when its release differs from baseline $($ThisVM.thisParams.cmDownloadVersion.baselineVersion)"
}

Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "FAIL: $script:Failures assertion(s) failed." -ForegroundColor Red
    exit 1
}

Write-Host 'PASS: ConfigMgr version aliases normalize in every supported cmOptions location.' -ForegroundColor Green
exit 0