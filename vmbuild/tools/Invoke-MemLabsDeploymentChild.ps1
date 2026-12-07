#requires -Version 7.4
[CmdletBinding()]
param (
    [Parameter(Mandatory)][string] $Configuration,
    [Parameter(Mandatory)][string] $OutputPath,
    [Parameter(Mandatory)][string] $GateName,
    [Parameter(Mandatory)][string] $GateReadyName,
    [Parameter(Mandatory)][string] $CrashPath,
    [int] $StartPhase = 0,
    [int[]] $Phase,
    [ValidateRange(2, 11)]
    [int] $StopPhase = 0,
    [switch] $KeepFailedVMs,
    [switch] $NoSnapshot,
    [switch] $Restore,
    [switch] $Automation,
    [ValidateSet('DomainMember', 'StandalonePki2609', 'DpStaging2509Http', 'PkiRsaTest')][string] $AutomationProfile = 'DomainMember'
)

function Assert-MemLabsDeploymentLease {
    $operationId = [Environment]::GetEnvironmentVariable('MEMLABS_LIVEOPS_OPERATION_ID', [EnvironmentVariableTarget]::Process)
    $leasePath = [Environment]::GetEnvironmentVariable('MEMLABS_LIVEOPS_LEASE_PATH', [EnvironmentVariableTarget]::Process)
    $handoffToken = [Environment]::GetEnvironmentVariable('MEMLABS_LIVEOPS_HANDOFF_TOKEN', [EnvironmentVariableTarget]::Process)
    $ownerPid = [Environment]::GetEnvironmentVariable('MEMLABS_LIVEOPS_OWNER_PID', [EnvironmentVariableTarget]::Process)
    $ownerStartUtc = [Environment]::GetEnvironmentVariable('MEMLABS_LIVEOPS_OWNER_START_UTC', [EnvironmentVariableTarget]::Process)
    if (-not $operationId -or -not $leasePath -or -not $handoffToken -or -not $ownerPid -or -not $ownerStartUtc) {
        throw 'Deployment child requires an active Live Ops lease handoff.'
    }

    $owner = Get-Content -LiteralPath $leasePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try { $handoffHash = [Convert]::ToHexString($sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($handoffToken))) }
    finally { $sha256.Dispose() }
    if ($owner.State -ne 'Active' -or $owner.OperationId -ne $operationId -or $owner.HandoffHash -ne $handoffHash) {
        throw 'Deployment child Live Ops lease handoff does not match the active owner.'
    }

    $currentProcess = Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -ErrorAction Stop
    $parentProcess = Get-Process -Id $currentProcess.ParentProcessId -ErrorAction Stop
    $expectedStart = [datetimeoffset]::Parse($ownerStartUtc).UtcDateTime
    $actualStart = $parentProcess.StartTime.ToUniversalTime()
    if ([int]$owner.PID -ne $parentProcess.Id -or [int]$ownerPid -ne $parentProcess.Id) {
        throw 'Deployment child parent PID does not match the active Live Ops lease owner.'
    }
    if ([math]::Abs(($actualStart - $expectedStart).TotalSeconds) -gt 1) {
        throw 'Deployment child parent start time does not match the Live Ops handoff.'
    }
    $leaseOwnerStart = if ($owner.ProcessStartUtc -is [datetime]) {
        ([datetime]$owner.ProcessStartUtc).ToUniversalTime()
    }
    else {
        [datetimeoffset]::Parse([string]$owner.ProcessStartUtc).UtcDateTime
    }
    if ([math]::Abs(($actualStart - $leaseOwnerStart).TotalSeconds) -gt 1) {
        throw 'Deployment child parent start time does not match the active Live Ops lease owner.'
    }
}

try {
    if ($StartPhase -and $Phase) { throw 'Specify either -StartPhase or -Phase, not both.' }
    if ($StopPhase -and ($StartPhase -or $Phase)) { throw 'Specify -StopPhase only for a fresh sequential deployment.' }
    [Environment]::SetEnvironmentVariable('MEMLABS_CRASH_LOG_PATH', $CrashPath, [EnvironmentVariableTarget]::Process)
    Assert-MemLabsDeploymentLease

    $startGate = [Threading.EventWaitHandle]::OpenExisting($GateName)
    $gateReady = [Threading.EventWaitHandle]::OpenExisting($GateReadyName)
    try {
        if (-not $gateReady.Set()) { throw 'Deployment child could not acknowledge the start gate.' }
        if (-not $startGate.WaitOne([TimeSpan]::FromMinutes(2))) {
            throw 'Deployment child start gate was not released within 2 minutes.'
        }
    }
    finally {
        $gateReady.Dispose()
        $startGate.Dispose()
    }

    $arguments = @{ Configuration = $Configuration; NoWindowResize = $true }
    if ($StartPhase) { $arguments.StartPhase = $StartPhase }
    if ($Phase) { $arguments.Phase = $Phase }
    if ($StopPhase) { $arguments.StopPhase = $StopPhase }
    if ($KeepFailedVMs) { $arguments.KeepFailedVMs = $true }
    if ($NoSnapshot) { $arguments.NoSnapshot = $true }
    if ($Restore) { $arguments.Restore = $true }
    if ($Automation) { $arguments.Automation = $true; $arguments.AutomationProfile = $AutomationProfile }
    elseif ($AutomationProfile -ne 'DomainMember') { throw 'A standalone automation profile requires Automation.' }

    $global:LASTEXITCODE = 0
    & (Join-Path (Split-Path -Parent $PSScriptRoot) 'New-Lab.ps1') @arguments *>> $OutputPath
    exit $LASTEXITCODE
}
catch {
    $bootstrapError = ($_ | Out-String).Trim()
    "DEPLOYMENT CHILD FAILURE:`r`n$bootstrapError" | Add-Content -LiteralPath $OutputPath -Encoding UTF8
    [Console]::Error.WriteLine($bootstrapError)
    exit 1
}