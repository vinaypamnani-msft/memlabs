#requires -Version 7.4
[CmdletBinding()]
param([ValidateSet('Start', 'Stop', 'Status', 'Diagnostics')][string]$Action = 'Start', [switch]$NoElevation)

$ErrorActionPreference = 'Stop'
if (-not [Environment]::Is64BitProcess -or -not $IsWindows) { throw 'Copilot Control requires 64-bit PowerShell 7.4+ on Windows.' }
. (Join-Path $PSScriptRoot 'Common.Control.ps1')
$paths = Get-MemLabsControlPaths
if ($Action -eq 'Diagnostics') {
    $latest = if (Test-Path -LiteralPath $paths.RuntimeRoot) {
        Get-ChildItem -LiteralPath $paths.RuntimeRoot -Filter 'install-*.json' -File -ErrorAction Stop |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
    else { $null }
    $attempt = $null
    if ($latest) {
        Assert-MemLabsControlProtectedPath -Path $latest.FullName -Boundary $paths.DataRoot
        $attempt = Get-Content -LiteralPath $latest.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    return [pscustomobject]@{
        latestAttempt = $attempt
        attemptPath = $(if ($latest) { $latest.FullName } else { $null })
        runtimePath = $paths.RuntimeFile
        workerErrorLog = Join-Path $paths.RuntimeRoot 'worker.stderr.log'
        adapterLog = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'MemLabs\CopilotControl\adapter.jsonl'
        journalPath = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'MemLabs\LiveOps\operations.jsonl'
    }
}
if ($Action -ne 'Start') {
    if ($Action -eq 'Status') { return (Invoke-MemLabsControlRequest -Method status) }
    if ((Invoke-MemLabsControlRequest -Method status).state -eq 'Stopped') { return [pscustomobject]@{ state = 'Stopped' } }
    $null = Invoke-MemLabsControlRequest -Method shutdown
    $deadline = [datetime]::UtcNow.AddSeconds(5)
    do {
        if ($null -eq (Get-MemLabsControlRuntime)) { return [pscustomobject]@{ state = 'Stopped' } }
        Start-Sleep -Milliseconds 50
    } while ([datetime]::UtcNow -lt $deadline)
    throw 'The stop request was accepted, but worker shutdown has not yet been verified.'
}

$runtime = Get-MemLabsControlRuntime
$alreadyRunning = $false
if ($null -ne $runtime) {
    $status = Invoke-MemLabsControlRequest -Method status
    if ($status.state -cnotin @('Ready', 'Busy') -or $status.packageHash -cne $runtime.packageHash) {
        throw 'The previously verified worker changed. Inspect Status; no replacement worker was started.'
    }
    $alreadyRunning = $true
}
if (-not $alreadyRunning) {
    if ($NoElevation) { throw 'Copilot Control is stopped. NoElevation forbids starting an administrator process; arrange explicit controller startup separately.' }
    Write-Host 'Preparing approved deployment code and cached media fingerprints. Large base images can take a moment...'
    $package = Get-MemLabsControlPackage
    $attempt = [guid]::NewGuid()
    . (Join-Path $PSScriptRoot 'Common.ControlDeployment.ps1')
    $archivePath = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-deployment-' + $attempt.ToString('N') + '.zip')
    $archive = New-MemLabsControlDeploymentArchive -Source $package.Deployment -Path $archivePath
    try {
    $loader = New-MemLabsControlBootstrap -Package $package -ClientSid $paths.ClientSid -AttemptId $attempt -DeploymentArchive $archive
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $elevated = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    finally { $identity.Dispose() }
    if ($elevated) {
        # Keep an already-elevated VMBuild UI as the worker's real, persistent ancestor.
        try { & ([scriptblock]::Create($loader)) | Out-Null }
        catch {
            if (-not (Test-Path -LiteralPath (Join-Path $paths.RuntimeRoot ("install-" + $attempt.ToString('D') + '.json')))) { throw }
        }
    }
    else {
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loader))
        if ($encoded.Length -gt 30000) { throw 'The frozen UAC bootstrap exceeds the Windows command-line limit; it was not launched.' }
        try {
            $installer = Start-Process -FilePath $paths.PowerShell -Verb RunAs `
                -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) -PassThru -ErrorAction Stop
        }
        catch {
            $failure = Get-MemLabsControlFailure -Exception $_.Exception -Phase Elevation
            $exception = [InvalidOperationException]::new("$($failure.message)`nNext step: $($failure.remediation)")
            $exception.Data['ControlFailure'] = $failure
            throw $exception
        }
        $installer.WaitForExit()
        $exitCode = $installer.ExitCode
    }
    }
    finally { if ([IO.File]::Exists($archivePath)) { [IO.File]::Delete($archivePath) } }
    $attemptPath = Join-Path $paths.RuntimeRoot ("install-" + $attempt.ToString('D') + '.json')
    if (-not (Test-Path -LiteralPath $attemptPath)) {
        throw 'The installer did not publish its protected attempt result. Elevation was cancelled or protected-state setup failed; no worker success is assumed.'
    }
    Assert-MemLabsControlProtectedPath -Path $attemptPath -Boundary $paths.DataRoot
    $installation = Get-Content -LiteralPath $attemptPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($installation.attemptId -cne $attempt.ToString('D') -or -not $installation.success -or (-not $elevated -and $exitCode -ne 0)) {
        $failure = if ($installation.Contains('failure')) { $installation.failure } else {
            @{ message = $installation.error; remediation = 'Choose Diagnostics for this attempt, correct the reported cause, then Retry.'; code = 'StartupFailed' }
        }
        $exception = [InvalidOperationException]::new("$($failure.message)`nNext step: $($failure.remediation)`nDiagnostics: $attemptPath")
        $exception.Data['ControlFailure'] = $failure
        throw $exception
    }
    $status = Invoke-MemLabsControlRequest -Method status
    if ($status.state -notin @('Ready', 'Busy')) { throw 'The worker exited after installation; MCP registration was not reported as successful.' }
}
$repositoryRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
try {
    $registration = @(Add-MemLabsControlMcpConfiguration -RepositoryRoot $repositoryRoot -AdapterPath (Join-Path $PSScriptRoot 'Invoke-ControlMcp.ps1'))
}
catch { throw "The control worker is $($status.state), but automatic MCP registration failed: $($_.Exception.Message)" }
[pscustomobject]@{
    state = $status.state
    alreadyRunning = $alreadyRunning
    packageHash = $status.packageHash
    mcpConfiguration = $registration
    message = $(if ($alreadyRunning) {
        'The existing approved worker was reused without elevation or checkout/media hashing. Checkout changes were not installed. Reconnect only the MCP adapter for client updates; keep VS Code unelevated.'
    } else {
        'MCP is registered without changing VS Code trust or tool approvals. Keep VS Code unelevated.'
    })
}
