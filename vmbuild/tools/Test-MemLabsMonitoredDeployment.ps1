<#
.SYNOPSIS
    Verifies semantic progress classification for monitored deployments.
#>
[CmdletBinding()]
param ([string] $RootPath)

if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$script:Failures = 0
function Assert-Equal {
    param ($Expected, $Actual, [string] $What)
    $passed = "$Expected" -eq "$Actual"
    if (-not $passed) { $script:Failures++ }
    Write-Host ('{0}  {1}' -f $(if ($passed) { 'PASS' } else { 'FAIL' }), $What)
}

function Import-MonitoredTestFunction {
    param ([string] $Path, [string] $Name)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { throw "$Path has $($errors.Count) parse error(s)" }
    $definition = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    if ($definition.Count -ne 1) { throw "Expected one $Name definition, found $($definition.Count)" }
    return [scriptblock]::Create($definition[0].Extent.Text)
}

function Invoke-MemLabsMonitorSequenceFixture {
    param (
        [Parameter(Mandatory)][string] $SourceRoot,
        [Parameter(Mandatory)][string] $Sequence,
        [Parameter(Mandatory)][string] $FixtureRoot,
        [switch] $NoSnapshot,
        [switch] $Restore,
        [switch] $Automation,
        [ValidateSet('Fresh', 'StartPhase', 'Phase', 'Restore')]
        [string] $InvocationMode = 'StartPhase',
        [switch] $PolicyOnly
    )

    $caseName = ($Sequence -replace '[,:]', '-') + "-$($InvocationMode.ToLowerInvariant())" + $(if ($NoSnapshot) { '-nosnapshot' } else { '-snapshot' }) + $(if ($Restore) { '-restore' } else { '' }) + $(if ($Automation) { '-automation' } else { '' }) + $(if ($PolicyOnly) { '-policy' } else { '' })
    $caseRoot = Join-Path $FixtureRoot $caseName
    $toolsRoot = Join-Path $caseRoot 'tools'
    $logsRoot = Join-Path $caseRoot 'logs'
    $null = New-Item -Path $toolsRoot, $logsRoot -ItemType Directory -Force
    Copy-Item -LiteralPath (Join-Path $SourceRoot 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Destination $toolsRoot
    Copy-Item -LiteralPath (Join-Path $SourceRoot 'tools\Invoke-MemLabsDeploymentChild.ps1') -Destination $toolsRoot
    @'
param([switch] $SkipMaintenanceRefresh, [switch] $SkipVmCacheRefresh, [switch] $SkipEnvironmentDetection, [switch] $SkipHostPreparation)
function Get-LocalAdminCredential { return $true }
function Get-VM { throw 'injected fixture rich diagnostics failure' }
function Get-MemLabsDscArtifactState {
    param([string] $DscRoot)
    $receiptPath = Join-Path $DscRoot 'DSC.build.json'
    $archivePath = Join-Path $DscRoot 'DSC.zip'
    if (-not (Test-Path -LiteralPath $receiptPath) -or -not (Test-Path -LiteralPath $archivePath)) {
        return [pscustomobject]@{ Current = $false; Reason = 'missing fixture artifact' }
    }
    try { $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -ErrorAction Stop }
    catch { return [pscustomobject]@{ Current = $false; Reason = 'invalid fixture receipt' } }
    $archiveIdentity = Get-Content -LiteralPath $archivePath -Raw
    [pscustomobject]@{ Current = ($archiveIdentity -eq [string]$receipt.ArchiveSha256); Reason = 'fixture archive mismatch' }
}
'@ | Set-Content -LiteralPath (Join-Path $caseRoot 'Common.ps1') -Encoding UTF8
    @'
param(
    [string] $Mode,
    [string] $Intent,
    [string[]] $Target,
    [string] $TargetType,
    [scriptblock] $Operation,
    [scriptblock] $Postcondition,
    [scriptblock] $FailureDiagnostics,
    [switch] $AllowMissingTargets,
    [switch] $IncludeOperationOutput
)
if ($env:MEMLABS_TEST_ALLOW_MISSING_CAPTURE) {
    [pscustomobject]@{ AllowMissingTargets = $AllowMissingTargets.IsPresent } |
        ConvertTo-Json | Set-Content -LiteralPath $env:MEMLABS_TEST_ALLOW_MISSING_CAPTURE -Encoding UTF8
    return
}
$operationId = 'fixture-operation'
$handoffToken = [guid]::NewGuid().ToString('N')
$sha256 = [Security.Cryptography.SHA256]::Create()
try { $handoffHash = [Convert]::ToHexString($sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($handoffToken))) }
finally { $sha256.Dispose() }
$ownerStartUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
$leasePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'fixture-lease.json'
[pscustomobject]@{
    OperationId = $operationId
    State = 'Active'
    PID = $PID
    ProcessStartUtc = $ownerStartUtc
    HandoffHash = $handoffHash
} | ConvertTo-Json -Compress | Set-Content -LiteralPath $leasePath -Encoding UTF8
$env:MEMLABS_LIVEOPS_OPERATION_ID = $operationId
$env:MEMLABS_LIVEOPS_LEASE_PATH = $leasePath
$env:MEMLABS_LIVEOPS_HANDOFF_TOKEN = $handoffToken
$env:MEMLABS_LIVEOPS_OWNER_PID = [string]$PID
$env:MEMLABS_LIVEOPS_OWNER_START_UTC = $ownerStartUtc
try { & $Operation }
catch {
    $_.Exception.Data['FailureStage'] = 'Operation'
    $_.Exception.Data['OperationId'] = $operationId
    $_.Exception.Data['JournalPath'] = 'fixture-operations.jsonl'
    $_.Exception.Data['ActiveOwnerMetadata'] = '{"owner":"fixture"}'
    $_.Exception.Data['FailureDiagnostics'] = @('fixture failure diagnostic')
    throw
}
'@ | Set-Content -LiteralPath (Join-Path $toolsRoot 'Invoke-MemLabsLiveOperation.ps1') -Encoding UTF8
    @'
param(
    [string] $Configuration,
    [switch] $NoWindowResize,
    [switch] $NoSnapshot,
    [switch] $Restore,
    [int] $StartPhase,
    [int[]] $Phase,
    [int] $StopPhase,
    [switch] $KeepFailedVMs,
    [switch] $Automation
)
$attempt = if (Test-Path -LiteralPath $env:MEMLABS_TEST_COUNTER_PATH) {
    [int](Get-Content -LiteralPath $env:MEMLABS_TEST_COUNTER_PATH -Raw) + 1
}
else { 1 }
Set-Content -LiteralPath $env:MEMLABS_TEST_COUNTER_PATH -Value $attempt
Write-Output "attempt=$attempt pid=$PID operation=$env:MEMLABS_LIVEOPS_OPERATION_ID"
Write-Output "nosnapshot=$($NoSnapshot.IsPresent)"
Write-Output "restore=$($Restore.IsPresent)"
Write-Output "automation=$($Automation.IsPresent)"
$actions = @($env:MEMLABS_TEST_EXIT_SEQUENCE -split ',')
$action = $actions[$attempt - 1]
if ($action -eq 'normal55') {
    & cmd.exe /c exit 55
    $global:LASTEXITCODE = 0
    return
}
$actionParts = @($action -split ':', 2)
$exitCode = [int]$actionParts[0]
if ($exitCode -eq 55) {
    $identity = if ($actionParts.Count -eq 2) { $actionParts[1] } else { 'same' }
    $dscRoot = Join-Path $PSScriptRoot 'DSC'
    New-Item -Path $dscRoot -ItemType Directory -Force | Out-Null
    [pscustomobject]@{
        SchemaVersion = 1
        ArchiveSha256 = $identity
        TemplateHelpDscPsd1Sha256 = 'psd1'
        TemplateHelpDscPsm1Sha256 = 'psm1'
        MemLabsVersion = $identity
        LatestHotfixVersion = $identity
    } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dscRoot 'DSC.build.json') -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $dscRoot 'DSC.zip') -Value $identity -NoNewline
}
exit $exitCode
'@ | Set-Content -LiteralPath (Join-Path $caseRoot 'New-Lab.ps1') -Encoding UTF8
    $configPath = Join-Path $caseRoot 'fixture.json'
    @{
        vmOptions = @{ domainName = 'fixture.test'; prefix = 'FIX-' }
        virtualMachines = @(@{ vmName = 'VM1'; hidden = $false })
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $configPath -Encoding UTF8
    $counterPath = Join-Path $caseRoot 'attempt.txt'
    $processInfo = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $processInfo.UseShellExecute = $false
    $processInfo.CreateNoWindow = $true
    $processInfo.RedirectStandardOutput = $true
    $processInfo.RedirectStandardError = $true
    foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', (Join-Path $toolsRoot 'Invoke-MemLabsMonitoredDeployment.ps1'), '-Configuration', $configPath, '-PollSeconds', '10', '-MaxHours', '1', '-KeepFailedVMs')) {
        $processInfo.ArgumentList.Add($argument)
    }
    switch ($InvocationMode) {
        'StartPhase' { $processInfo.ArgumentList.Add('-StartPhase'); $processInfo.ArgumentList.Add('4') }
        'Phase' { $processInfo.ArgumentList.Add('-Phase'); $processInfo.ArgumentList.Add('4') }
        'Restore' { $processInfo.ArgumentList.Add('-StartPhase'); $processInfo.ArgumentList.Add('4'); $processInfo.ArgumentList.Add('-Restore') }
    }
    if ($NoSnapshot) { $processInfo.ArgumentList.Add('-NoSnapshot') }
    if ($Restore) { $processInfo.ArgumentList.Add('-Restore') }
    if ($Automation) { $processInfo.ArgumentList.Add('-Automation') }
    $allowMissingCapturePath = Join-Path $caseRoot 'allow-missing.json'
    if ($PolicyOnly) { $processInfo.Environment['MEMLABS_TEST_ALLOW_MISSING_CAPTURE'] = $allowMissingCapturePath }
    $processInfo.Environment['MEMLABS_TEST_EXIT_SEQUENCE'] = $Sequence
    $processInfo.Environment['MEMLABS_TEST_COUNTER_PATH'] = $counterPath
    $process = [Diagnostics.Process]::Start($processInfo)
    $monitorOutputTask = $process.StandardOutput.ReadToEndAsync()
    $monitorErrorTask = $process.StandardError.ReadToEndAsync()
    try {
        if (-not $process.WaitForExit(60000)) {
            $process.Kill($true)
            $null = $process.WaitForExit(10000)
            throw "Monitor sequence fixture '$Sequence' exceeded 60 seconds."
        }
        $exitCode = $process.ExitCode
        $monitorOutput = $monitorOutputTask.GetAwaiter().GetResult()
        $monitorError = $monitorErrorTask.GetAwaiter().GetResult()
    }
    finally {
        $process.Dispose()
    }

    if ($PolicyOnly) {
        return [pscustomobject]@{
            ExitCode = $exitCode
            AllowMissingTargets = [bool](Get-Content -LiteralPath $allowMissingCapturePath -Raw | ConvertFrom-Json).AllowMissingTargets
            MonitorOutput = $monitorOutput
            MonitorError = $monitorError
            TemporaryFiles = @(Get-ChildItem -LiteralPath $caseRoot -Recurse -File -ErrorAction SilentlyContinue | Where-Object Extension -eq '.tmp')
        }
    }

    $outputPath = @(Get-ChildItem -LiteralPath $logsRoot -Filter 'MonitoredDeployment-*.out.txt' -File)[0].FullName
    $monitorPath = @(Get-ChildItem -LiteralPath $logsRoot -Filter 'MonitoredDeployment-*.jsonl' -File -ErrorAction SilentlyContinue | Where-Object Name -notlike '*.failure.json')[0].FullName
    $failurePath = @(Get-ChildItem -LiteralPath $logsRoot -Filter 'MonitoredDeployment-*.failure.json' -File -ErrorAction SilentlyContinue)[0].FullName
    $diagnosticsPath = @(Get-ChildItem -LiteralPath $logsRoot -Filter 'MonitoredDeployment-*.diagnostics.json' -File -ErrorAction SilentlyContinue)[0].FullName
    $output = Get-Content -LiteralPath $outputPath -Raw
    $childPids = @([regex]::Matches($output, 'pid=(?<PID>\d+)') | ForEach-Object { [int]$_.Groups['PID'].Value })
    $operationIds = @([regex]::Matches($output, 'operation=(?<ID>\S+)') | ForEach-Object { $_.Groups['ID'].Value })
    [pscustomobject]@{
        ExitCode = $exitCode
        Attempts = [int](Get-Content -LiteralPath $counterPath -Raw)
        Output = $output
        Monitor = if ($monitorPath) { @(Get-Content -LiteralPath $monitorPath | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() }
        Failure = if ($failurePath) { Get-Content -LiteralPath $failurePath -Raw | ConvertFrom-Json } else { $null }
        DiagnosticsPath = $diagnosticsPath
        Diagnostics = if ($diagnosticsPath) { Get-Content -LiteralPath $diagnosticsPath -Raw | ConvertFrom-Json } else { $null }
        MonitorOutput = $monitorOutput
        MonitorError = $monitorError
        ChildPids = $childPids
        OperationIds = $operationIds
        TemporaryFiles = @(Get-ChildItem -LiteralPath $caseRoot -Recurse -File -ErrorAction SilentlyContinue | Where-Object Extension -eq '.tmp')
    }
}

. (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1')
$monitorSource = Get-Content -LiteralPath (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Raw
$childSource = Get-Content -LiteralPath (Join-Path $RootPath 'tools\Invoke-MemLabsDeploymentChild.ps1') -Raw
$pathFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-path-fixture-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $pathFixtureRoot -ItemType Directory -Force
try {
    $absoluteConfigPath = Join-Path $pathFixtureRoot 'absolute.json'
    $null = New-Item -Path $absoluteConfigPath -ItemType File
    Assert-Equal $absoluteConfigPath (Resolve-MemLabsConfigurationPath -Path $absoluteConfigPath -BasePath $RootPath) 'absolute configuration path is not prefixed with the current directory'
    Assert-Equal $absoluteConfigPath (Resolve-MemLabsConfigurationPath -Path 'absolute.json' -BasePath $pathFixtureRoot) 'relative configuration path is anchored to the current directory'
}
finally {
    Remove-Item -LiteralPath $pathFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}
& {
    $guardRoot = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-new-target-' + [guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory((Join-Path $guardRoot 'fixture.test\FIX-VM1'))
    $existingNames = @()
    function Get-VM { [CmdletBinding()]param() foreach ($name in $existingNames) { [pscustomobject]@{ Name = $name } } }
    try {
        $collision = $null
        try { Assert-MemLabsNewDeploymentTargets -Names 'FIX-VM1' -BasePath $guardRoot -DomainName 'fixture.test' }
        catch { $collision = $_ }
        Assert-Equal $true ($collision.Exception.Message -like '*existing target storage*') 'lease-held new-only guard rejects a target-directory collision even before a VM registration exists'
        $existingNames = @('FIX-VM2')
        $collision = $null
        try { Assert-MemLabsNewDeploymentTargets -Names 'FIX-VM2' -BasePath $guardRoot -DomainName 'fixture.test' }
        catch { $collision = $_ }
        Assert-Equal $true ($collision.Exception.Message -like '*refuses to rebuild existing VM*') 'lease-held new-only guard rejects a VM registered after deployment was planned'
        $existingNames = @()
        $guardOutput = @(Assert-MemLabsNewDeploymentTargets -Names 'FIX-VM3' -BasePath $guardRoot -DomainName 'fixture.test')
        Assert-Equal 0 $guardOutput.Count 'a genuinely absent VM and target directory pass the new-only guard without emitting success-shaped output'
    }
    finally { Remove-Item -LiteralPath $guardRoot -Recurse -Force -ErrorAction Stop }
}
& {
    $retainedId = [guid]::NewGuid()
    $retained = [pscustomobject]@{
        Name = 'FIX-MCPTEST1'; Id = $retainedId
        Notes = '{"domain":"fixture.test","role":"DomainMember","operatingSystem":"Server 2025","inProgress":false,"lastPhaseComplete":2}'
    }
    $targets = @($retained)
    function Get-VM { [CmdletBinding()]param([string]$Name) $targets }
    $accepted = @(Assert-MemLabsResumedDeploymentTarget -Name 'FIX-MCPTEST1' -Id $retainedId -DomainName 'fixture.test')
    Assert-Equal 0 $accepted.Count 'the exact retained domain-member identity passes its lease-held recheck without output pollution'
    foreach ($case in @('replacement', 'duplicate-name', 'wrong-domain', 'wrong-role', 'active', 'incomplete-phase1')) {
        $retained.Id = $retainedId
        $note = @{ domain = 'fixture.test'; role = 'DomainMember'; operatingSystem = 'Server 2025'; inProgress = $false; lastPhaseComplete = 2 }
        $targets = @($retained)
        switch ($case) {
            'replacement' { $retained.Id = [guid]::NewGuid() }
            'duplicate-name' { $targets = @($retained, $retained) }
            'wrong-domain' { $note.domain = 'other.test' }
            'wrong-role' { $note.role = 'DC' }
            'active' { $note.inProgress = $true }
            'incomplete-phase1' { $note.lastPhaseComplete = 0 }
        }
        $retained.Notes = $note | ConvertTo-Json -Compress
        $failure = $null
        try { Assert-MemLabsResumedDeploymentTarget -Name 'FIX-MCPTEST1' -Id $retainedId -DomainName 'fixture.test' }
        catch { $failure = $_ }
        Assert-Equal $true ($null -ne $failure) "lease-held retained-target verification rejects $case before child launch"
    }
    $monitorAst = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1'), [ref]$null, [ref]$null)
    $operationAssignment = $monitorAst.Find({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$operation'
        }, $true)
    . ([scriptblock]::Create($operationAssignment.Extent.Text))
    $MaxHours = 1; $configurationPath = 'C:\fixture\retained.json'; $outputPath = 'C:\fixture\output.txt'; $childCrashPath = 'C:\fixture\crash.txt'
    $RequireNewVMs = $false; $ExpectedVmId = $retainedId; $vmNames = @('FIX-MCPTEST1'); $domainName = 'fixture.test'
    $targets = @([pscustomobject]@{ Name = 'FIX-MCPTEST1'; Id = [guid]::NewGuid(); Notes = $retained.Notes })
    $dispatch = [pscustomobject]@{ Calls = 0 }
    function New-MemLabsDeploymentProcess { $dispatch.Calls++; throw 'Unexpected child launch.' }
    $failure = $null
    try { & $operation }
    catch { $failure = $_ }
    Assert-Equal $true ($failure.Exception.Message -like '*identity changed before lease-held resumption*' -and $dispatch.Calls -eq 0) `
        'a GUID swap after planning is rejected by the shipped operation callback before any child dispatch'
}
& {
    $monitorAst = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1'), [ref]$null, [ref]$null)
    $assignment = $monitorAst.Find({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
            $node.Left.VariablePath.UserPath -eq 'postcondition'
        }, $true)
    . ([scriptblock]::Create($assignment.Extent.Text))
    $vmNames = @('FIX-VM1'); $domainName = 'fixture.test'; $ExpectedCompletedPhase = 11
    $Automation = $true; $RequireNewVMs = $true
    $postconditionId = [guid]::NewGuid(); $actualId = $postconditionId
    $guest = [pscustomobject]@{ Name = 'FIX-VM1'; Domain = 'fixture.test'; PartOfDomain = $true }
    $envelope = [pscustomobject]@{ CommandResult = $true; ScriptBlockFailed = $false; ScriptBlockOutput = $guest }
    function Get-VM {
        [CmdletBinding()]param([string]$Name)
        [pscustomobject]@{ Name = $Name; Id = $actualId; State = 'Running'; Notes = '{"inProgress":false,"lastPhaseComplete":11}' }
    }
    function Invoke-VmCommand {
        param($VmName, $VmDomainName, [switch]$SuppressLog, [switch]$AsJob, [switch]$FailOnRemoteError, $TimeoutSeconds, $SessionMaxRetries, $DisplayName, $ScriptBlock)
        if (-not $AsJob -or -not $FailOnRemoteError -or $TimeoutSeconds -ne 60 -or $SessionMaxRetries -ne 1) { throw 'Guest verification must be bounded and report remote errors.' }
        return $envelope
    }
    Assert-Equal $true (& $postcondition) 'new automated deployment accepts the real Invoke-VmCommand success envelope and independently observed guest domain membership'
    foreach ($case in @('failed-envelope', 'not-domain-joined', 'wrong-domain', 'wrong-computer', 'ambiguous-output')) {
        $guest.Name = 'FIX-VM1'; $guest.Domain = 'fixture.test'; $guest.PartOfDomain = $true
        $envelope.CommandResult = $true; $envelope.ScriptBlockFailed = $false; $envelope.ScriptBlockOutput = $guest
        switch ($case) {
            'failed-envelope' { $envelope.CommandResult = $false; $envelope.ScriptBlockFailed = $true }
            'not-domain-joined' { $guest.PartOfDomain = $false }
            'wrong-domain' { $guest.Domain = 'other.test' }
            'wrong-computer' { $guest.Name = 'FIX-OTHER' }
            'ambiguous-output' { $envelope.ScriptBlockOutput = @($guest, $guest) }
        }
        Assert-Equal $false (& $postcondition) "Phase 11 notes and Running are insufficient when guest verification reports $case"
    }
    $ExpectedVmId = $postconditionId; $RequireNewVMs = $false
    $guest.Name = 'FIX-VM1'; $guest.Domain = 'fixture.test'; $guest.PartOfDomain = $true
    $envelope.CommandResult = $true; $envelope.ScriptBlockFailed = $false; $envelope.ScriptBlockOutput = $guest
    Assert-Equal $true (& $postcondition) 'retained-VM completion verifies its unchanged ID plus actual guest membership'
    $actualId = [guid]::NewGuid()
    Assert-Equal $false (& $postcondition) 'a replacement VM cannot satisfy the resumed operation completion condition'
    $actualId = $postconditionId; $guest.PartOfDomain = $false
    Assert-Equal $false (& $postcondition) 'retained-VM Phase 11 metadata cannot substitute for real guest domain membership'
    $guest.PartOfDomain = $true
    Assert-Equal $true (& $postcondition) 'retained-VM completion recovers only after the actual domain membership observation succeeds'
}
$timeoutBlockStart = $monitorSource.IndexOf('if ($reason) {')
$timeoutBlockEnd = $monitorSource.IndexOf('throw "Monitored deployment stopped:', $timeoutBlockStart)
$timeoutBlock = if ($timeoutBlockStart -ge 0 -and $timeoutBlockEnd -gt $timeoutBlockStart) { $monitorSource.Substring($timeoutBlockStart, $timeoutBlockEnd - $timeoutBlockStart) } else { '' }
Assert-Equal $true ($timeoutBlock.IndexOf('CloseHandle($jobHandle)') -ge 0 -and $timeoutBlock.IndexOf('CloseHandle($jobHandle)') -lt $timeoutBlock.IndexOf('WaitForExit(30000)') -and $timeoutBlock.IndexOf('WaitForExit(30000)') -lt $timeoutBlock.IndexOf('Save-MemLabsDeploymentDiagnostics')) 'timeout terminates and awaits the process tree before guest diagnostics'
Assert-Equal $true ($monitorSource -match '\$diagnosticVmNames = @\(\$config\.virtualMachines' -and $monitorSource -match 'Save-MemLabsDeploymentDiagnosticsSafely -VMName \$diagnosticVmNames') 'failure diagnostics include hidden dependency VMs through the safe writer'
Assert-Equal $true ($monitorSource -match '\$arguments\.StopPhase = \$StopPhase' -and $childSource -match '\$arguments\.StopPhase = \$StopPhase') 'fresh monitored runs pass StopPhase through both process boundaries'
Assert-Equal $true ($monitorSource -match '\$arguments\.NoSnapshot = \$true' -and $childSource -match '\$arguments\.NoSnapshot = \$true') 'explicit NoSnapshot opt-out passes through both process boundaries'
Assert-Equal $true ($monitorSource -match '\$arguments\.Restore = \$true' -and $childSource -match '\$arguments\.Restore = \$true') 'Phase 8 restore mode passes through both process boundaries'
Assert-Equal $true ($monitorSource -match 'if \(\$Restore\) \{ ''Destructive'' \} else \{ ''Mutate'' \}') 'restore uses destructive Live Ops classification while ordinary deployment remains a mutation'
Assert-Equal $true ($monitorSource -match '-TargetType VM' -and $monitorSource -match '-AcknowledgeDestructive:\$Restore') 'monitored restore targets VMs and explicitly acknowledges destructive state loss'
Assert-Equal $true ($monitorSource -match '\$allowMissingTargets = -not \(\$StartPhase -or \$Phase -or \$Restore\)' -and $monitorSource -match '-AllowMissingTargets:\$allowMissingTargets') 'only fresh monitored deployments allow absent pre-operation VM targets'
Assert-Equal $true ($monitorSource -match 'All VM state after the selected MemLabs checkpoint will be discarded') 'monitored restore records its expected loss'
Assert-Equal $true ($childSource.IndexOf('$arguments = @{ Configuration = $Configuration; NoWindowResize = $true }', [StringComparison]::Ordinal) -ge 0) 'deployment child does not disable recovery snapshots by default'
Assert-Equal $true ($monitorSource -match '\$StopPhase -and \(\$StartPhase -or \$Phase\)') 'stop-phase mode rejects ambiguous start/phase combinations'
$expectedPhaseFunction = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Resolve-MemLabsExpectedCompletedPhase'
. $expectedPhaseFunction
Assert-Equal 4 (Resolve-MemLabsExpectedCompletedPhase -Phase @(2, 4) -ExpectedCompletedPhase 11 -ExpectedPhaseWasBound $false) 'phase-only run derives expected completion from its highest requested phase'
Assert-Equal 2 (Resolve-MemLabsExpectedCompletedPhase -StopPhase 2 -ExpectedCompletedPhase 11 -ExpectedPhaseWasBound $false) 'fresh stop-phase run derives its expected completion threshold'
Assert-Equal 7 (Resolve-MemLabsExpectedCompletedPhase -StopPhase 2 -ExpectedCompletedPhase 7 -ExpectedPhaseWasBound $true) 'explicit expected completion override is preserved'
Assert-Equal 11 (Resolve-MemLabsExpectedCompletedPhase -ExpectedCompletedPhase 11 -ExpectedPhaseWasBound $false) 'full deployment retains the default Phase 11 postcondition'
$exitActionFunction = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Resolve-MemLabsDeploymentExitAction'
. $exitActionFunction
Assert-Equal 'Complete' (Resolve-MemLabsDeploymentExitAction -ExitCode 0 -Attempt 1) 'successful child completes without a restart'
Assert-Equal 'Restart' (Resolve-MemLabsDeploymentExitAction -ExitCode 55 -Attempt 1 -RestartIdentity first) 'first DSC archive restart request relaunches the contained child'
Assert-Equal 'Fail' (Resolve-MemLabsDeploymentExitAction -ExitCode 37 -Attempt 1) 'ordinary nonzero child exit remains a failure'
$repeatedRestartError = $null
try { Resolve-MemLabsDeploymentExitAction -ExitCode 55 -Attempt 2 -RestartIdentity first -AcceptedRestartIdentities first }
catch { $repeatedRestartError = $_ }
Assert-Equal $true ($repeatedRestartError.Exception.Message -like '*same DSC artifact*') 'an identical DSC artifact restart request fails instead of looping'
$nonconsecutiveRestartError = $null
try { Resolve-MemLabsDeploymentExitAction -ExitCode 55 -Attempt 3 -RestartIdentity first -AcceptedRestartIdentities first, second }
catch { $nonconsecutiveRestartError = $_ }
Assert-Equal $true ($nonconsecutiveRestartError.Exception.Message -like '*same DSC artifact*') 'a nonconsecutive repeated DSC artifact fails instead of looping'
Assert-Equal $true ($childSource.IndexOf('*>> $OutputPath', [StringComparison]::Ordinal) -ge 0) 'deployment retries append to the synchronized output artifact'
Assert-Equal $true ($childSource -match '(?s)\$global:LASTEXITCODE = 0.+?New-Lab\.ps1.+?exit \$LASTEXITCODE') 'deployment child preserves explicit New-Lab exit codes'
Assert-Equal $true ($monitorSource -match '(?s)New-MemLabsDeploymentProcess.*?gateReady\.WaitOne.*?Add-MemLabsDeploymentProcessToJob.*?startGate\.Set\(\)' -and $childSource.IndexOf('gateReady.Set()') -lt $childSource.IndexOf('WaitOne([TimeSpan]::FromMinutes(2))') -and $childSource.IndexOf('WaitOne([TimeSpan]::FromMinutes(2))') -lt $childSource.IndexOf("& (Join-Path (Split-Path -Parent `$PSScriptRoot) 'New-Lab.ps1')")) 'deployment child acknowledges the gate then waits for job ownership before invoking New-Lab'
Assert-Equal $true ($monitorSource -match '(?s)finally \{.*?CloseHandle\(\$jobHandle\).*?\$process\.Kill\(\$true\).*?WaitForExit\(30000\)') 'monitor cleanup cannot return while an uncontained deployment process remains active'
Assert-Equal $true ($childSource -match '(?s)MEMLABS_CRASH_LOG_PATH.*?Assert-MemLabsDeploymentLease.*?catch \{.*?DEPLOYMENT CHILD FAILURE:.*?Add-Content -LiteralPath \$OutputPath' -and $monitorSource -match 'Monitored deployment failed during Live Ops stage.*?Failure=\$failureEvidence.*?Crash=\$crashEvidence.*?Output=\$outputPath.*?Monitor=\$monitorLogPath.*?Diagnostics=\$diagnosticsEvidence') 'bootstrap and callback failures publish truthful synchronized evidence paths'
Assert-Equal $true ($monitorSource -match '(?s)function Save-MemLabsDeploymentDiagnostics.+?\.tmp.+?ConvertFrom-Json.+?Move-Item.+?finally \{ Remove-Item') 'rich diagnostics publish atomically after JSON validation'
Assert-Equal $true (@([regex]::Matches($monitorSource, '(?s)try \{\s*Save-MemLabsDeploymentFailure.+?\}\s*catch')).Count -ge 2) 'failure-record writes are guarded so artifact I/O cannot replace the deployment cause'

$safeDiagnosticsWriter = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Save-MemLabsDeploymentDiagnosticsSafely'
$jsonArtifactTester = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Test-MemLabsJsonArtifact'
$safeFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-safe-diag-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $safeFixtureRoot -ItemType Directory
try {
    $malformedPath = Join-Path $safeFixtureRoot 'malformed.json'
    'not json' | Set-Content -LiteralPath $malformedPath -Encoding UTF8
    $replacementResult = & {
        param($SafeDefinition, $TestDefinition, $Path)
        function Save-MemLabsDeploymentDiagnostics {
            param([string[]]$VMName, [string]$DomainName, [string]$Path, [string]$Reason)
            [pscustomobject]@{ Reason = $Reason; Guests = @(); FatalEvents = @() } | ConvertTo-Json | Set-Content -LiteralPath $Path -Encoding UTF8
        }
        . $TestDefinition
        . $SafeDefinition
        Save-MemLabsDeploymentDiagnosticsSafely -VMName 'FIX-VM1' -DomainName 'fixture.test' -Path $Path -Reason 'replace malformed'
    } $safeDiagnosticsWriter $jsonArtifactTester $malformedPath
    Assert-Equal $true $replacementResult.Succeeded 'safe diagnostics replace a malformed preexisting artifact'
    Assert-Equal $true (& { param($Definition, $Path) . $Definition; Test-MemLabsJsonArtifact -Path $Path -Kind Diagnostics } $jsonArtifactTester $malformedPath) 'malformed diagnostics replacement is valid diagnostics JSON'

    foreach ($invalidJson in 'null', '42', '[]', '{}') {
        $invalidPath = Join-Path $safeFixtureRoot ("invalid-$([guid]::NewGuid().ToString('N')).json")
        $invalidJson | Set-Content -LiteralPath $invalidPath -Encoding UTF8
        Assert-Equal $false (& { param($Definition, $Path) . $Definition; Test-MemLabsJsonArtifact -Path $Path -Kind Diagnostics } $jsonArtifactTester $invalidPath) "diagnostics schema rejects $invalidJson"
        Assert-Equal $false (& { param($Definition, $Path) . $Definition; Test-MemLabsJsonArtifact -Path $Path -Kind Failure } $jsonArtifactTester $invalidPath) "failure schema rejects $invalidJson"
    }

    $fallbackPath = Join-Path $safeFixtureRoot 'fallback.json'
    $fallbackResult = & {
        param($SafeDefinition, $TestDefinition, $Path)
        function Save-MemLabsDeploymentDiagnostics { throw 'injected rich fallback cause' }
        . $TestDefinition
        . $SafeDefinition
        Save-MemLabsDeploymentDiagnosticsSafely -VMName 'FIX-VM1' -DomainName 'fixture.test' -Path $Path -Reason 'fallback succeeds'
    } $safeDiagnosticsWriter $jsonArtifactTester $fallbackPath
    Assert-Equal $true $fallbackResult.Succeeded 'fallback diagnostics publish valid JSON when the destination is writable'
    Assert-Equal 'injected rich fallback cause' $fallbackResult.Error 'successful fallback retains the rich-capture error'
    Assert-Equal $true (& { param($Definition, $Path) . $Definition; Test-MemLabsJsonArtifact -Path $Path -Kind Diagnostics } $jsonArtifactTester $fallbackPath) 'fallback diagnostics satisfy the diagnostics schema'
    $reusedFallback = & { param($SafeDefinition, $TestDefinition, $Path) . $TestDefinition; . $SafeDefinition; Save-MemLabsDeploymentDiagnosticsSafely -VMName 'FIX-VM1' -DomainName 'fixture.test' -Path $Path -Reason ignored } $safeDiagnosticsWriter $jsonArtifactTester $fallbackPath
    Assert-Equal 'injected rich fallback cause' $reusedFallback.Error 'reused fallback diagnostics retain the degraded-capture error'

    $richPath = Join-Path $safeFixtureRoot 'rich.json'
    [pscustomobject]@{ CapturedUtc = [datetime]::UtcNow.ToString('o'); Reason = 'rich'; Guests = @([pscustomobject]@{ VMName = 'FIX-VM1' }); FatalEvents = @() } |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $richPath -Encoding UTF8
    Assert-Equal $true (& { param($Definition, $Path) . $Definition; Test-MemLabsJsonArtifact -Path $Path -Kind Diagnostics } $jsonArtifactTester $richPath) 'rich diagnostics satisfy the diagnostics schema'

    $blockedPath = Join-Path $safeFixtureRoot 'missing\diagnostics.json'
    $blockedResult = & {
        param($SafeDefinition, $TestDefinition, $Path)
        function Save-MemLabsDeploymentDiagnostics { throw 'injected rich diagnostics failure' }
        . $TestDefinition
        . $SafeDefinition
        Save-MemLabsDeploymentDiagnosticsSafely -VMName 'FIX-VM1' -DomainName 'fixture.test' -Path $Path -Reason 'blocked fallback'
    } $safeDiagnosticsWriter $jsonArtifactTester $blockedPath
    Assert-Equal $false $blockedResult.Succeeded 'safe diagnostics report fallback publication failure'
    Assert-Equal '' $blockedResult.Path 'failed diagnostics publication advertises no path'
    Assert-Equal $true ($blockedResult.Error -like '*injected rich diagnostics failure*Fallback publication failed*') 'failed diagnostics publication preserves rich and fallback errors'
    Assert-Equal 0 @(Get-ChildItem -LiteralPath $safeFixtureRoot -Filter '*.tmp' -File -Recurse -ErrorAction SilentlyContinue).Count 'safe diagnostics tests leave no temporary files'
}
finally { Remove-Item -LiteralPath $safeFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue }

$failureWriter = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Save-MemLabsDeploymentFailure'
$stampWriter = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'New-MemLabsDeploymentStamp'
$stamps = @(& { . $stampWriter; New-MemLabsDeploymentStamp; New-MemLabsDeploymentStamp })
Assert-Equal 2 @($stamps | Sort-Object -Unique).Count 'simultaneous monitor attempts receive unique artifact names'
$failureFixturePath = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-failure-' + [guid]::NewGuid().ToString('N') + '.json')
$failureFixtureOutput = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-output-' + [guid]::NewGuid().ToString('N') + '.txt')
$failureFixtureCrashExport = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-crash-export-' + [guid]::NewGuid().ToString('N') + '.txt')
$blockedCrashExport = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-blocked-export-' + [guid]::NewGuid().ToString('N'))
try {
    . $failureWriter
    1..125 | ForEach-Object { "output line $_" } | Set-Content -LiteralPath $failureFixtureOutput
    $finishedInfo = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $finishedInfo.UseShellExecute = $false
    $finishedInfo.ArgumentList.Add('-NoProfile')
    $finishedInfo.ArgumentList.Add('-Command')
    $finishedInfo.ArgumentList.Add('exit 37')
    $finishedProcess = [Diagnostics.Process]::Start($finishedInfo)
    if (-not $finishedProcess.WaitForExit(10000)) { throw 'Completed-process fixture did not exit.' }
    $failureFixtureCrash = Join-Path ([IO.Path]::GetTempPath()) "VMBuild.unhandled.$($finishedProcess.Id).log"
    'fixture CLR crash stack' | Set-Content -LiteralPath $failureFixtureCrash
    Save-MemLabsDeploymentFailure -Path $failureFixturePath -Stage Operation -ErrorMessage 'fixture operation failed' -Process $finishedProcess `
        -OutputPath $failureFixtureOutput -MonitorPath 'monitor.jsonl' -DiagnosticsPath 'diagnostics.json' `
        -CrashSourcePath $failureFixtureCrash -CrashExportPath $failureFixtureCrashExport
    $operationFailure = Get-Content -LiteralPath $failureFixturePath -Raw | ConvertFrom-Json
    Assert-Equal $true (& { param($Definition, $Path) . $Definition; Test-MemLabsJsonArtifact -Path $Path -Kind Failure } $jsonArtifactTester $failureFixturePath) 'failure writer publishes the required failure-record schema'
    Assert-Equal 'Operation' $operationFailure.Stage 'operation failure artifact records its stage'
    Assert-Equal 'fixture operation failed' $operationFailure.Error 'operation failure artifact preserves the actionable error'
    Assert-Equal $finishedProcess.Id $operationFailure.ProcessId 'operation failure artifact records the exact child PID'
    Assert-Equal 37 $operationFailure.ExitCode 'operation failure artifact records the nonzero child exit code'
    Assert-Equal 120 @($operationFailure.OutputTail).Count 'operation failure artifact preserves the final 120 child-output lines'
    Assert-Equal 'output line 6' $operationFailure.OutputTail[0] 'operation failure output tail excludes older lines'
    Assert-Equal $failureFixtureCrash $operationFailure.CrashSource 'operation failure artifact records the PID-derived crash source path'
    Assert-Equal $failureFixtureCrashExport $operationFailure.CrashExport 'operation failure artifact records the top-level crash export path'
    Assert-Equal 'fixture CLR crash stack' $operationFailure.Crash.Trim() 'operation failure artifact embeds the CLR crash evidence'
    Assert-Equal 'fixture CLR crash stack' (Get-Content -LiteralPath $failureFixtureCrashExport -Raw).Trim() 'CLR crash evidence is exported to the top-level synchronized path'

    $staleFailurePath = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-stale-' + [guid]::NewGuid().ToString('N') + '.json')
    (Get-Item -LiteralPath $failureFixtureCrash).LastWriteTimeUtc = $finishedProcess.StartTime.ToUniversalTime().AddMinutes(-1)
    Save-MemLabsDeploymentFailure -Path $staleFailurePath -Stage Operation -ErrorMessage 'stale fixture' -Process $finishedProcess `
        -OutputPath $failureFixtureOutput -MonitorPath 'monitor.jsonl' -DiagnosticsPath 'diagnostics.json' `
        -CrashSourcePath $failureFixtureCrash -CrashExportPath $failureFixtureCrashExport
    $staleFailure = Get-Content -LiteralPath $staleFailurePath -Raw | ConvertFrom-Json
    Assert-Equal '' $staleFailure.Crash 'stale same-PID crash content is not attributed to the current child'
    Assert-Equal $true ($staleFailure.CrashCaptureError -like 'Ignored crash file outside child lifetime*') 'stale same-PID crash rejection is recorded'

    (Get-Item -LiteralPath $failureFixtureCrash).LastWriteTimeUtc = $finishedProcess.ExitTime.ToUniversalTime().AddMinutes(1)
    Save-MemLabsDeploymentFailure -Path $staleFailurePath -Stage Operation -ErrorMessage 'after-exit fixture' -Process $finishedProcess `
        -OutputPath $failureFixtureOutput -MonitorPath 'monitor.jsonl' -DiagnosticsPath 'diagnostics.json' `
        -CrashSourcePath $failureFixtureCrash -CrashExportPath $failureFixtureCrashExport
    $afterExitFailure = Get-Content -LiteralPath $staleFailurePath -Raw | ConvertFrom-Json
    Assert-Equal '' $afterExitFailure.Crash 'after-exit replacement crash content is not attributed to the child'
    Assert-Equal $true ($afterExitFailure.CrashCaptureError -like 'Ignored crash file outside child lifetime*') 'after-exit replacement rejection is recorded'

    $null = New-Item -Path $blockedCrashExport -ItemType Directory
    $blockedCrashExportPath = Join-Path $blockedCrashExport 'missing\crash.txt'
    (Get-Item -LiteralPath $failureFixtureCrash).LastWriteTimeUtc = [datetime]::UtcNow
    $blockedFailurePath = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-blocked-' + [guid]::NewGuid().ToString('N') + '.json')
    Save-MemLabsDeploymentFailure -Path $blockedFailurePath -Stage Operation -ErrorMessage 'original child failure' -Process $finishedProcess `
        -OutputPath $failureFixtureOutput -MonitorPath 'monitor.jsonl' -DiagnosticsPath 'diagnostics.json' `
        -CrashSourcePath $failureFixtureCrash -CrashExportPath $blockedCrashExportPath
    $blockedFailure = Get-Content -LiteralPath $blockedFailurePath -Raw | ConvertFrom-Json
    Assert-Equal 'original child failure' $blockedFailure.Error 'blocked crash export does not mask the original deployment failure'
    Assert-Equal 37 $blockedFailure.ExitCode 'blocked crash export retains the child exit code'
    Assert-Equal $true (-not [string]::IsNullOrWhiteSpace([string]$blockedFailure.CrashCaptureError)) 'blocked crash export records its diagnostic I/O error'
    Assert-Equal '' $blockedFailure.CrashExport 'blocked crash export is not advertised as completed evidence'
    Save-MemLabsDeploymentFailure -Path $failureFixturePath -Stage Unhandled -ErrorMessage 'fixture fallback' -OperationId 'fixture-id' -JournalPath 'operations.jsonl' -ActiveOwnerMetadata '{"owner":"fixture"}' -FailureDiagnostics @('diagnostic fixture') -OutputPath 'output.txt' -MonitorPath 'monitor.jsonl' -DiagnosticsPath 'diagnostics.json'
    $coordinationFailure = Get-Content -LiteralPath $failureFixturePath -Raw | ConvertFrom-Json
    Assert-Equal 'Unhandled' $coordinationFailure.Stage 'uncorrelated failure artifact receives a nonempty fallback stage'
    Assert-Equal 'fixture fallback' $coordinationFailure.Error 'fallback failure artifact preserves the caught error'
    Assert-Equal 'fixture-id|operations.jsonl|{"owner":"fixture"}|diagnostic fixture' "$($coordinationFailure.OperationId)|$($coordinationFailure.Journal)|$($coordinationFailure.ActiveOwner)|$(@($coordinationFailure.FailureDiagnostics) -join ',')" 'correlated failure artifact preserves Live Ops evidence'
    Assert-Equal 'output.txt|monitor.jsonl|diagnostics.json' "$($coordinationFailure.Output)|$($coordinationFailure.Monitor)|$($coordinationFailure.Diagnostics)" 'failure artifact records every synchronized evidence path'
}
finally {
    if ($finishedProcess) { $finishedProcess.Dispose() }
    Remove-Item -LiteralPath $failureFixturePath, $failureFixtureOutput, $failureFixtureCrash, $failureFixtureCrashExport, $staleFailurePath, $blockedFailurePath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $blockedCrashExport -Recurse -Force -ErrorAction SilentlyContinue
}

$leaseFunction = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsDeploymentChild.ps1') -Name 'Assert-MemLabsDeploymentLease'
$leasePath = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-child-lease-' + [guid]::NewGuid().ToString('N') + '.json')
$handoffToken = [guid]::NewGuid().ToString('N')
$sha256 = [Security.Cryptography.SHA256]::Create()
try { $handoffHash = [Convert]::ToHexString($sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($handoffToken))) }
finally { $sha256.Dispose() }
$ownerStartUtc = '2026-09-09T00:00:00.0000000Z'
[pscustomobject]@{ OperationId = 'test-operation'; State = 'Active'; PID = 4242; ProcessStartUtc = $ownerStartUtc; HandoffHash = $handoffHash } |
    ConvertTo-Json -Compress | Set-Content -LiteralPath $leasePath -Encoding UTF8
$savedLeaseEnvironment = @{}
foreach ($name in 'MEMLABS_LIVEOPS_OPERATION_ID', 'MEMLABS_LIVEOPS_LEASE_PATH', 'MEMLABS_LIVEOPS_HANDOFF_TOKEN', 'MEMLABS_LIVEOPS_OWNER_PID', 'MEMLABS_LIVEOPS_OWNER_START_UTC') {
    $savedLeaseEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, [EnvironmentVariableTarget]::Process)
}
try {
    foreach ($name in $savedLeaseEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $null, [EnvironmentVariableTarget]::Process)
    }
    $missingLeaseError = $null
    try { . $leaseFunction; Assert-MemLabsDeploymentLease }
    catch { $missingLeaseError = $_ }
    Assert-Equal $true ($missingLeaseError.Exception.Message -like '*requires an active Live Ops lease handoff*') 'deployment child rejects direct invocation without a lease handoff'

    $env:MEMLABS_LIVEOPS_OPERATION_ID = 'test-operation'
    $env:MEMLABS_LIVEOPS_LEASE_PATH = $leasePath
    $env:MEMLABS_LIVEOPS_HANDOFF_TOKEN = $handoffToken
    $env:MEMLABS_LIVEOPS_OWNER_PID = '4242'
    $env:MEMLABS_LIVEOPS_OWNER_START_UTC = $ownerStartUtc
    $validLeaseOutput = @(& {
            param($FunctionDefinition)
            function Get-CimInstance { [pscustomobject]@{ ParentProcessId = 4242 } }
            function Get-Process { [pscustomobject]@{ Id = 4242; StartTime = [datetime]::SpecifyKind([datetime]'2026-09-09T00:00:00', [DateTimeKind]::Utc) } }
            . $FunctionDefinition
            Assert-MemLabsDeploymentLease
        } $leaseFunction)
    Assert-Equal 0 $validLeaseOutput.Count 'deployment child accepts a matching active parent lease without output pollution'
    $env:MEMLABS_LIVEOPS_OPERATION_ID = 'wrong-operation'
    $mismatchedLeaseError = $null
    try { & {
            param($FunctionDefinition)
            function Get-CimInstance { [pscustomobject]@{ ParentProcessId = 4242 } }
            function Get-Process { [pscustomobject]@{ Id = 4242; StartTime = [datetime]::SpecifyKind([datetime]'2026-09-09T00:00:00', [DateTimeKind]::Utc) } }
            . $FunctionDefinition
            Assert-MemLabsDeploymentLease
        } $leaseFunction }
    catch { $mismatchedLeaseError = $_ }
    Assert-Equal $true ([bool]$mismatchedLeaseError) 'deployment child rejects a mismatched lease handoff'

    $childFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-child-fixture-' + [guid]::NewGuid().ToString('N'))
    $childFixtureTools = Join-Path $childFixtureRoot 'tools'
    $null = New-Item -Path $childFixtureTools -ItemType Directory -Force
    Copy-Item -LiteralPath (Join-Path $RootPath 'tools\Invoke-MemLabsDeploymentChild.ps1') -Destination $childFixtureTools
    @'
param([string] $Configuration, [switch] $NoWindowResize, [switch] $NoSnapshot, [int] $StopPhase)
Set-Content -LiteralPath $env:MEMLABS_TEST_CHILD_MARKER -Value "StopPhase=$StopPhase"
'@ | Set-Content -LiteralPath (Join-Path $childFixtureRoot 'New-Lab.ps1') -Encoding UTF8
    $childMarker = Join-Path $childFixtureRoot 'started.txt'
    $childOutput = Join-Path $childFixtureRoot 'output.txt'
    $realOwnerStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    [pscustomobject]@{ OperationId = 'test-operation'; State = 'Active'; PID = $PID; ProcessStartUtc = $realOwnerStart; HandoffHash = $handoffHash } |
        ConvertTo-Json -Compress | Set-Content -LiteralPath $leasePath -Encoding UTF8
    $env:MEMLABS_LIVEOPS_OPERATION_ID = 'test-operation'
    $env:MEMLABS_LIVEOPS_OWNER_PID = [string]$PID
    $env:MEMLABS_LIVEOPS_OWNER_START_UTC = $realOwnerStart
    $env:MEMLABS_TEST_CHILD_MARKER = $childMarker
    $childGateName = 'Local\MemLabsChildTest-' + [guid]::NewGuid().ToString('N')
    $childReadyName = $childGateName + '-Ready'
    $childGate = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $childGateName)
    $childReady = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $childReadyName)
    $childInfo = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $childInfo.UseShellExecute = $false
    $childCrashPath = Join-Path $childFixtureRoot 'child-crash.log'
    foreach ($argument in @('-NoProfile', '-File', (Join-Path $childFixtureTools 'Invoke-MemLabsDeploymentChild.ps1'), '-Configuration', 'fixture.json', '-OutputPath', $childOutput, '-GateName', $childGateName, '-GateReadyName', $childReadyName, '-CrashPath', $childCrashPath, '-StopPhase', '2')) {
        $childInfo.ArgumentList.Add($argument)
    }
    $childProcess = [Diagnostics.Process]::Start($childInfo)
    Assert-Equal $true $childReady.WaitOne(10000) 'real deployment child acknowledges its start gate'
    Assert-Equal $false (Test-Path -LiteralPath $childMarker) 'real deployment child does no New-Lab work before job assignment'
    $childJobHandle = [MemLabsNativeJob]::CreateKillOnClose()
    Add-MemLabsDeploymentProcessToJob -JobHandle $childJobHandle -Process $childProcess
    Assert-Equal $false (Test-Path -LiteralPath $childMarker) 'assigned deployment child remains blocked until parent gate release'
    $null = $childGate.Set()
    Assert-Equal $true $childProcess.WaitForExit(10000) 'released deployment child completes the harmless fixture'
    Assert-Equal 0 $childProcess.ExitCode 'released deployment child preserves the New-Lab exit code'
    Assert-Equal $true (Test-Path -LiteralPath $childMarker) 'real deployment child invokes New-Lab only after containment'
    Assert-Equal 'StopPhase=2' (Get-Content -LiteralPath $childMarker -Raw).Trim() 'deployment child passes StopPhase to New-Lab end to end'
    $null = [MemLabsNativeJob]::CloseHandle($childJobHandle)
    $childJobHandle = [IntPtr]::Zero
    $childProcess.Dispose()
    $childProcess = $null
    $childReady.Dispose()
    $childReady = $null
    $childGate.Dispose()
    $childGate = $null

    Remove-Item -LiteralPath $childMarker, $childOutput -Force -ErrorAction SilentlyContinue
    $conflictInfo = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $conflictInfo.UseShellExecute = $false
    foreach ($argument in @('-NoProfile', '-File', (Join-Path $childFixtureTools 'Invoke-MemLabsDeploymentChild.ps1'), '-Configuration', 'fixture.json', '-OutputPath', $childOutput, '-GateName', 'unused', '-GateReadyName', 'unused-ready', '-CrashPath', $childCrashPath, '-StartPhase', '3', '-StopPhase', '2')) {
        $conflictInfo.ArgumentList.Add($argument)
    }
    $conflictProcess = [Diagnostics.Process]::Start($conflictInfo)
    Assert-Equal $true $conflictProcess.WaitForExit(10000) 'conflicting child phase controls fail without waiting for a start gate'
    Assert-Equal 1 $conflictProcess.ExitCode 'conflicting child phase controls return failure'
    Assert-Equal $false (Test-Path -LiteralPath $childMarker) 'conflicting child phase controls cannot invoke New-Lab'
    Assert-Equal $true ((Get-Content -LiteralPath $childOutput -Raw) -like '*Specify -StopPhase only for a fresh sequential deployment*') 'conflicting child failure is actionable in the output artifact'
    $conflictProcess.Dispose()
    $conflictProcess = $null

    "throw 'fixture child bootstrap failure'" | Set-Content -LiteralPath (Join-Path $childFixtureRoot 'New-Lab.ps1') -Encoding UTF8
    Remove-Item -LiteralPath $childOutput -Force -ErrorAction SilentlyContinue
    $failureGateName = 'Local\MemLabsChildFailure-' + [guid]::NewGuid().ToString('N')
    $failureReadyName = $failureGateName + '-Ready'
    $failureGate = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $failureGateName)
    $failureReady = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $failureReadyName)
    $failureInfo = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $failureInfo.UseShellExecute = $false
    foreach ($argument in @('-NoProfile', '-File', (Join-Path $childFixtureTools 'Invoke-MemLabsDeploymentChild.ps1'), '-Configuration', 'fixture.json', '-OutputPath', $childOutput, '-GateName', $failureGateName, '-GateReadyName', $failureReadyName, '-CrashPath', $childCrashPath)) {
        $failureInfo.ArgumentList.Add($argument)
    }
    $failureProcess = [Diagnostics.Process]::Start($failureInfo)
    Assert-Equal $true $failureReady.WaitOne(10000) 'failing deployment child acknowledges its start gate'
    $failureJobHandle = [MemLabsNativeJob]::CreateKillOnClose()
    Add-MemLabsDeploymentProcessToJob -JobHandle $failureJobHandle -Process $failureProcess
    $null = $failureGate.Set()
    Assert-Equal $true $failureProcess.WaitForExit(10000) 'failing deployment child exits without hanging the monitor'
    Assert-Equal 1 $failureProcess.ExitCode 'deployment child returns failure when New-Lab throws'
    $failureOutput = Get-Content -LiteralPath $childOutput -Raw
    Assert-Equal $true ($failureOutput -like '*DEPLOYMENT CHILD FAILURE:*fixture child bootstrap failure*') 'deployment child preserves its bootstrap exception in the output artifact'
    $null = [MemLabsNativeJob]::CloseHandle($failureJobHandle)
    $failureJobHandle = [IntPtr]::Zero
    $failureProcess.Dispose()
    $failureProcess = $null
    $failureReady.Dispose()
    $failureReady = $null
    $failureGate.Dispose()
    $failureGate = $null

    $assignmentGateName = 'Local\MemLabsAssignmentTest-' + [guid]::NewGuid().ToString('N')
    $assignmentGate = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $assignmentGateName)
    $assignmentMarker = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-assignment-' + [guid]::NewGuid().ToString('N') + '.txt')
    $assignmentInfo = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $assignmentInfo.UseShellExecute = $false
    $assignmentInfo.ArgumentList.Add('-NoProfile')
    $assignmentInfo.ArgumentList.Add('-Command')
    $assignmentInfo.ArgumentList.Add('param($gateName, $marker); $gate = [Threading.EventWaitHandle]::OpenExisting($gateName); try { if ($gate.WaitOne(120000)) { Set-Content -LiteralPath $marker -Value started } } finally { $gate.Dispose() }')
    $assignmentInfo.ArgumentList.Add('-args')
    $assignmentInfo.ArgumentList.Add($assignmentGateName)
    $assignmentInfo.ArgumentList.Add($assignmentMarker)
    $assignmentProcess = [Diagnostics.Process]::Start($assignmentInfo)
    $assignmentFailure = $null
    try { Add-MemLabsDeploymentProcessToJob -JobHandle ([IntPtr]::Zero) -Process $assignmentProcess -TestAssignmentFailure }
    catch { $assignmentFailure = $_ }
    Assert-Equal $true ([bool]$assignmentFailure) 'injected job-assignment failure is observable'
    Assert-Equal $true $assignmentProcess.HasExited 'job-assignment failure terminates and awaits the unowned child'
    Assert-Equal $false (Test-Path -LiteralPath $assignmentMarker) 'job-assignment failure cannot release child work before containment'
    $assignmentProcess.Dispose()
    $assignmentGate.Dispose()
}
finally {
    if ($conflictProcess) {
        if (-not $conflictProcess.HasExited) { $conflictProcess.Kill($true); $null = $conflictProcess.WaitForExit(10000) }
        $conflictProcess.Dispose()
    }
    if ($failureJobHandle -and $failureJobHandle -ne [IntPtr]::Zero) { $null = [MemLabsNativeJob]::CloseHandle($failureJobHandle) }
    if ($failureProcess) {
        if (-not $failureProcess.HasExited) { $failureProcess.Kill($true); $null = $failureProcess.WaitForExit(10000) }
        $failureProcess.Dispose()
    }
    if ($failureReady) { $failureReady.Dispose() }
    if ($failureGate) { $failureGate.Dispose() }
    if ($childJobHandle -and $childJobHandle -ne [IntPtr]::Zero) { $null = [MemLabsNativeJob]::CloseHandle($childJobHandle) }
    if ($childProcess) {
        if (-not $childProcess.HasExited) { $childProcess.Kill($true); $null = $childProcess.WaitForExit(10000) }
        $childProcess.Dispose()
    }
    if ($childReady) { $childReady.Dispose() }
    if ($childGate) { $childGate.Dispose() }
    foreach ($name in $savedLeaseEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedLeaseEnvironment[$name], [EnvironmentVariableTarget]::Process)
    }
    [Environment]::SetEnvironmentVariable('MEMLABS_TEST_CHILD_MARKER', $null, [EnvironmentVariableTarget]::Process)
    Remove-Item -LiteralPath $leasePath -Force -ErrorAction SilentlyContinue
    if ($childFixtureRoot) { Remove-Item -LiteralPath $childFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue }
    if ($assignmentMarker) { Remove-Item -LiteralPath $assignmentMarker -Force -ErrorAction SilentlyContinue }
}
$sequenceFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-sequence-' + [guid]::NewGuid().ToString('N'))
try {
    $freshPolicy = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '0' -FixtureRoot $sequenceFixtureRoot -InvocationMode Fresh -PolicyOnly
    $startPhasePolicy = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '0' -FixtureRoot $sequenceFixtureRoot -InvocationMode StartPhase -PolicyOnly
    $phasePolicy = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '0' -FixtureRoot $sequenceFixtureRoot -InvocationMode Phase -PolicyOnly
    $restorePolicy = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '0' -FixtureRoot $sequenceFixtureRoot -InvocationMode Restore -PolicyOnly
    Assert-Equal 'True,False,False,False' (@($freshPolicy, $startPhasePolicy, $phasePolicy, $restorePolicy).AllowMissingTargets -join ',') 'actual Live Ops binding allows absent targets only for fresh monitored deployment'
    Assert-Equal '0,0,0,0' (@($freshPolicy, $startPhasePolicy, $phasePolicy, $restorePolicy).ExitCode -join ',') 'fresh-target policy binding fixtures all complete successfully'
    Assert-Equal 0 @($freshPolicy, $startPhasePolicy, $phasePolicy, $restorePolicy | ForEach-Object TemporaryFiles).Count 'fresh-target policy binding fixtures leave no temporary files'

    $normalSuccess = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence 'normal55' -FixtureRoot $sequenceFixtureRoot -Automation
    Assert-Equal 0 $normalSuccess.ExitCode 'normal New-Lab return ignores a stale native exit code 55'
    Assert-Equal $true ($normalSuccess.Output -match 'automation=True\b') 'Automation reaches the actual New-Lab child through both process boundaries'
    Assert-Equal 1 $normalSuccess.Attempts 'normal return after native exit 55 does not relaunch the child'
    Assert-Equal 0 @($normalSuccess.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'stale native exit 55 records no restart event'
    Assert-Equal 1 $normalSuccess.ChildPids.Count 'normal return output identifies its child process'
    Assert-Equal 0 @(Get-Process -Id $normalSuccess.ChildPids -ErrorAction SilentlyContinue).Count 'normal return leaves no child process running'

    $restartSuccess = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '55,0' -FixtureRoot $sequenceFixtureRoot
    Assert-Equal 0 $restartSuccess.ExitCode 'exit sequence 55,0 succeeds through the complete monitor loop'
    Assert-Equal 2 $restartSuccess.Attempts 'exit sequence 55,0 launches exactly two children'
    Assert-Equal 1 @([regex]::Matches($restartSuccess.Output, 'attempt=1\b')).Count 'restart output contains exactly one first-attempt marker'
    Assert-Equal 1 @([regex]::Matches($restartSuccess.Output, 'attempt=2\b')).Count 'restart output contains exactly one second-attempt marker'
    Assert-Equal $true ($restartSuccess.Output.IndexOf('attempt=1', [StringComparison]::Ordinal) -lt $restartSuccess.Output.IndexOf('attempt=2', [StringComparison]::Ordinal)) 'restart output retains both attempts in order'
    Assert-Equal 1 @($restartSuccess.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'exit sequence 55,0 records exactly one restart event'
    Assert-Equal 2 @([regex]::Matches($restartSuccess.Output, 'nosnapshot=False\b')).Count 'both default monitor attempts leave recovery snapshots enabled'
    Assert-Equal 2 $restartSuccess.OperationIds.Count 'restart output identifies both child operation handoffs'
    Assert-Equal 1 @($restartSuccess.OperationIds | Sort-Object -Unique).Count 'both restart attempts inherit one Live Ops operation identity'
    Assert-Equal 2 $restartSuccess.ChildPids.Count 'restart output identifies both child processes'
    Assert-Equal 0 @(Get-Process -Id $restartSuccess.ChildPids -ErrorAction SilentlyContinue).Count 'successful restart leaves no child process running'
    Assert-Equal $null $restartSuccess.Failure 'successful restart creates no failure artifact'
    Assert-Equal 0 $restartSuccess.TemporaryFiles.Count 'successful restart leaves no temporary artifact files'

    $distinctRestartSuccess = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '55:first,55:second,0' -FixtureRoot $sequenceFixtureRoot
    Assert-Equal 0 $distinctRestartSuccess.ExitCode 'two distinct DSC archive refreshes complete through the bounded monitor loop'
    Assert-Equal 3 $distinctRestartSuccess.Attempts 'two distinct DSC archive refreshes launch three children'
    Assert-Equal 2 @($distinctRestartSuccess.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'each distinct DSC archive refresh records a restart event'
    Assert-Equal 2 @($distinctRestartSuccess.Monitor | Where-Object ArtifactIdentity | Select-Object -ExpandProperty ArtifactIdentity -Unique).Count 'distinct restart events preserve distinct artifact identities'
    Assert-Equal 0 @(Get-Process -Id $distinctRestartSuccess.ChildPids -ErrorAction SilentlyContinue).Count 'distinct refresh success leaves no child process running'
    Assert-Equal $null $distinctRestartSuccess.Failure 'distinct refresh success creates no failure artifact'

    $nonconsecutiveRestart = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '55:first,55:second,55:first' -FixtureRoot $sequenceFixtureRoot
    Assert-Equal 1 $nonconsecutiveRestart.ExitCode 'nonconsecutive repeated DSC archive identity fails the complete monitor loop'
    Assert-Equal 3 $nonconsecutiveRestart.Attempts 'nonconsecutive repeated identity is rejected before a fourth child'
    Assert-Equal 2 @($nonconsecutiveRestart.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'only the two unique artifact identities record restart events'
    Assert-Equal $true ($nonconsecutiveRestart.Failure.Error -like '*same DSC artifact*') 'nonconsecutive repeated identity preserves its actionable reason'
    Assert-Equal 0 @(Get-Process -Id $nonconsecutiveRestart.ChildPids -ErrorAction SilentlyContinue).Count 'nonconsecutive repeat failure leaves no child process running'

    $restartNoSnapshot = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '55,0' -FixtureRoot $sequenceFixtureRoot -NoSnapshot
    Assert-Equal 0 $restartNoSnapshot.ExitCode 'explicit NoSnapshot exit sequence 55,0 succeeds through the complete monitor loop'
    Assert-Equal 2 $restartNoSnapshot.Attempts 'explicit NoSnapshot exit sequence launches exactly two children'
    Assert-Equal 2 @([regex]::Matches($restartNoSnapshot.Output, 'nosnapshot=True\b')).Count 'both restarted children inherit the explicit NoSnapshot opt-out'
    Assert-Equal 1 @($restartNoSnapshot.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'explicit NoSnapshot restart records exactly one restart event'
    Assert-Equal 2 $restartNoSnapshot.ChildPids.Count 'explicit NoSnapshot output identifies both child processes'
    Assert-Equal 0 @(Get-Process -Id $restartNoSnapshot.ChildPids -ErrorAction SilentlyContinue).Count 'explicit NoSnapshot restart leaves no child process running'
    Assert-Equal 0 $restartNoSnapshot.TemporaryFiles.Count 'explicit NoSnapshot restart leaves no temporary artifact files'

    $restoreSuccess = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '0' -FixtureRoot $sequenceFixtureRoot -Restore
    Assert-Equal 0 $restoreSuccess.ExitCode 'restore mode succeeds through the complete monitor loop'
    Assert-Equal 1 $restoreSuccess.Attempts 'restore mode launches exactly one child on success'
    Assert-Equal 1 @([regex]::Matches($restoreSuccess.Output, 'restore=True\b')).Count 'deployment child passes Restore to New-Lab'
    Assert-Equal 0 @($restoreSuccess.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'restore success records no restart event'
    Assert-Equal 1 $restoreSuccess.ChildPids.Count 'restore output identifies its child process'
    Assert-Equal 0 @(Get-Process -Id $restoreSuccess.ChildPids -ErrorAction SilentlyContinue).Count 'restore mode leaves no child process running'
    Assert-Equal 0 $restoreSuccess.TemporaryFiles.Count 'restore mode leaves no temporary artifact files'

    $repeatedRestart = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '55,55' -FixtureRoot $sequenceFixtureRoot
    Assert-Equal 1 $repeatedRestart.ExitCode 'exit sequence 55,55 fails the complete monitor loop'
    Assert-Equal 2 $repeatedRestart.Attempts 'exit sequence 55,55 is bounded at two children'
    Assert-Equal 1 @([regex]::Matches($repeatedRestart.Output, 'attempt=1\b')).Count 'repeated restart output contains exactly one first-attempt marker'
    Assert-Equal 1 @([regex]::Matches($repeatedRestart.Output, 'attempt=2\b')).Count 'repeated restart output contains exactly one second-attempt marker'
    Assert-Equal 55 $repeatedRestart.Failure.ExitCode 'repeated restart failure records the final child exit code'
    Assert-Equal $true ($repeatedRestart.Failure.Error -like '*same DSC artifact*') 'repeated restart failure preserves its actionable reason'
    Assert-Equal $true (Test-Path -LiteralPath $repeatedRestart.DiagnosticsPath -PathType Leaf) 'repeated restart failure writes its advertised diagnostics artifact'
    Assert-Equal $true ($repeatedRestart.Diagnostics.Reason -like '*same DSC artifact*') 'repeated restart diagnostics preserve the failure reason'
    Assert-Equal $true ($repeatedRestart.MonitorError -match 'Cause=' -and $repeatedRestart.MonitorError -match 'EvidenceErrors=') 'repeated restart final error preserves cause and degraded diagnostics evidence'
    Assert-Equal 1 @($repeatedRestart.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'exit sequence 55,55 records only the accepted first restart'
    Assert-Equal 2 $repeatedRestart.OperationIds.Count 'repeated restart output identifies both child operation handoffs'
    Assert-Equal 1 @($repeatedRestart.OperationIds | Sort-Object -Unique).Count 'repeated restart children inherit one Live Ops operation identity'
    Assert-Equal 2 $repeatedRestart.ChildPids.Count 'repeated restart output identifies both child processes'
    Assert-Equal 0 @(Get-Process -Id $repeatedRestart.ChildPids -ErrorAction SilentlyContinue).Count 'repeated restart failure leaves no child process running'
    Assert-Equal 0 $repeatedRestart.TemporaryFiles.Count 'repeated restart failure leaves no temporary artifact files'

    $ordinaryFailure = Invoke-MemLabsMonitorSequenceFixture -SourceRoot $RootPath -Sequence '37' -FixtureRoot $sequenceFixtureRoot
    Assert-Equal 1 $ordinaryFailure.ExitCode 'ordinary nonzero exit fails the complete monitor loop'
    Assert-Equal 1 $ordinaryFailure.Attempts 'ordinary nonzero exit does not relaunch the child'
    Assert-Equal 1 @([regex]::Matches($ordinaryFailure.Output, 'attempt=1\b')).Count 'ordinary failure output contains exactly one attempt marker'
    Assert-Equal 37 $ordinaryFailure.Failure.ExitCode 'ordinary failure artifact records the child exit code'
    Assert-Equal $true ($ordinaryFailure.Failure.Error -like '*exited with code 37*') 'ordinary failure artifact preserves its actionable reason'
    Assert-Equal 'fixture-operation|fixture-operations.jsonl|{"owner":"fixture"}|fixture failure diagnostic' "$($ordinaryFailure.Failure.OperationId)|$($ordinaryFailure.Failure.Journal)|$($ordinaryFailure.Failure.ActiveOwner)|$(@($ordinaryFailure.Failure.FailureDiagnostics) -join ',')" 'ordinary failure artifact merges Live Ops correlation without losing child evidence'
    Assert-Equal $true (Test-Path -LiteralPath $ordinaryFailure.DiagnosticsPath -PathType Leaf) 'ordinary failure writes its advertised diagnostics artifact'
    Assert-Equal $true ($ordinaryFailure.Diagnostics.Reason -like '*exited with code 37*') 'ordinary failure diagnostics preserve the child exit reason'
    Assert-Equal $true ($ordinaryFailure.MonitorError -match 'Cause=' -and $ordinaryFailure.MonitorError -match 'EvidenceErrors=') 'ordinary failure final error preserves cause and degraded diagnostics evidence'
    Assert-Equal 0 @($ordinaryFailure.Monitor | Where-Object Event -eq 'ChildRestartRequested').Count 'ordinary nonzero exit records no restart event'
    Assert-Equal 1 $ordinaryFailure.OperationIds.Count 'ordinary failure output identifies its lease handoff'
    Assert-Equal 1 $ordinaryFailure.ChildPids.Count 'ordinary failure output identifies its child process'
    Assert-Equal 0 @(Get-Process -Id $ordinaryFailure.ChildPids -ErrorAction SilentlyContinue).Count 'ordinary failure leaves no child process running'
    Assert-Equal 0 $ordinaryFailure.TemporaryFiles.Count 'ordinary failure leaves no temporary artifact files'
}
finally {
    Remove-Item -LiteralPath $sequenceFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
}
$path = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-' + [guid]::NewGuid().ToString('N') + '.jsonl')
$lockedPath = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-monitor-locked-' + [guid]::NewGuid().ToString('N') + '.jsonl')
$lockReadyPath = "$lockedPath.ready"
$start = [datetime]'2026-09-09T00:00:00Z'
try {
    @(
        @{ t = '2026-09-09T00:00:01Z'; comp = 'New-Lab'; msg = '### START DEPLOYMENT test' }
        @{ t = '2026-09-09T00:01:00Z'; comp = 'Write-VmJobLedger'; msg = '[JobLedger] disposed id=changing-noise' }
        @{ t = '2026-09-09T00:02:00Z'; comp = 'VM_Config'; msg = '[Phase 2]: BDC1: DSC: Current Status for BDC: Promoting to Domain Controller' }
        @{ t = '2026-09-09T00:32:00Z'; comp = 'VM_Config'; msg = '[Phase 2]: BDC1: DSC: Current Status for BDC: Promoting to Domain Controller' }
        @{ t = '2026-09-09T00:33:00Z'; comp = 'Get-VmSession'; msg = 'connectMs=90123 lastError=timeout' }
        @{ t = '2026-09-09T00:34:00Z'; comp = 'VM_Config'; msg = '[Phase 2]: BDC1: DSC: Current Status for BDC: Applying ru-RU locale' }
        @{ t = '2026-09-09T00:35:00Z'; comp = 'Wait-Phase'; msg = '[Phase 2] Jobs completed; 5 success, 0 warnings, 0 failures.' }
    ) | ForEach-Object { $_ | ConvertTo-Json -Compress } | Set-Content -LiteralPath $path -Encoding UTF8

    $records = @(Get-MemLabsDeploymentProgressRecords -Path $path -SinceUtc $start)
    Assert-Equal 5 $records.Count 'only semantic phase and DSC status records count as progress'
    Assert-Equal 2 @($records | Where-Object Signature -like 'dsc-status*Promoting*').Count 'repeated identical status is observable but has the same signature'
    Assert-Equal 1 @($records.Signature | Sort-Object -Unique | Where-Object { $_ -like 'dsc-status*Promoting*' }).Count 'repeated status does not create new semantic progress'
    Assert-Equal 0 @(Get-MemLabsDeploymentProgressRecords -Path $path -SinceUtc ($start.AddHours(1))).Count 'records before monitor start are ignored'

    $monitorRecordWriter = Import-MonitoredTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Write-MemLabsMonitorRecord'
    . $monitorRecordWriter
    $lockJob = Start-ThreadJob -ScriptBlock {
        param($Path, $ReadyPath)
        $stream = [IO.File]::Open($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            Set-Content -LiteralPath $ReadyPath -Value ready -NoNewline
            [Threading.Thread]::Sleep(750)
        }
        finally { $stream.Dispose() }
    } -ArgumentList $lockedPath, $lockReadyPath
    try {
        $readyDeadline = [datetime]::UtcNow.AddSeconds(5)
        while (-not (Test-Path -LiteralPath $lockReadyPath) -and [datetime]::UtcNow -lt $readyDeadline) {
            [Threading.Thread]::Sleep(25)
        }
        Assert-Equal $true (Test-Path -LiteralPath $lockReadyPath) 'monitor append fixture acquired an exclusive file lock'
        $exhaustionError = $null
        try { Write-MemLabsMonitorRecord -Path $lockedPath -Record ([pscustomobject]@{ Event = 'TooSoon' }) -RetryCount 2 -RetryDelayMilliseconds 25 }
        catch { $exhaustionError = $_ }
        Assert-Equal 32 ($exhaustionError.Exception.HResult -band 0xFFFF) 'monitor append rethrows sharing violation after bounded retry exhaustion'
        Write-MemLabsMonitorRecord -Path $lockedPath -Record ([pscustomobject]@{ Event = 'Heartbeat'; Sequence = 1 }) -RetryCount 20 -RetryDelayMilliseconds 100
        $lockedRecords = @(Get-Content -LiteralPath $lockedPath | ForEach-Object { $_ | ConvertFrom-Json -ErrorAction Stop })
        Assert-Equal 1 $lockedRecords.Count 'transient monitor sharing violation appends exactly one JSONL record after retry'
        Assert-Equal 'Heartbeat|1' "$($lockedRecords[0].Event)|$($lockedRecords[0].Sequence)" 'retried monitor append preserves the complete record'

        $missingParentPath = Join-Path $lockedPath 'missing\monitor.jsonl'
        $nonSharingStopwatch = [Diagnostics.Stopwatch]::StartNew()
        $nonSharingError = $null
        try { Write-MemLabsMonitorRecord -Path $missingParentPath -Record ([pscustomobject]@{ Event = 'InvalidPath' }) -RetryCount 20 -RetryDelayMilliseconds 100 }
        catch { $nonSharingError = $_ }
        $nonSharingStopwatch.Stop()
        Assert-Equal 3 ($nonSharingError.Exception.HResult -band 0xFFFF) 'monitor append preserves non-sharing I/O failure'
        Assert-Equal $true ($nonSharingStopwatch.ElapsedMilliseconds -lt 1000) 'monitor append does not retry non-sharing I/O failure'
    }
    finally {
        $null = Receive-Job -Job $lockJob -Wait -ErrorAction SilentlyContinue
        Remove-Job -Job $lockJob -Force -ErrorAction SilentlyContinue
    }

    $jobHandle = [MemLabsNativeJob]::CreateKillOnClose()
    $waitInfo = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $waitInfo.UseShellExecute = $false
    $waitInfo.ArgumentList.Add('-NoProfile')
    $waitInfo.ArgumentList.Add('-Command')
    $waitInfo.ArgumentList.Add('$event = [Threading.ManualResetEventSlim]::new($false); $event.Wait()')
    $ownedProcess = [Diagnostics.Process]::Start($waitInfo)
    [MemLabsNativeJob]::Assign($jobHandle, $ownedProcess.Handle)
    [MemLabsNativeJob]::CloseHandle($jobHandle) | Out-Null
    Assert-Equal $true $ownedProcess.WaitForExit(10000) 'closing the native job terminates the owned process tree'
    $ownedProcess.Dispose()
}
finally {
    Remove-Item -LiteralPath $path, $lockedPath, $lockReadyPath -Force -ErrorAction SilentlyContinue
}

if ($script:Failures -ne 0) { throw "$script:Failures monitored deployment test(s) failed" }
Write-Host 'ALL MONITORED DEPLOYMENT TESTS PASSED' -ForegroundColor Green