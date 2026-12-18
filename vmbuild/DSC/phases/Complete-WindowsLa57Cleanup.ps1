#requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('Test', 'Complete')][string]$Mode = 'Test')

$ErrorActionPreference = 'Stop'
$receiptPath = Join-Path $env:ProgramData 'MemLabs\La57StartupCleanup.json'

function Invoke-La57CleanupProcess {
    param(
        [Parameter(Mandatory)][string]$ExecutablePath,
        [Parameter(Mandatory)][string]$LogDirectory,
        [Parameter(Mandatory)][int]$TimeoutMilliseconds
    )

    $null = New-Item -ItemType Directory -Path $LogDirectory -Force -ErrorAction Stop
    $runName = 'La57Cleanup-' + [guid]::NewGuid().ToString('N')
    $stdoutPath = Join-Path $LogDirectory "$runName.stdout.log"
    $stderrPath = Join-Path $LogDirectory "$runName.stderr.log"
    $process = $null
    try {
        $process = Start-Process -FilePath $ExecutablePath -WorkingDirectory (Split-Path $ExecutablePath -Parent) `
            -NoNewWindow -PassThru -ErrorAction Stop `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
        $null = $process.Handle
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            throw "Windows LA57 cleanup process $($process.Id) is still running after its bounded wait. Servicing was not stopped. Output: $stdoutPath; $stderrPath"
        }
        $process.WaitForExit()
        $process.Refresh()
        if ($null -eq $process.ExitCode) { throw 'Windows LA57 cleanup did not report a process exit code.' }
        if ($process.ExitCode -ne 0) {
            $tail = @(
                Get-Content -LiteralPath $stdoutPath -Tail 10 -ErrorAction Stop
                Get-Content -LiteralPath $stderrPath -Tail 10 -ErrorAction Stop
            ) -join ' '
            if ($tail.Length -gt 2048) { $tail = $tail.Substring(0, 2048) }
            if ($process.ExitCode -eq 1 -and
                $tail -match '(?i)5-level paging is not supported on this platform') {
                return [pscustomobject]@{
                    ExitCode = $process.ExitCode
                    ProcessId = $process.Id
                    UnsupportedPlatform = $true
                }
            }
            throw "Windows LA57 cleanup process $($process.Id) exited with code $($process.ExitCode): $tail. Output: $stdoutPath; $stderrPath"
        }
        [pscustomobject]@{
            ExitCode = $process.ExitCode
            ProcessId = $process.Id
            UnsupportedPlatform = $false
        }
    }
    finally {
        # A servicing process must not be killed by the generic bounded-worker cleanup.
        if ($process) { $process.Dispose() }
    }
}

function Get-La57CleanupState {
    param([datetime]$BootTime = [datetime]::MinValue)

    $task = $null
    try {
        $task = Get-ScheduledTask -TaskPath '\Microsoft\Windows\Kernel\' -TaskName 'La57Cleanup' -ErrorAction Stop
    }
    catch {
        if ($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound*') { throw }
    }
    if (-not $task -or "$($task.State)" -eq 'Disabled') {
        $status = if ($task) { 'Disabled' } else { 'NotRegistered' }
        Write-Verbose "Windows LA57 cleanup: $status; the existing task policy is unchanged."
        return [pscustomobject]@{
            Status = $status; Complete = $true; Task = $task; Info = $null
            BootTime = $BootTime; CompletionMethod = 'NotApplicable'
        }
    }

    $actions = @($task.Actions)
    $expectedPath = Join-Path $env:windir 'System32\la57setup.exe'
    if ($actions.Count -ne 1 -or [string]::IsNullOrWhiteSpace("$($actions[0].Execute)") -or
        [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables("$($actions[0].Execute)")) -ine $expectedPath -or
        -not [string]::IsNullOrWhiteSpace("$($actions[0].Arguments)")) {
        throw 'Windows La57Cleanup has an unexpected action; refusing to run or accept a modified cleanup task.'
    }
    if ($BootTime -eq [datetime]::MinValue) {
        $BootTime = (Get-CimInstance -ClassName Win32_OperatingSystem -OperationTimeoutSec 15 -ErrorAction Stop).LastBootUpTime
        if ($BootTime -eq [datetime]::MinValue) { throw 'Windows LA57 cleanup could not determine the current boot time.' }
    }
    $info = Get-ScheduledTaskInfo -InputObject $task -ErrorAction Stop
    if ($info.LastRunTime -isnot [datetime] -or $null -eq $info.LastTaskResult) {
        throw 'Windows La57Cleanup returned incomplete run information.'
    }
    $complete = "$($task.State)" -eq 'Ready' -and
        ($info.LastTaskResult -is [int] -or $info.LastTaskResult -is [long] -or
            $info.LastTaskResult -is [uint32] -or $info.LastTaskResult -is [uint64]) -and $info.LastTaskResult -eq 0 -and
        $info.LastRunTime.ToUniversalTime() -ge $BootTime.ToUniversalTime()
    $completionMethod = if ($complete) { 'ScheduledTask' } else { $null }
    if (-not $complete -and "$($task.State)" -ne 'Running' -and
        (Test-Path -LiteralPath $receiptPath -ErrorAction Stop)) {
        try {
            if ((Get-Item -LiteralPath $receiptPath -ErrorAction Stop).Length -gt 16KB) {
                throw 'Completion receipt exceeds its size bound.'
            }
            $receipt = Get-Content -LiteralPath $receiptPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $binaryHash = (Get-FileHash -LiteralPath $expectedPath -Algorithm SHA256 -ErrorAction Stop).Hash
            $unsupportedPlatformProperty = $receipt.PSObject.Properties['UnsupportedPlatform']
            $unsupportedPlatformFieldValid = -not $unsupportedPlatformProperty -or $unsupportedPlatformProperty.Value -is [bool]
            $unsupportedPlatform = $unsupportedPlatformProperty -and $unsupportedPlatformProperty.Value -is [bool] -and
                $unsupportedPlatformProperty.Value -eq $true
            if (($receipt.SchemaVersion -is [int] -or $receipt.SchemaVersion -is [long]) -and $receipt.SchemaVersion -eq 1 -and
                $unsupportedPlatformFieldValid -and
                ($receipt.ExitCode -is [int] -or $receipt.ExitCode -is [long]) -and
                (($receipt.ExitCode -eq 0 -and -not $unsupportedPlatform) -or ($receipt.ExitCode -eq 1 -and $unsupportedPlatform)) -and
                $receipt.BootTimeUtcTicks -is [long] -and $receipt.BootTimeUtcTicks -eq $BootTime.ToUniversalTime().Ticks -and
                $receipt.ExecutablePath -ieq $expectedPath -and $receipt.ExecutableSha256 -eq $binaryHash) {
                $complete = $true
                $completionMethod = if ($unsupportedPlatform) { 'UnsupportedPlatform' } else { 'Foreground' }
            }
            else { Write-Verbose 'Windows LA57 cleanup: previous receipt does not prove completion for this boot and binary.' }
        }
        catch { Write-Warning "Windows LA57 cleanup receipt is unreadable or invalid; native completion will be re-established: $($_.Exception.Message)" }
    }
    [pscustomobject]@{
        Status = if ($complete) { 'Completed' } else { 'Pending' }
        Complete = $complete; Task = $task; Info = $info; BootTime = $BootTime
        ExecutablePath = $expectedPath; CompletionMethod = $completionMethod
    }
}

$state = Get-La57CleanupState
if ($Mode -eq 'Test') { return [bool]$state.Complete }

$started = $false
$processExitCode = $null
if (-not $state.Complete) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    for ($poll = 1; "$($state.Task.State)" -eq 'Running' -and
        $poll -le 180 -and $timer.Elapsed.TotalSeconds -lt 360; $poll++) {
        if ($poll -eq 1 -or $poll % 15 -eq 0) {
            Write-Verbose "Windows LA57 cleanup: awaiting an already-running Windows instance; elapsed=$([int]$timer.Elapsed.TotalSeconds)s."
        }
        Start-Sleep -Seconds 2
        $state = Get-La57CleanupState -BootTime $state.BootTime
        if ($state.Status -in @('Disabled', 'NotRegistered')) {
            throw 'Windows La57Cleanup was disabled or removed while awaiting completion; readiness is unverified.'
        }
    }
    if ("$($state.Task.State)" -eq 'Running') {
        throw 'An existing Windows LA57 cleanup instance is still running after its bounded wait. Servicing was not stopped; role installation must not continue.'
    }
    if (-not $state.Complete) {
        $remainingMilliseconds = [int][Math]::Floor((360 - $timer.Elapsed.TotalSeconds) * 1000)
        if ($remainingMilliseconds -le 0) { throw 'No time remains to verify Windows LA57 cleanup; role installation must not continue.' }
        $binaryHash = (Get-FileHash -LiteralPath $state.ExecutablePath -Algorithm SHA256 -ErrorAction Stop).Hash
        Write-Verbose "Windows LA57 cleanup: running the validated Windows utility directly; scheduler state=$($state.Task.State), previous result=$($state.Info.LastTaskResult)."
        $native = Invoke-La57CleanupProcess -ExecutablePath $state.ExecutablePath `
            -LogDirectory (Split-Path $receiptPath -Parent) -TimeoutMilliseconds $remainingMilliseconds
        $started = $true
        $processExitCode = $native.ExitCode
        $receipt = [ordered]@{
            SchemaVersion = 1; BootTimeUtc = $state.BootTime.ToUniversalTime().ToString('o')
            BootTimeUtcTicks = $state.BootTime.ToUniversalTime().Ticks
            CapturedAtUtc = [datetime]::UtcNow.ToString('o')
            ExecutablePath = $state.ExecutablePath; ExecutableSha256 = $binaryHash
            ExitCode = $native.ExitCode; ProcessId = $native.ProcessId
            UnsupportedPlatform = [bool]$native.UnsupportedPlatform
        }
        $temporaryPath = "$receiptPath.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            $receipt | ConvertTo-Json -Depth 3 -ErrorAction Stop |
                Set-Content -LiteralPath $temporaryPath -Encoding UTF8 -ErrorAction Stop
            if (Test-Path -LiteralPath $receiptPath -ErrorAction Stop) {
                [IO.File]::Replace($temporaryPath, $receiptPath, [System.Management.Automation.Language.NullString]::Value)
            }
            else { [IO.File]::Move($temporaryPath, $receiptPath) }
        }
        finally {
            if (Test-Path -LiteralPath $temporaryPath -ErrorAction Stop) {
                Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
            }
        }
        $state.Complete = $true
        $state.Status = 'Completed'
        $state.CompletionMethod = if ($native.UnsupportedPlatform) { 'UnsupportedPlatform' } else { 'Foreground' }
    }
}

$rebootRequired = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending' -ErrorAction Stop
[pscustomobject]@{
    Status = $state.Status
    Started = $started
    LastTaskResult = if ($state.Info) { $state.Info.LastTaskResult } else { $null }
    CompletionMethod = $state.CompletionMethod
    ProcessExitCode = $processExitCode
    RebootRequired = [bool]$rebootRequired
}
