#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'common\Common.Jobs.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$script:Warnings = [Collections.Generic.List[string]]::new()
function Write-Log {
    param($Message, [switch]$Warning, [switch]$LogOnly)
    if ($Warning) { $script:Warnings.Add("$Message") }
}

$realJob = Start-Job -ScriptBlock { Start-Sleep -Seconds 30 }
try {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Request-MemLabsJobStop -Job $realJob
    $watch.Stop()
    Assert-True ($watch.Elapsed.TotalSeconds -lt 1.5) 'Requesting cancellation blocked the caller.'
    $request = @($global:MemLabsJobStopRequests | Where-Object { $_.Job -eq $realJob })
    Assert-True ($request.Count -eq 1 -and $request[0].Task.Wait(10000) -and
        $realJob.State -eq 'Stopped') 'A real PSRemotingJob was not stopped through its public API.'
}
finally {
    Stop-Job -Job $realJob -ErrorAction Stop
    Remove-Job -Job $realJob -Force -ErrorAction Stop
    $null = Clear-MemLabsJobStopRequests
}

Add-Type -TypeDefinition @'
using System;
using System.Management.Automation;
using System.Threading;

public sealed class MemLabsBlockingStopFixture : Job
{
    public readonly ManualResetEvent Entered = new ManualResetEvent(false);
    public readonly ManualResetEvent Release = new ManualResetEvent(false);
    public bool FailStop;
    public bool EarlyTerminal;
    public MemLabsBlockingStopFixture() : base("fixture", "fixture-native-stop")
    {
        SetJobState(JobState.Running);
    }
    public override bool HasMoreData { get { return false; } }
    public override string Location { get { return "fixture"; } }
    public override string StatusMessage { get { return "fixture"; } }
    public override void StopJob()
    {
        if (EarlyTerminal) SetJobState(JobState.Stopped);
        Entered.Set();
        if (!Release.WaitOne(10000)) throw new TimeoutException("fixture stop exceeded its bound");
        if (FailStop) throw new InvalidOperationException("fixture cancellation failed");
        SetJobState(JobState.Stopped);
    }
}
'@

$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $root 'Common.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Common.ps1 has parser errors.' }
$cleanup = $ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Clear-OrphanRunspaces'
    }, $true)[0]
. ([scriptblock]::Create($cleanup.Extent.Text))
$script:Removed = 0
function Write-VmJobLedger { param($Op, $Job, $VmName, $DisplayName, $Detail) }
function Remove-Job { [CmdletBinding()]param($Job, [switch]$Force) $script:Removed++ }

$blocked = [MemLabsBlockingStopFixture]::new()
$blocked.EarlyTerminal = $true
try {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Request-MemLabsJobStop -Job $blocked
    $watch.Stop()
    Assert-True ($watch.Elapsed.TotalSeconds -lt 1.5 -and $blocked.Entered.WaitOne(5000)) `
        'A blocked native StopJob held up the request or never started.'
    Request-MemLabsJobStop -Job $blocked
    Assert-True ($global:MemLabsJobStopRequests.Count -eq 1 -and
        (Test-MemLabsJobStopPending -Job $blocked)) 'Pending cancellation was duplicated or forgotten after an early terminal state.'
    $global:ps_orphanRunspaces = [Collections.ArrayList]::Synchronized([Collections.ArrayList]::new())
    [void]$global:ps_orphanRunspaces.Add([pscustomobject]@{
            Ps = $null; Rs = $null; Sess = $null; Job = $blocked
            At = (Get-Date).AddMinutes(-10); VmName = 'fixture'; Reason = 'native cancellation fixture'
        })
    Assert-True ((Clear-OrphanRunspaces -Force) -eq 0 -and $script:Removed -eq 0) `
        'Forced cleanup disposed a job while its native stop method was still running.'
}
finally {
    $null = $blocked.Release.Set()
    $request = @($global:MemLabsJobStopRequests | Where-Object { $_.Job -eq $blocked })
    if ($request.Count) { Assert-True ($request[0].Task.Wait(10000)) 'Blocked stop fixture did not terminate.' }
    $null = Clear-OrphanRunspaces -Force
    $blocked.Dispose()
    $blocked.Entered.Dispose()
    $blocked.Release.Dispose()
}

$failed = [MemLabsBlockingStopFixture]::new()
$failed.FailStop = $true
try {
    Request-MemLabsJobStop -Job $failed
    $null = $failed.Release.Set()
    $request = @($global:MemLabsJobStopRequests | Where-Object { $_.Job -eq $failed })[0]
    try { $null = $request.Task.Wait(10000) }
    catch [AggregateException] {
        Assert-True ($request.Task.IsFaulted) 'Unexpected task failure state.'
    }
    $null = Clear-MemLabsJobStopRequests
    Assert-True (@($script:Warnings | Where-Object { $_ -like '*fixture cancellation failed*' }).Count -eq 1 -and
        $global:MemLabsJobStopRequests.Count -eq 0 -and $failed.State -eq 'Running') `
        'Failed cancellation was silent, leaked its request, or pretended the job stopped.'
}
finally {
    $failed.FailStop = $false
    $null = $failed.Release.Set()
    $failed.Dispose()
    $failed.Entered.Dispose()
    $failed.Release.Dispose()
}

Write-Host 'PASS -- real PSRemotingJob cancellation is nonblocking, active stop calls remain protected, and failures are reported.'
