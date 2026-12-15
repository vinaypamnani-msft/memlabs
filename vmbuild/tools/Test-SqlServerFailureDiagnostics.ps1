#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$collector = Join-Path $PSScriptRoot 'Get-SqlServerFailureDiagnostics.ps1'
$fixture = Join-Path ([IO.Path]::GetTempPath()) "memlabs-sql-diagnostics-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path (Join-Path $fixture 'SQL Logs')
$errorLog = Join-Path $fixture 'SQL Logs\CustomError.log'
$fixtureState = [pscustomobject]@{ ErrorLog = $errorLog; Mode = 'Normal'; ExpectedSinceUtc = $null }
$lines = @(0..1009 | ForEach-Object { "2026-12-07 11:45:00.000 spid52 fixture log $_" })
$lines += "2026-12-07 11:45:01.000 spid53 Password='FIRST-SECRET-PART"
$lines += "SECOND-SECRET-PART'"
$lines += '2026-12-07 11:45:02.000 spid54 ' + ('x' * 4096)
[IO.File]::WriteAllLines($fixtureState.ErrorLog, [string[]]$lines)
[IO.File]::WriteAllLines("$($fixtureState.ErrorLog).1", [string[]]@(
        'LEADING-SECRET-FRAGMENT',
        '2026-12-07 11:44:00.000 spid12 older error evidence'
    ))
foreach ($index in 1..12) {
    [IO.File]::WriteAllText((Join-Path $fixture "SQL Logs\SQLDump$index.txt"), 'DUMP-CONTENT-DO-NOT-EXPORT')
}
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Get-Service {
    [CmdletBinding()]
    param($Name)
    Assert-True ($Name -eq 'MSSQL$LAB') 'The collector inspected an unrelated SQL instance.'
    [pscustomobject]@{ Name = $Name; Status = 'Stopped'; StartType = 'Automatic' }
}
function Get-ItemProperty {
    [CmdletBinding()]
    param($LiteralPath)
    if ($fixtureState.Mode -eq 'RegistryFailure') { throw 'fixture SQL registry unavailable' }
    if ($LiteralPath -eq 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL') {
        return [pscustomobject]@{ LAB = 'MSSQL16.LAB'; OTHER = 'MSSQL16.OTHER' }
    }
    Assert-True ($LiteralPath -eq 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL16.LAB\MSSQLServer\Parameters') `
        'The collector guessed the instance registry path.'
    [pscustomobject]@{ SQLArg0 = '-dC:\fixture\master.mdf'; SQLArg1 = "-e`"$($fixtureState.ErrorLog)`"" }
}
function Get-Content {
    [CmdletBinding()]
    param($LiteralPath, [int]$Tail)
    Assert-True ($LiteralPath -in @($fixtureState.ErrorLog, "$($fixtureState.ErrorLog).1") -and $Tail -eq 1001) `
        'The collector read dump bodies, unrelated files, or an unbounded log.'
    if ($fixtureState.Mode -eq 'ReadFailure' -and $LiteralPath -eq $fixtureState.ErrorLog) { throw 'fixture current ERRORLOG unreadable' }
    Microsoft.PowerShell.Management\Get-Content @PSBoundParameters
}
function Get-WinEvent {
    [CmdletBinding()]
    param($FilterHashtable, $MaxEvents)
    Assert-True ($MaxEvents -eq 100 -and
        $FilterHashtable.ProviderName -in @('MSSQL$LAB', 'Microsoft-Windows-FailoverClustering')) `
        'The event collection lost its provider or time/count bounds.'
    if ($fixtureState.ExpectedSinceUtc) {
        Assert-True ($FilterHashtable.StartTime -eq $fixtureState.ExpectedSinceUtc) 'Delayed capture lost the failure-anchored event window.'
    }
    else {
        Assert-True ($FilterHashtable.StartTime -ge [datetime]::UtcNow.AddMinutes(-31)) 'The default event window is unbounded.'
    }
    if ($fixtureState.Mode -eq 'EventFailure' -and $FilterHashtable.LogName -eq 'Application') {
        throw 'fixture application channel unavailable'
    }
    [pscustomobject]@{ Id = 9001; TimeCreated = [datetime]::UtcNow; LevelDisplayName = 'Error'; Message = 'fixture SQL/cluster error' }
    [pscustomobject]@{ Id = 9002; TimeCreated = [datetime]::UtcNow; LevelDisplayName = 'Warning'; Message = 'connection PWD=EVENT-SECRET' }
    [pscustomobject]@{ Id = 9003; TimeCreated = [datetime]::UtcNow; LevelDisplayName = 'Warning'; Message = '{"client_secret":"JSON-EVENT-SECRET"}' }
}

try {
    $payload = @(& $collector -InstanceName LAB -AsJson)
    Assert-True ($payload.Count -eq 1 -and $payload[0] -is [string]) 'The collector did not return one JSON document.'
    $document = $payload[0] | ConvertFrom-Json
    Assert-True ($document.CollectionErrors.Count -eq 0 -and $document.Logs.Count -eq 2 -and
        ($document.Probes | Where-Object Name -eq SqlService).Data[0].Status -eq 'Stopped') `
        'SQL log capture incorrectly depends on a working SQL service or missed independent files.'
    $current = $document.Logs[0]
    Assert-True ($current.CapturedLines -le 1000 -and $current.TailTruncated -and
        $current.CharactersTruncated -and
        @($current.Content -split '\r?\n' | Where-Object { $_.Length -gt 2048 }).Count -eq 0) `
        'The actual log output exceeded its line or character bounds.'
    Assert-True ($current.CredentialEntriesOmitted -eq 1 -and $document.Logs[1].LeadingFragmentOmitted -and
        $payload[0] -notmatch 'FIRST-SECRET-PART|SECOND-SECRET-PART|LEADING-SECRET-FRAGMENT|EVENT-SECRET|JSON-EVENT-SECRET|DUMP-CONTENT-DO-NOT-EXPORT') `
        'Diagnostic capture exported a credential-bearing entry, partial leading record, or dump body.'
    Assert-True ($document.Logs[1].Content -match 'older error evidence' -and
        $document.DumpInventory.Count -eq 10 -and $document.DumpInventoryTruncated) `
        'Rolled ERRORLOG context or bounded dump metadata is missing.'
    foreach ($mode in @('ReadFailure', 'RegistryFailure', 'EventFailure')) {
        $fixtureState.Mode = $mode
        $partial = (& $collector -InstanceName LAB -AsJson) | ConvertFrom-Json
        Assert-True (($partial.CollectionErrors -join '; ') -match 'fixture' -and
            ($partial.Probes | Where-Object Name -eq SystemEvents).Success) `
            "$mode was hidden or prevented independent cluster-event evidence."
        if ($mode -eq 'ReadFailure') {
            Assert-True ($partial.Logs[0].CaptureMode -eq 'Failed' -and
                $partial.Logs[1].Content -match 'older error evidence') 'One failed log read suppressed the rolled log.'
        }
    }
    $fixtureState.Mode = 'Normal'
    $fixtureState.ExpectedSinceUtc = [datetime]::UtcNow.AddHours(-1)
    $delayed = (& $collector -InstanceName LAB -SinceUtc $fixtureState.ExpectedSinceUtc -AsJson) | ConvertFrom-Json
    Assert-True ($delayed.CollectionErrors.Count -eq 0) 'A delayed capture could not retain older failure context.'
}
finally {
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction Stop
}
Write-Host 'PASS -- SQL-node evidence works with the engine stopped, obeys output bounds, redacts credential entries, and records partial failures without dump bodies.'
