<#
.SYNOPSIS
    Verifies Live Ops lease exclusion, release, and journal behavior.

.DESCRIPTION
    Uses an isolated temporary coordination root and harmless HostResource
    operations. It does not query or modify Hyper-V, guests, or lab state.
#>
[CmdletBinding()]
param (
    [string] $RootPath
)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }

$script:Failures = 0
function Assert-LiveOpsEqual {
    param($Expected, $Actual, [string] $What)

    $passed = "$Expected" -eq "$Actual"
    if (-not $passed) { $script:Failures++ }
    $status = if ($passed) { 'PASS' } else { 'FAIL' }
    Write-Host ('{0}  {1}' -f $status, $What)
    if (-not $passed) {
        Write-Host "      expected: $Expected"
        Write-Host "      actual:   $Actual"
    }
}

function Import-LiveOpsTestFunction {
    param([string] $Path, [string] $Name)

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

function Invoke-IdleLauncherCoordinationFixture {
    param([Parameter(Mandatory)][scriptblock]$Action,[string]$LegacyCommandLine='')
    function Get-CimInstance {
        [CmdletBinding()]
        param([string]$ClassName)
        if ($ClassName -ne 'Win32_Process') { throw 'Unexpected idle-launcher fixture query.' }
        @(
            [pscustomobject]@{Name='pwsh.exe';ProcessId=$PID;ParentProcessId=0;CommandLine='pwsh -NoProfile';CreationDate=Get-Date},
            [pscustomobject]@{Name='pwsh.exe';ProcessId=7001;ParentProcessId=0;CommandLine='pwsh -NoExit -Command "./New-Lab.ps1"';CreationDate=Get-Date},
            [pscustomobject]@{Name='pwsh.exe';ProcessId=7002;ParentProcessId=0;CommandLine='pwsh -File C:\memlabs\vmbuild\New-Lab.ps1';CreationDate=Get-Date}
            if($LegacyCommandLine){[pscustomobject]@{Name='pwsh.exe';ProcessId=7003;ParentProcessId=0;CommandLine=$LegacyCommandLine;CreationDate=Get-Date}}
        )
    }
    & $helper -Mode Mutate -Intent 'harmless mutation with multiple idle launchers' -Target 'TEST-RESOURCE' `
        -TargetType HostResource -TestCoordinationRoot $testRoot -Operation $Action -Postcondition {$true} `
        -FailureDiagnostics {} -IncludeOperationOutput
}

$helper = Join-Path $RootPath 'tools\Invoke-MemLabsLiveOperation.ps1'
$helperSource = Get-Content -LiteralPath $helper -Raw
. (Import-LiveOpsTestFunction -Path $helper -Name 'Test-LiveOpsConflictingCommandLine')
. (Import-LiveOpsTestFunction -Path $helper -Name 'Read-LiveOpsActiveOwner')
$newLabPath=Join-Path $RootPath 'New-Lab.ps1'
. (Import-LiveOpsTestFunction -Path $newLabPath -Name Enter-NewLabNativeActivity)
. (Import-LiveOpsTestFunction -Path $newLabPath -Name Invoke-NewLabNativeConfigurationMenu)
. (Import-LiveOpsTestFunction -Path $newLabPath -Name Test-NewLabInheritedDeploymentLease)
$conflictingProcessesFunction = Import-LiveOpsTestFunction -Path $helper -Name 'Get-LiveOpsConflictingProcesses'
$vmStateFunction = Import-LiveOpsTestFunction -Path $helper -Name 'Get-LiveOpsVmState'
$missingState = @(& {
        param($FunctionDefinition)
        function Get-Command { [pscustomobject]@{ Name = 'Get-VM' } }
        function Get-VM { param([string] $Name) @() }
        . $FunctionDefinition
        Get-LiveOpsVmState -Name 'DELETED-VM' -Type VM -AllowMissing
    } $vmStateFunction)
Assert-LiveOpsEqual 1 $missingState.Count 'Post-operation VM snapshot returns one record for a deleted target'
Assert-LiveOpsEqual $false $missingState[0].Exists 'Post-operation VM snapshot records an intentionally deleted target as absent'
Assert-LiveOpsEqual $true ($helperSource -match 'Get-LiveOpsVmState -Name \$normalizedTargets -Type \$TargetType -AllowMissing') 'Post-operation snapshots opt into missing-target representation'
Assert-LiveOpsEqual $true ($helperSource -match 'Get-LiveOpsVmState -Name \$normalizedTargets -Type \$TargetType -AllowMissing:\$AllowMissingTargets') 'Pre-operation snapshots require an explicit missing-target opt-in'
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-liveops-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $testRoot -ItemType Directory -Force
$heldStream = $null

try {
    $leasePath = Join-Path $testRoot 'mutation.lock'
    $journalPath = Join-Path $testRoot 'operations.jsonl'
    $heldStream = [IO.File]::Open($leasePath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
    $ownerText = '{"OperationId":"other-session","PID":4242,"State":"Active"}'
    $ownerBytes = [Text.Encoding]::UTF8.GetBytes($ownerText)
    $heldStream.Write($ownerBytes, 0, $ownerBytes.Length)
    $heldStream.Flush()

    $releasingText = '{"OperationId":"releasing-session","PID":4343,"State":"Releasing"}'
    [IO.File]::WriteAllText((Join-Path $testRoot 'releasing.lock'), $releasingText)
    Assert-LiveOpsEqual $releasingText (Read-LiveOpsActiveOwner -Path (Join-Path $testRoot 'releasing.lock')) 'Releasing metadata remains visible as an active lease owner'

    $observeResult = & $helper -Mode Observe -Intent 'test concurrent observation' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'observed' } -IncludeOperationOutput
    Assert-LiveOpsEqual 'observed' $observeResult.Output[0] 'Observe operation may run while mutation lease is held'

    $emptyObserveResult = & $helper -Mode Observe -Intent 'test empty observation' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation {}
    Assert-LiveOpsEqual 0 $emptyObserveResult.Output.Count 'Literal empty operation executes with zero output'

    $observeFailureError = $null
    try {
        $null = & $helper -Mode Observe -Intent 'observe failure fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { throw 'observe fixture failure' }
    }
    catch { $observeFailureError = $_ }
    Assert-LiveOpsEqual $true ([bool]$observeFailureError) 'Observe operation failure returns correlation data'
    $observeFailureDiagnostics = $observeFailureError.Exception.Data['FailureDiagnostics']
    Assert-LiveOpsEqual $false ($null -eq $observeFailureDiagnostics) 'Observe failure stores a real diagnostics collection'
    Assert-LiveOpsEqual 0 $observeFailureDiagnostics.Count 'Observe failure reports zero diagnostics when no callback ran'

    $trailingRootResult = & $helper -Mode Observe -Intent 'trailing root fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot ($testRoot + [IO.Path]::DirectorySeparatorChar) -Operation {}
    Assert-LiveOpsEqual 0 $trailingRootResult.OutputCount 'Temporary coordination root accepts a trailing separator without changing identity'

    $externalCallerPath = Join-Path $testRoot 'external-caller.ps1'
    @'
param($Helper, $TestRoot)
& $Helper -Mode Observe -Intent 'external test-mode caller' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $TestRoot -Operation {}
'@ | Set-Content -LiteralPath $externalCallerPath -Encoding UTF8
    $externalCallerError = $null
    try { $null = & $externalCallerPath -Helper $helper -TestRoot $testRoot }
    catch { $externalCallerError = $_ }
    Assert-LiveOpsEqual $true ($externalCallerError.Exception.Message -like '*only be used by Test-MemLabsLiveOperation.ps1*') 'Temporary-root test mode rejects an external caller'

    $suppressedOutputResult = & $helper -Mode Observe -Intent 'test default output suppression' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'sensitive fixture output' }
    Assert-LiveOpsEqual 1 $suppressedOutputResult.OutputCount 'Wrapper records operation output count'
    Assert-LiveOpsEqual 0 $suppressedOutputResult.Output.Count 'Wrapper suppresses operation output unless explicitly requested'

    $streamSuppressionResult = & $helper -Mode Observe -Intent 'auxiliary stream suppression fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { $VerbosePreference = 'Continue'; $DebugPreference = 'Continue'; Write-Warning 'hidden warning'; Write-Information 'hidden information' -InformationAction Continue; Write-Verbose 'hidden verbose'; Write-Debug 'hidden debug'; Write-Host 'hidden host'; Write-Progress -Activity 'hidden progress'; 'safe output' } -IncludeOperationOutput
    Assert-LiveOpsEqual 1 $streamSuppressionResult.OutputCount 'Auxiliary operation streams do not pollute success output cardinality'
    Assert-LiveOpsEqual 'safe output' $streamSuppressionResult.Output[0] 'Auxiliary operation streams are suppressed from returned output'

    $normalizedTargetResult = & $helper -Mode Observe -Intent 'test target normalization' -Target @(' TEST-RESOURCE ', '', 'TEST-RESOURCE') -TargetType HostResource -TestCoordinationRoot $testRoot -Operation {}
    Assert-LiveOpsEqual 1 $normalizedTargetResult.Targets.Count 'Duplicate and blank target elements normalize to one target'
    $blankTargetError = $null
    try {
        $null = & $helper -Mode Observe -Intent 'blank target fixture' -Target @('', ' ') -TargetType HostResource -TestCoordinationRoot $testRoot -Operation {}
    }
    catch { $blankTargetError = $_ }
    Assert-LiveOpsEqual $true ($blankTargetError.Exception.Message -like '*non-empty target*') 'All-blank target list fails with the wrapper validation message'

    $blockedError = $null
    try {
        $null = & $helper -Mode Mutate -Intent 'must be rejected' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'should-not-run' } -Postcondition { $true } -FailureDiagnostics {} -SkipActiveProcessCheck
    }
    catch { $blockedError = $_ }
    Assert-LiveOpsEqual $true ([bool]$blockedError) 'Second mutation is rejected while lease is held'
    Assert-LiveOpsEqual $true ([string]$blockedError.Exception.Data['ActiveOwnerMetadata'] -like '*other-session*') 'Lease rejection includes readable owner metadata'
    Assert-LiveOpsEqual 'LeaseHeld' ([string]$blockedError.Exception.Data['FailureReason']) 'Lease rejection exposes a safe actionable reason'
    Assert-LiveOpsEqual $true ([string]$blockedError.Exception.Data['Remediation'] -like '*Do not delete*') 'Lease rejection explains safe remediation without automatic retries'

    $coordinationProbe = [pscustomobject]@{ Ran = $false }
    $processConflictError = & {
        function Get-CimInstance {
            [CmdletBinding()]
            param([string]$ClassName)
            if ($ClassName -ne 'Win32_Process') { throw 'Unexpected inventory class.' }
            @(
                [pscustomobject]@{ Name = 'pwsh.exe'; ProcessId = $PID; ParentProcessId = 0; CommandLine = 'pwsh -NoProfile'; CreationDate = Get-Date },
                [pscustomobject]@{ Name = 'pwsh.exe'; ProcessId = 765432; ParentProcessId = 0; CommandLine = 'pwsh -EncodedCommand sensitive-command-fixture'; CreationDate = Get-Date }
            )
        }
        try {
            $null = & $helper -Mode Mutate -Intent 'actionable process conflict fixture' -Target 'TEST-RESOURCE' -TargetType HostResource `
                -TestCoordinationRoot $testRoot -Operation { $coordinationProbe.Ran = $true } -Postcondition { $true } -FailureDiagnostics {}
        }
        catch { return $_ }
    }
    Assert-LiveOpsEqual 'ActiveProcessConflict' ([string]$processConflictError.Exception.Data['FailureReason']) 'Process conflicts survive exception correlation as a typed reason'
    Assert-LiveOpsEqual '765432' (@($processConflictError.Exception.Data['ConflictingProcessIds']) -join ',') 'Coordination failure identifies the exact blocking PID'
    Assert-LiveOpsEqual $true ([string]$processConflictError.Exception.Data['SafeMessage'] -like '*PID 765432*') 'The actionable message includes the blocking process without its command line'
    Assert-LiveOpsEqual $false $coordinationProbe.Ran 'A coordination failure never invokes the operation callback'

    $inspectionError = & {
        function Get-CimInstance {
            [CmdletBinding()]
            param([string]$ClassName)
            if ($ClassName -ne 'Win32_Process') { throw 'Unexpected inventory class.' }
            throw 'sensitive-process-inspection-fixture'
        }
        try {
            $null = & $helper -Mode Mutate -Intent 'actionable inventory failure fixture' -Target 'TEST-RESOURCE' -TargetType HostResource `
                -TestCoordinationRoot $testRoot -Operation { $coordinationProbe.Ran = $true } -Postcondition { $true } -FailureDiagnostics {}
        }
        catch { return $_ }
    }
    Assert-LiveOpsEqual 'ProcessInspectionFailed' ([string]$inspectionError.Exception.Data['FailureReason']) 'Unreadable process inventory fails closed with a distinct safe reason'
    Assert-LiveOpsEqual $false ([string]$inspectionError.Exception.Data['SafeMessage'] -like '*sensitive-process-inspection-fixture*') 'Process-inventory diagnostics do not disclose the original exception text'
    $coordinationRecords = @(Get-Content -LiteralPath $journalPath | ForEach-Object { $_ | ConvertFrom-Json })
    $conflictRecord = @($coordinationRecords | Where-Object { $_.Event -eq 'OperationFailed' -and $_.FailureReason -eq 'ActiveProcessConflict' })
    Assert-LiveOpsEqual 1 $conflictRecord.Count 'The journal retains the safe failure reason instead of only a generic exception type'
    Assert-LiveOpsEqual '765432' ($conflictRecord[0].ConflictingProcessIds -join ',') 'The journal retains the blocking PID for post-failure diagnosis'
    Assert-LiveOpsEqual $false ([IO.File]::ReadAllText($journalPath) -match 'sensitive-command-fixture|sensitive-process-inspection-fixture') 'Coordination diagnostics do not persist command lines or private exception messages'

    $controlLeaseError = $null
    try {
        $null = & $helper -Mode Mutate -CoordinationScope ControlLifecycle -Intent 'control install cannot overlap a held lease' `
            -Target 'MemLabs:CopilotControl' -TargetType HostResource -TestCoordinationRoot $testRoot `
            -Operation { $coordinationProbe.Ran = $true } -Postcondition { $true } -FailureDiagnostics {}
    }
    catch { $controlLeaseError = $_ }
    Assert-LiveOpsEqual 'LeaseHeld' ([string]$controlLeaseError.Exception.Data['FailureReason']) 'Control lifecycle still honors the authoritative host lease'
    Assert-LiveOpsEqual $false $coordinationProbe.Ran 'A held lease prevents control lifecycle changes'
    $idleLeaseError=$null
    try { $null=Invoke-IdleLauncherCoordinationFixture -Action {$coordinationProbe.Ran=$true} }
    catch { $idleLeaseError=$_ }
    Assert-LiveOpsEqual 'LeaseHeld' ([string]$idleLeaseError.Exception.Data['FailureReason']) 'Multiple idle launcher instances reach the authoritative lease instead of causing a process conflict'
    Assert-LiveOpsEqual $false $coordinationProbe.Ran 'A held mutation lease still prevents execution with multiple idle launchers open'

    $heldStream.Dispose()
    $heldStream = $null
    $idleLauncherResult=Invoke-IdleLauncherCoordinationFixture -Action {'idle-launchers-coexist'}
    Assert-LiveOpsEqual 'idle-launchers-coexist' $idleLauncherResult.Output[0] 'Idle New-Lab menus and NoExit shells may coexist with a lease-coordinated operation'
    Assert-LiveOpsEqual $true $idleLauncherResult.PostconditionPassed 'Idle-launcher coexistence does not bypass the lease-held postcondition'

    Assert-LiveOpsEqual $false (Test-NewLabInheritedDeploymentLease -VerifierPath (Join-Path $RootPath 'tools\Invoke-MemLabsDeploymentChild.ps1')) 'Ordinary native launchers cannot claim a monitored deployment lease'
    & {
        $inheritedProbe=@{Calls=0;Fail=$false}
        function Assert-MemLabsDeploymentLease {
            $inheritedProbe.Calls++
            if($inheritedProbe.Fail){throw 'contained inherited handoff verification failure'}
        }
        Assert-LiveOpsEqual $true (Test-NewLabInheritedDeploymentLease -VerifierPath $PSCommandPath) 'A monitored child reuses its verified parent lease instead of deadlocking on the native activity gate'
        Assert-LiveOpsEqual 1 $inheritedProbe.Calls 'Inherited lease reuse actually executes the owner-token/PID verifier'
        $inheritedProbe.Fail=$true;$inheritedFailure=$null
        try{$null=Test-NewLabInheritedDeploymentLease -VerifierPath $PSCommandPath}catch{$inheritedFailure=$_}
        Assert-LiveOpsEqual $true ($inheritedFailure.Exception.Message -like '*handoff verification failure*') 'Inherited verification failure cannot become a successful lease reuse'
        $inheritedProbe.Fail=$false;$inheritedProbe.Calls=0;$wrongVerifier=$null
        try{$null=Test-NewLabInheritedDeploymentLease -VerifierPath (Join-Path $RootPath 'tools\Invoke-MemLabsDeploymentChild.ps1')}catch{$wrongVerifier=$_}
        Assert-LiveOpsEqual $true ([bool]$wrongVerifier -and $inheritedProbe.Calls -eq 0) 'A same-named verifier from another file cannot authorize native activity-gate bypass'
    }
    $nativeActivityPath=Join-Path $testRoot 'native-deployments.lock'
    $nativeOne=$null;$nativeTwo=$null
    try {
        $nativeOne=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
        $nativeTwo=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
        Assert-LiveOpsEqual $true ($nativeOne.CanWrite -and $nativeTwo.CanWrite) 'Two active native deployments share the activity gate without serializing each other'
        $nativeConflict=$null;$coordinationProbe.Ran=$false
        try{$null=Invoke-IdleLauncherCoordinationFixture -Action {$coordinationProbe.Ran=$true}}catch{$nativeConflict=$_}
        Assert-LiveOpsEqual 'NativeDeploymentActive' ([string]$nativeConflict.Exception.Data['FailureReason']) 'Native activity blocks actual coordinated admission despite an unchanged idle-launcher command line'
        Assert-LiveOpsEqual $false $coordinationProbe.Ran 'An exclusive MCP lab callback cannot run during native work'
        $nativeControl=& $helper -Mode Mutate -CoordinationScope ControlLifecycle -Intent 'control start during parallel native deployments' `
            -Target 'MemLabs:CopilotControl' -TargetType HostResource -TestCoordinationRoot $testRoot `
            -Operation {'native-work-does-not-block-control-start'} -Postcondition {$true} -FailureDiagnostics {} -IncludeOperationOutput
        Assert-LiveOpsEqual 'native-work-does-not-block-control-start' $nativeControl.Output[0] 'Starting MCP control does not block or interrupt active native deployments'
        $nativeOne.Dispose();$nativeOne=$null
        $lastNativeConflict=$null
        try{$null=Invoke-IdleLauncherCoordinationFixture -Action {$coordinationProbe.Ran=$true}}catch{$lastNativeConflict=$_}
        Assert-LiveOpsEqual 'NativeDeploymentActive' ([string]$lastNativeConflict.Exception.Data['FailureReason']) 'One native deployment finishing cannot release another native deployment activity claim'
    }
    finally {
        if($nativeOne){$nativeOne.Dispose()}
        if($nativeTwo){$nativeTwo.Dispose()}
    }
    $afterNativeResult=Invoke-IdleLauncherCoordinationFixture -Action {'last-native-finished'}
    Assert-LiveOpsEqual 'last-native-finished' $afterNativeResult.Output[0] 'Exclusive MCP work resumes only after all native activity handles close'
    $transitionProbe=@{Entered=$false;Gate=$null;MutationRan=$false;SelectionHadNoLease=$false;Denied=$false}
    $nativeDeploymentLease=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
    try {
        $transitionError=$null
        try {
            $null=Invoke-NewLabNativeConfigurationMenu -NativeLease ([ref]$nativeDeploymentLease) -LeasePath $nativeActivityPath -SelectConfiguration {
                $transitionProbe.Entered=$true
                $transitionProbe.SelectionHadNoLease=$null -eq $nativeDeploymentLease
                $transitionProbe.Gate=[IO.File]::Open($nativeActivityPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::Read)
                [pscustomobject]@{DeployNow=$true;DeployConfig=$null;ConfigFileName='Locale-CM-Standalone'}
            }
            $transitionProbe.MutationRan=$true
        }
        catch {$transitionError=$_}
        Assert-LiveOpsEqual $true ($transitionProbe.Entered -and $transitionProbe.SelectionHadNoLease) 'The actual native menu releases startup activity before waiting for a selection'
        Assert-LiveOpsEqual $true ($transitionError.Exception.Message -like '*active MCP / Live Ops*') 'An idle-menu DeployNow transition rechecks the activity gate held by MCP'
        Assert-LiveOpsEqual $false $transitionProbe.MutationRan 'A denied DeployNow transition executes zero deployment mutation callbacks'
        Assert-LiveOpsEqual $true ($null -eq $nativeDeploymentLease) 'Refused deployment admission leaves no native activity handle behind'
    }
    finally {
        if($transitionProbe.Gate){$transitionProbe.Gate.Dispose()}
        if($nativeDeploymentLease){$nativeDeploymentLease.Dispose()}
    }
    $cancelLease=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
    $cancelResult=Invoke-NewLabNativeConfigurationMenu -NativeLease ([ref]$cancelLease) -LeasePath $nativeActivityPath -SelectConfiguration {
        [pscustomobject]@{DeployNow=$false;DeployConfig=$null}
    }
    Assert-LiveOpsEqual $true (-not $cancelResult.DeployNow -and $null -eq $cancelLease) 'Cancelling a menu leaves no deployment activity claim'
    $emptyMenuLease=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
    $emptySelection=@(Invoke-NewLabNativeConfigurationMenu -NativeLease ([ref]$emptyMenuLease) -LeasePath $nativeActivityPath -SelectConfiguration {})
    Assert-LiveOpsEqual $true ($emptySelection.Count -eq 0 -and $null -eq $emptyMenuLease) 'An existing no-result menu exit stays a harmless cancellation without retaining activity'
    $failedMenuLease=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
    $menuFailure=$null
    try{$null=Invoke-NewLabNativeConfigurationMenu -NativeLease ([ref]$failedMenuLease) -LeasePath $nativeActivityPath -SelectConfiguration {throw 'contained menu failure'}}
    catch{$menuFailure=$_}
    Assert-LiveOpsEqual $true ($menuFailure.Exception.Message -eq 'contained menu failure' -and $null -eq $failedMenuLease) 'Menu failure preserves its cause and cannot retain a native activity claim'
    $nativeRaceResult=Invoke-IdleLauncherCoordinationFixture -Action {
        $racingLease=$null
        try {$racingLease=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath}
        catch {$transitionProbe.Denied=$_.Exception.Message -like '*active MCP / Live Ops*'}
        finally {if($racingLease){$racingLease.Dispose()}}
        'exclusive-mcp-running'
    }
    Assert-LiveOpsEqual $true ($transitionProbe.Denied -and $nativeRaceResult.PostconditionPassed) 'Actual MCP operation ownership excludes a native deployment starting after process inspection'

    $controlResult = & {
        function Get-CimInstance {
            [CmdletBinding()]
            param([string]$ClassName)
            throw "Control startup must not inspect unrelated scripts: $ClassName"
        }
        & $helper -Mode Mutate -CoordinationScope ControlLifecycle -Intent 'control startup with unrelated scripts open' `
            -Target @('MemLabs:CopilotControl', 'Owner:S-1-5-21-1-2-3-1234') -TargetType HostResource -TestCoordinationRoot $testRoot `
            -Operation { 'control-started' } -Postcondition { $true } -FailureDiagnostics {} -IncludeOperationOutput
    }
    Assert-LiveOpsEqual 'control-started' $controlResult.Output[0] 'Control startup allows other scripts without scanning or interrupting them'
    Assert-LiveOpsEqual $true $controlResult.PostconditionPassed 'Control lifecycle completes only after a lease-held postcondition'
    foreach ($invalidScope in @(
            @{ Mode = 'Mutate'; Type = 'VM'; Target = 'MemLabs:CopilotControl' },
            @{ Mode = 'Observe'; Type = 'HostResource'; Target = 'MemLabs:CopilotControl' },
            @{ Mode = 'Destructive'; Type = 'HostResource'; Target = 'MemLabs:CopilotControl' },
            @{ Mode = 'Mutate'; Type = 'HostResource'; Target = 'SQL:EXAMPLE' },
            @{ Mode = 'Mutate'; Type = 'HostResource'; Target = @('MemLabs:CopilotControl', 'VM:EXAMPLE') }
        )) {
        $scopeError = $null
        try {
            $null = & $helper -Mode $invalidScope.Mode -CoordinationScope ControlLifecycle -Intent 'invalid control scope fixture' `
                -Target $invalidScope.Target -TargetType $invalidScope.Type -TestCoordinationRoot $testRoot `
                -Operation { throw 'must not run' } -Postcondition { $true } -FailureDiagnostics {} `
                -AcknowledgeDestructive -ExpectedLoss 'fixture' -RecoveryPath 'fixture'
        }
        catch { $scopeError = $_ }
        Assert-LiveOpsEqual $true ($scopeError.Exception.Message -like '*ControlLifecycle is restricted*') 'The control lifecycle classification cannot be applied to lab state or destructive work'
    }

    $missingPostconditionError = $null
    try {
        $null = & $helper -Mode Mutate -Intent 'missing postcondition fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'should-not-run' } -FailureDiagnostics {} -SkipActiveProcessCheck
    }
    catch { $missingPostconditionError = $_ }
    Assert-LiveOpsEqual $true ($missingPostconditionError.Exception.Message -like '*Postcondition*') 'Mutation requires a behavior-specific postcondition'

    $missingFailureDiagnosticsError = $null
    try {
        $null = & $helper -Mode Mutate -Intent 'missing failure diagnostics fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'should-not-run' } -Postcondition { $true } -SkipActiveProcessCheck
    }
    catch { $missingFailureDiagnosticsError = $_ }
    Assert-LiveOpsEqual $true ($missingFailureDiagnosticsError.Exception.Message -like '*FailureDiagnostics*') 'Mutation requires lease-held failure diagnostics'

    $unsafeBypassError = $null
    try {
        $null = & $helper -Mode Observe -Intent 'invalid bypass fixture' -Target 'NOT-A-REAL-VM' -TargetType VM -TestCoordinationRoot $testRoot -Operation {} -SkipActiveProcessCheck
    }
    catch { $unsafeBypassError = $_ }
    Assert-LiveOpsEqual $true ($unsafeBypassError.Exception.Message -like '*restricted to HostResource tests*') 'Active-process bypass cannot be used for VM targets'

    $junctionRoot = Join-Path $testRoot 'junction-root'
    $junctionTarget = Join-Path $testRoot 'junction-target'
    $null = New-Item -Path $junctionTarget -ItemType Directory -Force
    $null = New-Item -Path $junctionRoot -ItemType Junction -Target $junctionTarget -ErrorAction Stop
    $junctionBypassError = $null
    try {
        $null = & $helper -Mode Observe -Intent 'junction bypass fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $junctionRoot -Operation {} -SkipActiveProcessCheck
    }
    catch { $junctionBypassError = $_ }
    Assert-LiveOpsEqual $true ($junctionBypassError.Exception.Message -like '*restricted to HostResource tests*') 'Active-process bypass rejects junction coordination roots'

    $ancestorTarget = Join-Path $testRoot 'ancestor-target'
    $ancestorLink = Join-Path $testRoot 'ancestor-link'
    $null = New-Item -Path $ancestorTarget -ItemType Directory -Force
    $null = New-Item -Path $ancestorLink -ItemType Junction -Target $ancestorTarget -ErrorAction Stop
    $ancestorBypassError = $null
    try {
        $null = & $helper -Mode Observe -Intent 'junction ancestor fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot (Join-Path $ancestorLink 'child') -Operation {} -SkipActiveProcessCheck
    }
    catch { $ancestorBypassError = $_ }
    Assert-LiveOpsEqual $true ($ancestorBypassError.Exception.Message -like '*non-reparse-point*') 'Temporary-root test mode rejects a junction ancestor'

    $mutateResult = & $helper -Mode Mutate -Intent 'harmless mutation fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { [pscustomobject]@{ Changed = $true } } -Postcondition { param($Output) Write-Warning 'hidden postcondition warning'; return [bool]($Output.Count -eq 1 -and $Output[0].Changed) } -FailureDiagnostics {} -SkipActiveProcessCheck -IncludeOperationOutput
    Assert-LiveOpsEqual $true $mutateResult.Output[0].Changed 'Mutation executes after lease is released'
    Assert-LiveOpsEqual $true $mutateResult.PostconditionPassed 'Successful mutation records its postcondition result'

    $handoffNames = @('MEMLABS_LIVEOPS_OPERATION_ID', 'MEMLABS_LIVEOPS_LEASE_PATH', 'MEMLABS_LIVEOPS_HANDOFF_TOKEN', 'MEMLABS_LIVEOPS_OWNER_PID', 'MEMLABS_LIVEOPS_OWNER_START_UTC')
    $beforeHandoffEnvironment = @{}
    foreach ($name in $handoffNames) { $beforeHandoffEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, [EnvironmentVariableTarget]::Process) }
    $handoffResult = & $helper -Mode Mutate -Intent 'child handoff fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation {
        $metadata = Get-Content -LiteralPath $env:MEMLABS_LIVEOPS_LEASE_PATH -Raw | ConvertFrom-Json
        $sha256 = [Security.Cryptography.SHA256]::Create()
        try { $tokenHash = [Convert]::ToHexString($sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($env:MEMLABS_LIVEOPS_HANDOFF_TOKEN))) }
        finally { $sha256.Dispose() }
        [pscustomobject]@{
            OperationMatches = $metadata.OperationId -eq $env:MEMLABS_LIVEOPS_OPERATION_ID
            TokenMatches = $metadata.HandoffHash -eq $tokenHash
            OwnerMatches = [int]$env:MEMLABS_LIVEOPS_OWNER_PID -eq $PID
            StartMatches = [string]$metadata.ProcessStartUtc -and $env:MEMLABS_LIVEOPS_OWNER_START_UTC
        }
    } -Postcondition { param($Output) return [bool]($Output.Count -eq 1 -and $Output[0].OperationMatches -and $Output[0].TokenMatches -and $Output[0].OwnerMatches -and $Output[0].StartMatches) } -FailureDiagnostics {} -SkipActiveProcessCheck -IncludeOperationOutput
    Assert-LiveOpsEqual $true $handoffResult.PostconditionPassed 'Lease-held callback receives a handoff matching active owner metadata'
    $handoffEnvironmentRestored = $true
    foreach ($name in $handoffNames) {
        if ([Environment]::GetEnvironmentVariable($name, [EnvironmentVariableTarget]::Process) -ne $beforeHandoffEnvironment[$name]) { $handoffEnvironmentRestored = $false }
    }
    Assert-LiveOpsEqual $true $handoffEnvironmentRestored 'Live Ops restores child handoff environment after the callback'

    $multiOutputResult = & $helper -Mode Mutate -Intent 'two-output cardinality fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'first'; 'second' } -Postcondition { param($Output) return [bool]($Output.Count -eq 2 -and $Output[0] -eq 'first' -and $Output[1] -eq 'second') } -FailureDiagnostics {} -SkipActiveProcessCheck -IncludeOperationOutput
    Assert-LiveOpsEqual 2 $multiOutputResult.Output.Count 'Postcondition receives operation output without an extra array wrapper'

    $savedErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $nativeFailureResult = & $helper -Mode Mutate -Intent 'handled native failure fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation {
            $nativeOutput = @(& cmd.exe /d /c 'echo expected native stderr 1>&2 & exit /b 7' 2>&1)
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; OutputCount = $nativeOutput.Count }
        } -Postcondition { param($Output) return [bool]($Output.Count -eq 1 -and $Output[0].ExitCode -eq 7 -and $Output[0].OutputCount -gt 0) } -FailureDiagnostics {} -SkipActiveProcessCheck -IncludeOperationOutput
    }
    finally {
        $ErrorActionPreference = $savedErrorActionPreference
    }
    Assert-LiveOpsEqual 7 $nativeFailureResult.Output[0].ExitCode 'Operation callback handles expected native stderr and exit status under the caller preference'
    Assert-LiveOpsEqual $true $nativeFailureResult.PostconditionPassed 'Handled native failure reaches postcondition verification'

    $savedErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $nativePostconditionResult = & $helper -Mode Mutate -Intent 'handled native postcondition fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'changed' } -Postcondition {
            $nativeOutput = @(& cmd.exe /d /c 'echo expected postcondition stderr 1>&2 & exit /b 7' 2>&1)
            return [bool]($LASTEXITCODE -eq 7 -and $nativeOutput.Count -gt 0)
        } -FailureDiagnostics {} -SkipActiveProcessCheck
    }
    finally {
        $ErrorActionPreference = $savedErrorActionPreference
    }
    Assert-LiveOpsEqual $true $nativePostconditionResult.PostconditionPassed 'Postcondition callback handles expected native stderr under the caller preference'

    $savedErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $nativeDiagnosticsError = $null
        try {
            $null = & $helper -Mode Mutate -Intent 'handled native diagnostics fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { throw 'diagnostics trigger' } -Postcondition { $true } -FailureDiagnostics {
                $nativeOutput = @(& cmd.exe /d /c 'echo expected diagnostics stderr 1>&2 & exit /b 7' 2>&1)
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; OutputCount = $nativeOutput.Count }
            } -SkipActiveProcessCheck
        }
        catch { $nativeDiagnosticsError = $_ }
    }
    finally {
        $ErrorActionPreference = $savedErrorActionPreference
    }
    $nativeDiagnostics = $nativeDiagnosticsError.Exception.Data['FailureDiagnostics']
    Assert-LiveOpsEqual 7 $nativeDiagnostics[0].ExitCode 'Failure-diagnostics callback handles expected native stderr under the caller preference'

    $pipelineObservations = @(& $helper -Mode Mutate -Intent 'success pipeline ordering fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'changed' } -Postcondition { $true } -FailureDiagnostics {} -SkipActiveProcessCheck |
        ForEach-Object {
            $consumerProbe = [IO.File]::Open($leasePath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            try { [pscustomobject]@{ Result = $_; LeaseReleased = $true } }
            finally { $consumerProbe.Dispose() }
        })
    Assert-LiveOpsEqual 1 $pipelineObservations.Count 'Successful operation emits exactly one result after cleanup'
    Assert-LiveOpsEqual $true $pipelineObservations[0].LeaseReleased 'Pipeline consumer sees the authoritative lease already released'

    $disposeFailureError = $null
    $disposeFailureConsumerOutput = [Collections.Generic.List[object]]::new()
    try {
        & $helper -Mode Mutate -Intent 'lease disposal failure fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'changed' } -Postcondition { $true } -FailureDiagnostics {} -SkipActiveProcessCheck -TestLeaseDisposeFailure |
            ForEach-Object { $disposeFailureConsumerOutput.Add($_) }
    }
    catch { $disposeFailureError = $_ }
    Assert-LiveOpsEqual 'LeaseRelease' ([string]$disposeFailureError.Exception.Data['FailureStage']) 'Lease disposal failure rejects an otherwise successful operation at release'
    Assert-LiveOpsEqual $true ([bool]$disposeFailureError.Exception.Data['OperationSucceeded']) 'Lease disposal failure preserves that operation and postcondition completed'
    Assert-LiveOpsEqual 0 $disposeFailureConsumerOutput.Count 'Lease disposal failure emits no success object to pipeline consumers'
    $disposeFailureOperationId = [string]$disposeFailureError.Exception.Data['OperationId']
    $disposeFailureRecords = @(Get-Content -LiteralPath $journalPath | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object OperationId -eq $disposeFailureOperationId)
    Assert-LiveOpsEqual $false ([bool]($disposeFailureRecords | Where-Object Event -eq 'LeaseReleased' | Select-Object -First 1)) 'Lease disposal failure never produces a LeaseReleased journal event'
    Assert-LiveOpsEqual $true ($helperSource.IndexOf('$leaseStream.Dispose()') -lt $helperSource.IndexOf("Event = 'LeaseReleased'")) 'Wrapper closes the authoritative lease handle before journaling release'

    $exclusiveProbe = [IO.File]::Open($leasePath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $exclusiveProbe.Dispose()
    Assert-LiveOpsEqual $true $true 'Mutation lease handle is released after success'

    $destructiveError = $null
    try {
        $null = & $helper -Mode Destructive -Intent 'missing acknowledgment fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'should-not-run' } -Postcondition { $true } -FailureDiagnostics {} -ExpectedLoss 'fixture data' -RecoveryPath 'recreate fixture' -SkipActiveProcessCheck
    }
    catch { $destructiveError = $_ }
    Assert-LiveOpsEqual $true ($destructiveError.Exception.Message -like '*AcknowledgeDestructive*') 'Destructive mode requires explicit acknowledgment'

    $destructiveMetadataError = $null
    try {
        $null = & $helper -Mode Destructive -Intent 'missing recovery metadata fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'should-not-run' } -Postcondition { $true } -FailureDiagnostics {} -AcknowledgeDestructive -SkipActiveProcessCheck
    }
    catch { $destructiveMetadataError = $_ }
    Assert-LiveOpsEqual $true ($destructiveMetadataError.Exception.Message -like '*ExpectedLoss*RecoveryPath*') 'Destructive mode requires expected-loss and recovery metadata'

    $destructiveResult = & $helper -Mode Destructive -Intent 'harmless destructive contract fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'fixture changed' } -Postcondition { $true } -FailureDiagnostics {} -ExpectedLoss 'temporary fixture value' -RecoveryPath 'rerun fixture setup' -AcknowledgeDestructive -SkipActiveProcessCheck
    Assert-LiveOpsEqual $true $destructiveResult.PostconditionPassed 'Acknowledged destructive fixture verifies its postcondition'

    $failureDiagnostics = {
        $diagnosticProbe = $null
        try {
            $diagnosticProbe = [IO.File]::Open($leasePath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            throw 'failure diagnostics ran without the mutation lease'
        }
        catch [IO.IOException] {
            'lease-held'
        }
        finally {
            if ($diagnosticProbe) { $diagnosticProbe.Dispose() }
        }
    }
    $failureError = $null
    try {
        $null = & $helper -Mode Mutate -Intent 'planted failure fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { throw 'planted live-ops failure' } -Postcondition { $true } -FailureDiagnostics $failureDiagnostics -SkipActiveProcessCheck
    }
    catch { $failureError = $_ }
    Assert-LiveOpsEqual $true ($failureError.Exception.Message -like '*Live operation failed*OperationId=*JournalPath=*') 'Operation failure returns sanitized correlation data'
    Assert-LiveOpsEqual $true (-not $failureError.Exception.Message.Contains('planted live-ops failure')) 'Correlated failure message does not expose the original exception text'
    Assert-LiveOpsEqual $null $failureError.Exception.InnerException 'Correlated failure does not retain the original exception as InnerException'
    Assert-LiveOpsEqual $true (-not [string]::IsNullOrWhiteSpace([string]$failureError.Exception.Data['OperationId'])) 'Failed operation exposes its operation ID'
    Assert-LiveOpsEqual $journalPath ([string]$failureError.Exception.Data['JournalPath']) 'Failed operation exposes its journal path'
    Assert-LiveOpsEqual 'lease-held' (@($failureError.Exception.Data['FailureDiagnostics']) -join ',') 'Failed operation exposes lease-held diagnostic evidence to the caller'

    $postFailureProbe = [IO.File]::Open($leasePath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $postFailureProbe.Dispose()
    Assert-LiveOpsEqual $true $true 'Mutation lease handle is released after failure'

    $falsePostconditionError = $null
    try {
        $null = & $helper -Mode Mutate -Intent 'false postcondition fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'changed' } -Postcondition { $false } -FailureDiagnostics { 'postcondition failure evidence' } -SkipActiveProcessCheck
    }
    catch { $falsePostconditionError = $_ }
    Assert-LiveOpsEqual 'Postcondition' ([string]$falsePostconditionError.Exception.Data['FailureStage']) 'False postcondition fails the operation at the postcondition stage'
    $postconditionFailureProbe = [IO.File]::Open($leasePath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $postconditionFailureProbe.Dispose()
    Assert-LiveOpsEqual $true $true 'Mutation lease handle is released after postcondition failure'

    $pollutedPostconditionError = $null
    try {
        $null = & $helper -Mode Mutate -Intent 'polluted postcondition fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { 'changed' } -Postcondition { 'diagnostic'; $true } -FailureDiagnostics {} -SkipActiveProcessCheck
    }
    catch { $pollutedPostconditionError = $_ }
    Assert-LiveOpsEqual 'Postcondition' ([string]$pollutedPostconditionError.Exception.Data['FailureStage']) 'Postcondition output pollution fails closed'

    $records = @(Get-Content -LiteralPath $journalPath | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-LiveOpsEqual $true ($records.Count -gt 0) 'Journal contains operation records'
    Assert-LiveOpsEqual $true ([bool]($records | Where-Object Event -eq 'LeaseAcquired' | Select-Object -First 1)) 'Journal records lease acquisition'
    Assert-LiveOpsEqual 'ControlLifecycle' ($records | Where-Object { $_.Event -eq 'Requested' -and $_.Owner.Intent -eq 'control startup with unrelated scripts open' } | Select-Object -First 1 -ExpandProperty Owner).CoordinationScope 'Journal explicitly identifies control lifecycle coordination'
    Assert-LiveOpsEqual $true ([bool]($records | Where-Object Event -eq 'OperationCompleted' | Select-Object -First 1)) 'Journal records successful completion'
    Assert-LiveOpsEqual $true ([bool]($records | Where-Object Event -eq 'PostconditionChecked' | Select-Object -First 1)) 'Journal records postcondition verification'
    $failureDiagnosticRecord = $records | Where-Object Event -eq 'FailureDiagnosticsCompleted' | Select-Object -First 1
    Assert-LiveOpsEqual 1 $failureDiagnosticRecord.OutputCount 'Failure diagnostics execute while the mutation lease is held'
    Assert-LiveOpsEqual $true ([bool]($records | Where-Object Event -eq 'OperationFailed' | Select-Object -First 1)) 'Journal records rejected and failed operations'
    Assert-LiveOpsEqual $true ([bool]($records | Where-Object Event -eq 'LeaseReleased' | Select-Object -First 1)) 'Journal records lease release'
    Assert-LiveOpsEqual $false ([bool](Get-Content -LiteralPath $journalPath -Raw | Select-String 'planted live-ops failure' -SimpleMatch)) 'Journal does not persist exception message text'
    $destructiveRequest = $records | Where-Object { $_.Event -eq 'Requested' -and $_.Owner.Mode -eq 'Destructive' -and $_.Owner.Intent -eq 'harmless destructive contract fixture' } | Select-Object -First 1
    Assert-LiveOpsEqual 'temporary fixture value' $destructiveRequest.Owner.ExpectedLoss 'Journal records destructive expected loss'
    Assert-LiveOpsEqual 'rerun fixture setup' $destructiveRequest.Owner.RecoveryPath 'Journal records destructive recovery path'

    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\memlabs\vmbuild\New-Lab.ps1') 'A configuration-free New-Lab launcher is not evidence of an active deployment'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\memlabs\vmbuild\New-Lab.ps1 -Configuration lab.json') 'An explicit legacy New-Lab deployment remains a process conflict'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -NoExit -Command "./New-Lab.ps1"') 'A bare NoExit parent menu does not conflict with a foreground coordinator child'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -NoExit -Command "./New-Lab.ps1"') 'An unrelated persistent New-Lab menu remains available without blocking other instances'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -NoExit -Command "./New-Lab.ps1 -Configuration lab.json"') 'NoExit does not hide an explicitly configured legacy deployment'
    $nativeTokens=$null;$nativeParseErrors=$null
    $nativeAst=[Management.Automation.Language.Parser]::ParseFile($newLabPath,[ref]$nativeTokens,[ref]$nativeParseErrors)
    if($nativeParseErrors.Count){throw 'Cannot parse native parameter-binding and lifetime contracts.'}
    $nativeBinder=[scriptblock]::Create($nativeAst.ParamBlock.Extent.Text+"`n[pscustomobject]@{Bound=`$true}")
    $bindingCases=0;$missedBindings=[Collections.Generic.List[string]]::new()
    foreach($parameter in @('Configuration','Phase','StartPhase','StopPhase','SkipPhase','DownloadFilesOnly','Restore','Migrate')){
        for($length=1;$length -le $parameter.Length;$length++){
            $short=$parameter.Substring(0,$length)
            $value=if($parameter -eq 'Configuration'){'Locale-CM-Standalone'}elseif($parameter -like '*Phase'){6}else{$true}
            $bound=@{};$bound[$short]=$value
            try{$null=& $nativeBinder @bound}catch [Management.Automation.ParameterBindingException]{continue}
            $argument=if($value -is [bool]){"-$short"}else{"-$short $value"}
            foreach($commandLine in @(
                "pwsh -File C:\memlabs\vmbuild\New-Lab.ps1 $argument",
                "pwsh -NoExit -Command `"& '.\New-Lab.ps1' $argument`"",
                "pwsh -Command `"Write-Output 'New-Lab.ps1'; & .\New-Lab.ps1 $argument`""
            )){
                $bindingCases++
                if(-not(Test-LiveOpsConflictingCommandLine -CommandLine $commandLine)){$missedBindings.Add($commandLine)}
            }
        }
    }
    Assert-LiveOpsEqual $true ($bindingCases -gt 100 -and $missedBindings.Count -eq 0) "All $bindingCases actually accepted named-prefix, NoExit and preceding-payload deployment forms remain conservative conflicts"
    foreach($legacyLine in @(
        'pwsh -File C:\memlabs\vmbuild\New-Lab.ps1 Locale-CM-Standalone',
        'pwsh -File C:\memlabs\vmbuild\New-Lab.ps1 -Con Locale-CM-Standalone',
        'pwsh -Command "Write-Output ''New-Lab.ps1''; & .\New-Lab.ps1 -Configuration Locale-CM-Standalone"'
    )){
        $legacyAdmissionError=$null;$coordinationProbe.Ran=$false
        try{$null=Invoke-IdleLauncherCoordinationFixture -LegacyCommandLine $legacyLine -Action {$coordinationProbe.Ran=$true}}
        catch{$legacyAdmissionError=$_}
        Assert-LiveOpsEqual 'ActiveProcessConflict' ([string]$legacyAdmissionError.Exception.Data['FailureReason']) 'Actual process admission rejects an extensionless positional, abbreviated or later legacy invocation'
        Assert-LiveOpsEqual $false $coordinationProbe.Ran 'No mutation callback executes for a configured legacy invocation'
    }
    $nativeLifetime=@($nativeAst.FindAll({param($n)
        $n -is [Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally -and
        $n.Finally.Extent.Text.Contains('if ($nativeDeploymentLease) { $nativeDeploymentLease.Dispose() }')
    },$true))
    Assert-LiveOpsEqual 1 $nativeLifetime.Count 'One native activity lifetime encloses startup, menus, phases and cleanup'
    if($nativeLifetime.Count -eq 1){
        Assert-LiveOpsEqual $true ($nativeLifetime[0].Body.Extent.Text.Contains('Initialize-NewLabHyperVPrerequisite') -and
            $nativeLifetime[0].Body.Extent.Text.Contains('Remove-VirtualMachine -VmName') -and
            $nativeLifetime[0].Body.Extent.Text.Contains('Invoke-HostMemoryReclaim')) 'Native activity remains owned through startup preparation and final deployment cleanup'
        $releaseNative=[scriptblock]::Create($nativeLifetime[0].Finally.Extent.Text.TrimStart('{').TrimEnd('}'))
        $nativeDeploymentLease=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
        try {throw 'native contained fixture failure'}
        catch {}
        finally {& $releaseNative}
        $afterNativeFailure=Invoke-IdleLauncherCoordinationFixture -Action {'native-finally-released'}
        Assert-LiveOpsEqual 'native-finally-released' $afterNativeFailure.Output[0] 'The actual native finally releases admission after a contained deployment failure'
    }
    $ancestorConflicts = @(& {
            param($FunctionDefinition)
            function Get-CimInstance {
                @(
                    [pscustomobject]@{ Name = 'pwsh.exe'; ProcessId = $PID; ParentProcessId = 7002; CommandLine = 'pwsh -NoProfile' }
                    [pscustomobject]@{ Name = 'pwsh.exe'; ProcessId = 7002; ParentProcessId = 7001; CommandLine = 'pwsh -NoProfile' }
                    [pscustomobject]@{ Name = 'pwsh.exe'; ProcessId = 7001; ParentProcessId = 0; CommandLine = 'pwsh -NoExit -Command "./New-Lab.ps1"' }
                    [pscustomobject]@{ Name = 'pwsh.exe'; ProcessId = 8000; ParentProcessId = 0; CommandLine = 'pwsh -NoExit -Command "./New-Lab.ps1"' }
                    [pscustomobject]@{ Name = 'pwsh.exe'; ProcessId = 9000; ParentProcessId = 0; CommandLine = 'pwsh -File C:\memlabs\vmbuild\New-Lab.ps1 -Configuration lab.json' }
                )
            }
            . $FunctionDefinition
            Get-LiveOpsConflictingProcesses
        } $conflictingProcessesFunction)
    Assert-LiveOpsEqual 1 $ancestorConflicts.Count 'Ancestor-chain process scan ignores idle launchers and returns only explicit legacy work'
    Assert-LiveOpsEqual 9000 $ancestorConflicts[0].ProcessId 'Ancestor-chain process scan retains a positively configured unrelated deployment'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\memlabs\vmbuild\tools\Invoke-MemLabsDeploymentChild.ps1 -Configuration x.json') 'Active-process matcher detects an uncoordinated deployment child'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -Command "Start-Phase -Phase 3"') 'Active-process matcher detects direct Start-Phase command'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -Command "Start-Phase; Write-Host done"') 'Active-process matcher detects semicolon-delimited Start-Phase command'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -EncodedCommand ZgBpAHgAdAB1AHIAZQA=') 'Active-process matcher conservatively detects encoded PowerShell commands'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\memlabs\vmbuild\tools\Invoke-MemLabsLiveOperation.ps1 -Mode Observe') 'Observe wrappers remain concurrent with lease-coordinated mutations'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\memlabs\vmbuild\tools\Invoke-MemLabsLiveOperation.ps1 -Mode Mutate') 'Mutation wrappers defer to the authoritative file lease'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\memlabs\vmbuild\tools\Invoke-MemLabsLiveOperation.ps1 -Mode Observe -Intent "Inspect New-Lab.ps1"') 'Wrapper intent text cannot become a legacy process conflict'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\memlabs\vmbuild\tools\Invoke-MemLabsLiveOperation.ps1 -Mode Mutate -Intent "Run Start-Phase"') 'Wrapper mutation arguments defer to lease coordination'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -EncodedCommand ZgBpAHgAdAB1AHIAZQA= Invoke-MemLabsLiveOperation.ps1') 'Encoded wrapper command lines remain conservatively blocked'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'powershell.exe /EncodedCommand ZgBpAHgAdAB1AHIAZQA=') 'Slash-prefixed encoded commands remain conservatively blocked'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -EncodedCom ZgBpAHgAdAB1AHIAZQA=') 'EncodedCommand mid-prefix abbreviation remains conservatively blocked'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'powershell.exe "-EncodedCom" ZgBpAHgAdAB1AHIAZQA=') 'Quoted EncodedCommand mid-prefix remains conservatively blocked'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -Command "& C:\memlabs\vmbuild\New-Lab.ps1 -Configuration lab.json; Write-Output Invoke-MemLabsLiveOperation.ps1"') 'Wrapper text cannot hide an explicit unwrapped deployment'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -Command "New-Lab.ps1 -Configuration lab.json # -File C:\memlabs\vmbuild\tools\Invoke-MemLabsLiveOperation.ps1 "') 'Wrapper-like File text inside a Command payload cannot hide explicit legacy work'
    Assert-LiveOpsEqual $true (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh "-Command" "New-Lab.ps1 -Configuration lab.json # -File C:\memlabs\vmbuild\tools\Invoke-MemLabsLiveOperation.ps1 "') 'Quoted Command mode cannot hide an explicit unwrapped deployment'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh "-File" "C:\memlabs\vmbuild\tools\Invoke-MemLabsLiveOperation.ps1" -Mode Observe -Intent "Inspect New-Lab.ps1"') 'Quoted File mode still identifies the real wrapper entry point'
    Assert-LiveOpsEqual $false (Test-LiveOpsConflictingCommandLine -CommandLine 'pwsh -File C:\temp\Start-Phase-benign-fixture.ps1') 'Active-process matcher ignores longer benign command names'

    $journalFailureDiagnostics = {
        Remove-Item -LiteralPath $journalPath -Force
        $null = New-Item -Path $journalPath -ItemType Directory -Force
        'journal failure evidence'
    }
    $journalFailureError = $null
    try {
        $null = & $helper -Mode Mutate -Intent 'journal failure fixture' -Target 'TEST-RESOURCE' -TargetType HostResource -TestCoordinationRoot $testRoot -Operation { throw 'journal-break trigger' } -Postcondition { $true } -FailureDiagnostics $journalFailureDiagnostics -SkipActiveProcessCheck
    }
    catch { $journalFailureError = $_ }
    Assert-LiveOpsEqual $true (-not [string]::IsNullOrWhiteSpace([string]$journalFailureError.Exception.Data['OperationId'])) 'Failure journal errors do not mask the operation ID'
    Assert-LiveOpsEqual $journalPath ([string]$journalFailureError.Exception.Data['JournalPath']) 'Failure journal errors do not mask the journal path'
    Assert-LiveOpsEqual 'journal failure evidence' (@($journalFailureError.Exception.Data['FailureDiagnostics']) -join ',') 'Failure journal errors do not mask diagnostic evidence'
    Assert-LiveOpsEqual $true (-not [string]::IsNullOrWhiteSpace([string]$journalFailureError.Exception.Data['FailureJournalErrorType'])) 'Failure journal error type is attached to correlation data'
    Assert-LiveOpsEqual $true (-not [string]::IsNullOrWhiteSpace([string]$journalFailureError.Exception.Data['LeaseReleaseJournalErrorType'])) 'Lease-release journal errors attach without masking the original operation failure'
    $afterCoordinatorFailure=Enter-NewLabNativeActivity -LeasePath $nativeActivityPath
    Assert-LiveOpsEqual $true $afterCoordinatorFailure.CanWrite 'Coordinator failure and journal failure release the exclusive native activity gate'
    $afterCoordinatorFailure.Dispose()
}
finally {
    if ($heldStream) { $heldStream.Dispose() }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:Failures -ne 0) { throw "$script:Failures Live Ops test(s) failed" }
Write-Host 'ALL MEMLABS LIVE OPS TESTS PASSED' -ForegroundColor Green