#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()][string]$InstanceName = 'MSSQLSERVER',
    [datetime]$SinceUtc = [datetime]::UtcNow.AddMinutes(-30),
    [string]$OutputPath,
    [switch]$AsJson
)

$ErrorActionPreference = 'Stop'
if ($AsJson -and $PSBoundParameters.ContainsKey('OutputPath')) {
    throw 'Use either AsJson or OutputPath, not both.'
}
$collectionErrors = [Collections.Generic.List[string]]::new()
$probes = [Collections.Generic.List[object]]::new()
$logs = [Collections.Generic.List[object]]::new()
$credentialPattern = '(?i)(password|pwd|token|secret)["'']?\s*[:=]|Authorization\s*:\s*Bearer'
$serviceName = if ($InstanceName -ieq 'MSSQLSERVER') { 'MSSQLSERVER' } else { "MSSQL`$$InstanceName" }
$logPath = $null
$dumpInventory = @()
$dumpInventoryTruncated = $false

function ConvertTo-SqlDiagnosticLogTail {
    param([string[]]$Lines)

    $output = [Collections.Generic.List[string]]::new()
    $entry = @{
        Lines = [Collections.Generic.List[string]]::new()
        Sensitive = $false; Redactions = 0; CharactersTruncated = $false; LeadingFragmentOmitted = $false
    }
    $flush = {
        if ($entry.Lines.Count) {
            if ($entry.Sensitive) {
                $output.Add('[REDACTED: credential-bearing SQL log entry omitted]')
                $entry.Redactions++
            }
            else { foreach ($line in $entry.Lines) { $output.Add($line) } }
        }
        $entry.Lines.Clear()
        $entry.Sensitive = $false
    }
    foreach ($line in $Lines) {
        if ($line -match '^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}') {
            & $flush
        }
        elseif (-not $entry.Lines.Count) {
            $entry.LeadingFragmentOmitted = $true
            continue
        }
        if ($line -match $credentialPattern) { $entry.Sensitive = $true }
        if ($line.Length -gt 2048) { $entry.CharactersTruncated = $true }
        $entry.Lines.Add($line.Substring(0, [Math]::Min(2048, $line.Length)))
    }
    & $flush
    [pscustomobject]@{
        Content = $output -join "`r`n"
        CapturedLines = $output.Count
        CredentialEntriesOmitted = $entry.Redactions
        CharactersTruncated = $entry.CharactersTruncated
        LeadingFragmentOmitted = $entry.LeadingFragmentOmitted
    }
}

try {
    $service = Get-Service -Name $serviceName -ErrorAction Stop
    $probes.Add([pscustomobject]@{
            Name = 'SqlService'; Success = $true
            Data = @([pscustomobject]@{ Name = $service.Name; Status = "$($service.Status)"; StartType = "$($service.StartType)" })
            Error = $null
        })
}
catch {
    $collectionErrors.Add("SQL service '$serviceName': $($_.Exception.Message)")
    $probes.Add([pscustomobject]@{ Name = 'SqlService'; Success = $false; Data = @(); Error = $_.Exception.Message })
}

try {
    $instances = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL' -ErrorAction Stop
    $instance = $instances.PSObject.Properties[$InstanceName]
    if (-not $instance -or [string]::IsNullOrWhiteSpace("$($instance.Value)")) {
        throw "SQL instance '$InstanceName' is not registered."
    }
    $parameters = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$($instance.Value)\MSSQLServer\Parameters" -ErrorAction Stop
    $errorLogArguments = @($parameters.PSObject.Properties | Where-Object {
            $_.Name -like 'SQLArg*' -and $_.Value -is [string] -and
                $_.Value.StartsWith('-e', [StringComparison]::OrdinalIgnoreCase)
        })
    if ($errorLogArguments.Count -ne 1) { throw 'Expected exactly one SQL ERRORLOG startup argument.' }
    $logPath = $errorLogArguments[0].Value.Substring(2).Trim().Trim('"')
    if (-not [IO.Path]::IsPathRooted($logPath) -or $logPath.StartsWith('\\')) {
        throw 'SQL ERRORLOG must resolve to a local, rooted path.'
    }
    $logPath = [IO.Path]::GetFullPath($logPath)
    $probes.Add([pscustomobject]@{ Name = 'SqlErrorLogPath'; Success = $true; Data = @($logPath); Error = $null })
}
catch {
    $collectionErrors.Add("SQL ERRORLOG discovery: $($_.Exception.Message)")
    $probes.Add([pscustomobject]@{ Name = 'SqlErrorLogPath'; Success = $false; Data = @(); Error = $_.Exception.Message })
}

if ($logPath) {
    foreach ($path in @($logPath, "$logPath.1")) {
        $log = [ordered]@{
            Path = $path; OriginalLengthBytes = $null; LastWriteTimeUtc = $null
            CaptureMode = 'Tail1000LinesMax2048Characters'; Content = $null
            CapturedLines = 0; TailTruncated = $false; CharactersTruncated = $false
            LeadingFragmentOmitted = $false; CredentialEntriesOmitted = 0; Error = $null
        }
        try {
            $file = Get-Item -LiteralPath $path -ErrorAction Stop
            $log.OriginalLengthBytes = $file.Length
            $log.LastWriteTimeUtc = $file.LastWriteTimeUtc
            $lines = @(Get-Content -LiteralPath $path -Tail 1001 -ErrorAction Stop)
            $log.TailTruncated = $lines.Count -gt 1000
            if ($log.TailTruncated) { $lines = @($lines | Select-Object -Last 1000) }
            $safe = ConvertTo-SqlDiagnosticLogTail -Lines $lines
            if (-not $safe.CapturedLines -and $lines.Count) {
                throw 'No timestamped SQL log entries were recognized; an unverified leading fragment was not exported.'
            }
            foreach ($property in @('Content', 'CapturedLines', 'CharactersTruncated',
                    'LeadingFragmentOmitted', 'CredentialEntriesOmitted')) {
                $log[$property] = $safe.$property
            }
        }
        catch {
            $log.CaptureMode = 'Failed'
            $log.Error = "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
            $collectionErrors.Add("SQL log '$path': $($log.Error)")
        }
        $logs.Add([pscustomobject]$log)
    }
    try {
        $dumpFiles = @(Get-ChildItem -LiteralPath (Split-Path -Path $logPath -Parent) -Filter 'SQLDump*' -File -ErrorAction Stop |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 11)
        $dumpInventoryTruncated = $dumpFiles.Count -gt 10
        $dumpInventory = @($dumpFiles | Select-Object -First 10 Name, Length, LastWriteTimeUtc)
    }
    catch { $collectionErrors.Add("SQL dump inventory: $($_.Exception.Message)") }
}

foreach ($channel in @(
        @{ LogName = 'Application'; ProviderName = $serviceName },
        @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-FailoverClustering' }
    )) {
    try {
        $events = @()
        try {
            $events = @(Get-WinEvent -FilterHashtable @{
                    LogName = $channel.LogName; ProviderName = $channel.ProviderName
                    StartTime = $SinceUtc.ToUniversalTime()
                } -MaxEvents 100 -ErrorAction Stop)
        }
        catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
        }
        $rows = @(foreach ($event in $events) {
                $message = "$($event.Message)"
                $redacted = $message -match $credentialPattern
                if ($redacted) { $message = '[REDACTED: credential-bearing event omitted]' }
                [pscustomobject]@{
                    TimeCreatedUtc = $event.TimeCreated.ToUniversalTime().ToString('o')
                    Id = $event.Id; Level = $event.LevelDisplayName
                    Message = $message.Substring(0, [Math]::Min(2048, $message.Length))
                    MessageTruncated = $message.Length -gt 2048; Redacted = $redacted
                }
            })
        $probes.Add([pscustomobject]@{
                Name = "$($channel.LogName)Events"; Success = $true
                Data = $rows; LimitReached = $events.Count -eq 100; Error = $null
            })
    }
    catch {
        $collectionErrors.Add("$($channel.LogName) SQL/cluster events: $($_.Exception.Message)")
        $probes.Add([pscustomobject]@{
                Name = "$($channel.LogName)Events"; Success = $false; Data = @(); Error = $_.Exception.Message
            })
    }
}

$evidence = [ordered]@{
    SchemaVersion = 1; ComputerName = $env:COMPUTERNAME; CollectedAt = [datetime]::UtcNow.ToString('o')
    InstanceName = $InstanceName; Probes = $probes.ToArray(); Logs = $logs.ToArray()
    EventWindowStartUtc = $SinceUtc.ToUniversalTime().ToString('o')
    DumpInventory = $dumpInventory; DumpInventoryTruncated = $dumpInventoryTruncated
    CollectionErrors = $collectionErrors.ToArray()
    Note = 'Read-only local registry, ERRORLOG tails, events, and dump-file metadata. No SQL connection, service changes, or dump bodies.'
}
$json = $evidence | ConvertTo-Json -Depth 10
if ($AsJson) { $json }
elseif ($OutputPath) { $json | Set-Content -LiteralPath $OutputPath -Encoding UTF8 -ErrorAction Stop }
else { [pscustomobject]$evidence }
