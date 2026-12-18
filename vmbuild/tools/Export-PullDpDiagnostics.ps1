#requires -Version 7.0
<#
.SYNOPSIS
    Captures a failed Pull DP and its source from the MemLabs labhost.
.DESCRIPTION
    Run on the labhost using its normal MemLabs Hyper-V access. Uses existing
    VM inventory, credentials, bounded PowerShell Direct and file transfer.
    Only diagnostic staging files are written/removed in guests. No services,
    distributions, IIS settings, or content-library files are changed.
    Captures owning-site logs too. Produces a ZIP and a persistent manifest;
    partial collection is clearly reported and still preserves usable evidence.
.EXAMPLE
    .\Export-PullDpDiagnostics.ps1 -SiteServerVmName ZZ-GYRO -PullDpVmName ZZ-CREPE -SourceDpVmName ZZ-WAFFLE
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SiteServerVmName,
    [Parameter(Mandatory)][string]$PullDpVmName,
    [Parameter(Mandatory)][string]$SourceDpVmName,
    [string]$OutputDirectory = (Join-Path $env:TEMP 'MemLabs-PullDpDiagnostics')
)

$ErrorActionPreference = 'Stop'
if (-not (Get-Command Save-CMRoleFailureDiagnostics -ErrorAction Ignore)) {
    $initialization = @{
        InJob = $true; VerboseEnabled = $false; SkipStorageInit = $true
        SkipMaintenanceRefresh = $true; SkipVmCacheRefresh = $true
        SkipEnvironmentDetection = $true; SkipHostPreparation = $true
    }
    . (Join-Path $PSScriptRoot '..\Common.ps1') @initialization
}
if ($Common.LocalAdmin -isnot [pscredential]) {
    if (-not $Common.CachePath -or -not (Test-Path -LiteralPath (Join-Path $Common.CachePath 'vmbuildadmin.txt') -PathType Leaf -ErrorAction Stop)) {
        throw 'Cached MemLabs guest credentials are unavailable. Use the labhost account that ran the deployment; no collection was started.'
    }
    $loaded = @(Get-LocalAdminCredential)
    if ($loaded.Count -ne 1 -or $loaded[0] -isnot [bool] -or -not $loaded[0] -or $Common.LocalAdmin -isnot [pscredential]) {
        throw 'Cached MemLabs guest credentials are unavailable. Use the labhost account that ran the deployment; no collection was started.'
    }
}
$inventory = @(Get-List -Type VM)
$selected = @(foreach ($name in @($SiteServerVmName, $PullDpVmName, $SourceDpVmName)) {
    $vmMatches = @($inventory | Where-Object { $_.vmName -ieq $name })
    if ($vmMatches.Count -ne 1) { throw "Expected one VM named '$name' in MemLabs inventory; found $($vmMatches.Count)." }
    $vmMatches[0]
})
if (@($selected.vmName | Sort-Object -Unique).Count -ne 3) { throw 'Specify three distinct site/Pull DP/source DP VMs.' }
$domain = "$($selected[0].domain)"
if (-not $domain -or @($selected | Where-Object { $_.domain -ine $domain }).Count) {
    throw 'All three VMs must have the same nonempty inventory domain.'
}
if ($selected[0].role -notin @('Primary', 'CAS')) { throw 'SiteServerVmName must identify a Primary or CAS.' }
$siteCode = "$($selected[0].siteCode)"
if (-not $siteCode) { throw 'The site server inventory has no site code.' }
$targets = @(foreach ($index in 0..2) {
    [pscustomobject]@{
        vmName = $selected[$index].vmName; domain = $domain
        role = if ($index -eq 0) { $selected[$index].role } else { 'SiteSystem' }
        siteCode = $siteCode
        installDP = $index -gt 0
        enablePullDP = $index -eq 1
        pullDPSourceDP = if ($index -eq 1) { $SourceDpVmName } else { $null }
    }
})
$captureDirectory = Join-Path ([IO.Path]::GetFullPath($OutputDirectory)) ("PullDP-{0}-{1}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'), [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $captureDirectory -Force -ErrorAction Stop
$config = [pscustomobject]@{ virtualMachines = $targets }
Write-Host "Observe: collecting $SiteServerVmName, $PullDpVmName and $SourceDpVmName; no deployment repair."
$statusPaths = @(Save-CMRoleFailureDiagnostics -VmName $SiteServerVmName -DomainName $domain -Phase 8 -Roles DP -DeployConfig $config -OutputDirectory $captureDirectory -PassThru)
if ($statusPaths.Count -ne 1) { throw "Collection returned no unique manifest. Inspect $captureDirectory." }
$status = Get-Content -LiteralPath $statusPaths[0] -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
$zip = "$captureDirectory.zip"
$shareablePaths = @($statusPaths[0])
$shareablePaths += @($status.Targets | Where-Object { $_.CaptureStatus -in @('Completed', 'CompletedWithErrors') } |
    ForEach-Object { $_.HostPath })
Compress-Archive -LiteralPath $shareablePaths -DestinationPath $zip -ErrorAction Stop
if ($status.CaptureStatus -ne 'Completed') {
    Write-Warning "Collection is $($status.CaptureStatus). Missing/unreadable evidence is recorded in the manifest; share the ZIP anyway."
}
Write-Host "Capture status: $($status.CaptureStatus)"
Write-Host "Share this archive: $zip"
Get-Item -LiteralPath $zip -ErrorAction Stop
