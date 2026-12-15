if ($null -eq $global:MemLabsJobStopRequests) {
    $global:MemLabsJobStopRequests = [System.Collections.ArrayList]::Synchronized(
        (New-Object System.Collections.ArrayList))
}

function Clear-MemLabsJobStopRequests {
    $cleared = 0
    foreach ($request in @($global:MemLabsJobStopRequests)) {
        if (-not $request.Task.IsCompleted) { continue }
        if ($request.Task.IsFaulted) {
            $detail = ($request.Task.Exception.Flatten().InnerExceptions |
                ForEach-Object { $_.Message }) -join '; '
            $message = "Job '$($request.Job.Name)' cancellation failed: $(($detail -replace '\s+', ' ').Trim())"
            if (Get-Command Write-Log -CommandType Function -ErrorAction SilentlyContinue) {
                Write-Log $message -Warning
            }
            else {
                Write-Warning $message
            }
        }
        [void]$global:MemLabsJobStopRequests.Remove($request)
        $cleared++
    }
    return $cleared
}

function Test-MemLabsJobStopPending {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Management.Automation.Job]$Job)

    foreach ($request in @($global:MemLabsJobStopRequests)) {
        if ($request.Job -eq $Job -and -not $request.Task.IsCompleted) { return $true }
    }
    return $false
}

function Request-MemLabsJobStop {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Management.Automation.Job]$Job)

    $null = Clear-MemLabsJobStopRequests
    if ($Job.State -in @('Completed', 'Failed', 'Stopped')) { return }
    if (Test-MemLabsJobStopPending -Job $Job) { return }

    # A CLR method delegate can run on the thread pool without a PowerShell runspace.
    $stopAction = [System.Delegate]::CreateDelegate([System.Action], $Job, 'StopJob')
    $task = [System.Threading.Tasks.Task]::Run([System.Action]$stopAction)
    [void]$global:MemLabsJobStopRequests.Add([pscustomobject]@{ Job = $Job; Task = $task })
}
