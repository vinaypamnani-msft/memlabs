#requires -Version 5.1
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$installPath = Join-Path $RootPath 'DSC\phases\InstallAndUpdateSCCM.ps1'

$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($installPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { throw "$installPath has parse errors: $($errors -join '; ')" }
$helperTokens = $null
$helperErrors = $null
$helperAst = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $RootPath 'DSC\phases\ScriptFunctions.ps1'), [ref]$helperTokens, [ref]$helperErrors)
if ($helperErrors.Count) { throw "ScriptFunctions.ps1 has parse errors: $($helperErrors -join '; ')" }
foreach ($name in @('New-SqlAoNodeConnectionString', 'Invoke-SqlAoCommand',
        'Get-MemLabsExceptionSummary', 'Get-SqlAoCanaryErrorEvidence', 'Test-SqlAoCanaryTransientFailure',
        'Write-MemLabsExceptionDetails')) {
    $helper = @($helperAst.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true))
    if ($helper.Count -ne 1) { throw "Expected one $name definition." }
    . ([scriptblock]::Create($helper[0].Extent.Text))
}
$definition = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Invoke-SqlAoSetupCanaryAttempt'
        }, $true))
if ($definition.Count -ne 1) { throw "Expected one Invoke-SqlAoSetupCanaryAttempt definition; found $($definition.Count)." }
. ([scriptblock]::Create($definition[0].Extent.Text))
$wrapper = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Invoke-SqlAoSetupCanary'
        }, $true))
if ($wrapper.Count -ne 1) { throw 'Expected one Invoke-SqlAoSetupCanary definition.' }
. ([scriptblock]::Create($wrapper[0].Extent.Text))

$script:StatusMessages = [System.Collections.Generic.List[string]]::new()
$script:DetailMessages = [System.Collections.Generic.List[string]]::new()
function Write-DscStatus {
    param([string]$Message, [switch]$Failure, [switch]$Warning)
    [void]$script:StatusMessages.Add("$(if ($Failure) { 'FAIL' } else { 'INFO' }):$Message")
}
function Write-StatusLogEntry {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject, $Component, $Type)
    process { $script:DetailMessages.Add("$Component|$Type|$InputObject") }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Get-TestServer {
    param([string]$ConnectionString)
    if ($ConnectionString -match '(?i)(?:^|;)Server=([^,;]+)') { return $Matches[1] }
    return 'LISTENER'
}

function Get-TestPort {
    param([string]$ConnectionString)
    if ($ConnectionString -match '(?i)(?:^|;)Server=[^,;]+,([^;]+)') { return $Matches[1] }
    return '1433'
}

$script:NativeProviderError = $null
$missingDriver = [Data.Odbc.OdbcConnection]::new("Driver={MemLabs-NotInstalled-$([guid]::NewGuid().ToString('N'))};")
try { $missingDriver.Open() }
catch [Data.Odbc.OdbcException] { $script:NativeProviderError = $_.Exception }
finally { $missingDriver.Dispose() }
Assert-True ($script:NativeProviderError -and $script:NativeProviderError.Errors.Count -gt 0) `
    'The local nonexistent-driver fixture did not produce native ODBC diagnostic records.'

function New-TestOdbcException {
    param([Parameter(Mandatory)][int[]]$Numbers)

    $flags = [Reflection.BindingFlags]'Instance,NonPublic'
    $collection = [Activator]::CreateInstance([Data.Odbc.OdbcErrorCollection], $true)
    $errorConstructor = [Data.Odbc.OdbcError].GetConstructor(
        $flags, $null, [type[]]@([string], [string], [string], [int]), $null)
    foreach ($number in $Numbers) {
        $nativeRecord = $errorConstructor.Invoke([object[]]@(
                'MemLabs test', "Synthetic SQL native error $number.", '40001', $number))
        [void][Data.Odbc.OdbcErrorCollection].GetMethod('Add', $flags).Invoke($collection, @($nativeRecord))
    }
    $exceptionConstructor = [Data.Odbc.OdbcException].GetConstructor(
        $flags, $null, [type[]]@([string], [Data.Odbc.OdbcErrorCollection]), $null)
    return $exceptionConstructor.Invoke(@('Synthetic native SQL failure.', $collection))
}

foreach ($numbers in @(@(1205), @(1222, 3621), @(1205, 823), @(10054), @(18456))) {
    $errorRecord = [Management.Automation.ErrorRecord]::new(
        (New-TestOdbcException -Numbers $numbers), 'NativeFixture', 'InvalidOperation', $null)
    $evidence = Get-SqlAoCanaryErrorEvidence -ErrorRecord $errorRecord
    $expectedRetry = $numbers[0] -in @(1205, 1222) -and $numbers -notcontains 823
    Assert-True ((Test-SqlAoCanaryTransientFailure -Evidence $evidence) -eq $expectedRetry) `
        "Unsafe native-error retry classification for $($numbers -join ',')."
    if ($expectedRetry) {
        $evidence.Exceptions[0].NativeErrorsTruncated = $true
        Assert-True (-not (Test-SqlAoCanaryTransientFailure -Evidence $evidence)) `
            'Truncated native records were accepted as a complete retryable error chain.'
        $evidence.Exceptions[0].NativeErrorsTruncated = $false
        $evidence.Exceptions[0].NativeErrors[0] | Add-Member NoteProperty Class 20
        Assert-True (-not (Test-SqlAoCanaryTransientFailure -Evidence $evidence)) `
            'A fatal provider severity was overridden by a retryable native error number.'
    }
    $evidence.ExceptionChainTruncated = $true
    Assert-True (-not (Test-SqlAoCanaryTransientFailure -Evidence $evidence)) `
        'Truncated evidence was accepted as proof of a transient failure.'
}

function Invoke-RecoveryScenario {
    param(
        [Parameter(Mandatory)][string]$FailureStage,
        [string]$ListenerConnectionString = 'Driver={SQL Server};Server=LISTENER,1500;Database=master'
    )

    $script:StatusMessages.Clear()
    $script:DetailMessages.Clear()
    $diagnosticPath = Join-Path ([IO.Path]::GetTempPath()) "memlabs-canary-$([guid]::NewGuid().ToString('N')).json"
    if ($FailureStage -in @('EvidenceWriteFailure', 'TransientEvidenceFailure')) {
        $diagnosticPath = Join-Path ([IO.Path]::GetTempPath()) "memlabs-absent-$([guid]::NewGuid().ToString('N'))\failure.json"
    }
    else { '{"RunId":"stale"}' | Set-Content -LiteralPath $diagnosticPath -Encoding UTF8 }
    $runId = [guid]::NewGuid().ToString()
    $script:Scenario = [ordered]@{
        FailureStage             = $FailureStage
        Primary                  = 'NODE1'
        ListenerFailuresRemaining = if ($FailureStage -eq 'ListenerStabilization') { 2 } elseif ($FailureStage -eq 'FailbackStabilization') { 2 } else { 0 }
        ReplicaFailuresRemaining = if ($FailureStage -eq 'ReplicaHealth') { 2 } else { 0 }
        PostDdlFailuresRemaining = if ($FailureStage -eq 'PostFailoverDdl') { 1 } else { 0 }
        FailbackFailuresRemaining = if ($FailureStage -eq 'FailbackCommand') { 1 } else { 0 }
        FailoverCommands         = [System.Collections.Generic.List[string]]::new()
        DropAttempts             = [System.Collections.Generic.List[string]]::new()
        TuningCommands           = [System.Collections.Generic.List[string]]::new()
        NodePorts                = [System.Collections.Generic.List[string]]::new()
        NodeConnections          = [System.Collections.Generic.List[string]]::new()
        MergeCommands            = [System.Collections.Generic.List[string]]::new()
        BeforeTables             = [System.Collections.Generic.List[string]]::new()
        Trace                    = [System.Collections.Generic.List[string]]::new()
        NativeFailuresRemaining  = if ($FailureStage -eq 'TransientTwice') { 2 } else { 1 }
        NativeNumbers            = if ($FailureStage -eq 'TransientLockTimeout') { @(1222) } else { @(1205) }
        ProbeFaults              = 0
        DiagnosticPath           = $diagnosticPath
        InitialDiagnostic        = $null
    }

    $commandHook = {
        param($ConnectionString, $CommandText, $TimeoutSeconds, $Scalar)

        $server = Get-TestServer -ConnectionString $ConnectionString
        if ($server -in @('NODE1', 'NODE2')) {
            [void]$script:Scenario.NodePorts.Add((Get-TestPort -ConnectionString $ConnectionString))
            $script:Scenario.NodeConnections.Add($ConnectionString)
        }
        if ($CommandText -match 'ComputerNamePhysicalNetBIOS') {
            if ($script:Scenario.Primary -eq 'NODE2' -and $script:Scenario.ListenerFailuresRemaining -gt 0) {
                $script:Scenario.ListenerFailuresRemaining--
                return 'WRONGNODE'
            }
            return $script:Scenario.Primary
        }
        if ($CommandText -match 'SESSION_TIMEOUT = 30' -and $CommandText -match 'HEALTH_CHECK_TIMEOUT = 60000') {
            [void]$script:Scenario.TuningCommands.Add($CommandText)
            if ($script:Scenario.FailureStage -eq 'TransientOwnershipChange' -and
                $script:Scenario.TuningCommands.Count -eq 2) { $script:Scenario.Primary = 'NODE2' }
            return
        }
        if ($CommandText -match 'dm_hadr_database_replica_cluster_states') {
            $script:Scenario.Trace.Add("Ready:$server")
            if ($script:Scenario.FailureStage -in @('FatalReadiness', 'InvalidReadiness') -and
                $script:Scenario.ProbeFaults -eq 0) {
                $script:Scenario.ProbeFaults++
                $number = if ($script:Scenario.FailureStage -eq 'FatalReadiness') { 823 } else { 207 }
                throw (New-TestOdbcException -Numbers @($number))
            }
            if ($script:Scenario.BeforeTables.Count -gt 0 -and
                $script:Scenario.FailureStage -in @('PreFailoverNotReady', 'OtherDatabaseNotReady', 'AsyncCommit', 'TransientUnhealthy')) {
                if ($server -eq 'NODE2') {
                    if ($script:Scenario.FailureStage -eq 'AsyncCommit') { return 'ASYNCHRONOUS_COMMIT|1|1' }
                    if ($script:Scenario.FailureStage -eq 'PreFailoverNotReady') { return 'SYNCHRONOUS_COMMIT|1|0' }
                    return 'SYNCHRONOUS_COMMIT|2|1'
                }
            }
            if ($script:Scenario.FailureStage -eq 'PreFailbackNotReady' -and
                $script:Scenario.Primary -eq 'NODE2' -and $server -eq 'NODE1' -and
                $script:Scenario.MergeCommands.Count -gt 0) { return 'SYNCHRONOUS_COMMIT|1|0' }
            if ($script:Scenario.FailureStage -eq 'PostFailoverNotReady' -and
                $script:Scenario.Primary -eq 'NODE2' -and $server -eq 'NODE1') { return 'SYNCHRONOUS_COMMIT|2|1' }
            return 'SYNCHRONOUS_COMMIT|1|1'
        }
        if ($CommandText -match 'dm_hadr_availability_replica_states') {
            $role = if ($server -ieq $script:Scenario.Primary) { 'PRIMARY' } else { 'SECONDARY' }
            if ($script:Scenario.Primary -eq 'NODE2' -and $server -ieq 'NODE2' -and
                $script:Scenario.ReplicaFailuresRemaining -gt 0) {
                $script:Scenario.ReplicaFailuresRemaining--
                return "$role|DISCONNECTED|NOT_HEALTHY|NOT SYNCHRONIZING|NOT_HEALTHY"
            }
            return "$role|CONNECTED|HEALTHY|SYNCHRONIZED|HEALTHY"
        }
        if ($CommandText -match 'ALTER AVAILABILITY GROUP.+FAILOVER') {
            [void]$script:Scenario.FailoverCommands.Add($server)
            $script:Scenario.Trace.Add("Failover:$server")
            if ($server -ieq 'NODE2' -and
                $script:Scenario.FailureStage -in @('WrappedFailover', 'WrappedFailoverAndCleanup', 'EvidenceWriteFailure')) {
                $script:Scenario.Primary = $server
                throw [InvalidOperationException]::new('The connection has been disabled.', $script:NativeProviderError)
            }
            if ($server -ieq 'NODE1' -and (Test-Path -LiteralPath $script:Scenario.DiagnosticPath)) {
                $script:Scenario.InitialDiagnostic = Get-Content -LiteralPath $script:Scenario.DiagnosticPath -Raw |
                    ConvertFrom-Json
            }
            if ($server -eq 'NODE2' -and $script:Scenario.FailureStage -in @('TransientFailover', 'TransientRecoveryFailure') -and
                $script:Scenario.NativeFailuresRemaining -gt 0) {
                $script:Scenario.NativeFailuresRemaining--
                if ($script:Scenario.FailureStage -eq 'TransientRecoveryFailure') { $script:Scenario.Primary = 'NODE2' }
                throw (New-TestOdbcException -Numbers @(1205))
            }
            if ($server -eq 'NODE1' -and $script:Scenario.FailureStage -eq 'TransientRecoveryFailure') {
                throw 'Synthetic recovery failure.'
            }
            if ($server -ieq 'NODE1' -and $script:Scenario.FailbackFailuresRemaining -gt 0) {
                $script:Scenario.FailbackFailuresRemaining--
                throw 'Synthetic failback command failure.'
            }
            $script:Scenario.Primary = $server
            return
        }
        if ($CommandText -match 'CREATE TABLE dbo\.\[(MemLabsAgCanaryBefore_[^\]]+)\]') {
            $script:Scenario.BeforeTables.Add($Matches[1])
            $script:Scenario.Trace.Add('BeforeDDL')
            if ($script:Scenario.FailureStage -like 'Transient*' -and
                $script:Scenario.FailureStage -notin @('TransientFailover', 'TransientRecoveryFailure') -and
                $script:Scenario.NativeFailuresRemaining -gt 0) {
                $script:Scenario.NativeFailuresRemaining--
                throw (New-TestOdbcException -Numbers $script:Scenario.NativeNumbers)
            }
        }
        if ($CommandText -match 'CREATE TABLE dbo\.\[MemLabsAgCanaryAfter_' -and
            $script:Scenario.PostDdlFailuresRemaining -gt 0) {
            $script:Scenario.PostDdlFailuresRemaining--
            throw 'Synthetic post-failover DDL failure.'
        }
        if ($CommandText -match 'MERGE dbo\.\[MemLabsAgCanaryBefore_') {
            [void]$script:Scenario.MergeCommands.Add($CommandText)
            $script:Scenario.Trace.Add('AfterDDL')
        }
        if ($CommandText -match 'DROP TABLE dbo\.\[(MemLabsAgCanary(?:Before|After)_[^\]]+)\]') {
            [void]$script:Scenario.DropAttempts.Add($Matches[1])
            if ($script:Scenario.FailureStage -in @('Cleanup', 'WrappedFailoverAndCleanup', 'TransientCleanupFailure')) {
                throw "Synthetic cleanup failure for $($Matches[1])."
            }
        }
    }

    try {
    $result = Invoke-SqlAoSetupCanary `
        -ListenerConnectionString $ListenerConnectionString `
        -ListenerName 'LISTENER' `
        -Node1 'NODE1' `
        -Node2 'NODE2' `
        -Node1Port '1433' `
        -Node2Port '1433' `
        -AvailabilityGroupName 'Test AG' `
        -DiagnosticPath $diagnosticPath -RunId $runId `
        -TestHooks @{
            Command              = $commandHook
            PollAttempts         = 2
            PollSeconds          = 0
            StabilizationSeconds = 60
            RetryDelaySeconds    = 0
        }

    return [pscustomobject]@{
        Result   = [bool]$result
        State    = $script:Scenario
        Messages = @($script:StatusMessages)
        Details = @($script:DetailMessages)
        RunId = $runId
        Evidence = if (Test-Path -LiteralPath $diagnosticPath) {
            Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
        } else { $null }
    }
    }
    finally {
        if (Test-Path -LiteralPath $diagnosticPath) { Remove-Item -LiteralPath $diagnosticPath -Force }
        foreach ($temporaryFile in @(Get-ChildItem -LiteralPath (Split-Path $diagnosticPath -Parent) `
                    -Filter "$([IO.Path]::GetFileName($diagnosticPath)).*.tmp" -File -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $temporaryFile.FullName -Force
        }
    }
}

foreach ($stage in @(
        'ListenerStabilization',
        'ReplicaHealth',
        'PostFailoverDdl',
        'FailbackCommand',
        'FailbackStabilization'
    )) {
    $scenario = Invoke-RecoveryScenario -FailureStage $stage
    Assert-True (-not $scenario.Result) "$stage failure was reported as success."
    Assert-True ($scenario.State.Primary -eq 'NODE1') "$stage failure left $($scenario.State.Primary) primary instead of restoring NODE1."
    Assert-True ($scenario.State.FailoverCommands.Count -ge 2) "$stage failure did not attempt a recovery failback."
    Assert-True ($scenario.State.DropAttempts.Count -eq 2) "$stage failure did not attempt both table cleanups."
    Assert-True (@($scenario.Messages | Where-Object { $_ -match 'recovery:.+restored original primary' }).Count -eq 1) `
        "$stage failure did not report successful original-primary recovery."
    if ($stage -eq 'ReplicaHealth') {
        Assert-True (@($scenario.Messages | Where-Object {
                    $_ -match 'replica \[NODE2\] did not reach PRIMARY/CONNECTED/HEALTHY/SYNCHRONIZED' -and
                    $_ -match 'Last state: PRIMARY\|DISCONNECTED\|NOT_HEALTHY'
                }).Count -eq 1) 'Replica-health failure did not preserve the exact node and final DMV state.'
    }
}

Assert-True ($definition[0].Extent.Text -match
    '(?s)\$initialDeadline\s*=\s*New-CanaryStageDeadline.+?Wait-CanaryTransitionReady.+?-DeadlineUtc \$initialDeadline') `
    'Initial replica checks do not share one bounded stabilization window.'
Assert-True ($definition[0].Extent.Text -match
    '(?s)\$failoverDeadline\s*=\s*New-CanaryStageDeadline.+?Wait-CanaryListenerOwner.+?\$failoverDeadline.+?Wait-CanaryTransitionReady.+?\$failoverDeadline') `
    'Post-failover listener and replica checks do not share one bounded stabilization window.'
Assert-True ($definition[0].Extent.Text -match 'listener \[\$ListenerName\] owner attempt') `
    'Listener stabilization does not emit progress heartbeats.'

$cleanupScenario = Invoke-RecoveryScenario -FailureStage 'Cleanup'
Assert-True (-not $cleanupScenario.Result) 'Cleanup failures were reported as success.'
Assert-True ($cleanupScenario.State.Primary -eq 'NODE1') 'Cleanup failure changed the final primary.'
Assert-True ($cleanupScenario.State.DropAttempts.Count -eq 2) 'The first cleanup failure prevented the second cleanup attempt.'
Assert-True (@($cleanupScenario.Messages | Where-Object { $_ -match 'cleanup failed for' }).Count -eq 2) `
    'Cleanup failures were not reported independently for both tables.'

$successScenario = Invoke-RecoveryScenario -FailureStage 'None'
Assert-True $successScenario.Result 'The healthy SQLAO rehearsal did not succeed.'
Assert-True ($successScenario.State.Primary -eq 'NODE1') 'The healthy SQLAO rehearsal did not return to the original primary.'
Assert-True ($successScenario.State.DropAttempts.Count -eq 2) 'The healthy SQLAO rehearsal did not remove both canary tables.'
Assert-True ($null -eq $successScenario.Evidence) 'A healthy attempt retained stale failure evidence.'
Assert-True ($successScenario.State.TuningCommands.Count -eq 1) 'The healthy SQLAO rehearsal did not apply slow-host timeout tuning.'
Assert-True ($successScenario.State.NodePorts.Count -gt 0) 'The healthy SQLAO rehearsal did not connect directly to either physical node.'
Assert-True (@($successScenario.State.NodePorts | Where-Object { $_ -ne '1433' }).Count -eq 0) `
    "Physical SQLAO node commands did not consistently use node port 1433: $($successScenario.State.NodePorts -join ', ')."
Assert-True ($successScenario.State.MergeCommands.Count -eq 1) `
    'The healthy SQLAO rehearsal did not exercise synchronized MERGE DML after failover.'
Assert-True ($successScenario.State.MergeCommands[0] -match 'TOP \(8192\)') `
    'The SQLAO MERGE rehearsal no longer uses a substantial source row set.'
Assert-True ($successScenario.State.MergeCommands[0] -match 'DBCC CHECKTABLE') `
    'The SQLAO MERGE rehearsal no longer verifies the target table afterward.'
$trace = @($successScenario.State.Trace)
foreach ($transition in @(
        @{ Write = 'BeforeDDL'; Failover = 'Failover:NODE2' },
        @{ Write = 'AfterDDL'; Failover = 'Failover:NODE1' }
    )) {
    $writeIndex = [Array]::IndexOf($trace, $transition.Write)
    $failoverIndex = [Array]::IndexOf($trace, $transition.Failover)
    $between = @($trace[($writeIndex + 1)..($failoverIndex - 1)])
    Assert-True ($between -contains 'Ready:NODE1' -and $between -contains 'Ready:NODE2') `
        "Both physical replicas were not rechecked after $($transition.Write) and before $($transition.Failover)."
}

foreach ($stage in @('PreFailoverNotReady', 'OtherDatabaseNotReady', 'AsyncCommit')) {
    $scenario = Invoke-RecoveryScenario -FailureStage $stage
    Assert-True (-not $scenario.Result -and $scenario.State.FailoverCommands.Count -eq 0) `
        "$stage was allowed to issue a failover after TESTDB writes."
}
foreach ($stage in @('FatalReadiness', 'InvalidReadiness')) {
    $scenario = Invoke-RecoveryScenario -FailureStage $stage
    Assert-True (-not $scenario.Result -and $scenario.State.ProbeFaults -eq 1 -and
        $scenario.State.BeforeTables.Count -eq 0 -and $scenario.State.TuningCommands.Count -eq 1 -and
        @($scenario.Evidence.Failure.Exceptions.NativeErrors).Count -gt 0) `
        "$stage was swallowed by readiness polling and converted into a healthy canary."
}
$scenario = Invoke-RecoveryScenario -FailureStage PreFailbackNotReady
Assert-True (-not $scenario.Result -and $scenario.State.Primary -eq 'NODE2' -and
    $scenario.State.FailoverCommands.Count -eq 1) `
    'An unready original primary was forcibly failed back to during normal operation or recovery.'
$scenario = Invoke-RecoveryScenario -FailureStage PostFailoverNotReady
Assert-True (-not $scenario.Result -and $scenario.State.MergeCommands.Count -eq 0 -and
    $scenario.State.FailoverCommands.Count -eq 1) `
    'Post-failover database recovery was treated as complete based only on TESTDB.'

foreach ($stage in @('TransientPreDdl', 'TransientLockTimeout', 'TransientFailover')) {
    $scenario = Invoke-RecoveryScenario -FailureStage $stage
    Assert-True ($scenario.Result -and $scenario.State.TuningCommands.Count -eq 2 -and
        $scenario.State.Primary -eq 'NODE1' -and $scenario.State.DropAttempts.Count -eq 4 -and
        @($scenario.State.BeforeTables | Select-Object -Unique).Count -eq 2) `
        "$stage did not rerun one complete, clean canary with new table identities."
    Assert-True ($scenario.Evidence.Outcome -eq 'PassedAfterRetry' -and $scenario.Evidence.Attempts.Count -eq 2 -and
        $scenario.Evidence.Attempts[0].Status -eq 'Failed' -and $scenario.Evidence.Attempts[1].Status -eq 'Passed' -and
        $scenario.Evidence.Failure.Summary -eq $scenario.Evidence.Attempts[0].Failure.Summary -and
        @($scenario.Messages | Where-Object { $_ -like 'FAIL:*' }).Count -eq 0) `
        "$stage lost the original failure/second outcome or published a terminal failure before its guarded retry."
}
foreach ($stage in @('TransientCleanupFailure', 'TransientRecoveryFailure', 'TransientUnhealthy', 'TransientEvidenceFailure')) {
    $scenario = Invoke-RecoveryScenario -FailureStage $stage
    Assert-True (-not $scenario.Result -and $scenario.State.TuningCommands.Count -eq 1) `
        "$stage allowed a retry without verified cleanup, recovery, readiness, or durable evidence."
    if ($stage -eq 'TransientRecoveryFailure') {
        Assert-True ($scenario.Evidence.Recovery.Status -eq 'Failed' -and $scenario.Evidence.Recovery.Errors.Count -gt 0) `
            'The recovery-failure fixture did not actually execute and fail original-primary recovery.'
    }
}
$scenario = Invoke-RecoveryScenario -FailureStage TransientTwice
Assert-True (-not $scenario.Result -and $scenario.State.TuningCommands.Count -eq 2 -and
    $scenario.Evidence.Attempts.Count -eq 2 -and $scenario.Evidence.Attempts[1].Status -eq 'Failed') `
    'Repeated transient faults exceeded the two-attempt budget or lost the second failure.'
$scenario = Invoke-RecoveryScenario -FailureStage TransientOwnershipChange
Assert-True (-not $scenario.Result -and $scenario.State.BeforeTables.Count -eq 1 -and
    $scenario.State.FailoverCommands.Count -eq 0 -and
    $scenario.Evidence.Attempts[1].Failure.Summary -match 'ownership changed between canary attempts') `
    'A changed owner between attempts was silently accepted as the new original primary.'

$scenario = Invoke-RecoveryScenario -FailureStage None -ListenerConnectionString `
    'Driver={ODBC Driver 18 for SQL Server};Server=LISTENER,1500;Database=master;Trusted_Connection=yes;Encrypt=yes;TrustServerCertificate=no'
Assert-True $scenario.Result 'The canary did not preserve the tested modern-driver connection settings.'
foreach ($connectionString in $scenario.State.NodeConnections) {
    $builder = [Data.Odbc.OdbcConnectionStringBuilder]::new($connectionString)
    Assert-True ($builder.Driver -eq '{ODBC Driver 18 for SQL Server}' -and
        $builder['Encrypt'] -eq 'yes' -and $builder['TrustServerCertificate'] -eq 'no' -and
        $builder['Server'] -in @('NODE1', 'NODE2')) `
        'A physical-node canary connection changed the tested driver/TLS policy or retained the listener target/port.'
}

foreach ($stage in @('WrappedFailover', 'WrappedFailoverAndCleanup')) {
    $scenario = Invoke-RecoveryScenario -FailureStage $stage
    Assert-True (-not $scenario.Result -and $scenario.State.Primary -eq 'NODE1') `
        'A disabled-connection wrapper was accepted as success or prevented original-primary recovery.'
    $evidence = $scenario.Evidence
    Assert-True ($evidence.RunId -eq $scenario.RunId -and $evidence.Stage -eq 'Failover request' -and
        $evidence.Target -eq 'NODE2,1433' -and $evidence.Recovery.Status -eq 'Restored' -and
        $evidence.Cleanup.Count -eq 2) 'The captured failure stage, target, run identity, or recovery outcomes are wrong.'
    $native = @($evidence.Failure.Exceptions.NativeErrors | Where-Object { $null -ne $_ })
    Assert-True ($native.Count -gt 0 -and
        $native[0].SQLState -eq $script:NativeProviderError.Errors[0].SQLState -and
        $native[0].NativeError -eq $script:NativeProviderError.Errors[0].NativeError) `
        'Native SQLSTATE/error numbers were hidden behind the disabled-connection wrapper.'
    Assert-True ($scenario.State.InitialDiagnostic.Recovery.Status -eq 'Pending' -and
        $scenario.State.InitialDiagnostic.Failure.Summary -eq $evidence.Failure.Summary) `
        'The original error was not durable before recovery or was replaced by a later cleanup error.'
    Assert-True (($scenario.Messages -join '; ') -like "*$($native[0].SQLState)*" -and
        ($scenario.Details -join '; ') -like '*SQLAOCanary*System.Data.Odbc.OdbcException*') `
        'The operator-facing status and detailed log do not preserve the provider cause.'
    Assert-True (($evidence | ConvertTo-Json -Depth 12) -notmatch 'ListenerConnectionString|Trusted_Connection') `
        'Diagnostic evidence exported a connection string.'
}
$unwritable = Invoke-RecoveryScenario -FailureStage EvidenceWriteFailure
Assert-True (-not $unwritable.Result -and
    @($unwritable.Messages | Where-Object { $_ -match 'could not persist failure evidence' }).Count -gt 0 -and
    @($unwritable.Messages | Where-Object { $_ -like 'FAIL:*' -and $_ -match 'System.Data.Odbc.OdbcException' }).Count -eq 1) `
    'A diagnostic write failure masked the original SQL failure or was silently ignored.'

$cstest5 = Get-Content -LiteralPath (Join-Path $RootPath 'config\tests\CSTest5-A-CSPS-PSHA.json') -Raw |
    ConvertFrom-Json
$cstest5SqlAoNodes = @($cstest5.virtualMachines | Where-Object { $_.role -eq 'SQLAO' })
Assert-True ($cstest5SqlAoNodes.Count -eq 2) 'CSTest5 no longer contains the expected SQLAO pair.'
Assert-True (@($cstest5SqlAoNodes | Where-Object { $_.sqlVersion -ne 'SQL Server 2022' }).Count -eq 0) `
    'CSTest5 SQLAO nodes must use SQL Server 2022 after repeated SQL Server 2019 severity-22 engine failures.'
Assert-True (@($cstest5SqlAoNodes | Where-Object { $_.memory -ne '12GB' }).Count -eq 0) `
    'CSTest5 SQLAO nodes must retain the 12 GB reliability allocation.'

Write-Host 'PASS -- SQLAO canary verifies all-database transition readiness, permits one verified native-transient rerun, preserves both attempts, and blocks unsafe recovery, cleanup, driver, and error-classification paths.'
