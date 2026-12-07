#requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('Test', 'Complete')][string]$Mode = 'Test')

$ErrorActionPreference = 'Stop'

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
        return [pscustomobject]@{ Status = $status; Complete = $true; Task = $task; Info = $null; BootTime = $BootTime }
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
    $complete = "$($task.State)" -eq 'Ready' -and $info.LastTaskResult -eq 0 -and
        $info.LastRunTime.ToUniversalTime() -ge $BootTime.ToUniversalTime()
    [pscustomobject]@{
        Status = if ($complete) { 'Completed' } else { 'Pending' }
        Complete = $complete; Task = $task; Info = $info; BootTime = $BootTime
    }
}

$state = Get-La57CleanupState
if ($Mode -eq 'Test') { return [bool]$state.Complete }

$started = $false
if (-not $state.Complete) {
    $initialRunTime = $state.Info.LastRunTime
    $observedActive = "$($state.Task.State)" -in @('Running', 'Queued')
    if (-not $observedActive) {
        if ($state.Task.Settings.AllowDemandStart -ne $true) {
            throw 'Windows La57Cleanup does not allow demand start; finish the existing Windows cleanup before continuing.'
        }
        Start-ScheduledTask -InputObject $state.Task -ErrorAction Stop
        $started = $true
    }

    $timer = [Diagnostics.Stopwatch]::StartNew()
    for ($poll = 1; $poll -le 180 -and $timer.Elapsed.TotalSeconds -lt 360; $poll++) {
        $state = Get-La57CleanupState -BootTime $state.BootTime
        if ($state.Status -in @('Disabled', 'NotRegistered')) {
            throw 'Windows La57Cleanup was disabled or removed while awaiting completion; readiness is unverified.'
        }
        if ($state.Complete) { break }
        if ("$($state.Task.State)" -in @('Running', 'Queued')) { $observedActive = $true }
        if ("$($state.Task.State)" -eq 'Ready' -and
            $state.Info.LastRunTime.ToUniversalTime() -ge $state.BootTime.ToUniversalTime() -and
            ($observedActive -or $state.Info.LastRunTime -gt $initialRunTime) -and
            $state.Info.LastTaskResult -notin @(267009, 267045)) {
            throw "Windows La57Cleanup failed with task result $($state.Info.LastTaskResult)."
        }
        if ($poll -eq 1 -or $poll % 15 -eq 0) {
            Write-Verbose "Windows LA57 cleanup: waiting; state=$($state.Task.State), result=$($state.Info.LastTaskResult), elapsed=$([int]$timer.Elapsed.TotalSeconds)s."
        }
        if ($poll -lt 180 -and $timer.Elapsed.TotalSeconds -lt 360) { Start-Sleep -Seconds 2 }
    }
    if (-not $state.Complete) {
        throw "Windows La57Cleanup did not complete successfully within its bounded wait (state=$($state.Task.State), result=$($state.Info.LastTaskResult)). Servicing was not stopped; role installation must not continue."
    }
}

$rebootRequired = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending' -ErrorAction Stop
[pscustomobject]@{
    Status = $state.Status
    Started = $started
    LastTaskResult = if ($state.Info) { $state.Info.LastTaskResult } else { $null }
    RebootRequired = [bool]$rebootRequired
}
