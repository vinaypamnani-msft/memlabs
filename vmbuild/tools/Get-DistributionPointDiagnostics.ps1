#requires -Version 5.1
<#
.SYNOPSIS
    Collects read-only Pull DP, transfer, DP-provider and source-IIS evidence.
.DESCRIPTION
    Runs inside a DP through automatic failure capture or locally with AsJson.
    Does not restart services, submit downloads, or change configuration.
    Active and rolled logs up to 8 MiB are read in full; larger logs retain
    12000 lines, capped at 4 MiB of text. IIS retains the four newest files per
    site. Missing evidence, read errors and truncation are recorded explicitly.
    Use Export-PullDpDiagnostics.ps1 on the labhost for collection and redaction.
#>
[CmdletBinding()]
param([switch]$AsJson, [string]$OutputPath, [switch]$ExpectPullDp)

$ErrorActionPreference = 'Stop'
if ($AsJson -and $OutputPath) { throw 'Specify AsJson or OutputPath, not both.' }
$probes = [Collections.Generic.List[object]]::new()
$logs = [Collections.Generic.List[object]]::new()
$collectionErrors = [Collections.Generic.List[string]]::new()
$directories = [Collections.Generic.List[string]]::new()

function Invoke-DpDiagnosticProbe {
    param([string]$Name, [scriptblock]$Action)
    $probe = [ordered]@{ Name = $Name; Success = $false; Data = @(); Error = $null }
    try {
        $probe.Data = @(& $Action)
        $probe.Success = $true
    }
    catch {
        $probe.Error = "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
        $collectionErrors.Add("$Name`: $($probe.Error)")
    }
    $probes.Add([pscustomobject]$probe)
    [pscustomobject]$probe
}

function Read-DpDiagnosticLog {
    param([string]$Path)
    $log = [ordered]@{
        Path = $Path; OriginalLengthBytes = $null; LastWriteTimeUtc = $null
        CaptureMode = 'Full'; Truncated = $false; Content = $null; Error = $null
    }
    try {
        $file = Get-Item -LiteralPath $Path -ErrorAction Stop
        $log.OriginalLengthBytes = $file.Length
        $log.LastWriteTimeUtc = $file.LastWriteTimeUtc
        if ($file.Length -le 8MB) {
            $log.Content = [string](Get-Content -LiteralPath $Path -Raw -ErrorAction Stop)
        }
        else {
            $log.CaptureMode = 'Last12000Lines'
            $log.Truncated = $true
            $log.Content = (Get-Content -LiteralPath $Path -Tail 12000 -ErrorAction Stop) -join "`r`n"
            if ($log.Content.Length -gt 4MB) {
                $log.Content = $log.Content.Substring($log.Content.Length - 4MB)
                $log.CaptureMode = 'Last4MiCharactersOf12000Lines'
            }
        }
    }
    catch {
        $log.CaptureMode = 'Failed'
        $log.Error = "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
    }
    [pscustomobject]$log
}

foreach ($serviceName in @('CcmExec', 'BITS', 'W3SVC', 'WAS')) {
    $null = Invoke-DpDiagnosticProbe "Service:$serviceName" {
        Get-Service -Name $serviceName -ErrorAction Stop |
            Select-Object Name, @{ Name = 'Status'; Expression = { "$($_.Status)" } }
    }
}
$null = Invoke-DpDiagnosticProbe 'ClientLogDirectory' {
    $path = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\CCM\Logging\@GLOBAL' -Name LogDirectory -ErrorAction Stop).LogDirectory
    if (-not $path -or [IO.Path]::IsPathRooted($path) -eq $false -or $path -like '\\*') {
        throw 'Client LogDirectory is absent or not a local absolute path.'
    }
    $directories.Add($path)
    $path
}
$null = Invoke-DpDiagnosticProbe 'DpShare' {
    $shares = @(Get-CimInstance -ClassName Win32_Share -Filter "Name='SMS_DP$'" -OperationTimeoutSec 10 -ErrorAction Stop)
    if (-not $shares.Count) { throw 'SMS_DP$ share was not found.' }
    foreach ($share in $shares) {
        if ($share.Path -and $share.Path -notlike '\\*') {
            $directories.Add((Join-Path $share.Path 'sms\logs'))
        }
        $share | Select-Object Name, Path
    }
}
$null = Invoke-DpDiagnosticProbe 'FixedDisks' {
    Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -OperationTimeoutSec 10 -ErrorAction Stop |
        Select-Object DeviceID, Size, FreeSpace
}
$null = Invoke-DpDiagnosticProbe 'BitsJobs' {
    Import-Module BitsTransfer -ErrorAction Stop
    Get-BitsTransfer -AllUsers -ErrorAction Stop |
        Select-Object JobId, DisplayName, JobState, CreationTime, ModificationTime,
            BytesTransferred, BytesTotal, ErrorDescription, ErrorCode,
            @{ Name = 'RemoteFiles'; Expression = { @($_.FileList | ForEach-Object { $_.RemoteName }) } }
}

foreach ($drive in [IO.DriveInfo]::GetDrives()) {
    if ($drive.DriveType -ne [IO.DriveType]::Fixed -or -not $drive.IsReady) { continue }
    foreach ($suffix in @('SMS_CCM\Logs', 'Windows\CCM\Logs', 'Program Files\SMS_CCM\Logs', 'SMS_DP$\sms\logs')) {
        $directories.Add((Join-Path $drive.RootDirectory.FullName $suffix))
    }
}
$inventory = [Collections.Generic.List[object]]::new()
foreach ($directory in @($directories | Sort-Object -Unique)) {
    $null = Invoke-DpDiagnosticProbe "LogInventory:$directory" {
        if (-not (Test-Path -LiteralPath $directory -PathType Container -ErrorAction Stop)) {
            [pscustomobject]@{ Path = $directory; Status = 'Absent' }
            return
        }
        $files = @(Get-ChildItem -LiteralPath $directory -File -ErrorAction Stop |
            Where-Object { $_.Name -match '^(PullDP|DataTransferService|ContentTransferManager|CAS|LocationServices|CcmMessaging|smsdpprov|SMSDPMon|PrestageContent)(-[^\\]+)?\.(log|lo_)$' })
        foreach ($file in $files) { $inventory.Add($file) }
        [pscustomobject]@{ Path = $directory; Status = 'Measured'; Matches = $files.Count }
    }
}

$iis = Invoke-DpDiagnosticProbe 'IisSites' {
    $path = Join-Path $env:windir 'System32\inetsrv\config\applicationHost.config'
    $config = [xml](Get-Content -LiteralPath $path -Raw -ErrorAction Stop)
    $defaults = $config.SelectSingleNode('/configuration/system.applicationHost/sites/siteDefaults/logFile')
    foreach ($site in $config.SelectNodes('/configuration/system.applicationHost/sites/site')) {
        $logFile = $site.SelectSingleNode('logFile')
        $directory = if ($logFile -and $logFile.GetAttribute('directory')) { $logFile.GetAttribute('directory') }
            elseif ($defaults -and $defaults.GetAttribute('directory')) { $defaults.GetAttribute('directory') }
            else { '%SystemDrive%\inetpub\logs\LogFiles' }
        $directory = [Environment]::ExpandEnvironmentVariables($directory)
        [pscustomobject]@{
            Name = $site.GetAttribute('name'); Id = $site.GetAttribute('id')
            LogDirectory = Join-Path $directory "W3SVC$($site.GetAttribute('id'))"
            Bindings = @($site.SelectNodes('bindings/binding') | ForEach-Object {
                [pscustomobject]@{ Protocol = $_.GetAttribute('protocol'); Binding = $_.GetAttribute('bindingInformation') }
            })
            ContentDirectories = @(foreach ($application in $site.SelectNodes('application')) {
                foreach ($directoryEntry in $application.SelectNodes('virtualDirectory')) {
                    $urlPath = $application.GetAttribute('path').TrimEnd('/') + '/' + $directoryEntry.GetAttribute('path').TrimStart('/')
                    [pscustomobject]@{
                        ApplicationPath = $application.GetAttribute('path')
                        VirtualDirectoryPath = $directoryEntry.GetAttribute('path')
                        UrlPath = $urlPath; PhysicalPath = $directoryEntry.GetAttribute('physicalPath')
                    }
                }
            })
        }
    }
}
foreach ($site in @($iis.Data)) {
    $null = Invoke-DpDiagnosticProbe "IisLogInventory:$($site.Name)" {
        if ($site.LogDirectory -like '\\*' -or -not [IO.Path]::IsPathRooted($site.LogDirectory)) {
            throw 'IIS log path is not a local absolute path; remote filesystem probes are not performed.'
        }
        $files = @(Get-ChildItem -LiteralPath $site.LogDirectory -Filter '*.log' -File -ErrorAction Stop |
            Sort-Object LastWriteTimeUtc -Descending)
        foreach ($file in @($files | Select-Object -First 4)) { $inventory.Add($file) }
        [pscustomobject]@{ Path = $site.LogDirectory; Available = $files.Count; Retained = [Math]::Min(4, $files.Count); Truncated = $files.Count -gt 4 }
    }
}
foreach ($file in @($inventory | Sort-Object FullName -Unique)) {
    $log = Read-DpDiagnosticLog -Path $file.FullName
    $logs.Add($log)
    if ($log.Error) { $collectionErrors.Add("$($log.Path): $($log.Error)") }
}
$requiredLogs = @('smsdpprov')
if ($ExpectPullDp) { $requiredLogs += @('PullDP', 'DataTransferService', 'ContentTransferManager') }
foreach ($required in $requiredLogs) {
    if (-not @($logs | Where-Object { [IO.Path]::GetFileName($_.Path) -match "^$required(?:-[^\\]+)?\.(log|lo_)$" -and -not $_.Error }).Count) {
        $collectionErrors.Add("No readable $required log was found. Inspect directory discovery and inventory probes; content absence is not inferred.")
    }
}
$json = [ordered]@{
    ComputerName = $env:COMPUTERNAME; CollectedAt = [datetime]::UtcNow.ToString('o')
    PowerShellVersion = $PSVersionTable.PSVersion.ToString()
    Probes = $probes.ToArray(); Logs = $logs.ToArray(); CollectionErrors = $collectionErrors.ToArray()
    Note = 'Read-only snapshot. BITS jobs and log tails describe collection time, not necessarily the failed attempt. No configuration or service changes.'
} | ConvertTo-Json -Depth 16 -ErrorAction Stop
if ($AsJson) { return $json }
if (-not $OutputPath) { $OutputPath = Join-Path $env:TEMP "$env:COMPUTERNAME-DistributionPointDiagnostics.json" }
Set-Content -LiteralPath $OutputPath -Value $json -Encoding UTF8 -ErrorAction Stop
Get-Item -LiteralPath $OutputPath -ErrorAction Stop
