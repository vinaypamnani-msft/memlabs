# InstallAndUpdateSCCM.ps1
param(
    [string]$ConfigFilePath,
    [string]$LogPath
)
Write-DscStatus "Started InstallAndUpdateSCCM.ps1"

# Invoke-Command against a remote host (the DC or a SQLAO node) uses WinRM,
# which has NO native timeout -- if the target's WinRM/CIM is briefly wedged
# the call blocks for minutes and stalls this Phase 8 DSC script. Run it via
# -AsJob and bound it with Wait-Job -Timeout; on overrun the job (and its
# stuck WinRM session) is killed and we return $null so the best-effort
# recovery caller continues instead of hanging. PS5.1-safe.
function Invoke-CommandWithTimeout {
    param(
        [Parameter(Mandatory)] [string] $ComputerName,
        [Parameter(Mandatory)] [scriptblock] $ScriptBlock,
        [object[]] $ArgumentList = @(),
        [int] $TimeoutSec = 120
    )
    $job = $null
    try {
        $job = Invoke-Command -ComputerName $ComputerName -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -AsJob -ErrorAction Stop
        if (Wait-Job -Job $job -Timeout $TimeoutSec) {
            return (Receive-Job -Job $job -ErrorAction SilentlyContinue)
        }
        Write-DscStatus "Invoke-CommandWithTimeout: remote command on '$ComputerName' did not finish within ${TimeoutSec}s -- killing it and continuing."
        return $null
    }
    catch {
        return $null
    }
    finally {
        if ($job) {
            try { Stop-Job -Job $job -ErrorAction SilentlyContinue } catch {}
            try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch {}
        }
    }
}

function Test-CmServiceNotFoundError {
    param([Parameter(Mandatory)]$ErrorRecord)

    return ([string]$ErrorRecord.FullyQualifiedErrorId -eq 'NoServiceFoundForGivenName,Microsoft.PowerShell.Commands.GetServiceCommand')
}

function Get-CmSetupFailureLine {
    param(
        [AllowNull()][object[]]$Lines,
        [int]$ExitCode
    )

    if ($ExitCode -ne 0) { return "setup.exe exited with code $ExitCode" }
    $failure = @($Lines | Select-String -Pattern "Failed Configuration Manager Server Setup|fatal errors|cannot be completed|doesn't have administrative rights|^(?:~)?Setup failed to" | Select-Object -First 1)
    if ($failure.Count -eq 0) { return '' }
    return ([string](($failure[0].Line -split '\$\$<')[0])).Trim().TrimStart('~')
}

function Get-CmSetupCompletionFailureReason {
    param(
        [AllowNull()][object[]]$LogLines,
        [int]$ExitCode,
        [AllowEmptyString()][string]$ConfigurationManagerModule,
        [bool]$ConfigurationManagerModuleExists
    )

    $setupFailureLine = Get-CmSetupFailureLine -Lines $LogLines -ExitCode $ExitCode
    if ($setupFailureLine) { return $setupFailureLine }
    if (-not $ConfigurationManagerModule -or -not $ConfigurationManagerModuleExists) {
        return "setup.exe returned without installing the requested Configuration Manager console module at '$ConfigurationManagerModule'"
    }
    return ''
}

function Invoke-SqlSetupCanary {
    param(
        [Parameter(Mandatory)][string]$ConnectionString,
        [Parameter(Mandatory)][string]$SiteCode
    )

    $safeSiteCode = $SiteCode -replace '[^A-Za-z0-9_]', '_'
    $databaseName = "MemLabs_Phase8Canary_${safeSiteCode}_$([guid]::NewGuid().ToString('N'))"
    $connection = $null
    $failure = $null
    $cleanupFailure = $null

    try {
        $connection = New-Object System.Data.Odbc.OdbcConnection $ConnectionString
        $connection.Open()

        $identityCommand = $connection.CreateCommand()
        $identityCommand.CommandTimeout = 30
        $identityCommand.CommandText = @"
SELECT CAST(SERVERPROPERTY('ServerName') AS nvarchar(128)),
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(128)),
       CAST(SERVERPROPERTY('Edition') AS nvarchar(128))
"@
        $identityReader = $identityCommand.ExecuteReader()
        try {
            if ($identityReader.Read()) {
                Write-DscStatus "SQL storage-engine canary: server=$($identityReader.GetString(0)); version=$($identityReader.GetString(1)); edition=$($identityReader.GetString(2))"
            }
        }
        finally {
            $identityReader.Close()
        }

        foreach ($systemDatabase in @('master', 'model', 'msdb')) {
            $checkCommand = $connection.CreateCommand()
            $checkCommand.CommandTimeout = 120
            $checkCommand.CommandText = "DBCC CHECKDB ([$systemDatabase]) WITH NO_INFOMSGS, ALL_ERRORMSGS"
            $null = $checkCommand.ExecuteNonQuery()
            Write-DscStatus "SQL storage-engine canary: DBCC CHECKDB [$systemDatabase] passed."
        }

        $createCommand = $connection.CreateCommand()
        $createCommand.CommandTimeout = 120
        $createCommand.CommandText = "CREATE DATABASE [$databaseName]"
        $null = $createCommand.ExecuteNonQuery()

        $ddlCommand = $connection.CreateCommand()
        $ddlCommand.CommandTimeout = 180
        $ddlCommand.CommandText = @"
USE [$databaseName];
CREATE TABLE dbo.MemLabsStorageEngineCanary
(
    CanaryId int NOT NULL,
    Payload char(200) NOT NULL
);
WITH E1(N) AS
(
    SELECT 1
    FROM (VALUES (0),(0),(0),(0),(0),(0),(0),(0),(0),(0)) AS A(N)
    CROSS JOIN (VALUES (0),(0),(0),(0),(0),(0),(0),(0),(0),(0)) AS B(N)
),
E2(N) AS
(
    SELECT 1 FROM E1 AS A CROSS JOIN E1 AS B
)
INSERT dbo.MemLabsStorageEngineCanary (CanaryId, Payload)
SELECT TOP (8192) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), REPLICATE('X', 200)
FROM E2;
ALTER TABLE dbo.MemLabsStorageEngineCanary
    ADD CONSTRAINT PK_MemLabsStorageEngineCanary
    PRIMARY KEY CLUSTERED (CanaryId);
DBCC CHECKTABLE (N'dbo.MemLabsStorageEngineCanary') WITH NO_INFOMSGS, ALL_ERRORMSGS;
DBCC CHECKDB (N'$databaseName') WITH NO_INFOMSGS, ALL_ERRORMSGS;
"@
        $null = $ddlCommand.ExecuteNonQuery()
        Write-DscStatus "SQL storage-engine canary: clustered primary-key creation and integrity checks passed in [$databaseName]."
    }
    catch {
        $failure = $_
    }
    finally {
        if ($connection) {
            try { $connection.Close() } catch {}
            $connection.Dispose()
        }

        $cleanupConnection = $null
        try {
            $cleanupConnection = New-Object System.Data.Odbc.OdbcConnection $ConnectionString
            $cleanupConnection.Open()
            $cleanupCommand = $cleanupConnection.CreateCommand()
            $cleanupCommand.CommandTimeout = 120
            $cleanupCommand.CommandText = @"
IF DB_ID(N'$databaseName') IS NOT NULL
BEGIN
    ALTER DATABASE [$databaseName] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [$databaseName];
END
"@
            $null = $cleanupCommand.ExecuteNonQuery()
        }
        catch {
            $cleanupFailure = $_
        }
        finally {
            if ($cleanupConnection) {
                try { $cleanupConnection.Close() } catch {}
                $cleanupConnection.Dispose()
            }
        }
    }

    if ($failure) {
        Write-DscStatus "SQL storage-engine canary failed before ConfigMgr setup: $($failure.Exception.Message). Refusing to create CM_$SiteCode; inspect the SQL ERRORLOG and dump files." -Failure
        if ($cleanupFailure) {
            Write-DscStatus "SQL storage-engine canary cleanup also failed for [$databaseName]: $($cleanupFailure.Exception.Message)"
        }
        return $false
    }
    if ($cleanupFailure) {
        Write-DscStatus "SQL storage-engine canary passed but cleanup failed for [$databaseName]: $($cleanupFailure.Exception.Message). Refusing to continue with an unclean SQL instance." -Failure
        return $false
    }

    Write-DscStatus "SQL storage-engine canary completed and removed [$databaseName]."
    return $true
}

function Invoke-SqlAoSetupCanaryAttempt {
    param(
        [Parameter(Mandatory)][string]$ListenerConnectionString,
        [Parameter(Mandatory)][string]$ListenerName,
        [Parameter(Mandatory)][string]$Node1,
        [Parameter(Mandatory)][string]$Node2,
        [Parameter(Mandatory)][string]$Node1Port,
        [Parameter(Mandatory)][string]$Node2Port,
        [Parameter(Mandatory)][string]$AvailabilityGroupName,
        [Parameter(Mandatory)][string]$DiagnosticPath,
        [string]$RunId,
        [hashtable]$TestHooks,
        [Parameter(Mandatory)][int]$AttemptNumber,
        [object[]]$PreviousAttempts = @(),
        [string]$ExpectedOriginalPrimary
    )

    $databaseName = 'TESTDB'
    $suffix = [guid]::NewGuid().ToString('N')
    $beforeTable = "MemLabsAgCanaryBefore_$suffix"
    $afterTable = "MemLabsAgCanaryAfter_$suffix"
    $agIdentifier = '[' + ($AvailabilityGroupName -replace ']', ']]') + ']'
    $tables = @($beforeTable, $afterTable)
    $failed = $null
    $listener = $null
    $primaryNode = $null
    $secondaryNode = $null
    $primaryConnectionString = $null
    $secondaryConnectionString = $null
    $roleTransitionStarted = $false
    $returnedToOriginalPrimary = $false
    $startedAtUtc = [DateTime]::UtcNow
    $stage = 'Initialization'
    $target = $ListenerName
    $failedStage = $null
    $failedTarget = $null
    $failedAtUtc = $null
    $failureEvidence = $null
    $recoveryFinished = $false
    $retryAllowed = $false
    $retryReason = 'Not evaluated'
    $evidenceBeforeRecoveryWritten = $false
    $snapshotWritten = $false
    $recoveryErrors = [Collections.Generic.List[object]]::new()
    $cleanupResults = [Collections.Generic.List[object]]::new()
    $pollAttempts = if ($TestHooks -and $TestHooks.ContainsKey('PollAttempts')) { [int]$TestHooks.PollAttempts } else { 45 }
    $pollSeconds = if ($TestHooks -and $TestHooks.ContainsKey('PollSeconds')) { [int]$TestHooks.PollSeconds } else { 20 }
    $stabilizationSeconds = if ($TestHooks -and $TestHooks.ContainsKey('StabilizationSeconds')) {
        [int]$TestHooks.StabilizationSeconds
    }
    else {
        15 * 60
    }

    function Get-CanaryAttemptEvidence {
        [pscustomobject]@{
            Number = $AttemptNumber
            Status = if ($failed) { 'Failed' } else { 'Passed' }
            StartedAtUtc = $startedAtUtc.ToString('o')
            FailedAtUtc = if ($failedAtUtc) { $failedAtUtc.ToString('o') } else { $null }
            Stage = $failedStage; Target = $failedTarget; OriginalPrimary = $primaryNode
            Failure = $failureEvidence
            Recovery = [pscustomobject]@{
                Status = if (-not $roleTransitionStarted) { 'NotRequired' }
                    elseif (-not $recoveryFinished) { 'Pending' }
                    elseif ($returnedToOriginalPrimary) { 'Restored' }
                    else { 'Failed' }
                Errors = $recoveryErrors.ToArray()
            }
            Cleanup = $cleanupResults.ToArray()
            Retry = [pscustomobject]@{ Allowed = $retryAllowed; Reason = $retryReason }
        }
    }

    function Write-CanaryFailureEvidence {
        $temporaryPath = "$DiagnosticPath.$([guid]::NewGuid().ToString('N')).tmp"
        $written = $false
        try {
            $attemptEvidence = @($PreviousAttempts) + @((Get-CanaryAttemptEvidence))
            $firstFailure = @($attemptEvidence | Where-Object Status -eq 'Failed')[0]
            $document = [ordered]@{
                SchemaVersion = 2; CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
                StartedAtUtc = $attemptEvidence[0].StartedAtUtc; FailedAtUtc = $firstFailure.FailedAtUtc
                RunId = $RunId; ComputerName = $env:COMPUTERNAME
                AvailabilityGroup = $AvailabilityGroupName; Listener = $ListenerName
                Nodes = @([pscustomobject]@{ Name = $Node1; Port = $Node1Port },
                    [pscustomobject]@{ Name = $Node2; Port = $Node2Port })
                Stage = $firstFailure.Stage; Target = $firstFailure.Target; OriginalPrimary = $firstFailure.OriginalPrimary
                Failure = $firstFailure.Failure; Recovery = $firstFailure.Recovery; Cleanup = $firstFailure.Cleanup
                Outcome = if ($failed) { 'Failed' } else { 'PassedAfterRetry' }
                Attempts = $attemptEvidence
            }
            $json = $document | ConvertTo-Json -Depth 16 -ErrorAction Stop
            if ([Text.Encoding]::UTF8.GetByteCount($json) + 5 -gt 4MB) {
                throw 'SQLAO failure snapshot exceeds the 4 MiB capture bound.'
            }
            $json | Set-Content -LiteralPath $temporaryPath -Encoding UTF8 -ErrorAction Stop
            if (Test-Path -LiteralPath $DiagnosticPath -ErrorAction Stop) {
                [IO.File]::Replace($temporaryPath, $DiagnosticPath, [System.Management.Automation.Language.NullString]::Value)
            }
            else { [IO.File]::Move($temporaryPath, $DiagnosticPath) }
            $written = $true
        }
        catch {
            Write-DscStatus "SQLAO canary: could not persist failure evidence '$DiagnosticPath': $($_.Exception.Message). The original SQL failure remains authoritative." -Warning
        }
        finally {
            try {
                if (Test-Path -LiteralPath $temporaryPath -ErrorAction Stop) {
                    Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
                }
            }
            catch { Write-DscStatus "SQLAO canary: diagnostic temporary-file cleanup failed: $($_.Exception.Message)" -Warning }
        }
        return $written
    }

    function New-CanaryStageDeadline {
        return [DateTime]::UtcNow.AddSeconds($stabilizationSeconds)
    }

    function Invoke-CanaryCommand {
        param(
            [Parameter(Mandatory)][string]$ConnectionString,
            [Parameter(Mandatory)][string]$CommandText,
            [int]$TimeoutSeconds = 120,
            [switch]$Scalar
        )
        Invoke-SqlAoCommand @PSBoundParameters -TestHooks $TestHooks
    }

    function Test-CanaryProbeMustStop {
        param([Parameter(Mandatory)][Management.Automation.ErrorRecord]$ErrorRecord)

        $evidence = Get-SqlAoCanaryErrorEvidence -ErrorRecord $ErrorRecord
        if ($evidence.ExceptionChainTruncated) { return $true }
        foreach ($exception in $evidence.Exceptions) {
            if ($exception.NativeErrorsTruncated) { return $true }
            foreach ($nativeError in $exception.NativeErrors) {
                if (($nativeError.PSObject.Properties['Class'] -and $nativeError.Class -ge 20) -or
                    $nativeError.NativeError -in @(102, 105, 207, 208, 229, 297, 300, 596, 823, 824, 825, 832, 3624, 9001, 18456)) {
                    return $true
                }
            }
        }
        return $false
    }

    function Wait-CanaryReplicaReady {
        param(
            [string]$NodeName,
            [string]$ConnectionString,
            [string]$ExpectedRole,
            [DateTime]$DeadlineUtc
        )
        $lastState = ''
        for ($attempt = 1; $attempt -le $pollAttempts; $attempt++) {
            try {
                $state = Invoke-CanaryCommand -ConnectionString $ConnectionString -TimeoutSeconds 30 -Scalar -CommandText @"
SELECT TOP (1)
       rs.role_desc + '|' + rs.connected_state_desc + '|' + rs.synchronization_health_desc + '|' +
       drs.synchronization_state_desc + '|' + drs.synchronization_health_desc
FROM sys.dm_hadr_availability_replica_states rs
JOIN sys.availability_replicas ar ON rs.replica_id = ar.replica_id
JOIN sys.availability_groups ag ON rs.group_id = ag.group_id
JOIN sys.dm_hadr_database_replica_states drs ON drs.group_database_id =
    (SELECT group_database_id FROM sys.availability_databases_cluster WHERE database_name = N'$databaseName')
WHERE ag.name = N'$($AvailabilityGroupName.Replace("'", "''"))'
  AND rs.is_local = 1
  AND drs.is_local = 1
  AND drs.database_id = DB_ID(N'$databaseName')
"@
                $lastState = "$state"
                $parts = $lastState -split '\|'
                if ($parts.Count -ge 5 -and $parts[0] -eq $ExpectedRole -and
                    $parts[1] -eq 'CONNECTED' -and $parts[2] -eq 'HEALTHY' -and
                    $parts[3] -eq 'SYNCHRONIZED' -and $parts[4] -eq 'HEALTHY') {
                    return $true
                }
            }
            catch {
                if (Test-CanaryProbeMustStop -ErrorRecord $_) { throw }
                $lastState = Get-MemLabsExceptionSummary -Exception $_.Exception
            }
            if ($attempt -eq 1 -or $attempt % 5 -eq 0) {
                Write-DscStatus "SQLAO canary: replica [$NodeName] readiness attempt $attempt/$pollAttempts expected=$ExpectedRole; observed=$lastState"
            }
            $remainingSeconds = [int][Math]::Ceiling(($DeadlineUtc - [DateTime]::UtcNow).TotalSeconds)
            if ($remainingSeconds -le 0) { break }
            if ($attempt -lt $pollAttempts -and $pollSeconds -gt 0) {
                Start-Sleep -Seconds ([Math]::Min($pollSeconds, $remainingSeconds))
            }
        }
        Write-DscStatus "SQLAO canary: replica [$NodeName] did not reach $ExpectedRole/CONNECTED/HEALTHY/SYNCHRONIZED within the shared stabilization window. Last state: $lastState"
        return $false
    }

    function Wait-CanaryListenerOwner {
        param([string]$ExpectedNode, [DateTime]$DeadlineUtc)
        $lastOwner = ''
        for ($attempt = 1; $attempt -le $pollAttempts; $attempt++) {
            try {
                $lastOwner = "$(Invoke-CanaryCommand -ConnectionString $ListenerConnectionString -TimeoutSeconds 30 -Scalar -CommandText "SELECT CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS nvarchar(128))")"
                if ($lastOwner.Split('.')[0] -ieq $ExpectedNode.Split('.')[0]) { return $true }
            }
            catch {
                if (Test-CanaryProbeMustStop -ErrorRecord $_) { throw }
                $lastOwner = Get-MemLabsExceptionSummary -Exception $_.Exception
            }
            if ($attempt -eq 1 -or $attempt % 5 -eq 0) {
                Write-DscStatus "SQLAO canary: listener [$ListenerName] owner attempt $attempt/$pollAttempts expected=$ExpectedNode; observed=$lastOwner"
            }
            $remainingSeconds = [int][Math]::Ceiling(($DeadlineUtc - [DateTime]::UtcNow).TotalSeconds)
            if ($remainingSeconds -le 0) { break }
            if ($attempt -lt $pollAttempts -and $pollSeconds -gt 0) {
                Start-Sleep -Seconds ([Math]::Min($pollSeconds, $remainingSeconds))
            }
        }
        Write-DscStatus "SQLAO canary: listener '$ListenerName' did not move to expected owner '$ExpectedNode' within the shared stabilization window. Last owner: $lastOwner"
        return $false
    }

    function Wait-CanaryTransitionReady {
        param(
            [string]$SourceNode,
            [string]$SourceConnectionString,
            [string]$TargetNode,
            [string]$TargetConnectionString,
            [DateTime]$DeadlineUtc
        )
        if (-not (Wait-CanaryReplicaReady -NodeName $SourceNode -ConnectionString $SourceConnectionString `
                    -ExpectedRole 'PRIMARY' -DeadlineUtc $DeadlineUtc) -or
            -not (Wait-CanaryReplicaReady -NodeName $TargetNode -ConnectionString $TargetConnectionString `
                    -ExpectedRole 'SECONDARY' -DeadlineUtc $DeadlineUtc)) {
            return $false
        }
        foreach ($replica in @(
                @{ Name = $SourceNode; ConnectionString = $SourceConnectionString; RequireFailoverReady = 0 },
                @{ Name = $TargetNode; ConnectionString = $TargetConnectionString; RequireFailoverReady = 1 }
            )) {
            $ready = $false
            $lastState = ''
            for ($attempt = 1; $attempt -le $pollAttempts; $attempt++) {
                if ([DateTime]::UtcNow -ge $DeadlineUtc) { break }
                try {
                    $lastState = "$(Invoke-CanaryCommand -ConnectionString $replica.ConnectionString -TimeoutSeconds 30 -Scalar -CommandText @"
SELECT ar.availability_mode_desc + N'|' +
       CONVERT(nvarchar(12), (SELECT COUNT(*) FROM sys.availability_databases_cluster WHERE group_id = ag.group_id)) + N'|' +
       CONVERT(nvarchar(12), (
           SELECT COUNT(*)
           FROM sys.availability_databases_cluster adb
           JOIN sys.dm_hadr_database_replica_states drs ON drs.group_database_id = adb.group_database_id
           JOIN sys.dm_hadr_database_replica_cluster_states cs ON cs.group_database_id = adb.group_database_id
               AND cs.replica_id = drs.replica_id
           WHERE adb.group_id = ag.group_id AND drs.replica_id = ar.replica_id AND drs.is_local = 1
             AND drs.database_state = 0 AND drs.is_suspended = 0
             AND drs.synchronization_state_desc = N'SYNCHRONIZED'
             AND drs.synchronization_health_desc = N'HEALTHY' AND cs.is_database_joined = 1
             AND ($($replica.RequireFailoverReady) = 0 OR cs.is_failover_ready = 1)))
FROM sys.availability_groups ag
JOIN sys.availability_replicas ar ON ar.group_id = ag.group_id
JOIN sys.dm_hadr_availability_replica_states rs ON rs.replica_id = ar.replica_id AND rs.is_local = 1
WHERE ag.name = N'$($AvailabilityGroupName.Replace("'", "''"))'
"@)"
                    $parts = $lastState -split '\|'
                    $databaseCount = 0
                    $readyCount = 0
                    if ($parts.Count -eq 3 -and $parts[0] -eq 'SYNCHRONOUS_COMMIT' -and
                        [int]::TryParse($parts[1], [ref]$databaseCount) -and $databaseCount -gt 0 -and
                        [int]::TryParse($parts[2], [ref]$readyCount) -and $readyCount -eq $databaseCount) {
                        $ready = $true
                        break
                    }
                }
                catch {
                    if (Test-CanaryProbeMustStop -ErrorRecord $_) { throw }
                    $lastState = Get-MemLabsExceptionSummary -Exception $_.Exception
                }
                if ($attempt -eq 1 -or $attempt % 5 -eq 0) {
                    Write-DscStatus "SQLAO canary: all-database readiness [$($replica.Name)] attempt $attempt/$pollAttempts; observed=$lastState"
                }
                $remainingSeconds = [int][Math]::Ceiling(($DeadlineUtc - [DateTime]::UtcNow).TotalSeconds)
                if ($remainingSeconds -le 0) { break }
                if ($attempt -lt $pollAttempts -and $pollSeconds -gt 0) {
                    Start-Sleep -Seconds ([Math]::Min($pollSeconds, $remainingSeconds))
                }
            }
            if (-not $ready) {
                Write-DscStatus "SQLAO canary: [$($replica.Name)] did not reach synchronous-commit readiness for every AG database. Last state: $lastState"
                return $false
            }
        }
        return $true
    }

    function Restore-CanaryOriginalPrimary {
        if (-not $roleTransitionStarted -or -not $primaryNode -or -not $primaryConnectionString) {
            return $true
        }

        try {
            $owner = "$(Invoke-CanaryCommand -ConnectionString $ListenerConnectionString -TimeoutSeconds 30 -Scalar -CommandText "SELECT CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS nvarchar(128))")"
            if ($owner.Split('.')[0] -ieq $primaryNode.Split('.')[0]) {
                if (-not (Wait-CanaryTransitionReady -SourceNode $primaryNode -SourceConnectionString $primaryConnectionString `
                            -TargetNode $secondaryNode -TargetConnectionString $secondaryConnectionString `
                            -DeadlineUtc (New-CanaryStageDeadline))) {
                    Write-DscStatus "SQLAO canary recovery: listener reports the original primary [$primaryNode], but the replicas are not ready."
                    return $false
                }
                Write-DscStatus "SQLAO canary recovery: original primary [$primaryNode] is already restored."
                return $true
            }
        }
        catch {
            $recoveryErrors.Add((Get-SqlAoCanaryErrorEvidence -ErrorRecord $_))
            Write-DscStatus "SQLAO canary recovery: could not confirm the listener owner before failback: $($_.Exception.Message)"
            if (Test-CanaryProbeMustStop -ErrorRecord $_) { return $false }
        }

        try {
            $recoveryDeadline = New-CanaryStageDeadline
            if (-not (Wait-CanaryTransitionReady -SourceNode $secondaryNode -SourceConnectionString $secondaryConnectionString `
                        -TargetNode $primaryNode -TargetConnectionString $primaryConnectionString -DeadlineUtc $recoveryDeadline)) {
                throw "The replicas are not ready to restore original primary [$primaryNode]."
            }
            Write-DscStatus "SQLAO canary recovery: attempting failback to original primary [$primaryNode]."
            Invoke-CanaryCommand -ConnectionString $primaryConnectionString -TimeoutSeconds 180 `
                -CommandText "ALTER AVAILABILITY GROUP $agIdentifier FAILOVER"
            if (-not (Wait-CanaryListenerOwner -ExpectedNode $primaryNode -DeadlineUtc $recoveryDeadline) -or
                -not (Wait-CanaryTransitionReady -SourceNode $primaryNode -SourceConnectionString $primaryConnectionString `
                        -TargetNode $secondaryNode -TargetConnectionString $secondaryConnectionString -DeadlineUtc $recoveryDeadline)) {
                throw "Failback to original primary [$primaryNode] did not stabilize."
            }
            Write-DscStatus "SQLAO canary recovery: restored original primary [$primaryNode]."
            return $true
        }
        catch {
            $recoveryErrors.Add((Get-SqlAoCanaryErrorEvidence -ErrorRecord $_))
            Write-DscStatus "SQLAO canary recovery failed to restore original primary [$primaryNode]: $($_.Exception.Message)"
            return $false
        }
    }

    try {
        $node1ConnectionString = New-SqlAoNodeConnectionString -Server $Node1 -Port $Node1Port -TemplateConnectionString $ListenerConnectionString
        $node2ConnectionString = New-SqlAoNodeConnectionString -Server $Node2 -Port $Node2Port -TemplateConnectionString $ListenerConnectionString
        Write-DscStatus "SQLAO canary: listener checks use [$ListenerName]; physical replica checks and failover commands use [$Node1,$Node1Port] and [$Node2,$Node2Port]."

        $stage = 'Replica timeout tuning'
        Invoke-CanaryCommand -ConnectionString $ListenerConnectionString -TimeoutSeconds 120 -CommandText @"
DECLARE @sql nvarchar(max) = N'';
SELECT @sql = @sql +
    N'ALTER AVAILABILITY GROUP $agIdentifier MODIFY REPLICA ON N''' +
    REPLACE(replica_server_name, N'''', N'''''') +
    N''' WITH (SESSION_TIMEOUT = 30);'
FROM sys.availability_replicas
WHERE group_id = (SELECT group_id FROM sys.availability_groups WHERE name = N'$($AvailabilityGroupName.Replace("'", "''"))')
  AND session_timeout < 30;
IF @sql <> N'' EXEC sys.sp_executesql @sql;
ALTER AVAILABILITY GROUP $agIdentifier SET (HEALTH_CHECK_TIMEOUT = 60000);
IF EXISTS
(
    SELECT 1
    FROM sys.availability_replicas
    WHERE group_id = (SELECT group_id FROM sys.availability_groups WHERE name = N'$($AvailabilityGroupName.Replace("'", "''"))')
      AND session_timeout < 30
)
    THROW 51000, 'SQLAO replica SESSION_TIMEOUT did not reach 30 seconds.', 1;
IF EXISTS
(
    SELECT 1
    FROM sys.availability_groups
    WHERE name = N'$($AvailabilityGroupName.Replace("'", "''"))'
      AND health_check_timeout < 60000
)
    THROW 51001, 'SQLAO HEALTH_CHECK_TIMEOUT did not reach 60000 milliseconds.', 1;
"@
        Write-DscStatus "SQLAO canary: slow-host tolerance verified (replica session timeout >=30s; health check timeout >=60s)."

        $stage = 'Initial listener owner and replica health'
        $currentOwner = "$(Invoke-CanaryCommand -ConnectionString $ListenerConnectionString -TimeoutSeconds 30 -Scalar -CommandText "SELECT CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS nvarchar(128))")"
        $primaryNode = if ($currentOwner.Split('.')[0] -ieq $Node1.Split('.')[0]) { $Node1 } elseif ($currentOwner.Split('.')[0] -ieq $Node2.Split('.')[0]) { $Node2 } else { throw "Listener owner '$currentOwner' is not either configured SQLAO node." }
        $secondaryNode = if ($primaryNode -ieq $Node1) { $Node2 } else { $Node1 }
        $secondaryConnectionString = if ($secondaryNode -ieq $Node1) { $node1ConnectionString } else { $node2ConnectionString }
        $primaryConnectionString = if ($primaryNode -ieq $Node1) { $node1ConnectionString } else { $node2ConnectionString }
        if ($ExpectedOriginalPrimary -and $primaryNode -ine $ExpectedOriginalPrimary) {
            throw "Listener ownership changed between canary attempts; expected original primary [$ExpectedOriginalPrimary], observed [$primaryNode]."
        }

        $initialDeadline = New-CanaryStageDeadline
        if (-not (Wait-CanaryTransitionReady -SourceNode $primaryNode -SourceConnectionString $primaryConnectionString `
                    -TargetNode $secondaryNode -TargetConnectionString $secondaryConnectionString -DeadlineUtc $initialDeadline)) {
            throw 'The existing TESTDB AG was not stable before the rehearsal.'
        }

        $stage = 'Pre-failover TESTDB DDL'
        Invoke-CanaryCommand -ConnectionString $ListenerConnectionString -TimeoutSeconds 180 -CommandText @"
USE [$databaseName];
CREATE TABLE dbo.[$beforeTable] (CanaryId int NOT NULL, Payload char(200) NOT NULL);
WITH E1(N) AS
(
    SELECT 1 FROM (VALUES (0),(0),(0),(0),(0),(0),(0),(0),(0),(0)) AS A(N)
    CROSS JOIN (VALUES (0),(0),(0),(0),(0),(0),(0),(0),(0),(0)) AS B(N)
),
E2(N) AS (SELECT 1 FROM E1 AS A CROSS JOIN E1 AS B)
INSERT dbo.[$beforeTable] (CanaryId, Payload)
SELECT TOP (8192) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), REPLICATE('X', 200) FROM E2;
ALTER TABLE dbo.[$beforeTable] ADD CONSTRAINT [PK_$beforeTable] PRIMARY KEY CLUSTERED (CanaryId);
"@
        Write-DscStatus "SQLAO canary: clustered-key DDL passed on TESTDB before failover."

        $stage = 'Pre-failover readiness after TESTDB DDL'
        $target = $secondaryNode
        if (-not (Wait-CanaryTransitionReady -SourceNode $primaryNode -SourceConnectionString $primaryConnectionString `
                    -TargetNode $secondaryNode -TargetConnectionString $secondaryConnectionString `
                    -DeadlineUtc (New-CanaryStageDeadline))) {
            throw 'The replicas were not failover-ready after the pre-failover TESTDB writes.'
        }
        $stage = 'Failover request'
        $target = "$secondaryNode,$(if ($secondaryNode -ieq $Node1) { $Node1Port } else { $Node2Port })"
        $roleTransitionStarted = $true
        Invoke-CanaryCommand -ConnectionString $secondaryConnectionString -TimeoutSeconds 180 `
            -CommandText "ALTER AVAILABILITY GROUP $agIdentifier FAILOVER"
        $stage = 'Post-failover listener and replica health'
        $target = $ListenerName
        $failoverDeadline = New-CanaryStageDeadline
        if (-not (Wait-CanaryListenerOwner -ExpectedNode $secondaryNode -DeadlineUtc $failoverDeadline) -or
            -not (Wait-CanaryTransitionReady -SourceNode $secondaryNode -SourceConnectionString $secondaryConnectionString `
                    -TargetNode $primaryNode -TargetConnectionString $primaryConnectionString -DeadlineUtc $failoverDeadline)) {
            throw 'The first SQLAO canary failover did not stabilize.'
        }
        Write-DscStatus "SQLAO canary: controlled failover to [$secondaryNode] completed."

        $stage = 'Post-failover TESTDB DDL and MERGE'
        Invoke-CanaryCommand -ConnectionString $ListenerConnectionString -TimeoutSeconds 180 `
            -CommandText @"
USE [$databaseName];
CREATE TABLE dbo.[$afterTable] (CanaryId int NOT NULL, Payload char(200) NOT NULL);
WITH E1(N) AS
(
    SELECT 1 FROM (VALUES (0),(0),(0),(0),(0),(0),(0),(0),(0),(0)) AS A(N)
    CROSS JOIN (VALUES (0),(0),(0),(0),(0),(0),(0),(0),(0),(0)) AS B(N)
),
E2(N) AS (SELECT 1 FROM E1 AS A CROSS JOIN E1 AS B)
INSERT dbo.[$afterTable] (CanaryId, Payload)
SELECT TOP (8192) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) + 4096, REPLICATE('Y', 200) FROM E2;
ALTER TABLE dbo.[$afterTable] ADD CONSTRAINT [PK_$afterTable] PRIMARY KEY CLUSTERED (CanaryId);
MERGE dbo.[$beforeTable] AS Target
USING dbo.[$afterTable] AS Source
    ON Source.CanaryId = Target.CanaryId
WHEN MATCHED THEN
    UPDATE SET Payload = Source.Payload
WHEN NOT MATCHED BY TARGET THEN
    INSERT (CanaryId, Payload) VALUES (Source.CanaryId, Source.Payload);
DBCC CHECKTABLE (N'dbo.$beforeTable') WITH NO_INFOMSGS;
"@
        Write-DscStatus "SQLAO canary: clustered-key DDL and synchronized MERGE passed on TESTDB after failover."

        $stage = 'Pre-failback readiness after TESTDB DDL and MERGE'
        $target = $primaryNode
        if (-not (Wait-CanaryTransitionReady -SourceNode $secondaryNode -SourceConnectionString $secondaryConnectionString `
                    -TargetNode $primaryNode -TargetConnectionString $primaryConnectionString `
                    -DeadlineUtc (New-CanaryStageDeadline))) {
            throw 'The replicas were not failback-ready after the post-failover TESTDB writes.'
        }
        $stage = 'Failback request'
        $target = "$primaryNode,$(if ($primaryNode -ieq $Node1) { $Node1Port } else { $Node2Port })"
        Invoke-CanaryCommand -ConnectionString $primaryConnectionString -TimeoutSeconds 180 `
            -CommandText "ALTER AVAILABILITY GROUP $agIdentifier FAILOVER"
        $stage = 'Post-failback listener and replica health'
        $target = $ListenerName
        $failbackDeadline = New-CanaryStageDeadline
        if (-not (Wait-CanaryListenerOwner -ExpectedNode $primaryNode -DeadlineUtc $failbackDeadline) -or
            -not (Wait-CanaryTransitionReady -SourceNode $primaryNode -SourceConnectionString $primaryConnectionString `
                    -TargetNode $secondaryNode -TargetConnectionString $secondaryConnectionString -DeadlineUtc $failbackDeadline)) {
            throw 'The SQLAO canary failback did not stabilize.'
        }
        $returnedToOriginalPrimary = $true
        Write-DscStatus "SQLAO canary: controlled failback to [$primaryNode] completed."
    }
    catch {
        $failed = $_
        $failedStage = $stage
        $failedTarget = $target
        $failedAtUtc = [DateTime]::UtcNow
        $failureEvidence = Get-SqlAoCanaryErrorEvidence -ErrorRecord $failed
        $evidenceBeforeRecoveryWritten = Write-CanaryFailureEvidence
        Write-DscStatus "SQLAO canary failed at '$failedStage' on '$failedTarget': $($failureEvidence.Summary). Capturing the original error before recovery." -Warning
        Write-MemLabsExceptionDetails -ErrorRecord $failed -Component 'SQLAOCanary' -Type 2
    }
    finally {
        if ($listener) {
            try { $listener.Close() } catch {}
            $listener.Dispose()
        }
        if (-not $returnedToOriginalPrimary) {
            $returnedToOriginalPrimary = Restore-CanaryOriginalPrimary
            if (-not $returnedToOriginalPrimary -and -not $failed) {
                $failed = [System.Management.Automation.ErrorRecord]::new(
                    [InvalidOperationException]::new("SQLAO canary could not restore original primary [$primaryNode]."),
                    'SqlAoCanaryFailbackFailed',
                    [System.Management.Automation.ErrorCategory]::InvalidOperation,
                    $primaryNode)
                $failedStage = 'Original-primary recovery'
                $failedTarget = $primaryNode
                $failedAtUtc = [DateTime]::UtcNow
                $failureEvidence = Get-SqlAoCanaryErrorEvidence -ErrorRecord $failed
            }
        }
        $recoveryFinished = $true
        foreach ($table in $tables) {
            try {
                Invoke-CanaryCommand -ConnectionString $ListenerConnectionString -TimeoutSeconds 180 `
                    -CommandText "USE [$databaseName]; IF OBJECT_ID(N'dbo.$table', N'U') IS NOT NULL DROP TABLE dbo.[$table];"
                $cleanupResults.Add([pscustomobject]@{ Table = $table; Status = 'RemovedOrAbsent'; Error = $null })
            }
            catch {
                $cleanupError = Get-SqlAoCanaryErrorEvidence -ErrorRecord $_
                $cleanupResults.Add([pscustomobject]@{ Table = $table; Status = 'Failed'; Error = $cleanupError })
                if (-not $failed) {
                    $failed = $_
                    $failedStage = 'Canary table cleanup'
                    $failedTarget = $ListenerName
                    $failedAtUtc = [DateTime]::UtcNow
                    $failureEvidence = $cleanupError
                }
                Write-DscStatus "SQLAO canary cleanup failed for [$table]: $($_.Exception.Message)"
            }
        }
        if ($failed -or $PreviousAttempts.Count -gt 0) { $snapshotWritten = Write-CanaryFailureEvidence }
    }

    if ($failed) {
        $retryReason = 'Failure is not an explicitly retryable native SQL deadlock/lock timeout.'
        if ($AttemptNumber -eq 1 -and (Test-SqlAoCanaryTransientFailure -Evidence $failureEvidence)) {
            $retryReason = 'Recovery, cleanup, ownership, or durable evidence did not permit a safe rerun.'
            if ($primaryNode -and $returnedToOriginalPrimary -and $recoveryErrors.Count -eq 0 -and
                $cleanupResults.Count -eq 2 -and @($cleanupResults | Where-Object Status -ne 'RemovedOrAbsent').Count -eq 0 -and
                $evidenceBeforeRecoveryWritten -and $snapshotWritten) {
                $retryDeadline = New-CanaryStageDeadline
                if ((Wait-CanaryListenerOwner -ExpectedNode $primaryNode -DeadlineUtc $retryDeadline) -and
                    (Wait-CanaryTransitionReady -SourceNode $primaryNode -SourceConnectionString $primaryConnectionString `
                        -TargetNode $secondaryNode -TargetConnectionString $secondaryConnectionString -DeadlineUtc $retryDeadline)) {
                    $retryAllowed = $true
                    $retryReason = 'Native SQL deadlock/lock timeout; original owner, both replicas, all AG databases, cleanup, and durable evidence verified.'
                }
            }
        }
        elseif ($AttemptNumber -eq 2) { $retryReason = 'The two-attempt canary budget is exhausted.' }
        $snapshotWritten = Write-CanaryFailureEvidence
        if (-not $snapshotWritten) {
            $retryAllowed = $false
            $retryReason = 'Could not persist the retry decision; rerunning is disabled.'
        }
    }
    [pscustomobject]@{
        Success = -not $failed -and ($PreviousAttempts.Count -eq 0 -or $snapshotWritten)
        RetryAllowed = $retryAllowed
        Evidence = Get-CanaryAttemptEvidence
        FailureMessage = if ($failed) { "stage='$failedStage'; target='$failedTarget'; $($failureEvidence.Summary)" }
            else { 'Could not persist the successful retry outcome; the first failure remains authoritative.' }
    }
}

function Invoke-SqlAoSetupCanary {
    param(
        [Parameter(Mandatory)][string]$ListenerConnectionString,
        [Parameter(Mandatory)][string]$ListenerName,
        [Parameter(Mandatory)][string]$Node1,
        [Parameter(Mandatory)][string]$Node2,
        [Parameter(Mandatory)][string]$Node1Port,
        [Parameter(Mandatory)][string]$Node2Port,
        [Parameter(Mandatory)][string]$AvailabilityGroupName,
        [Parameter(Mandatory)][string]$DiagnosticPath,
        [string]$RunId,
        [hashtable]$TestHooks
    )
    try {
        if (Test-Path -LiteralPath $DiagnosticPath -ErrorAction Stop) {
            Remove-Item -LiteralPath $DiagnosticPath -Force -ErrorAction Stop
        }
    }
    catch {
        Write-DscStatus "SQLAO canary: could not clear previous diagnostic '$DiagnosticPath': $($_.Exception.Message). Prior evidence may remain stale." -Warning
    }
    $attempts = [Collections.Generic.List[object]]::new()
    $expectedOriginalPrimary = $null
    $retryDelaySeconds = if ($TestHooks -and $TestHooks.ContainsKey('RetryDelaySeconds')) {
        [int]$TestHooks.RetryDelaySeconds
    } else { 30 }
    for ($attemptNumber = 1; $attemptNumber -le 2; $attemptNumber++) {
        $result = Invoke-SqlAoSetupCanaryAttempt @PSBoundParameters -AttemptNumber $attemptNumber `
            -PreviousAttempts $attempts.ToArray() -ExpectedOriginalPrimary $expectedOriginalPrimary
        if ($result.Success) {
            if ($attemptNumber -gt 1) {
                Write-DscStatus "SQLAO canary passed on attempt $attemptNumber/2 after a classified transient error. Both attempts remain in '$DiagnosticPath'." -Warning
            }
            Write-DscStatus "SQLAO failover/DDL canary completed and removed its TESTDB tables."
            return $true
        }
        $attempts.Add($result.Evidence)
        if ($attemptNumber -eq 1 -and $result.RetryAllowed) {
            $expectedOriginalPrimary = $result.Evidence.OriginalPrimary
            Write-DscStatus "SQLAO canary attempt 1/2 failed with a native SQL deadlock/lock timeout. Recovery, cleanup, and evidence are verified; rerunning the whole canary in $retryDelaySeconds seconds, not replaying the failed command." -Warning
            if ($retryDelaySeconds -gt 0) { Start-Sleep -Seconds $retryDelaySeconds }
            continue
        }
        Write-DscStatus "SQLAO failover/DDL canary failed before ConfigMgr setup on attempt $attemptNumber/2: $($result.FailureMessage). Refusing to launch setup.exe." -Failure
        return $false
    }
}

function Format-CmUpdateErrorRecord {
    param([Parameter(Mandatory)]$ErrorRecord)

    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add("Type=$($ErrorRecord.Exception.GetType().FullName)")
    $parts.Add("Message=$($ErrorRecord.Exception.Message -replace '\r?\n', ' ')")
    if ($ErrorRecord.Exception.StackTrace) { $parts.Add("ExceptionStack=$($ErrorRecord.Exception.StackTrace -replace '\r?\n', ' <- ')") }
    if ($ErrorRecord.Exception.InnerException) {
        $parts.Add("InnerType=$($ErrorRecord.Exception.InnerException.GetType().FullName)")
        $parts.Add("InnerMessage=$($ErrorRecord.Exception.InnerException.Message -replace '\r?\n', ' ')")
    }
    if ($ErrorRecord.FullyQualifiedErrorId) { $parts.Add("FullyQualifiedErrorId=$($ErrorRecord.FullyQualifiedErrorId)") }
    if ($ErrorRecord.CategoryInfo) { $parts.Add("Category=$($ErrorRecord.CategoryInfo)") }
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) { $parts.Add("ErrorDetails=$($ErrorRecord.ErrorDetails.Message -replace '\r?\n', ' ')") }
    if ($null -ne $ErrorRecord.TargetObject) { $parts.Add("TargetObject=$($ErrorRecord.TargetObject)") }
    if ($ErrorRecord.InvocationInfo -and $ErrorRecord.InvocationInfo.PositionMessage) {
        $parts.Add("Position=$($ErrorRecord.InvocationInfo.PositionMessage -replace '\r?\n', ' ')")
    }
    if ($ErrorRecord.ScriptStackTrace) { $parts.Add("Stack=$($ErrorRecord.ScriptStackTrace -replace '\r?\n', ' <- ')") }
    return ($parts -join '; ')
}

function Get-CmSiteUpdateByPackageGuid {
    param(
        [Parameter(Mandatory)][string]$PackageGuid,
        [Parameter(Mandatory)][string]$PackageName,
        [ValidateRange(1, 20)][int]$MaximumAttempts = 3,
        [ValidateRange(0, 3600)][int]$RetrySeconds = 30,
        [switch]$SuppressFailureStatus
    )

    $lastError = ''
    for ($attempt = 1; $attempt -le $MaximumAttempts; $attempt++) {
        try {
            $package = Get-CMSiteUpdate -Fast -ErrorAction Stop |
                Where-Object { "$($_.PackageGuid)" -eq $PackageGuid } |
                Select-Object -First 1
            if ($package) { return $package }
            $lastError = 'the provider returned no matching package'
        }
        catch {
            $lastError = Format-CmUpdateErrorRecord -ErrorRecord $_
        }

        Write-DscStatus "WARNING: Could not refresh Configuration Manager update '$PackageName' ($PackageGuid) by provider key (attempt $attempt/$MaximumAttempts): $lastError"
        if ($attempt -lt $MaximumAttempts -and $RetrySeconds -gt 0) {
            Start-Sleep -Seconds $RetrySeconds
        }
    }

    $failureMessage = "Could not refresh Configuration Manager update '$PackageName' ($PackageGuid) by provider key after $MaximumAttempts attempts. Last error: $lastError"
    if (-not $SuppressFailureStatus.IsPresent) {
        Write-DscStatus $failureMessage -Failure
    }
    throw $failureMessage
}

function Start-CmSiteUpdatePackageDownload {
    param(
        [Parameter(Mandatory)]$UpdatePackage,
        [ValidateRange(1, 20)][int]$MaximumAttempts = 5,
        [ValidateRange(0, 3600)][int]$RetrySeconds = 60
    )

    $packageGuid = "$($UpdatePackage.PackageGuid)"
    $packageName = "$($UpdatePackage.Name)"
    if (-not $packageGuid) {
        throw "Configuration Manager update '$packageName' has no PackageGuid"
    }

    $lastError = ''
    $lastFailureStage = ''
    $lastObservedState = "$($UpdatePackage.State)"
    for ($attempt = 1; $attempt -le $MaximumAttempts; $attempt++) {
        $attemptStage = 'provider refresh'
        try {
            $currentPackage = Get-CmSiteUpdateByPackageGuid -PackageGuid $packageGuid -PackageName $packageName -MaximumAttempts 1 -RetrySeconds 0 -SuppressFailureStatus
            $lastObservedState = "$($currentPackage.State)"
            if (-not $lastObservedState) {
                throw "Configuration Manager update '$packageName' ($packageGuid) has no provider State"
            }
            if ($lastObservedState -ne '327682') {
                Write-DscStatus "Configuration Manager update '$packageName' ($packageGuid) advanced to state $lastObservedState before the download invocation; skipping the duplicate request."
                return $currentPackage
            }
            $attemptStage = 'download invocation'
            $currentPackage | Invoke-CMSiteUpdateDownload -Force -WarningAction SilentlyContinue -ErrorAction Stop
            return $currentPackage
        }
        catch {
            $lastError = Format-CmUpdateErrorRecord -ErrorRecord $_
            $lastFailureStage = $attemptStage
            Write-DscStatus "WARNING: Configuration Manager update '$packageName' ($packageGuid, state=$lastObservedState) $attemptStage failed (attempt $attempt/$MaximumAttempts): $lastError"
            if ($attempt -lt $MaximumAttempts -and $RetrySeconds -gt 0) {
                Start-Sleep -Seconds $RetrySeconds
            }
        }
    }

    throw "Could not request the download for '$packageName' ($packageGuid, lastState=$lastObservedState) after $MaximumAttempts attempts. Last failure during $lastFailureStage`: $lastError"
}

function Start-CmSetupProcessWithBreadcrumb {
    param(
        [Parameter(Mandatory)][string]$BreadcrumbPath,
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$ArgumentList
    )

    $flagDir = Split-Path -Parent $BreadcrumbPath
    if (-not (Test-Path -LiteralPath $flagDir)) {
        New-Item -ItemType Directory -Path $flagDir -Force -ErrorAction Stop | Out-Null
    }
    Set-Content -LiteralPath $BreadcrumbPath -Value (Get-Date -Format 'o') -Force -ErrorAction Stop
    return Start-Process -FilePath $FilePath -ArgumentList $ArgumentList -Wait -PassThru -ErrorAction Stop
}

function Get-CmDatabaseProbeTargets {
    param(
        [Parameter(Mandatory)][string]$ListenerTarget,
        [bool]$InstallToAO,
        [AllowEmptyString()][string]$NodeName = '',
        [int]$NodePort = 1433
    )

    $targets = [Collections.Generic.List[string]]::new()
    $targets.Add($ListenerTarget)
    if ($InstallToAO -and $NodeName) {
        $nodeTarget = if ($NodePort -and $NodePort -ne 1433) { "$NodeName,$NodePort" } else { $NodeName }
        if (-not $targets.Contains($nodeTarget)) { $targets.Add($nodeTarget) }
    }
    return @($targets)
}

function Get-CmOdbcPreflightCandidates {
    param(
        [Parameter(Mandatory)][string]$Target,
        [bool]$MultiSubnet
    )

    $candidates = [Collections.Generic.List[object]]::new()
    if (-not $MultiSubnet) {
        $candidates.Add([pscustomobject]@{
                Driver = 'SQL Server'
                ConnectionString = "Driver={SQL Server};AutoTranslate=no;Server=$Target;Database=master;Trusted_Connection=yes;Encrypt=no;TrustServerCertificate=yes"
            })
    }
    $multiSubnetOption = if ($MultiSubnet) { ';MultiSubnetFailover=Yes' } else { '' }
    $candidates.Add([pscustomobject]@{
            Driver = 'ODBC Driver 18'
            # MemLabs does not bind a listener-SAN SQL certificate by default.
            # Match setup's non-secure probe and the other deployment probes.
            ConnectionString = "Driver={ODBC Driver 18 for SQL Server};AutoTranslate=no;Server=$Target;Database=master;Trusted_Connection=yes;Encrypt=no;TrustServerCertificate=yes$multiSubnetOption"
        })
    return @($candidates)
}

function Get-CmDatabaseStateForRetry {
    param(
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][string[]]$Targets,
        [AllowEmptyString()][string]$MultiSubnetTarget = ''
    )

    $state = [pscustomobject]@{ Reached = $false; Exists = $false; Target = ''; Error = '' }
    $reachedTargets = [Collections.Generic.List[string]]::new()
    $targetErrors = [Collections.Generic.List[string]]::new()
    foreach ($target in $Targets) {
        $connection = $null
        $targetReached = $false
        $targetExists = $false
        $targetError = ''
        try {
            $multiSubnetOption = if ($MultiSubnetTarget -and $target -ieq $MultiSubnetTarget) { ';MultiSubnetFailover=True' } else { '' }
            $connection = New-Object System.Data.SqlClient.SqlConnection "Data Source=$target;Initial Catalog=master;Integrated Security=True;Connect Timeout=10;Encrypt=False;TrustServerCertificate=True$multiSubnetOption"
            $connection.Open()
            $command = $connection.CreateCommand()
            $command.CommandText = 'SELECT COUNT(*) FROM sys.databases WHERE name = @n'
            $parameter = $command.Parameters.Add('@n', [System.Data.SqlDbType]::NVarChar, 128)
            $parameter.Value = $DatabaseName
            $databaseCount = $command.ExecuteScalar()
            if ($null -eq $databaseCount -or $databaseCount -is [DBNull]) {
                throw 'SQL database existence query returned no scalar value.'
            }
            if ($databaseCount -isnot [int] -or $databaseCount -lt 0) {
                throw "SQL database existence query returned an invalid scalar value of type '$($databaseCount.GetType().FullName)'."
            }
            $targetExists = ($databaseCount -gt 0)
            $targetReached = $true
        }
        catch { $targetError = $_.Exception.Message }
        finally {
            if ($connection) {
                try { $connection.Close() }
                catch {
                    $targetError = "SQL connection cleanup failed after the database query: $($_.Exception.Message)"
                    if (-not $targetExists) { $targetReached = $false }
                }
            }
        }
        if ($targetExists) {
            $state.Exists = $true
            $state.Reached = $true
            $state.Target = $target
            $state.Error = $targetError
            return $state
        }
        if ($targetReached) {
            $reachedTargets.Add($target)
        }
        else {
            $targetErrors.Add("$target`: $targetError")
        }
    }
    if ($Targets.Count -gt 0 -and $reachedTargets.Count -eq $Targets.Count) {
        $state.Reached = $true
        $state.Target = $reachedTargets -join ', '
    }
    elseif ($targetErrors.Count -gt 0) {
        $state.Error = $targetErrors -join '; '
    }
    else {
        $state.Error = 'No SQL database probe targets were supplied.'
    }
    return $state
}

function Repair-StaleCmSetupTypeForRetry {
    param(
        [Parameter(Mandatory)][string]$SiteCode,
        [Parameter(Mandatory)]$DatabaseState
    )

    if (-not $DatabaseState.Reached) {
        throw "Cannot prepare ConfigMgr setup retry because database state was not measured: $($DatabaseState.Error)"
    }
    if ($DatabaseState.Exists) {
        throw "Cannot prepare ConfigMgr setup retry while CM_$SiteCode exists on $($DatabaseState.Target)."
    }

    $setupPath = 'HKLM:\SOFTWARE\Microsoft\SMS\Setup'
    if (-not (Test-Path -Path $setupPath -ErrorAction Stop)) { return $false }
    $setupValues = Get-ItemProperty -Path $setupPath -ErrorAction Stop
    $setupTypeProperty = $setupValues.PSObject.Properties['Type']
    if ($null -eq $setupTypeProperty) { return $false }
    $setupType = $setupTypeProperty.Value
    if ($null -eq $setupType -or (([int]$setupType -band 0x0B) -eq 0)) { return $false }
    $blockers = [Collections.Generic.List[string]]::new()
    $services = [Collections.Generic.List[object]]::new()
    foreach ($serviceName in 'SMS_EXECUTIVE', 'SMS_SITE_COMPONENT_MANAGER') {
        try {
            $service = Get-Service -Name $serviceName -ErrorAction Stop
            if ($service) { $services.Add($service) }
        }
        catch [Microsoft.PowerShell.Commands.ServiceCommandException] {
            if (-not (Test-CmServiceNotFoundError -ErrorRecord $_)) {
                throw "Could not determine whether ConfigMgr service '$serviceName' remains: $($_.Exception.Message)"
            }
        }
        catch { throw "Could not determine whether ConfigMgr service '$serviceName' remains: $($_.Exception.Message)" }
    }
    if ($services.Count -gt 0) { $blockers.Add("services=$($services.Name -join ',')") }
    try {
        $site = Get-CimInstance -Namespace "root\SMS\Site_$SiteCode" -ClassName SMS_Site -ErrorAction Stop
        if ($site) { $blockers.Add("WMI=root\SMS\Site_$SiteCode") }
    }
    catch [Microsoft.Management.Infrastructure.CimException] {
        if ($_.Exception.NativeErrorCode.ToString() -ne 'InvalidNamespace') {
            throw "Could not determine whether ConfigMgr site WMI remains: $($_.Exception.Message)"
        }
    }
    catch { throw "Could not determine whether ConfigMgr site WMI remains: $($_.Exception.Message)" }
    foreach ($path in 'HKLM:\SOFTWARE\Microsoft\SMS\Operations\Management Server Role', 'HKLM:\SOFTWARE\Microsoft\SMS\Providers\Sites') {
        if (-not (Test-Path -Path $path -ErrorAction Stop)) { continue }
        try { $children = @(Get-ChildItem -Path $path -ErrorAction Stop) }
        catch { throw "Could not enumerate ConfigMgr installed-state registry path '$path': $($_.Exception.Message)" }
        if ($children.Count -gt 0) { $blockers.Add("registry=$path") }
    }
    if ($blockers.Count -gt 0) {
        throw "Refusing to clear stale ConfigMgr Setup Type=$setupType because installed-site markers remain: $($blockers -join '; ')"
    }

    Set-ItemProperty -Path $setupPath -Name 'Type' -Type DWord -Value 0 -ErrorAction Stop
    $verifiedType = Get-ItemPropertyValue -Path $setupPath -Name 'Type' -ErrorAction Stop
    if ([int]$verifiedType -ne 0) { throw "ConfigMgr Setup Type recovery did not take: expected 0, found $verifiedType." }
    return $true
}

# Read config json
$deployConfig = Get-Content $ConfigFilePath | ConvertFrom-Json

# Get required values from config
$DomainFullName = $deployConfig.parameters.domainName
$ThisMachineName = $deployConfig.parameters.ThisMachineName
$ThisVM = $deployConfig.virtualMachines | where-object { $_.vmName -eq $ThisMachineName }
$CurrentRole = $ThisVM.role
$psvms = $deployConfig.VirtualMachines | Where-Object { $_.Role -eq "Primary" -and $_.ParentSiteCode -eq $thisVM.SiteCode }
$PSVM = $deployConfig.virtualMachines | where-object { $_.vmName -eq $ThisVM.thisParams.Primary }

# Per-VM cmOptions wins over the rehydrated global so multi-hierarchy deploys
# (CAS hierarchy alongside a separate standalone Primary with differing
# version/OfflineSCP/UsePKI) pick this VM's own hierarchy settings.
$cmo = if ($ThisVM.cmOptions) { $ThisVM.cmOptions } else { $deployConfig.cmOptions }
$CM = if ($cmo.version -eq "tech-preview") { "CMTP" } else { "CMCB" }

# Read this VM's locale settings. The global values are retained for old configs.
$locale = if ($ThisVM.locale) { $ThisVM.locale } elseif ($deployConfig.domainDefaults.DefaultLocale) { $deployConfig.domainDefaults.DefaultLocale } elseif ($deployConfig.vmOptions.locale) { $deployConfig.vmOptions.locale } else { 'en-US' }
$cmLanguage = "ENG"
if ($locale -and $locale -ne "en-US") {
    $localeSettings = if ($ThisVM.localeSettings) { $ThisVM.localeSettings } else { $deployConfig.vmOptions.localeSettings }
    if (-not $localeSettings) {
        $localeConfigPath = "C:\staging\locale\_localeConfig.json"
        $localeConfig = Get-Content -Path $localeConfigPath -Force -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $localeSettings = $localeConfig.$locale
    }
    $cmLanguage = $localeSettings.CMLanguage

    # Falling back to ENG if invalid language was set
    if ($cmLanguage.Length -ne 3) {
        $cmLanguage = "ENG"
    }
}

# Set scenario
$scenario = "Standalone"
if ($ThisVM.role -eq "CAS" -or $ThisVM.parentSiteCode) { $scenario = "Hierarchy" }
Write-DscStatus "InstallAndUpdateSCCM.ps1 Scenario $scenario"
# Set Install Dir
$SMSInstallDir = "C:\Program Files\Microsoft Configuration Manager"
if ($ThisVM.cmInstallDir) {
    $SMSInstallDir = $ThisVM.cmInstallDir
}

# SQL FQDN
$installToAO = $false

$installToAO = $false
if ($ThisVM.remoteSQLVM) {
    $sqlServerName = $ThisVM.remoteSQLVM
    $SQLVM = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $sqlServerName }
    $sqlInstanceName = $SQLVM.sqlInstanceName
    if ($SQLVM.sqlPort) {
        $sqlPort = $SQLVM.sqlPort
    }
    else {
        $sqlPort = 1433
    }
    $sqlNode1Port = $sqlPort
    if ($SQLVM.AlwaysOnListenerName) {
        $installToAO = $true
        $sqlServerName = $SQLVM.AlwaysOnListenerName
        $sqlNode1 = $SQLVM.VMName
        $sqlNode2 = $SQLVM.OtherNode
        $SQLNode2VM = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $sqlNode2 }
        $sqlNode2Port = if ($SQLNode2VM.sqlPort) { $SQLNode2VM.sqlPort } else { $sqlNode1Port }
        $sqlAOGroupName = $SQLVM.AlwaysOnGroupName
        $agBackupShare = $SQLVM.thisParams.SQLAO.BackupShareFQ
        $sqlPort = $SQLVM.thisParams.SQLAO.SQLAOPort
    }
}
else {
    $sqlServerName = $env:COMPUTERNAME
    $sqlInstanceName = $ThisVM.sqlInstanceName
    if ($ThisVM.sqlPort) {
        $sqlPort = $ThisVM.sqlPort
    }
    else {
        $sqlPort = 1433
    }
}

# Set Site Code
if ($ThisVM.siteCode) {
    $SiteCode = $ThisVM.siteCode
}

# Create $CM and redist dir before we create the INI
if (!(Test-Path C:\$CM\Redist)) {
    New-Item C:\$CM\Redist -ItemType directory | Out-Null
}

# Read Actions file

$ConfigurationFile = Join-Path -Path $LogPath -ChildPath "ScriptWorkflow.json"
$Configuration = Get-Content -Path $ConfigurationFile | ConvertFrom-Json

$sqlAoMaxDopParameters = $null
$sqlAoPolicyRequested = $false
if ($installToAO) {
    $sqlAoMaxDopParameters = @{
        Node1 = $sqlNode1; Node2 = $sqlNode2
        Node1Port = "$sqlNode1Port"; Node2Port = "$sqlNode2Port"
    }
    $contextSql = @($deployConfig.virtualMachines | Where-Object {
            $_.vmName -in @($sqlNode1, $sqlNode2) -and (Test-MemLabsWorkflowContextOnlyVM -VM $_)
        })
    $sqlAoPolicyRequested = $contextSql.Count -eq 0
    if ($sqlAoPolicyRequested -and -not (Set-SqlAoLabMaxDop @sqlAoMaxDopParameters)) { return }
    if (-not $sqlAoPolicyRequested) { Write-DscStatus 'Existing SQLAO MAXDOP policy is preserved; SQL baseline changes were not requested.' }
}

# Reset upgrade action (in case called again in add to existing scenario), but not if already completed
if ($Configuration.UpgradeSCCM.Status -ne 'Completed') {
    $Configuration.UpgradeSCCM.Status = 'NotStart'
    $Configuration.UpgradeSCCM.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
}

# On re-entry, Status='Running' means the prior attempt did not reach the
# 'Completed' write. The runner may have been interrupted, or setup.exe may
# have returned a fatal error. What's safe to do next depends on which sub-step
# was active:
#
#   * setupdl.exe (the pre-req downloader) is idempotent -- it has its own
#     two-successes-in-a-row verification loop and will quickly re-verify
#     already-downloaded files. Safe to re-run.
#   * setup.exe before it creates the site database: nothing of substance
#     committed yet (no CM_<sitecode> on the SQL server). Safe to re-run.
#   * setup.exe after the CM_<sitecode> database exists: partial install
#     state lives in SQL and on disk; re-running setup.exe is unsafe and
#     the supported recovery is to restore the Phase 8 checkpoint on this
#     VM.
#
# Two breadcrumbs disambiguate:
#   $setupExeStartedFlag: written just before Start-Process setup.exe.
#   CM_<SiteCode> database on $sqlServerName\$sqlInstanceName: probed via
#     a short-timeout System.Data.SqlClient query against sys.databases.
#
# Decision matrix on Status='Running' re-entry:
#   flag absent                      -> setupdl/ini phase, reset to NotStart
#   flag present + DB absent         -> setup.exe failed early, reset
#   flag present + DB present        -> fail loudly, demand checkpoint
#   flag present + SQL unreachable   -> fail loudly (conservative; can't
#                                       confirm DB state, assume worst)
$setupExeStartedFlag = 'C:\staging\DSC\InstallSCCM.setupexe.started'
if ($Configuration.InstallSCCM.Status -eq 'Running') {

    $resetReason = $null      # if set, we will reset to NotStart
    $failReason = $null      # if set, we will Write-DscStatus -Failure and return

    if (-not (Test-Path $setupExeStartedFlag)) {
        $resetReason = "setup.exe breadcrumb absent -- prior attempt was killed before setup.exe launched (still in setupdl or earlier)."
    }
    else {
        # Breadcrumb present. Probe the site DB to decide whether setup.exe
        # got far enough to do real damage.
        $cmDbName = "CM_$SiteCode"
        if ($sqlInstanceName -and $sqlInstanceName -ine 'MSSQLSERVER') {
            $sqlDataSource = "$sqlServerName\$sqlInstanceName"
        }
        else {
            $sqlDataSource = $sqlServerName
        }
        if ($sqlPort -and $sqlPort -ne 1433) {
            $sqlDataSource = "$sqlServerName,$sqlPort"
        }

        # For SQLAO, if the listener fails try the actual SQL node which has
        # a real computer account and works with Integrated Auth.
        $sqlProbeTargets = @(Get-CmDatabaseProbeTargets -ListenerTarget $sqlDataSource -InstallToAO $installToAO -NodeName $sqlNode1 -NodePort $sqlNode1Port)

        Write-DscStatus "InstallSCCM.Status='Running' on re-entry with setup.exe breadcrumb present. Probing for database [$cmDbName] (targets: $($sqlProbeTargets -join ', ')) to decide whether retry is safe..."

        $probeReached = $false
        $probeDbExists = $false
        $probeError = $null
        $multiSubnetTarget = if ($installToAO -and $SQLVM.thisParams.SQLAO.MultiSubnetFailover) { $sqlDataSource } else { '' }
        $databaseState = Get-CmDatabaseStateForRetry -DatabaseName $cmDbName -Targets $sqlProbeTargets -MultiSubnetTarget $multiSubnetTarget
        $probeDbExists = $databaseState.Exists
        $probeReached = $databaseState.Reached
        $probeError = $databaseState.Error
        if ($databaseState.Target) { $sqlDataSource = $databaseState.Target }

        if (-not $probeReached) {
            $failReason = "setup.exe breadcrumb present but SQL probe failed (tried: $($sqlProbeTargets -join ', ')): $probeError. Cannot confirm whether [$cmDbName] exists; refusing to retry blind. Restore the Phase 8 checkpoint on this VM and re-run the deployment. See C:\ConfigMgrSetup.log for how far the prior attempt got."
        }
        elseif ($probeDbExists) {
            $failReason = "setup.exe breadcrumb present and [$cmDbName] already exists on [$sqlDataSource] -- the prior setup.exe attempt left a partial site database. setup.exe cannot be safely re-run against a partial install. Restore the Phase 8 checkpoint on this VM and re-run the deployment. See C:\ConfigMgrSetup.log for how far the prior attempt got."
        }
        else {
            $resetReason = "setup.exe breadcrumb present but [$cmDbName] does not exist on [$sqlDataSource] -- prior setup.exe attempt failed before creating the site database, so no install state was committed. Safe to retry."
            try {
                if (Repair-StaleCmSetupTypeForRetry -SiteCode $SiteCode -DatabaseState $databaseState) {
                    $resetReason += " Cleared stale HKLM:\SOFTWARE\Microsoft\SMS\Setup\Type after verifying no ConfigMgr services, site WMI, server-role keys, or provider-site keys remain."
                }
            }
            catch {
                $failReason = "Database [$cmDbName] is absent, but stale local ConfigMgr setup state could not be safely recovered: $($_.Exception.Message)"
            }
        }
    }

    if ($failReason) {
        Write-DscStatus $failReason -Failure
        return
    }

    # Otherwise reset and fall through to the install block.
    Write-DscStatus "InstallSCCM.Status='Running' on re-entry: $resetReason Resetting to 'NotStart' so setupdl + setup.exe re-run from a clean state."
    # Clear the breadcrumb so the next attempt starts from a clean state.
    if (Test-Path $setupExeStartedFlag) {
        Remove-Item -Path $setupExeStartedFlag -Force -ErrorAction SilentlyContinue
    }
    $Configuration.InstallSCCM.Status = 'NotStart'
    $Configuration.InstallSCCM.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
}

# Ground truth check: if Status='Completed' from a prior deploy, verify that
# ConfigMgr is actually installed (registry key present AND site database
# exists).  On redeploy the VM may be rebuilt but ScriptWorkflow.json
# survives, causing us to skip the install even though CM is gone.
if ($Configuration.InstallSCCM.Status -eq 'Completed') {

    $regPresent = $false
    $identificationPath = 'HKLM:\SOFTWARE\Microsoft\SMS\Identification'
    if (Test-Path -LiteralPath $identificationPath) {
        try {
            $identification = Get-ItemProperty -LiteralPath $identificationPath -ErrorAction Stop
            $siteCodeProperty = $identification.PSObject.Properties['Site Code']
            if ($siteCodeProperty -and $siteCodeProperty.Value) { $regPresent = $true }
        }
        catch { }
    }

    # If registry says CM is installed, try WMI first. The SMS Provider uses
    # CM's own SQL connection (with proper SPNs/auth) so it works reliably
    # with SQLAO listeners where raw System.Data.SqlClient can fail due to
    # Kerberos issues against the listener VNN.
    $siteHealthy = $false
    $wmiSiteError = $null
    if ($regPresent) {
        # After a reboot the SMS Provider can take a few minutes to register its
        # namespace, so one miss is not an answer. A site that finished setup
        # always has root\SMS\Site_<code>; one that died in Init_Database never does.
        # 15x30s matches Get-SMSProvider's own 450s budget, so this gate can never
        # reject a site that the provider wait further down would have accepted.
        for ($wmiTry = 1; $wmiTry -le 15; $wmiTry++) {
            try {
                $wmiSite = Get-CimInstance -Namespace "root\SMS\Site_$SiteCode" -Class "SMS_Site" -ErrorAction Stop
                if ($wmiSite) {
                    $siteHealthy = $true
                    Write-DscStatus "InstallSCCM.Status='Completed' -- WMI confirms site $SiteCode is operational (SMS_Site present, attempt $wmiTry)"
                    break
                }
            }
            catch {
                $wmiSiteError = $_.Exception.Message
            }
            if ($wmiTry -eq 1) {
                Write-DscStatus "Registry present but WMI SMS_Site check failed: $wmiSiteError. Retrying for up to 7 min before falling back to the SQL probe..."
            }
            if ($wmiTry -lt 15) { Start-Sleep -Seconds 30 }
        }
        if (-not $siteHealthy) {
            Write-DscStatus "WMI SMS_Site for site $SiteCode never appeared after 15 attempts (last error: $wmiSiteError). Falling back to SQL probe..."
        }
    }

    if (-not $siteHealthy) {
        # Either registry is missing or WMI failed. Fall back to direct SQL probe.
        $dbExists = $false
        $sqlReachable = $false
        $cmDbName = "CM_$SiteCode"
        if ($sqlInstanceName -and $sqlInstanceName -ine 'MSSQLSERVER') {
            $sqlDataSource = "$sqlServerName\$sqlInstanceName"
        }
        else {
            $sqlDataSource = $sqlServerName
        }
        if ($sqlPort -and $sqlPort -ne 1433) {
            $sqlDataSource = "$sqlServerName,$sqlPort"
        }

        # For SQLAO, if the listener fails try the actual SQL node name which
        # has a real computer account and works with Integrated Auth.
        $sqlProbeTargets = @(Get-CmDatabaseProbeTargets -ListenerTarget $sqlDataSource -InstallToAO $installToAO -NodeName $sqlNode1 -NodePort $sqlNode1Port)

        foreach ($probeTarget in $sqlProbeTargets) {
            try {
                $multiSubnetOption = if ($installToAO -and $SQLVM.thisParams.SQLAO.MultiSubnetFailover -and $probeTarget -ieq $sqlDataSource) { ';MultiSubnetFailover=True' } else { '' }
                $cs = "Data Source=$probeTarget;Initial Catalog=master;Integrated Security=True;Connect Timeout=10;Encrypt=False;TrustServerCertificate=True$multiSubnetOption"
                $conn = New-Object System.Data.SqlClient.SqlConnection $cs
                $conn.Open()
                try {
                    $cmd = $conn.CreateCommand()
                    $cmd.CommandText = "SELECT COUNT(*) FROM sys.databases WHERE name = @n"
                    $p = $cmd.Parameters.Add('@n', [System.Data.SqlDbType]::NVarChar, 128)
                    $p.Value = $cmDbName
                    [int]$probeCount = $cmd.ExecuteScalar()
                    $dbExists = ($probeCount -gt 0)
                    $sqlReachable = $true
                    $sqlDataSource = $probeTarget
                }
                finally {
                    $conn.Close()
                }
                break  # connected successfully, stop trying
            }
            catch {
                Write-DscStatus "SQL probe of [$probeTarget] for [$cmDbName] failed: $($_.Exception.Message)"
            }
        }

        # Decision matrix (only reached when SMS_Site could NOT be read, so a
        # completed install has already been ruled out by the strongest oracle):
        #   db=Y                    -> FAIL, partial/corrupt install needs checkpoint
        #   db=N  sql=Y             -> safe retry, nothing committed
        #   any   sql=N             -> FAIL, can't confirm state
        if (-not $sqlReachable) {
            Write-DscStatus "InstallSCCM.Status='Completed' but SQL is unreachable (tried: $($sqlProbeTargets -join ', ')). Cannot confirm whether [$cmDbName] exists; refusing to retry blind. Check SQL connectivity or restore the Phase 8 checkpoint." -Failure
            return
        }
        elseif ($dbExists) {
            # Setup writes SMS\Identification and creates CM_<site> early, so a
            # present registry key proves nothing about how far it got.
            $partialDetail = if ($regPresent) {
                "registry key SMS\Identification is present and [$cmDbName] exists on [$sqlDataSource], but the site's WMI namespace root\SMS\Site_$SiteCode does not -- setup.exe committed the database and then died before the site came up"
            }
            else {
                "registry key SMS\Identification is missing while [$cmDbName] exists on [$sqlDataSource]"
            }
            Write-DscStatus "InstallSCCM.Status='Completed' but $partialDetail. This is a partial/corrupt install; setup.exe cannot be safely re-run over it. Restore the Phase 8 checkpoint on this VM (or drop [$cmDbName] from every replica) and re-run the deployment. See C:\ConfigMgrSetup.log for how far the prior attempt got." -Failure
            return
        }
        else {
            # DB absent (with or without registry) — safe to re-install.
            $missing = @()
            if (-not $regPresent) { $missing += "registry key SMS\Identification" }
            $missing += "database [$cmDbName] on [$sqlDataSource]"
            Write-DscStatus "InstallSCCM.Status='Completed' but CM is not actually installed (missing: $($missing -join ', ')). Resetting to 'NotStart' for re-install."
            if (Test-Path $setupExeStartedFlag) {
                Remove-Item -Path $setupExeStartedFlag -Force -ErrorAction SilentlyContinue
            }
            $Configuration.InstallSCCM.Status = 'NotStart'
            $Configuration.InstallSCCM.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
            Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
        }
    }
}

if ($Configuration.InstallSCCM.Status -ne "Completed" -and $Configuration.InstallSCCM.Status -ne "Running") {

    $cmDbName = "CM_$SiteCode"
    if ($sqlInstanceName -and $sqlInstanceName -ine 'MSSQLSERVER') { $sqlDataSource = "$sqlServerName\$sqlInstanceName" }
    else { $sqlDataSource = $sqlServerName }
    if ($sqlPort -and $sqlPort -ne 1433) { $sqlDataSource = "$sqlServerName,$sqlPort" }
    $sqlProbeTargets = @(Get-CmDatabaseProbeTargets -ListenerTarget $sqlDataSource -InstallToAO $installToAO -NodeName $sqlNode1 -NodePort $sqlNode1Port)
    $multiSubnetTarget = if ($installToAO -and $SQLVM.thisParams.SQLAO.MultiSubnetFailover) { $sqlDataSource } else { '' }
    $preLaunchDatabaseState = Get-CmDatabaseStateForRetry -DatabaseName $cmDbName -Targets $sqlProbeTargets -MultiSubnetTarget $multiSubnetTarget
    try {
        if (Repair-StaleCmSetupTypeForRetry -SiteCode $SiteCode -DatabaseState $preLaunchDatabaseState) {
            Write-DscStatus "Cleared stale HKLM:\SOFTWARE\Microsoft\SMS\Setup\Type before setup launch after verifying [$cmDbName] absent and no ConfigMgr services, site WMI, server-role keys, or provider-site keys remain."
        }
    }
    catch {
        Write-DscStatus "ConfigMgr pre-launch stale-state recovery refused: $($_.Exception.Message)" -Failure
        return
    }

    # Set Install action as Running
    $Configuration.InstallSCCM.Status = 'Running'
    $Configuration.InstallSCCM.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile

    # Ensure CM files were downloaded
    $cmsourcepath = "c:\$CM"
    if (!(Test-Path $cmsourcepath)) {
        Write-DscStatus "$CM Does not exist. Failed." -Failure
        return
    }

    Write-DscStatus "Creating $scenario.ini file" # Standalone or Hierarchy
    $CMINIPath = "c:\$CM\$scenario.ini"

    $cmini = @'
[Identification]
Action=%InstallAction%
Preview=0

[Options]
ProductID=%ProductID%
SiteCode=%SiteCode%
SiteName=%SiteName%
SMSInstallDir=%InstallDir%
SDKServer=%MachineFQDN%
RoleCommunicationProtocol=HTTPorHTTPS
ClientsUsePKICertificate=0
PrerequisiteComp=1
PrerequisitePath=C:\%CM%\REdist
MobileDeviceLanguage=0
AdminConsole=1
JoinCEIP=0
%AddServerLanguages%
%AddClientLanguages%

[SQLConfigOptions]
SQLServerName=%SQLMachineFQDN%
DatabaseName=%SQLInstance%CM_%SiteCode%
SQLServerPort=%SqlPort%
SQLSSBPort=4022

AGBackupShare=

[CloudConnectorOptions]
CloudConnector=1
CloudConnectorServer=%MachineFQDN%
UseProxy=0
ProxyName=
ProxyPort=

[SystemCenterOptions]
SysCenterId=

[HierarchyExpansionOption]

[SABranchOptions]
SAActive=1
CurrentBranch=1
'@

    # Get SQL instance info
    #$inst = (get-itemproperty 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server').InstalledInstances[0]
    #$p = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL').$inst
    #$sqlinfo = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$p\$inst"

    # Set ini values
    $installAction = if ($CurrentRole -eq "CAS") { "InstallCAS" } else { "InstallPrimarySite" }
    $productID = "EVAL"

    if ($CM -ne "CMTP") {
        if (-not $($cmo.EVALVersion)) {
            if ($($deployConfig.parameters.ProductID)) {
                $productID = $($deployConfig.parameters.ProductID)
            }
        }
    }
    $cmini = $cmini.Replace('%ProductID%', $productID)
    $cmini = $cmini.Replace('%InstallAction%', $installAction)
    $cmini = $cmini.Replace('%InstallDir%', $SMSInstallDir)
    $cmini = $cmini.Replace('%MachineFQDN%', "$env:computername.$DomainFullName")
    $cmini = $cmini.Replace('%SQLMachineFQDN%', "$sqlServerName.$DomainFullName")
    $cmini = $cmini.Replace('%SqlPort%', $sqlPort)
    $cmini = $cmini.Replace('%SiteCode%', $SiteCode)
    # $cmini = $cmini.Replace('%SQLDataFilePath%', $sqlinfo.DefaultData)
    # $cmini = $cmini.Replace('%SQLLogFilePath%', $sqlinfo.DefaultLog)
    $cmini = $cmini.Replace('%CM%', $CM)

    if ($($cmo.InstallSCP) -eq $false) {
        $cmini = $cmini.Replace('CloudConnector=1', "CloudConnector=0")
    }

    if ($($cmo.OfflineSCP) -eq $true) {
        $cmini = $cmini.Replace('CloudConnector=1', "CloudConnector=0")
    }

    if ($installToAO) {
        $cmini = $cmini.Replace('AGBackupShare=', "AGBackupShare=$agBackupShare")
    }

    if ($deployConfig.parameters.SysCenterId) {
        $cmini = $cmini.Replace('SysCenterId=', "SysCenterId=$($deployConfig.parameters.SysCenterId)")
    }

    # Remove items not needed on CAS
    if ($installAction -eq "InstallCAS") {
        $cmini = $cmini.Replace('RoleCommunicationProtocol=HTTPorHTTPS', "")
        $cmini = $cmini.Replace('ClientsUsePKICertificate=0', "")
    }

    # Set site name
    if ($CM -eq "CMTP") {
        $cmini = $cmini.Replace('%SiteName%', "ConfigMgr Tech Preview")
        $cmini = $cmini.Replace('Preview=0', "Preview=1")
    }
    else {
        $cmini = $cmini.Replace('Preview=0', "")
        if ($installAction -eq "InstallCAS") {
            if (-not [string]::IsNullOrWhiteSpace($ThisVM.siteName)) {
                $cmini = $cmini.Replace('%SiteName%', $ThisVM.siteName)
            }
            else {
                $cmini = $cmini.Replace('%SiteName%', "ConfigMgr CAS")
            }
        }
        else {
            if (-not [string]::IsNullOrWhiteSpace($ThisVM.siteName)) {
                $cmini = $cmini.Replace('%SiteName%', $ThisVM.siteName)
            }
            else {
                $cmini = $cmini.Replace('%SiteName%', "ConfigMgr Primary Site")
            }
        }
    }

    if ($sqlInstanceName -ieq "MSSQLSERVER" -or $installToAO) {
        $cmini = $cmini.Replace('%SQLInstance%', "")
    }
    else {
        $tinstance = $sqlInstanceName.ToUpperInvariant() + "\"
        $cmini = $cmini.Replace('%SQLInstance%', $tinstance)
    }

    # Set language
    if ($cmLanguage -ne "ENG") {
        $cmini = $cmini.Replace('%AddServerLanguages%', "AddServerLanguages=${cmLanguage}")
        $cmini = $cmini.Replace('%AddClientLanguages%', "AddClientLanguages=${cmLanguage}")
    }
    else {
        $cmini = $cmini.Replace('%AddServerLanguages%', '')
        $cmini = $cmini.Replace('%AddClientLanguages%', '')
    }

    # Write Setup entry, which causes the job on host to overwrite status with entries from ConfigMgrSetup.log
    Write-DscStatusSetup

    #Setup Downloader

    $CMDir = "c:\$CM"
    $CMDirnew = Join-Path $CMDir "cd.retail"
    if (Test-Path $CMDirnew -PathType Container) {
        $CMDir = $CMDirnew
    }
    else {
        $CMDirnew = Join-Path $CMDir "cd.retail.LN"
        if (Test-Path $CMDirnew -PathType Container) {
            $CMDir = $CMDirnew
        }
        else {
            $CMDirnew = Join-Path $CMDir "cd.preview"
            if (Test-Path $CMDirnew -PathType Container) {
                $CMDir = $CMDirnew
            }
        }
    }

    # Prefer the mounted CM ISO (DVD) when present. The host mounts the CM ISO on
    # this site server's DVD right before Phase 8 (Mount-CmIsoForPhase), so we run
    # setupdl.exe + setup.exe DIRECTLY off the read-only media instead of a
    # create-time copy under C:\CMCB. The C:\CMCB\cd.retail* resolution above is
    # the fallback for URL-download CM versions (DownloadSCCM extracts there).
    # $CMDir has no trailing slash so "$CMDir\SMSSETUP\..." stays a valid path.
    $cmDvd = Get-Volume | Where-Object { $_.DriveType -eq 'CD-ROM' -and $_.DriveLetter } | Where-Object {
        Test-Path ("$($_.DriveLetter):\SMSSETUP\BIN\X64\Setup.exe")
    } | Select-Object -First 1
    if ($cmDvd) {
        $CMDir = "$($cmDvd.DriveLetter):"
        Write-DscStatus "Installing ConfigMgr from mounted ISO on drive $CMDir"
    }

    $CMBin = "$CMDir\SMSSETUP\BIN\X64"
    $CMSetupDL = "$CMBin\Setupdl.exe"
    $CMRedist = "C:\$CM\REdist"
    $CMLog = "C:\ConfigMgrSetup.log"

    Write-DscStatus "Starting Pre-Req Download using $CMSetupDL /NOUI $CMRedist"

    # If the Phase 3 "ScriptWorkflow Download" pre-warm task is still
    # registered/running, stop it and kill any setupdl.exe it left behind so
    # our own download below is the only setupdl writing to $CMRedist / $CMLog.
    # The pre-warm only populates REdist (idempotent); whatever it finished
    # persists on disk and this run just verifies it -- which is fast.
    Stop-CMSetupPrereqPrewarm

    # The setupdl loop is single-sourced in ScriptFunctions.ps1 so this path
    # and the Phase 3 pre-warm (ScriptWorkflow.ps1 -DownloadOnly) stay in sync.
    $dlOk = Invoke-CMSetupPrereqDownload -CMSetupDL $CMSetupDL -CMRedist $CMRedist -CMLog $CMLog -MaxTries 20
    if (-not $dlOk) {
        Write-DscStatus "Pre-Req Downloading failed after 20 tries. see $CMLog" -Failure
        # Set Status to not 'Running' so it can run again.
        $Configuration.InstallSCCM.Status = 'Failed'
        $Configuration.InstallSCCM.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
        Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
        return
    }

    # Create ini
    $cmini > $CMINIPath

    # Install CM
    $CMInstallationFile = "$CMDir\SMSSETUP\BIN\X64\Setup.exe"
    $CMFileVersion = Get-Item -Path $CMInstallationFile -ErrorAction SilentlyContinue

    # Pre-flight: verify SQL connectivity using the FQDN with Integrated Auth
    # before launching setup.exe. Setup.exe uses the FQDN for Kerberos auth
    # which requires DNS resolution. LLMNR/NetBIOS won't work.
    #
    # Known failure mode: SQLAO listener DNS A record missing — the cluster
    # service was supposed to register it but didn't. We detect this, attempt
    # to register the record ourselves, and retry the connection.
    if ($sqlServerName -ne $env:COMPUTERNAME) {
        $sqlFQDN = "$sqlServerName.$DomainFullName"
        $sqlTarget = $sqlFQDN
        if ($sqlPort -and $sqlPort -ne 1433) {
            $sqlTarget = "$sqlFQDN,$sqlPort"
        }

        # Step 1: Verify DNS resolves the SQL server FQDN.
        # If missing (common for SQLAO listeners), escalate through:
        #   a) Force AD replication (record may exist but not replicated to our DC)
        #   b) Bounce the cluster Network Name resource (makes cluster re-register DNS)
        #   c) Register the A record directly on the DC as last resort
        $dnsOk = $false
        $clusterBounced = $false
        for ($dnsTry = 1; $dnsTry -le 3; $dnsTry++) {
            try {
                Clear-DnsClientCache -ErrorAction SilentlyContinue
                $dnsResult = @(Resolve-DnsName -Name $sqlFQDN -Type A -ErrorAction Stop)
                if ($dnsResult.Count -gt 0) {
                    $dnsOk = $true
                    Write-DscStatus "SQL pre-flight DNS: '$sqlFQDN' resolves to $($dnsResult.IPAddress -join ', ')"
                    break
                }
            }
            catch {
                Write-DscStatus "SQL pre-flight DNS: attempt $dnsTry/3 — '$sqlFQDN' not resolvable: $($_.Exception.Message)"
            }
            if (-not $dnsOk -and $installToAO) {
                # Discover ALL DCs for replication
                $allDCs = @(Get-ADDomainController -Filter * -ErrorAction SilentlyContinue | Select-Object -ExpandProperty HostName)
                $dcName = $null
                if ($allDCs.Count -gt 0) {
                    $dcName = $allDCs[0]
                }
                else {
                    $gpHistoryPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\History'
                    $dcName = $null
                    if (Test-Path -LiteralPath $gpHistoryPath) {
                        try {
                            $gpHistory = Get-ItemProperty -LiteralPath $gpHistoryPath -ErrorAction Stop
                            $dcNameProperty = $gpHistory.PSObject.Properties['DCName']
                            if ($dcNameProperty) { $dcName = $dcNameProperty.Value }
                        }
                        catch { }
                    }
                    if ($dcName) { $dcName = $dcName.TrimStart('\\') }
                    $dcCandidates = @($dcName, ("$env:LOGONSERVER".TrimStart('\\')) | Where-Object { $_ })
                    try {
                        $dcCandidates += @(Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$DomainFullName" -Type SRV -ErrorAction Stop |
                                Where-Object { $_.NameTarget } |
                                Sort-Object Priority, @{ Expression = 'Weight'; Descending = $true } |
                                ForEach-Object { "$($_.NameTarget)".TrimEnd('.') })
                    }
                    catch {}
                    $allDCs = @($dcCandidates | Where-Object { $_ } | Select-Object -Unique)
                    $dcName = $allDCs | Select-Object -First 1
                }
                if (-not $dcName) {
                    Write-DscStatus "SQL pre-flight DNS: no domain controller could be discovered from AD, Group Policy history, LOGONSERVER, or DNS SRV records; retrying DNS resolution."
                    Start-Sleep -Seconds 5
                    continue
                }
                $dcShortNames = @($allDCs | ForEach-Object { ($_ -split '\.')[0] })

                # Attempt a) Force AD replication — the record may already exist
                # on one DC but not yet replicated to the one this VM queries.
                if ($dnsTry -eq 1) {
                    Write-DscStatus "SQL pre-flight DNS: forcing AD replication across $($allDCs.Count) DC(s)"
                    try {
                        Invoke-CommandWithTimeout -ComputerName $dcName -TimeoutSec 120 -ScriptBlock {
                            param($dcNames)
                            $dcNames | ForEach-Object { repadmin /syncall $_ /AdeP 2>&1 | Out-Null }
                        } -ArgumentList (,$dcShortNames)
                        Start-Sleep -Seconds 5
                        Clear-DnsClientCache -ErrorAction SilentlyContinue
                    }
                    catch {
                        Write-DscStatus "SQL pre-flight DNS: replication attempt failed: $($_.Exception.Message)"
                    }
                }

                # Attempt b) Bounce the listener's cluster Network Name resource
                # on the SQLAO node — this makes the cluster service re-register
                # its DNS records. The CAS doesn't have FailoverClusters, so run
                # via Invoke-Command on the SQLAO node.
                if ($dnsTry -eq 2 -and $sqlNode1) {
                    Write-DscStatus "SQL pre-flight DNS: bouncing cluster Network Name for '$sqlServerName' on $sqlNode1"
                    try {
                        Invoke-CommandWithTimeout -ComputerName $sqlNode1 -TimeoutSec 90 -ScriptBlock {
                            param($listenerName)
                            Import-Module FailoverClusters -ErrorAction SilentlyContinue
                            $nnRes = Get-ClusterResource -ErrorAction SilentlyContinue |
                                Where-Object { $_.ResourceType -eq 'Network Name' -and $_.OwnerGroup -eq $listenerName }
                            if ($nnRes) {
                                $nnRes | Stop-ClusterResource -ErrorAction SilentlyContinue
                                Start-Sleep -Seconds 3
                                $nnRes | Start-ClusterResource -ErrorAction SilentlyContinue
                                Start-Sleep -Seconds 5
                            }
                        } -ArgumentList $sqlServerName
                        $clusterBounced = $true
                        # Force replication again after the cluster re-registered
                        Invoke-CommandWithTimeout -ComputerName $dcName -TimeoutSec 120 -ScriptBlock {
                            param($dcNames)
                            $dcNames | ForEach-Object { repadmin /syncall $_ /AdeP 2>&1 | Out-Null }
                        } -ArgumentList (,$dcShortNames)
                        Start-Sleep -Seconds 5
                        Clear-DnsClientCache -ErrorAction SilentlyContinue
                    }
                    catch {
                        Write-DscStatus "SQL pre-flight DNS: cluster bounce failed: $($_.Exception.Message)"
                    }
                }

                # Attempt c) Register the A record directly as last resort.
                if ($dnsTry -eq 3) {
                    try {
                        $agIPAddr = $null
                        # Try Get-ClusterResource on the SQLAO node to find the listener IP
                        if ($sqlNode1) {
                            $agIPAddr = Invoke-CommandWithTimeout -ComputerName $sqlNode1 -TimeoutSec 60 -ScriptBlock {
                                param($listenerName)
                                Import-Module FailoverClusters -ErrorAction SilentlyContinue
                                $ipRes = Get-ClusterResource -ErrorAction SilentlyContinue |
                                    Where-Object { $_.ResourceType -eq 'IP Address' -and $_.OwnerGroup -eq $listenerName } |
                                    Select-Object -First 1
                                if ($ipRes) {
                                    return ($ipRes | Get-ClusterParameter -Name Address -ErrorAction SilentlyContinue).Value
                                }
                            } -ArgumentList $sqlServerName
                        }
                        # Fallback: resolve the short name via NetBIOS/LLMNR
                        if (-not $agIPAddr) {
                            $shortResolve = [System.Net.Dns]::GetHostAddresses($sqlServerName) |
                                Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
                            if ($shortResolve) { $agIPAddr = $shortResolve.IPAddressToString }
                        }
                        if ($agIPAddr) {
                            Write-DscStatus "SQL pre-flight DNS: registering A record '$sqlServerName' -> $agIPAddr on DC '$dcName'"
                            Invoke-CommandWithTimeout -ComputerName $dcName -TimeoutSec 60 -ScriptBlock {
                                param($zone, $name, $ip)
                                # Remove any stale record first, then add fresh
                                $existing = Get-DnsServerResourceRecord -ZoneName $zone -Name $name -RRType A -ErrorAction SilentlyContinue
                                if (-not $existing) {
                                    Add-DnsServerResourceRecordA -ZoneName $zone -Name $name -IPv4Address $ip -ErrorAction Stop
                                }
                            } -ArgumentList $DomainFullName, $sqlServerName, $agIPAddr
                            # Force replication after registration
                            if ($allDCs.Count -gt 1) {
                                Invoke-CommandWithTimeout -ComputerName $dcName -TimeoutSec 120 -ScriptBlock {
                                    param($dcNames)
                                    $dcNames | ForEach-Object { repadmin /syncall $_ /AdeP 2>&1 | Out-Null }
                                } -ArgumentList (,$dcShortNames)
                            }
                            Start-Sleep -Seconds 5
                            Clear-DnsClientCache -ErrorAction SilentlyContinue
                        }
                        else {
                            Write-DscStatus "SQL pre-flight DNS: could not determine listener IP for registration"
                        }
                    }
                    catch {
                        Write-DscStatus "SQL pre-flight DNS: could not register A record: $($_.Exception.Message)"
                    }
                }
            }
            if ($dnsTry -lt 3) { Start-Sleep -Seconds 10 }
        }
        if (-not $dnsOk) {
            Write-DscStatus "SQL pre-flight DNS: WARNING — '$sqlFQDN' still not resolvable after registration attempts. Proceeding with SQL connection test anyway."
        }

        # Step 2: Verify SQL connectivity using ODBC — the same driver and
        # connection strings that setup.exe's CSql::Connect() uses.
        #
        # setup.exe tries two connection strings in order:
        #   1) DRIVER={SQL Server} + Trusted_Connection=yes + Encrypt=no
        #   2) DRIVER={ODBC Driver 18} + Trusted_Connection=yes + Encrypt=yes;TrustServerCertificate=no
        # We test the same way. If both fail after retries, setup.exe would
        # also fail with error 18452 ("untrusted domain").
        #
        # If we bounced the cluster Network Name during DNS recovery, auth
        # can take 10-15 min to settle. Use a longer retry window.
        if ($clusterBounced) {
            $sqlPreCheckMax = 60   # 60 attempts x 15s = 15 min (cluster settling)
            Write-DscStatus "SQL pre-flight: cluster was bounced during DNS recovery, using extended retry window (15 min)"
        }
        else {
            $sqlPreCheckMax = 12   # 12 attempts x 15s = 3 min
        }
        $sqlPreCheckOk = $false
        $multiSubnetOdbc = $installToAO -and $SQLVM.thisParams.SQLAO.MultiSubnetFailover
        for ($sqlTry = 1; $sqlTry -le $sqlPreCheckMax; $sqlTry++) {
            $sqlPreCheckErrors = [Collections.Generic.List[string]]::new()
            foreach ($candidate in @(Get-CmOdbcPreflightCandidates -Target $sqlTarget -MultiSubnet $multiSubnetOdbc)) {
                try {
                    $odbcConn = New-Object System.Data.Odbc.OdbcConnection $candidate.ConnectionString
                    $odbcConn.Open()
                    $odbcConn.Close()
                    $sqlPreCheckOk = $true
                    $sqlPreCheckCs = $candidate.ConnectionString
                    Write-DscStatus "SQL pre-flight: ODBC connected to [$sqlTarget] on attempt $sqlTry ($($candidate.Driver))"
                    break
                }
                catch {
                    $sqlPreCheckErrors.Add("$($candidate.Driver): $($_.Exception.Message)")
                }
            }
            if ($sqlPreCheckOk) { break }
            Write-DscStatus "SQL pre-flight: attempt $sqlTry/$sqlPreCheckMax to [$sqlTarget] failed: $($sqlPreCheckErrors -join ' | ')"
            if ($sqlTry -lt $sqlPreCheckMax) { Start-Sleep -Seconds 15 }
        }
        if (-not $sqlPreCheckOk) {
            Write-DscStatus "SQL pre-flight: ODBC failed after $sqlPreCheckMax attempts to [$sqlTarget]. setup.exe would also fail. Cannot start." -Failure
            Write-DscStatus "SQL pre-flight: Last errors -- $($sqlPreCheckErrors -join ' | ')"
            return
        }

        # Step 3: Verify Kerberos authentication to remote SQL.
        # NTLM works but can fail intermittently during cluster settling
        # when the DC is briefly unreachable for pass-through validation.
        # If we see NTLM, wait up to 5 min for Kerberos to become available.
        $authScheme = $null
        $kerbMaxAttempts = 20   # 20 x 15s = 5 min
        for ($authTry = 1; $authTry -le $kerbMaxAttempts; $authTry++) {
            try {
                $authConn = New-Object System.Data.Odbc.OdbcConnection $sqlPreCheckCs
                $authConn.Open()
                $authCmd = $authConn.CreateCommand()
                $authCmd.CommandText = "SELECT auth_scheme FROM sys.dm_exec_connections WHERE session_id = @@SPID"
                $authScheme = $authCmd.ExecuteScalar()
                $authConn.Close()
            }
            catch {
                Write-DscStatus "SQL pre-flight: could not query auth_scheme (attempt $authTry): $($_.Exception.Message)"
                $authScheme = $null
            }
            if ($authScheme -eq 'KERBEROS') {
                Write-DscStatus "SQL pre-flight: auth_scheme = KERBEROS on attempt $authTry — good"
                break
            }
            if ($authTry -eq 1) {
                Write-DscStatus "SQL pre-flight: auth_scheme = $authScheme (not KERBEROS). Waiting up to 5 min for Kerberos to become available..."
            }
            if ($authTry -lt $kerbMaxAttempts) { Start-Sleep -Seconds 15 }
        }
        if ($authScheme -and $authScheme -ne 'KERBEROS') {
            Write-DscStatus "SQL pre-flight: WARNING — auth_scheme still $authScheme after $kerbMaxAttempts attempts. setup.exe may fail with error 18452 during cluster settling. Check SPNs and msDS-SupportedEncryptionTypes on the SQL service account."
        }

        # Step 3.5: Verify this site server's COMPUTER ACCOUNT has admin /
        # remote-WMI rights on every SQL host that backs the site DB. The
        # SQL probes above only validate the SQL login path (Integrated
        # Auth via Kerberos), but ConfigMgr Setup ALSO walks the SQL
        # host(s) via remote WMI (root\cimv2) during its prereq pass to
        # read SQL config/services. That call uses our computer account's
        # OS-level credentials, not the SQL login, and surfaces as the
        # cryptic prereq:
        #   "The site server computer's machine account does not have
        #    Administrator's privileges on the SQL Server selected for
        #    site database installation."
        # The host-side Phase 8 preflight (Common.Phases.ps1) already
        # tries to add $env:COMPUTERNAME$ to BUILTIN\Administrators on
        # every SQL node before this DSC script runs, but membership can
        # still be missing on this exact box at this exact moment due to
        # AD replication lag, GPO churn, a stale Kerberos ticket caching
        # the old token, or a manually-edited SQL host. Probe it here so
        # we fail in seconds with a precise pointer instead of waiting
        # for setup.exe's prereq pass to surface it minutes later. The
        # Phase 8 per-VM job's outer timeout would otherwise let the
        # whole deploy hang while dependent nodes wait.
        #
        # IMPORTANT (SQLAO): probe the physical AG NODES only, NEVER the
        # listener. On an AO install $sqlServerName is the AlwaysOn
        # LISTENER name (a virtual cluster network name / VCO), not a
        # real machine. Get-CimInstance -ComputerName <listener> opens a
        # WinRM/Kerberos session that resolves to whichever node currently
        # owns the listener IP, and that node's WinRM rejects the
        # HOST/<listener> service ticket as the wrong principal -> error
        # 0x80090322 (SEC_E_WRONG_PRINCIPAL, "An unknown security error
        # occurred"). This is inherently flaky (depends on listener
        # ownership / SPN registration / ticket cache at that instant), so
        # it spuriously hard-failed Phase 8 on a perfectly healthy site.
        # CM Setup's own prereq pass walks the physical nodes (zz-fries /
        # zz-shake) via WMI, NOT the listener, so the nodes are the
        # correct -- and only -- thing to validate here.
        $wmiTargets = New-Object System.Collections.Generic.List[string]
        if ($installToAO) {
            if ($sqlNode1 -and $sqlNode1 -ne $env:COMPUTERNAME -and -not $wmiTargets.Contains($sqlNode1)) { $wmiTargets.Add($sqlNode1) | Out-Null }
            if ($sqlNode2 -and $sqlNode2 -ne $env:COMPUTERNAME -and -not $wmiTargets.Contains($sqlNode2)) { $wmiTargets.Add($sqlNode2) | Out-Null }
        }
        elseif ($sqlServerName -and $sqlServerName -ne $env:COMPUTERNAME) {
            # Non-AO: $sqlServerName is a real remote SQL machine; probe it.
            $wmiTargets.Add($sqlServerName) | Out-Null
        }
        if ($wmiTargets.Count -gt 0) {
            $wmiFailures = New-Object System.Collections.Generic.List[string]
            foreach ($wmiHost in $wmiTargets) {
                $wmiOk = $false
                $wmiErr = $null
                # 6 attempts x 10s = 60s. Anything genuinely broken
                # (account not a member) reports ACCESS_DENIED on the
                # FIRST attempt; the retry budget is for transient
                # RPC/DCOM warmup right after VMs cold-boot.
                for ($wmiTry = 1; $wmiTry -le 6; $wmiTry++) {
                    try {
                        $null = Get-CimInstance -ComputerName $wmiHost -Namespace 'root\cimv2' -ClassName Win32_ComputerSystem -OperationTimeoutSec 15 -ErrorAction Stop
                        $note = if ($wmiTry -gt 1) { " (attempt $wmiTry)" } else { '' }
                        Write-DscStatus "SQL pre-flight WMI: $env:COMPUTERNAME`$ has admin/WMI access to [$wmiHost]$note"
                        $wmiOk = $true
                        break
                    }
                    catch {
                        $wmiErr = $_.Exception.Message
                        Write-DscStatus "SQL pre-flight WMI: attempt $wmiTry/6 to [$wmiHost] failed: $wmiErr"
                    }
                    if ($wmiTry -lt 6) { Start-Sleep -Seconds 10 }
                }
                if (-not $wmiOk) {
                    $wmiFailures.Add("[$wmiHost] $wmiErr") | Out-Null
                }
            }
            if ($wmiFailures.Count -gt 0) {
                Write-DscStatus "SQL pre-flight WMI: $env:COMPUTERNAME`$ cannot WMI to: $($wmiFailures -join ' | '). CM Setup would fail its prereq pass with 'Computer account doesn't have admininstrative rights to the SQL Server'. Add $env:COMPUTERNAME`$ to BUILTIN\Administrators on each listed SQL host (e.g. 'net localgroup Administrators $env:USERDOMAIN\$env:COMPUTERNAME`$ /add' from the SQL host) and re-run -StartPhase 8. Refusing to launch setup.exe blind -- a failed prereq pass would otherwise hang for many minutes per VM and stall every dependent node." -Failure
                return
            }
        }

        # Step 4: AG synchronization stability gate (SQLAO only).
        # ConfigMgr Setup's Init_Database does an unconditional failover to
        # the secondary (to set db_owner / clr / trustworthy on the AG db)
        # and then a failback. Each leg waits a hardcoded ~15 min for the AG
        # to report HEALTHY/SYNCHRONIZED. If the secondary is still seeding,
        # is briefly NOT_HEALTHY, or its replica state-machine gets stuck in
        # UNKNOWN after the failback, setup fails with:
        #     "Init_Database (AG) - Something went wrong waiting for
        #      synchronization to report as healthy."
        #     "~Setup has encountered fatal errors during database
        #      initialization. Contact your SQL administrator."
        # The site DB CM_<sitecode> is committed BEFORE that failover, so a
        # retry needs a Phase 8 checkpoint restore. We require N consecutive
        # clean polls (not just one momentary HEALTHY blip) before allowing
        # setup.exe to launch, and resume any suspended AG dbs as we go.
        if ($installToAO -and $sqlPreCheckCs -and $sqlAOGroupName) {
            $agStableMin     = 6        # consecutive clean polls required (~2m stability)
            $agPollInterval  = 20       # seconds between polls
            $agMaxAttempts   = 45       # 45 * 20s = 15 min max wall-clock on slower hosts
            $agCleanStreak   = 0
            $agLastSnapshot  = $null
            $agStable        = $false
            $agReplicaQuery  = @"
SELECT ar.replica_server_name,
       rs.role_desc,
       rs.connected_state_desc,
       rs.synchronization_health_desc,
       rs.operational_state_desc,
       rs.recovery_health_desc
FROM sys.dm_hadr_availability_replica_states rs
JOIN sys.availability_groups ag ON rs.group_id = ag.group_id
JOIN sys.availability_replicas ar ON rs.replica_id = ar.replica_id
WHERE ag.name = '$sqlAOGroupName'
"@
            $agSuspendedQuery = @"
SELECT DISTINCT adb.database_name
FROM sys.dm_hadr_database_replica_states drs
JOIN sys.availability_databases_cluster adb ON drs.group_database_id = adb.group_database_id
WHERE drs.is_suspended = 1
"@
            for ($agTry = 1; $agTry -le $agMaxAttempts; $agTry++) {
                $replicas = @()
                try {
                    $agConn = New-Object System.Data.Odbc.OdbcConnection $sqlPreCheckCs
                    $agConn.Open()
                    try {
                        $agCmd = $agConn.CreateCommand()
                        $agCmd.CommandTimeout = 30
                        $agCmd.CommandText = $agReplicaQuery
                        $agReader = $agCmd.ExecuteReader()
                        while ($agReader.Read()) {
                            $replicas += [pscustomobject]@{
                                Name   = $agReader['replica_server_name']
                                Role   = $agReader['role_desc']
                                Conn   = $agReader['connected_state_desc']
                                Health = $agReader['synchronization_health_desc']
                                Op     = if ($agReader.IsDBNull(4)) { 'UNKNOWN' } else { $agReader['operational_state_desc'] }
                                Rec    = if ($agReader.IsDBNull(5)) { 'UNKNOWN' } else { $agReader['recovery_health_desc'] }
                            }
                        }
                        $agReader.Close()
                    }
                    finally { $agConn.Close() }
                }
                catch {
                    Write-DscStatus "AG pre-flight: attempt $agTry/$agMaxAttempts — replica query failed: $($_.Exception.Message)"
                    $agCleanStreak = 0
                    if ($agTry -lt $agMaxAttempts) { Start-Sleep -Seconds $agPollInterval }
                    continue
                }

                if ($replicas.Count -eq 0) {
                    Write-DscStatus "AG pre-flight: attempt $agTry/$agMaxAttempts — AG '$sqlAOGroupName' returned 0 replicas (listener may not be on a node that hosts the AG yet)"
                    $agCleanStreak = 0
                }
                else {
                    $snapshot = ($replicas | ForEach-Object { "$($_.Name)[$($_.Role)/$($_.Conn)/$($_.Health)/op=$($_.Op)/rec=$($_.Rec)]" }) -join '; '
                    $allHealthy = $true
                    foreach ($r in $replicas) {
                        # Connected + synchronization-health are populated for EVERY replica
                        # (local and remote) -- these are the authoritative cross-replica gates.
                        if ($r.Conn -ne 'CONNECTED' -or $r.Health -ne 'HEALTHY') {
                            $allHealthy = $false
                            break
                        }
                        # operational_state / recovery_health are ONLY populated for the LOCAL
                        # replica in sys.dm_hadr_availability_replica_states; they come back NULL
                        # (-> 'UNKNOWN' here) for any remote replica. Since this pre-flight queries
                        # through the listener it always lands on the PRIMARY, so only the primary's
                        # row carries real op/rec values -- enforce them there only. Gating op/rec on
                        # the (remote) secondary would make this loop NEVER reach HEALTHY on a
                        # perfectly healthy AG (the long-standing 'op=UNKNOWN/rec=UNKNOWN' false WARN).
                        if ($r.Role -eq 'PRIMARY') {
                            if ($r.Op  -eq 'UNKNOWN' -or $r.Op  -eq 'OFFLINE' -or
                                $r.Rec -eq 'UNKNOWN' -or $r.Rec -eq 'ONLINE_IN_PROGRESS') {
                                $allHealthy = $false
                                break
                            }
                        }
                    }
                    if ($allHealthy) {
                        $agCleanStreak++
                        if ($snapshot -ne $agLastSnapshot -or $agCleanStreak -eq $agStableMin) {
                            Write-DscStatus "AG pre-flight: attempt $agTry — HEALTHY (streak $agCleanStreak/$agStableMin) [$snapshot]"
                            $agLastSnapshot = $snapshot
                        }
                        if ($agCleanStreak -ge $agStableMin) {
                            $agStable = $true
                            Write-DscStatus "AG pre-flight: AG '$sqlAOGroupName' stable for $($agStableMin * $agPollInterval)s — safe for ConfigMgr Init_Database failover/failback"
                            break
                        }
                    }
                    else {
                        if ($snapshot -ne $agLastSnapshot) {
                            Write-DscStatus "AG pre-flight: attempt $agTry/$agMaxAttempts — UNHEALTHY [$snapshot]"
                            $agLastSnapshot = $snapshot
                        }
                        $agCleanStreak = 0
                        # Remediation: resume any suspended AG databases via the listener.
                        # (Endpoint cycling / per-node SQL restarts are intentionally NOT
                        # done here — those require remoting into the SQLAO nodes and
                        # belong to Test-SQLAOFunctionality. We do the cheap, safe
                        # remediation only; if the AG is in serious trouble we surface
                        # the WARN and let the operator look at it.)
                        try {
                            $rsConn = New-Object System.Data.Odbc.OdbcConnection $sqlPreCheckCs
                            $rsConn.Open()
                            try {
                                $suspended = @()
                                $rsCmd = $rsConn.CreateCommand()
                                $rsCmd.CommandTimeout = 30
                                $rsCmd.CommandText = $agSuspendedQuery
                                $rsReader = $rsCmd.ExecuteReader()
                                while ($rsReader.Read()) { $suspended += [string]$rsReader['database_name'] }
                                $rsReader.Close()
                                foreach ($db in $suspended) {
                                    try {
                                        $resCmd = $rsConn.CreateCommand()
                                        $resCmd.CommandTimeout = 30
                                        $resCmd.CommandText = "ALTER DATABASE [$db] SET HADR RESUME"
                                        $null = $resCmd.ExecuteNonQuery()
                                        Write-DscStatus "AG pre-flight: resumed suspended AG database '$db'"
                                    }
                                    catch {
                                        Write-DscStatus "AG pre-flight: failed to resume '$db': $($_.Exception.Message)"
                                    }
                                }
                            }
                            finally { $rsConn.Close() }
                        }
                        catch {
                            Write-DscStatus "AG pre-flight: suspended-database probe failed: $($_.Exception.Message)"
                        }
                    }
                }

                if ($agStable) { break }
                if ($agTry -lt $agMaxAttempts) { Start-Sleep -Seconds $agPollInterval }
            }

            if (-not $agStable) {
                Write-DscStatus "AG pre-flight: AG '$sqlAOGroupName' did not stay HEALTHY for $($agStableMin * $agPollInterval)s within $($agMaxAttempts * $agPollInterval)s. Refusing to launch ConfigMgr setup because Init_Database performs its own failover/failback and would likely fail. Last state: $agLastSnapshot." -Failure
                return
            }
        }
    }

    $sqlCanaryConnectionString = $sqlPreCheckCs
    if (-not $sqlCanaryConnectionString) {
        $localSqlTarget = if ($sqlInstanceName -and $sqlInstanceName -ine 'MSSQLSERVER') {
            "$env:COMPUTERNAME\$sqlInstanceName"
        }
        else {
            $env:COMPUTERNAME
        }
        if ($sqlPort -and $sqlPort -ne 1433) {
            $localSqlTarget = "$env:COMPUTERNAME,$sqlPort"
        }
        $sqlCanaryConnectionString = "Driver={SQL Server};AutoTranslate=no;Server=$localSqlTarget;Database=master;Trusted_Connection=yes;Encrypt=no;TrustServerCertificate=yes"
    }
    if (-not (Invoke-SqlSetupCanary -ConnectionString $sqlCanaryConnectionString -SiteCode $SiteCode)) {
        return
    }
    if ($installToAO) {
        if (-not (Invoke-SqlAoSetupCanary -ListenerConnectionString $sqlCanaryConnectionString `
                    -ListenerName $sqlServerName -Node1 $sqlNode1 -Node2 $sqlNode2 `
                    -Node1Port "$sqlNode1Port" -Node2Port "$sqlNode2Port" `
                    -AvailabilityGroupName $sqlAOGroupName -RunId "$ScriptWorkflowRunId" `
                    -DiagnosticPath (Join-Path $LogPath 'SqlAoCanaryFailure.json'))) {
            return
        }
    }

    # ConfigMgr seeds the AG secondary through this share, and its RESTORE LOG names no
    # backup set, so it reads the FIRST one in the file. A .bak/.trn left by a previous
    # build is restored instead of the one setup just wrote, and SQL rejects it with 3154
    # -- surfaced only as the generic 3013. Phase 5 creates the share with a DSC File
    # resource set to Ensure=Present, which never purges, so nothing else clears it.
    if ($installToAO -and $agBackupShare) {
        try {
            $staleSeed = @(Get-ChildItem -Path (Join-Path $agBackupShare '*') -Include '*.bak', '*.trn' -File -ErrorAction Stop)
            if ($staleSeed.Count -eq 0) {
                Write-DscStatus "AG seeding share '$agBackupShare' holds no leftover backups."
            }
            foreach ($s in $staleSeed) {
                try {
                    Remove-Item -LiteralPath $s.FullName -Force -ErrorAction Stop
                    Write-DscStatus "Deleted stale AG seeding backup '$($s.Name)' ($([int]($s.Length / 1MB))MB, written $($s.LastWriteTime.ToString('yyyy-MM-dd HH:mm')))"
                }
                catch {
                    Write-DscStatus "WARNING: could not delete stale AG seeding backup '$($s.Name)': $($_.Exception.Message). If it predates this build, Init_Database will fail with SQL 3154."
                }
            }
        }
        catch {
            Write-DscStatus "WARNING: could not read AG seeding share '$agBackupShare': $($_.Exception.Message). A leftover .trn there fails Init_Database with SQL 3154."
        }
    }

    Write-DscStatus "Starting Install of CM from $CMInstallationFile [$($CMFileVersion.VersionInfo.FileVersion)]"
    start-sleep -seconds 2

    # Rename any existing ConfigMgrSetup.log from a prior attempt so the host
    # monitoring loop (bail-early check) only sees errors from THIS run.
    if (Test-Path 'C:\ConfigMgrSetup.log') {
        $oldLogName = "C:\ConfigMgrSetup_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
        try {
            Rename-Item -Path 'C:\ConfigMgrSetup.log' -NewName (Split-Path $oldLogName -Leaf) -Force
            Write-DscStatus "Renamed prior ConfigMgrSetup.log to $(Split-Path $oldLogName -Leaf)"
        }
        catch {
            Write-DscStatus "Warning: could not rename prior ConfigMgrSetup.log: $($_.Exception.Message)"
        }
    }

    Write-DscStatusSetup

    # Drop a breadcrumb so a future re-entry can tell whether the prior
    # 'Running' state was killed during setupdl (safe to retry) or during
    # setup.exe (must restore Phase 8 checkpoint). See the Status='Running'
    # gate near the top of this script for the consuming side.
    try {
        $setupProcess = Start-CmSetupProcessWithBreadcrumb -BreadcrumbPath $setupExeStartedFlag -FilePath $CMInstallationFile -ArgumentList ('/NOUSERINPUT /script "' + $CMINIPath + '"')
    }
    catch {
        Write-DscStatus "Cannot launch setup.exe because its mandatory breadcrumb could not be written at $setupExeStartedFlag : $($_.Exception.Message)" -Failure
        return
    }
    $setupExitCode = $setupProcess.ExitCode
    if ($sqlAoPolicyRequested -and -not (Set-SqlAoLabMaxDop @sqlAoMaxDopParameters)) { return }

    # Check if setup.exe failed the prerequisite check. If so, rename the
    # log, re-run the SQL pre-flight (Kerberos may have settled since our
    # first check), and re-launch setup.exe once. A second prereq failure
    # falls through to the normal failure path.
    if (Test-Path 'C:\ConfigMgrSetup.log') {
        $prereqFail = Get-Content 'C:\ConfigMgrSetup.log' -Tail 10 -ErrorAction SilentlyContinue |
            Select-String "Prereq check didn't pass" | Select-Object -First 1
        if ($prereqFail) {
            Write-DscStatus "setup.exe failed prerequisite check on first attempt. Renaming log and retrying after SQL pre-flight..."
            $failLogName = "C:\ConfigMgrSetup_prereqfail_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
            try { Rename-Item -Path 'C:\ConfigMgrSetup.log' -NewName (Split-Path $failLogName -Leaf) -Force }
            catch { Write-DscStatus "Warning: could not rename prereq-failed log: $($_.Exception.Message)" }

            # Re-run SQL pre-flight (Steps 2-3) before second attempt
            if ($sqlServerName -ne $env:COMPUTERNAME) {
                # Step 2 retry: ODBC connectivity
                $sqlPreCheckOk = $false
                $sqlPreCheckCs = $null
                for ($sqlTry = 1; $sqlTry -le 20; $sqlTry++) {
                    $sqlPreCheckErrors = [Collections.Generic.List[string]]::new()
                    foreach ($candidate in @(Get-CmOdbcPreflightCandidates -Target $sqlTarget -MultiSubnet $multiSubnetOdbc)) {
                        try {
                            $odbcConn = New-Object System.Data.Odbc.OdbcConnection $candidate.ConnectionString
                            $odbcConn.Open(); $odbcConn.Close()
                            $sqlPreCheckOk = $true; $sqlPreCheckCs = $candidate.ConnectionString
                            Write-DscStatus "Prereq retry: ODBC connected on attempt $sqlTry ($($candidate.Driver))"
                            break
                        }
                        catch {
                            $sqlPreCheckErrors.Add("$($candidate.Driver): $($_.Exception.Message)")
                        }
                    }
                    if ($sqlPreCheckOk) { break }
                    Write-DscStatus "Prereq retry: ODBC attempt $sqlTry/20 to [$sqlTarget] failed: $($sqlPreCheckErrors -join ' | ')"
                    if ($sqlTry -lt 20) { Start-Sleep -Seconds 15 }
                }
                if (-not $sqlPreCheckOk) {
                    Write-DscStatus "Prereq retry: ODBC still failing after 20 attempts. Cannot retry setup.exe." -Failure
                    return
                }

                # Step 3 retry: Kerberos auth check
                $authScheme = $null
                for ($authTry = 1; $authTry -le 20; $authTry++) {
                    try {
                        $authConn = New-Object System.Data.Odbc.OdbcConnection $sqlPreCheckCs
                        $authConn.Open()
                        $authCmd = $authConn.CreateCommand()
                        $authCmd.CommandText = "SELECT auth_scheme FROM sys.dm_exec_connections WHERE session_id = @@SPID"
                        $authScheme = $authCmd.ExecuteScalar()
                        $authConn.Close()
                    } catch { $authScheme = $null }
                    if ($authScheme -eq 'KERBEROS') {
                        Write-DscStatus "Prereq retry: auth_scheme = KERBEROS on attempt $authTry — good"
                        break
                    }
                    if ($authTry -eq 1) {
                        Write-DscStatus "Prereq retry: auth_scheme = $authScheme, waiting up to 5 min for Kerberos..."
                    }
                    if ($authTry -lt 20) { Start-Sleep -Seconds 15 }
                }
                if ($authScheme -and $authScheme -ne 'KERBEROS') {
                    Write-DscStatus "Prereq retry: WARNING — auth_scheme still $authScheme after 20 attempts"
                }
            }

            Write-DscStatus "Re-launching setup.exe (attempt 2)"
            $setupProcess = Start-Process -Filepath ($CMInstallationFile) -ArgumentList ('/NOUSERINPUT /script "' + $CMINIPath + '"') -Wait -PassThru
            $setupExitCode = $setupProcess.ExitCode
            if ($sqlAoPolicyRequested -and -not (Set-SqlAoLabMaxDop @sqlAoMaxDopParameters)) { return }

            # Check if the retry also failed prereq
            if (Test-Path 'C:\ConfigMgrSetup.log') {
                $prereqFail2 = Get-Content 'C:\ConfigMgrSetup.log' -Tail 10 -ErrorAction SilentlyContinue |
                    Select-String "Prereq check didn't pass" | Select-Object -First 1
                if ($prereqFail2) {
                    Write-DscStatus "setup.exe failed prerequisite check on both attempts. Check C:\ConfigMgrSetup.log." -Failure
                    return
                }
            }
        }
    }

    # setup.exe returning is not setup.exe succeeding -- a database-init fatal ends
    # with "Contact your SQL administrator" in its own log and nothing else. Marking
    # Completed here strands the site for good: every later re-run takes the
    # "already installed" path and waits for an SMS Provider that will never exist.
    # Same tail and patterns the host monitor uses, so both sides agree on "fatal".
    $setupLogTail = if (Test-Path 'C:\ConfigMgrSetup.log') { @(Get-Content 'C:\ConfigMgrSetup.log' -Tail 60 -ErrorAction SilentlyContinue) } else { @() }
    $uiInstallDirectory = $null
    try {
        $uiInstallDirectory = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Setup' `
            -Name 'UI Installation Directory' -ErrorAction Stop
    }
    catch [System.Management.Automation.ItemNotFoundException] {}
    catch [System.Management.Automation.PSArgumentException] {}
    $configurationManagerModule = if ($uiInstallDirectory) { Join-Path $uiInstallDirectory 'bin\ConfigurationManager.psd1' } else { '' }
    $configurationManagerModuleExists = [bool]($configurationManagerModule -and (Test-Path -LiteralPath $configurationManagerModule -PathType Leaf))
    $completionFailureReason = Get-CmSetupCompletionFailureReason -LogLines $setupLogTail -ExitCode $setupExitCode `
        -ConfigurationManagerModule $configurationManagerModule -ConfigurationManagerModuleExists $configurationManagerModuleExists
    if ($completionFailureReason) {
        # Leave Status='Running' and the breadcrumb in place: re-entry then takes
        # the partial-install path, which knows a checkpoint restore is required.
        Write-DscStatus "setup.exe did not complete successfully -- NOT marking the install complete: $completionFailureReason. Check C:\ConfigMgrSetup.log." -Failure
        return
    }

    Write-DscStatus "Installation finished [$($CMFileVersion.VersionInfo.FileVersion)]."

    # Write action completed
    $Configuration.InstallSCCM.Status = 'Completed'
    $Configuration.InstallSCCM.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
    start-sleep -seconds 5
    $firstRun = $true

}
else {
    Write-DscStatus "ConfigMgr is already installed"
    $firstRun = $false
    Write-DscStatusSetup
}

# Read Site Code from registry
$SiteCode = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -Name 'Site Code'
if (-not $SiteCode) {
    Write-DscStatus "Failed to get 'Site Code' from SOFTWARE\Microsoft\SMS\Identification. Install may have failed. Check C:\ConfigMgrSetup.log" -Failure
    return
}

if ($installToAO -and $SQLVM.thisParams.SQLAO.MultiSubnetFailover) {
    $listenerTarget = if ($sqlPort -and $sqlPort -ne 1433) { "$sqlServerName,$sqlPort" } else { $sqlServerName }
    $connection = $null
    try {
        $connectionString = "Data Source=$listenerTarget;Initial Catalog=master;Integrated Security=True;Connect Timeout=15;Encrypt=False;TrustServerCertificate=True;MultiSubnetFailover=True"
        $connection = New-Object System.Data.SqlClient.SqlConnection $connectionString
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandText = @'
SELECT COUNT(*)
FROM sys.availability_group_listener_ip_addresses
WHERE ip_address IN
(
    SELECT local_net_address
    FROM sys.dm_exec_connections
    WHERE session_id = @@SPID
)
'@
        $listenerMatch = [int]$command.ExecuteScalar()
        if ($listenerMatch -lt 1) {
            throw "SQL session local address was not recognized as an availability group listener address."
        }

        $identificationPath = 'HKLM:\SOFTWARE\Microsoft\SMS\Identification'
        New-ItemProperty -Path $identificationPath -Name 'Availability Group' -PropertyType DWord -Value 1 -Force -ErrorAction Stop | Out-Null
        New-ItemProperty -Path $identificationPath -Name 'MSF Enabled' -PropertyType DWord -Value 1 -Force -ErrorAction Stop | Out-Null
        $availabilityGroupEnabled = Get-ItemPropertyValue -Path $identificationPath -Name 'Availability Group' -ErrorAction Stop
        $multiSubnetEnabled = Get-ItemPropertyValue -Path $identificationPath -Name 'MSF Enabled' -ErrorAction Stop
        $identificationKey = Get-Item -Path $identificationPath -ErrorAction Stop
        $availabilityGroupKind = $identificationKey.GetValueKind('Availability Group')
        $multiSubnetKind = $identificationKey.GetValueKind('MSF Enabled')
        if ($availabilityGroupEnabled -ne 1 -or $multiSubnetEnabled -ne 1 -or
            $availabilityGroupKind -ne [Microsoft.Win32.RegistryValueKind]::DWord -or
            $multiSubnetKind -ne [Microsoft.Win32.RegistryValueKind]::DWord) {
            throw "ConfigMgr SQLAO registry state did not converge."
        }
        Write-DscStatus "Verified listener endpoint [$listenerTarget] and enabled ConfigMgr Availability Group / MSF registry state."
    }
    catch {
        Write-DscStatus "Failed to validate and enable ConfigMgr multi-subnet SQL failover for listener [$listenerTarget]: $($_.Exception.Message)" -Failure
        return
    }
    finally {
        if ($connection) {
            try { $connection.Close() } catch {}
            $connection.Dispose()
        }
    }
}

# Existing sites can emerge from Phase 3 with ConfigMgr core services stopped
# after Windows feature servicing. Provider WMI can remain reachable while
# ScriptWorkflow silently runs without distmgr/rcm/hman. Restore and verify the
# producer services before any role/content work.
foreach ($coreServiceName in @('SMS_EXECUTIVE', 'SMS_SITE_COMPONENT_MANAGER')) {
    $coreServiceReady = $false
    for ($serviceAttempt = 1; $serviceAttempt -le 3; $serviceAttempt++) {
        $coreService = try {
            Get-Service -Name $coreServiceName -ErrorAction Stop
        }
        catch [Microsoft.PowerShell.Commands.ServiceCommandException] {
            $null
        }
        if ($coreService -and $coreService.Status -eq 'Running') {
            $coreServiceReady = $true
            break
        }
        try {
            Start-Service -Name $coreServiceName -ErrorAction Stop
            (Get-Service -Name $coreServiceName -ErrorAction Stop).WaitForStatus(
                [System.ServiceProcess.ServiceControllerStatus]::Running,
                [TimeSpan]::FromSeconds(30))
            $coreServiceReady = $true
            break
        }
        catch {
            Write-DscStatus "$coreServiceName was not Running; start attempt $serviceAttempt/3 failed: $($_.Exception.Message)"
        }
        if ($serviceAttempt -lt 3) { Start-Sleep -Seconds 5 }
    }
    if (-not $coreServiceReady) {
        $finalService = try {
            Get-Service -Name $coreServiceName -ErrorAction Stop
        }
        catch [Microsoft.PowerShell.Commands.ServiceCommandException] {
            $null
        }
        $finalState = if ($finalService) { "$($finalService.Status)" } else { 'Absent' }
        Write-DscStatus "ConfigMgr core service '$coreServiceName' did not reach Running after 3 attempts (state=$finalState). Stopping before provider, role, and content work." -Failure
        return
    }
    Write-DscStatus "ConfigMgr core service '$coreServiceName' is Running."
}

# Provider
$smsProvider = Get-SMSProvider -SiteCode $SiteCode
if (-not $smsProvider.FQDN) {
    Write-DscStatus "Failed to get SMS Provider for site $SiteCode. Install may have failed. Check C:\ConfigMgrSetup.log" -Failure
    return $false
}

# Set CMSite Provider
$worked = Set-CMSiteProvider -SiteCode $SiteCode -ProviderFQDN $($smsProvider.FQDN)
if (-not $worked) {
    Write-DscStatus "Failed to load the ConfigMgr Powershell Components for site $SiteCode, and provider $($smsProvider.FQDN). Install may have failed. Check C:\ConfigMgrSetup.log" -Failure
    return $false
}

# Set the current location to be the site code.
Set-Location "$($SiteCode):\"
if ((Get-Location).Drive.Name -ne $SiteCode) {
    Write-DscStatus "Failed to Set-Location to $SiteCode`:"
    return $false
}

function Ensure-CmProviderLocalAdminMembership {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AccountName,
        [int]$Attempts = 6,
        [int]$RetrySeconds = 5
    )

    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            $group = Get-LocalGroup -Name 'SMS Admins' -ErrorAction Stop
            $members = @(Get-LocalGroupMember -Group $group.Name -ErrorAction Stop)
            if (@($members | Where-Object { $_.Name -ieq $AccountName }).Count -gt 0) {
                Write-DscStatus "'$AccountName' is present in local group 'SMS Admins' (attempt $attempt/$Attempts)."
                return $true
            }

            Write-DscStatus "Adding '$AccountName' to local group 'SMS Admins' (attempt $attempt/$Attempts)."
            Add-LocalGroupMember -Group $group.Name -Member $AccountName -ErrorAction Stop
        }
        catch {
            Write-DscStatus "Could not ensure '$AccountName' in local group 'SMS Admins' (attempt $attempt/$Attempts): $($_.Exception.Message)"
        }
        if ($attempt -lt $Attempts) { Start-Sleep -Seconds $RetrySeconds }
    }
    return $false
}

# Add vmbuildadmin as Full Admin

$userName = "vmbuildadmin"
$userDomain = $env:USERDOMAIN
$domainUserName = "$userDomain\$userName"
$exists = Get-CMAdministrativeUser -RoleName "Full Administrator" | Where-Object { $_.LogonName -like "*$userName*" }

if (-not $exists) {
    Write-DscStatus "Adding '$userName' account as Full Administrator in ConfigMgr"
    $i = 0
    do {
        $i++
        New-CMAdministrativeUser -Name $domainUserName -RoleName "Full Administrator" `
            -SecurityScopeName "All", "All Systems", "All Users and User Groups"
        Start-Sleep -Seconds 10
        $exists = Get-CMAdministrativeUser -RoleName "Full Administrator" | Where-Object { $_.LogonName -eq $domainUserName }
    }
    until ($exists -or $i -gt 10)
}

if (-not $exists) {
    Write-DscStatus "Failed to add 'vmbuildadmin' account as Full Administrator in ConfigMgr"
}
if (-not (Ensure-CmProviderLocalAdminMembership -AccountName $domainUserName)) {
    Write-DscStatus "Failed to add '$domainUserName' to local group 'SMS Admins'. Phase 11 provider queries would run with no local provider authorization." -Failure
    return $false
}

# Check if we should update
$UpdateRequired = $false
# Servicing-revision selectors choose media, not an in-console update.
if ($cmo.version -notin "current-branch", "tech-preview" -and
    ($cmo.version -replace '^(\d{4})-SR[1-9]\d*$', '$1') -ne $ThisVM.thisParams.cmDownloadVersion.baselineVersion) {
    $UpdateRequired = $true

    if ($($cmo.InstallSCP) -eq $false) {
        $UpdateRequired = $false
    }

    if ($($cmo.OfflineSCP) -eq $true) {
        $UpdateRequired = $false        
    }

}

if ($($cmo.OfflineSCP) -eq $true) {
    $UpdateRequired = $false
    Write-DscStatus "Installing Offline SCP"
    Add-CMServiceConnectionPoint -SiteSystemServerName "$env:computername.$DomainFullName" -SiteCode $SiteCode -Mode Offline
}


if ($Configuration.UpgradeSCCM.Status -eq 'Completed') {
    # Verify the update is actually installed before skipping
    $targetVersion = $cmo.version
    if (-not $UpdateRequired) {
        # No in-console update applies here (baseline media is already at this version,
        # or the SCP is offline/absent), so there is no site-update record to find and
        # the check below would fail forever.
        Write-DscStatus "UpgradeSCCM Completed and no in-console update applies for 'Configuration Manager $targetVersion'. Skipping upgrade."
    }
    else {
        $installedUpdate = Get-CMSiteUpdate -Fast | Where-Object { $_.State -eq 196612 -and $_.Name -eq "Configuration Manager $targetVersion" }
        if ($installedUpdate) {
            Write-DscStatus "Update 'Configuration Manager $targetVersion' verified as installed. Skipping upgrade."
            $UpdateRequired = $false
        }
        else {
            Write-DscStatus "UpgradeSCCM marked Completed but update 'Configuration Manager $targetVersion' not found in installed state. Re-running upgrade."
            $Configuration.UpgradeSCCM.Status = 'NotStart'
            Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
            $UpdateRequired = $true
        }
    }
}

if ($UpdateRequired) {

    if ($InstalltoAO) {
        try {
            Get-ChildItem "SQLSERVER:\Sql\$sqlServerName\DEFAULT\AvailabilityGroups\$sqlAOGroupName\AvailabilityDatabases" | Resume-SqlAvailabilityDatabase -ErrorAction SilentlyContinue
            Get-ChildItem "SQLSERVER:\Sql\$sqlNode2\DEFAULT\AvailabilityGroups\$sqlAOGroupName\AvailabilityDatabases" | Resume-SqlAvailabilityDatabase -ErrorAction SilentlyContinue
            Get-ChildItem "SQLSERVER:\Sql\$sqlNode1\DEFAULT\AvailabilityGroups\$sqlAOGroupName\AvailabilityDatabases" | Resume-SqlAvailabilityDatabase -ErrorAction SilentlyContinue
        }
        catch {}
    }
    # Update actions file
    $Configuration.UpgradeSCCM.Status = 'Running'
    $Configuration.UpgradeSCCM.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile

    # Check if DMP Downloader is has recently checked for updates

    $registryPath = "HKLM:\Software\Microsoft\SMS\COMPONENTS\SMS_DMP_DOWNLOADER"
    $valueName = "LastSyncedTime"
    
    $lastSyncedTimeHex = (Get-ItemProperty -Path $registryPath -Name $valueName).$valueName
    
    $epoch = [DateTime]::ParseExact("1970-01-01", "yyyy-MM-dd", [System.Globalization.CultureInfo]::InvariantCulture)
    
    $lastSyncedTime = $epoch.AddSeconds($lastSyncedTimeHex)
    
    $currentTimeUTC = (Get-Date).ToUniversalTime()
    
    $timeDifference = $currentTimeUTC - $lastSyncedTime
    
    # Check if the time difference is less than or equal to 60 minutes
    if ($timeDifference.TotalMinutes -le 60) {
        Write-DscStatus "[DMP Downloader] The LastSyncedTime was updated in the last 60 minutes. Checking for updates."
    }
    else {
        Write-DscStatus "[DMP Downloader] The LastSyncedTime was not updated in the last 60 minutes."
        Set-ItemProperty -Path $registryPath -Name $valueName -Value 0 -Force
        Set-ItemProperty -Path $registryPath -Name "LastSyncRequestTime" -Value 0 -Force
        # Wait before checking DMP Downloader status
        Start-Sleep -Seconds 30
        Write-DscStatus "Checking for updates. Waiting for DMP Downloader."

        # Set var
        $upgradingfailed = $false
        $originalbuildnumber = ""

        # Wait for SMS_DMP_DOWNLOADER running
        $counter = 0
        $key = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $subKey = $key.OpenSubKey("SOFTWARE\Microsoft\SMS\Components\SMS_Executive\Threads\SMS_DMP_DOWNLOADER")
        $DMPState = $subKey.GetValue("Current State")

        if ($DMPState -ne "Running") {
            Restart-Service -DisplayName "SMS_Site_Component_Manager" -ErrorAction SilentlyContinue
        }

        while ($DMPState -ne "Running") {
            $counter += 1
            Write-DscStatus "SMS_DMP_DOWNLOADER state is: $DMPState" -RetrySeconds 30
            Start-Sleep -Seconds 30
            $DMPState = $subKey.GetValue("Current State")

            if (0 -eq $counter % 10) {
                Write-DscStatus "SMS_DMP_DOWNLOADER state is still $DMPState. Restarting SiteComp service."
                Restart-Service -DisplayName "SMS_Site_Component_Manager" -ErrorAction SilentlyContinue
                Start-Sleep 30
            }
        }


        Write-DscStatus "SMS_DMP_DOWNLOADER state is: $DMPState. Checking for updates."

    }




    #----------------------------------------------------
    $state = @{
        0      = 'UNKNOWN'
        2      = 'ENABLED'
        #DMP DOWNLOAD
        262145 = 'DOWNLOAD_IN_PROGRESS'
        262146 = 'DOWNLOAD_SUCCESS'
        327679 = 'DOWNLOAD_FAILED'
        #APPLICABILITY
        327681 = 'APPLICABILITY_CHECKING'
        327682 = 'APPLICABILITY_SUCCESS'
        393213 = 'APPLICABILITY_HIDE'
        393214 = 'APPLICABILITY_NA'
        393215 = 'APPLICABILITY_FAILED'
        #CONTENT
        65537  = 'CONTENT_REPLICATING'
        65538  = 'CONTENT_REPLICATION_SUCCESS'
        131071 = 'CONTENT_REPLICATION_FAILED'
        #PREREQ
        131073 = 'PREREQ_IN_PROGRESS'
        131074 = 'PREREQ_SUCCESS'
        131075 = 'PREREQ_WARNING'
        196607 = 'PREREQ_ERROR'
        #Apply changes
        196609 = 'INSTALL_IN_PROGRESS'
        196610 = 'INSTALL_WAITING_SERVICE_WINDOW'
        196611 = 'INSTALL_WAITING_PARENT'
        196612 = 'INSTALL_SUCCESS'
        196613 = 'INSTALL_PENDING_REBOOT'
        262143 = 'INSTALL_FAILED'
        #CMU SERVICE UPDATEI
        196614 = 'INSTALL_CMU_VALIDATING'
        196615 = 'INSTALL_CMU_STOPPED'
        196616 = 'INSTALL_CMU_INSTALLFILES'
        196617 = 'INSTALL_CMU_STARTED'
        196618 = 'INSTALL_CMU_SUCCESS'
        196619 = 'INSTALL_WAITING_CMU'
        262142 = 'INSTALL_CMU_FAILED'
        #DETAILED INSTALL STATUS
        196620 = 'INSTALL_INSTALLFILES'
        196621 = 'INSTALL_UPGRADESITECTRLIMAGE'
        196622 = 'INSTALL_CONFIGURESERVICEBROKER'
        196623 = 'INSTALL_INSTALLSYSTEM'
        196624 = 'INSTALL_CONSOLE'
        196625 = 'INSTALL_INSTALLBASESERVICES'
        196626 = 'INSTALL_UPDATE_SITES'
        196627 = 'INSTALL_SSB_ACTIVATION_ON'
        196628 = 'INSTALL_UPGRADEDATABASE'
        196629 = 'INSTALL_UPDATEADMINCONSOLE'
    }
    #----------------------------------------------------

    # Get build number of current install
    $sites = Get-CMSite
    if ($originalbuildnumber -eq "") {
        if ($sites.count -eq 1) {
            $originalbuildnumber = $sites.BuildNumber
        }
        else {
            $originalbuildnumber = $sites[0].BuildNumber
        }
    }
    Write-DscStatus "InstallAndUpdateSCCM.ps1 Found Current Build number $originalbuildnumber"
    # Check for updates
    $retrytimes = 0
    $downloadretrycount = 0
    $updatepack = Get-UpdatePack -UpdateVersion $cmo.version
    if ($updatepack -ne "") {
        Write-DscStatus "Found '$($updatepack.Name)' update."
    }
    else {
        Write-DscStatus "No updates found."
    }

    # Best-effort CM in-console-version -> baseline build-number map. Used by the
    # version guard below (skip a same-version/no-op update) and by the monitor
    # loop's INSTALL_WAITING_PARENT handling (accept 'already at target' as done).
    # Unknown/future versions are absent on purpose: the code then falls through
    # to the normal path (no false skips) and the bounded monitor loop still
    # protects against a wedge.
    $cmVersionBuildMap = @{
        '2103' = 9049; '2107' = 9058; '2111' = 9068; '2203' = 9078
        '2207' = 9088; '2211' = 9096; '2303' = 9106; '2309' = 9122
        '2403' = 9128; '2409' = 9132
    }
    $targetBuild = $cmVersionBuildMap["$($cmo.version)"]
    $currentBuildNum = 0
    [int]::TryParse("$originalbuildnumber", [ref]$currentBuildNum) | Out-Null

    # Version guard: if the site is ALREADY at (or above) the build this update
    # would install, applying it is a no-op self-update. On a top-level site
    # (a CAS / standalone primary has NO parent) that same-version update can
    # wedge the state machine at INSTALL_WAITING_PARENT forever -- observed on
    # CT1-CS1SITE (build 9122 = 2309) being told to 'update to 2309'. Skip it
    # here rather than entering the monitor loop.
    if ($updatepack -ne "" -and $targetBuild -and $currentBuildNum -ge $targetBuild) {
        Write-DscStatus "Site is already at build $currentBuildNum (>= $targetBuild for CM $($cmo.version)); '$($updatepack.Name)' is a same-version/no-op update. Skipping to avoid an INSTALL_WAITING_PARENT wedge on a top-level site."
        $Configuration.UpgradeSCCM.Status = 'Completed'
        Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
        $updatepack = ""
    }

    $updateCompleted = $false
    $upgradeFailureReason = $null
    # Work on update
    while ($updatepack -ne "") {

        if ($updateCompleted) {
            break
        }

        # Set failure if retry exhausted
        if ($retrytimes -eq 3) {
            $upgradingfailed = $true
            $upgradeFailureReason = "Upgrade retry budget was exhausted after 3 attempts."
            break
        }

        # Get update info
        $updatePackageGuid = "$($updatepack.PackageGuid)"
        $updatePackageName = "$($updatepack.Name)"
        if (-not $updatePackageGuid) {
            Write-DscStatus "Configuration Manager update '$updatePackageName' has no PackageGuid; refusing to make update decisions without a stable provider key." -Failure
            return
        }
        $updatepack = Get-CmSiteUpdateByPackageGuid -PackageGuid $updatePackageGuid -PackageName $updatePackageName
        if ($updatepack.state -eq 196612 -or $updatepack.state -eq 199612) {
            $updateCompleted = $true
            break
        }

        # If the update is already installing (196609-196629), skip straight
        # to the monitoring loop. Re-triggering EnableHTTPS, download, prereq,
        # or Install-CMSiteUpdate would all throw "Cannot perform an update
        # at this time" and waste retry attempts.
        $installInProgress = ($updatepack.State -ge 196609 -and $updatepack.State -le 196629)
        if ($installInProgress) {
            Write-DscStatus "Update '$($updatepack.Name)' is already installing (state $($updatepack.State) = $($state[$updatepack.State])). Monitoring."
        }

        if (-not $installInProgress -and -not $cmo.UsePKI) {
            # Enable E-HTTP. This takes time on new install because SSLState flips, so start the script but don't monitor.
            Write-DscStatus "Not UsePKI Running EnableEHTTP.ps1"
            $ScriptFile = Join-Path -Path $PSScriptRoot -ChildPath "EnableEHTTP.ps1"
            Invoke-DotSource -Script $ScriptFile -Arguments $ConfigFilePath, $LogPath, $firstRun
            Write-DscStatus "EnableEHTTP.ps1 done"
        }
        elseif (-not $installInProgress) {
            Write-DscStatus "UsePKI Running EnableHTTPS.ps1"
            $ScriptFile = Join-Path -Path $PSScriptRoot -ChildPath "EnableHTTPS.ps1"
            Invoke-DotSource -Script $ScriptFile -Arguments $ConfigFilePath, $LogPath, $firstRun
            Write-DscStatus "EnableHTTPS.ps1 done"
        }

        # Invoke update download
        while (-not $installInProgress -and ($updatepack.State -eq 327682 -or $updatepack.State -eq 262145 -or $updatepack.State -eq 327679)) {

            # Package not downloaded
            if ($updatepack.State -eq 327682) {

                Write-DscStatus "Invoking download for '$($updatepack.Name)', waiting for download to begin."
                try {
                    $updatepack = Start-CmSiteUpdatePackageDownload -UpdatePackage $updatepack
                }
                catch {
                    $downloadFailure = $_.Exception.Message
                    Write-DscStatus "$downloadFailure The site remains on baseline build $originalbuildnumber; stopping Phase 8 before dependent roles are configured." -Failure
                    return
                }
                Restart-Service -DisplayName "SMS_Executive" -ErrorAction SilentlyContinue
                Start-Sleep 120                               

                # Check state
                $updatepack = Get-CmSiteUpdateByPackageGuid -PackageGuid $updatePackageGuid -PackageName $updatePackageName
                $downloadstarttime = get-date
                while ($updatepack.State -eq 327682) {

                    # Get update state
                    Write-DscStatus "Waiting for '$($updatepack.Name)' download to begin" -RetrySeconds 60
                    Start-Sleep 60

                    # Check state again
                    $downloadspan = New-TimeSpan -Start $downloadstarttime -End (Get-Date)
                    $updatepack = Get-CmSiteUpdateByPackageGuid -PackageGuid $updatePackageGuid -PackageName $updatePackageName

                    # Trigger restart every 5 mins
                    if (0 -eq $downloadspan.Minutes % 5) {
                        Write-DscStatus "Still waiting for '$($updatepack.Name)' download to begin, Restarting SmsExec."
                        Restart-Service -DisplayName "SMS_Executive" -ErrorAction SilentlyContinue
                    }

                    # Been an hour, increment retry counter
                    if ($downloadspan.Hours -ge 1) {
                        Write-DscStatus "Still waiting for '$($updatepack.Name)' download to begin, Restarting SmsExec and incrementing retry counter."
                        Restart-Service -DisplayName "SMS_Executive"
                        $downloadretrycount++
                        Start-Sleep 120
                        $downloadstarttime = get-date
                    }

                    # Give up and fail after 2 hours
                    if ($downloadretrycount -ge 2) {
                        Write-DscStatus "Timed out waiting for '$($updatepack.Name)' download to start."
                        break
                    }
                }
            }

            # Give up and fail
            if ($downloadretrycount -ge 2) {
                break
            }

            #waiting package downloaded
            $downloadstarttime = get-date
            while ($updatepack.State -eq 262145) {
                Write-DscStatus "Download in progress. Waiting for '$($updatepack.Name)' download to complete" -RetrySeconds 30
                Start-Sleep 30
                $updatepack = Get-CmSiteUpdateByPackageGuid -PackageGuid $updatePackageGuid -PackageName $updatePackageName
                $downloadspan = New-TimeSpan -Start $downloadstarttime -End (Get-Date)
                if ($downloadspan.Minutes -ge 30) {
                    Write-DscStatus "Still waiting for '$($updatepack.Name)' download to complete'. Restarting SmsExec."
                    Restart-Service -DisplayName "SMS_Executive"
                    Start-Sleep 120
                    $downloadstarttime = get-date
                }
            }

            #downloading failed
            if ($updatepack.State -eq 327679) {
                $retrytimes++
                Start-Sleep 300
                continue
            }
        }

        if ($downloadretrycount -ge 2) {
            Write-DscStatus "Timed out waiting for '$($updatepack.Name)' download to complete."
            $upgradingfailed = $true
            $upgradeFailureReason = "Timed out waiting for '$($updatepack.Name)' download after $downloadretrycount bounded retry windows."
            break
        }

        # trigger prerequisites check after the package downloaded
        if (-not $installInProgress) {
            try {
                Invoke-CMSiteUpdatePrerequisiteCheck -Name $updatepack.Name
            }
            catch {
                Write-DscStatus "WARNING: Invoke-CMSiteUpdatePrerequisiteCheck threw: $_"
            }
        }
        $count = 0
        while (-not $installInProgress -and $updatepack.State -ne 196607 -and $updatepack.State -ne 131074 -and $updatepack.State -ne 131075 -and $updatepack.State -ne 262143 -and $updatepack.State -ne 196612 -and $updatepack.State -ne 196609) {

            $count++
            if ($count -eq 12) {
                try {
                    Invoke-CMSiteUpdatePrerequisiteCheck -Name $updatepack.Name
                }
                catch {
                    Write-DscStatus "WARNING: Invoke-CMSiteUpdatePrerequisiteCheck retry threw: $_"
                }
            }
            if ($count -ge 30) {
                breaK
            }
            Write-DscStatus "[$($state[$updatepack.State])] Prereq check for '$($updatepack.Name)'."
            Start-Sleep 90
            $updatepack = Get-CmSiteUpdateByPackageGuid -PackageGuid $updatePackageGuid -PackageName $updatePackageName
            
        }

        if (-not $installInProgress -and $updatepack.State -eq 196607) {
            Write-DscStatus "Update State: PREREQ_FAILED"
            $retrytimes++
            Start-Sleep 100
            continue
        }

        if ($InstalltoAO) {
            try {
                Get-ChildItem "SQLSERVER:\Sql\$sqlServerName\DEFAULT\AvailabilityGroups\$sqlAOGroupName\AvailabilityDatabases" | Resume-SqlAvailabilityDatabase -ErrorAction SilentlyContinue
                Get-ChildItem "SQLSERVER:\Sql\$sqlNode2\DEFAULT\AvailabilityGroups\$sqlAOGroupName\AvailabilityDatabases" | Resume-SqlAvailabilityDatabase -ErrorAction SilentlyContinue
                Get-ChildItem "SQLSERVER:\Sql\$sqlNode1\DEFAULT\AvailabilityGroups\$sqlAOGroupName\AvailabilityDatabases" | Resume-SqlAvailabilityDatabase -ErrorAction SilentlyContinue
            }
            catch {}
        }
        # trigger setup after the prerequisites check
        if (-not $installInProgress) {
            Write-DscStatus "Calling Install-CMSiteUpdate -Name $updatepack.Name -SkipPrerequisiteCheck -Force"
            try {
                Install-CMSiteUpdate -Name $updatepack.Name -SkipPrerequisiteCheck -Force
            }
            catch {
                # Check if the update started installing despite the error
                $updatepack = Get-CmSiteUpdateByPackageGuid -PackageGuid $updatePackageGuid -PackageName $updatePackageName
                if ($updatepack.State -ge 196609 -and $updatepack.State -le 196629) {
                    Write-DscStatus "Install-CMSiteUpdate threw but update is now installing (state $($updatepack.State)). Monitoring."
                }
                else {
                    Write-DscStatus "WARNING: Install-CMSiteUpdate threw: $_"
                    $retrytimes++
                    Start-Sleep 60
                    continue
                }
            }
        }
        # Bounded, self-healing monitor loop. The OLD loop was UNBOUNDED and only
        # exited on PREREQ_ERROR / INSTALL_FAILED / INSTALL_SUCCESS -- so a wedged
        # update on a TOP-LEVEL site (a CAS / standalone primary has NO parent) spun
        # forever. Two live wedges seen on CT1-CS1SITE applying 2309: (a) a
        # same-version update parking at INSTALL_WAITING_PARENT (196611) forever, and
        # (b) a genuine 9106->9122 update sitting at INSTALL_IN_PROGRESS (196609) for
        # 120 min while cmupdate.log idle-polled ("Waiting for changes ... 600s").
        # Add: an overall deadline, a shared stuck-state self-heal for 196611 AND a
        # prolonged 196609 (already-at-target => accept as done; else a one-shot
        # SMS_EXECUTIVE bounce so cmupdate/hman re-evaluate), a last-chance
        # build-based fast-accept at the deadline, and cmupdate/hman/dmpdownloader
        # log tails on give-up.
        $monitorStart = Get-Date
        $monitorDeadlineMin = 120
        $smsExecSelfHealed = $false
        $lastMonitorState = $null
        $stateUnchangedSince = Get-Date
        # False once a state refresh has failed: $updatepack is then a frozen snapshot, so
        # "State unchanged" means "not read", which is not evidence of a wedge.
        $stateReadOk = $true
        while ($updatepack.State -ne 196607 -and $updatepack.State -ne 262143 -and $updatepack.State -ne 196612) {
            if ($updatepack.Flag -eq 1) {
                Write-DscStatus "Update State: PREREQ_ONLY"
                try {
                    Install-CMSiteUpdate -Name $updatepack.Name -SkipPrerequisiteCheck -Force
                }
                catch {
                    Write-DscStatus "WARNING: Install-CMSiteUpdate (PREREQ_ONLY) threw: $_"
                }
            }    
            #if ($updatepack.State -eq 131074 -and $updatepack.Flag -eq 1) {
            # PREREQ_SUCCESS and Flag = 1 means the update is in prereq only mode.
            #    Install-CMSiteUpdate -Name $updatepack.Name -SkipPrerequisiteCheck -Force
            #}

            $elapsedMin = ((Get-Date) - $monitorStart).TotalMinutes

            # Track how long we've sat on the SAME state. A healthy install walks
            # THROUGH the detailed sub-states (196620-196629); a wedge sits on one
            # state -- typically 196609 INSTALL_IN_PROGRESS or 196611
            # INSTALL_WAITING_PARENT -- with cmupdate.log idle ("Waiting for changes
            # ... updates will be polled in 600 seconds").
            if ($updatepack.State -ne $lastMonitorState) {
                $lastMonitorState = $updatepack.State
                $stateUnchangedSince = Get-Date
            }
            $stateStuckMin = ((Get-Date) - $stateUnchangedSince).TotalMinutes

            # A top-level site (a CAS / standalone primary has NO parent) can sit
            # indefinitely once cmupdate goes idle -- both at INSTALL_WAITING_PARENT
            # (196611, waiting on a parent that doesn't exist) and at a wedged
            # INSTALL_IN_PROGRESS (196609, observed live on CT1-CS1SITE applying
            # 2309: State stuck at 196609 for 120 min while cmupdate.log idle-polled).
            # For either: (1) if the site's ACTUAL BuildNumber already reached the
            # target build, the update effectively applied -- accept as done (the
            # package State just never flipped to INSTALL_SUCCESS); otherwise
            # (2) bounce SMS_EXECUTIVE once so CONFIGURATION_MANAGER_UPDATE / hman
            # re-evaluate the cmupdate.box trigger. WAITING_PARENT is anomalous
            # immediately (threshold 8m); IN_PROGRESS is a normal *active* state, so
            # only treat it as wedged after a long stall on the SAME state (45m) to
            # avoid disrupting a legitimate long-running install.
            $stuckState = ($updatepack.State -eq 196611) -or ($updatepack.State -eq 196609)
            $stuckThreshold = if ($updatepack.State -eq 196611) { 8 } else { 45 }
            if ($stuckState -and $stateReadOk -and $stateStuckMin -ge $stuckThreshold) {
                $isTopLevel = $false
                $curBuild = 0
                try {
                    $selfSite = Get-CMSite | Where-Object { $_.SiteCode -eq $sitecode }
                    if ($selfSite -and [string]::IsNullOrEmpty("$($selfSite.ReportingSiteCode)")) { $isTopLevel = $true }
                    [int]::TryParse("$($selfSite.BuildNumber)", [ref]$curBuild) | Out-Null
                }
                catch {}

                if ($isTopLevel) {
                    if ($targetBuild -and $curBuild -ge $targetBuild) {
                        Write-DscStatus "'$($updatepack.Name)' stuck at $($state[$updatepack.State]) on top-level site $sitecode for $([int]$stateStuckMin)m, but site is already at build $curBuild (>= $targetBuild). Treating as already-updated and continuing."
                        $updateCompleted = $true
                        break
                    }
                    if (-not $smsExecSelfHealed) {
                        Write-DscStatus "'$($updatepack.Name)' stuck at $($state[$updatepack.State]) on top-level site $sitecode for $([int]$stateStuckMin)m. Restarting SMS_EXECUTIVE once to force CONFIGURATION_MANAGER_UPDATE to re-evaluate. See cmupdate.log/hman.log."
                        Restart-Service -DisplayName "SMS_Executive" -ErrorAction SilentlyContinue
                        $smsExecSelfHealed = $true
                        Start-Sleep -Seconds 120
                    }
                }
            }

            # Overall deadline: scrape cmupdate/hman/dmpdownloader tails and fail with
            # an actionable message instead of spinning forever.
            if ($elapsedMin -ge $monitorDeadlineMin) {
                $diag = ""
                try {
                    $cmSetupPath = 'HKLM:\SOFTWARE\Microsoft\SMS\Setup'
                    $cmInstallDir = $null
                    if (Test-Path -LiteralPath $cmSetupPath) {
                        $cmSetup = Get-ItemProperty -LiteralPath $cmSetupPath -ErrorAction Stop
                        $installDirProperty = $cmSetup.PSObject.Properties['Installation Directory']
                        if ($installDirProperty) { $cmInstallDir = $installDirProperty.Value }
                    }
                    if ($cmInstallDir) {
                        # cmupdate.log is the decisive one -- tail it deeper. The 2303->2309
                        # in-console update hangs mid-install in a KNOWN product bug
                        # (ADO #26532278 / #17508537): cmupdate's DCOM step wedges when the
                        # HKLM\SOFTWARE\Microsoft\Ole MachineAccessRestriction /
                        # MachineLaunchRestriction values are absent, leaving the package at
                        # INSTALL_IN_PROGRESS while the monitor thread idle-polls cmupdate.box.
                        $logTails = @{ 'cmupdate.log' = 60; 'hman.log' = 8; 'dmpdownloader.log' = 8 }
                        foreach ($lg in $logTails.Keys) {
                            $lp = Join-Path $cmInstallDir "Logs\$lg"
                            if (Test-Path $lp) {
                                $tail = (Get-Content -Path $lp -Tail $logTails[$lg] -ErrorAction SilentlyContinue) -join "`n"
                                if ($tail) { $diag += "`n--- $lg (tail) ---`n$tail" }
                            }
                        }
                    }
                }
                catch {}

                # Read-only probe of the DCOM/OLE machine restriction values behind the
                # known 2303->2309 stuck-upgrade bug (ADO #26532278). If either value is
                # missing, surface it -- that is the prime suspect for a wedged
                # INSTALL_IN_PROGRESS on this hop (fixed in later builds; the RTM 2309
                # in-console update still hits it).
                try {
                    $olePath = 'HKLM:\SOFTWARE\Microsoft\Ole'
                    $oleProps = if (Test-Path -LiteralPath $olePath) {
                        Get-ItemProperty -LiteralPath $olePath -ErrorAction Stop
                    }
                    $haveAccess = $oleProps -and $null -ne $oleProps.MachineAccessRestriction
                    $haveLaunch = $oleProps -and $null -ne $oleProps.MachineLaunchRestriction
                    if (-not $haveAccess -or -not $haveLaunch) {
                        $diag += "`n--- DCOM/OLE restriction check ---`nMachineAccessRestriction present: $haveAccess; MachineLaunchRestriction present: $haveLaunch. MISSING value(s) match ADO #26532278 (2303->2309 upgrade hangs when these HKLM\SOFTWARE\Microsoft\Ole values are absent). Workaround: set default DCOM COM Security limits (dcomcnfg -> My Computer -> COM Security -> Edit Limits) to populate them, then reboot + rerun."
                    }
                    else {
                        $diag += "`n--- DCOM/OLE restriction check ---`nMachineAccessRestriction + MachineLaunchRestriction both present (not the ADO #26532278 missing-value signature)."
                    }
                }
                catch {}
                # Last-chance fast-accept: if the site's actual BuildNumber reached
                # the target build, the update applied even though the package State
                # never flipped to INSTALL_SUCCESS -- accept it rather than failing.
                $finalBuild = 0
                try {
                    $selfSiteF = Get-CMSite | Where-Object { $_.SiteCode -eq $sitecode }
                    [int]::TryParse("$($selfSiteF.BuildNumber)", [ref]$finalBuild) | Out-Null
                }
                catch {}
                if ($targetBuild -and $finalBuild -ge $targetBuild) {
                    Write-DscStatus "Update '$($updatepack.Name)' did not reach INSTALL_SUCCESS within $monitorDeadlineMin min (last state: $($state[$updatepack.State]) [$($updatepack.State)]), but site $sitecode is at build $finalBuild (>= $targetBuild). Treating as already-updated.$diag"
                    $updateCompleted = $true
                    break
                }
                Write-DscStatus "Update '$($updatepack.Name)' did not complete within $monitorDeadlineMin min (last state: $($state[$updatepack.State]) [$($updatepack.State)]). cmupdate.log went idle without reaching INSTALL_SUCCESS. See cmupdate.log/hman.log.$diag"
                $upgradingfailed = $true
                $upgradeFailureReason = "Update '$($updatepack.Name)' exceeded the ${monitorDeadlineMin}-minute monitor deadline in state $($state[$updatepack.State]) [$($updatepack.State)]."
                $updateCompleted = $true
                break
            }

            Write-DscStatus "Updating to '$($updatepack.Name)'. Current State: $($state[$updatepack.State]) ($([int]$elapsedMin)m/$monitorDeadlineMin`m)"
            Start-Sleep -Seconds 60
            # Cleared first: a swallowed failure here used to leave the PREVIOUS poll's rows
            # in $instance, so a dead query kept logging a stale timestamp as current progress.
            $instance = $null
            try {
                $instance = Get-CimInstance -Class SMS_CM_UpdatePackDetailedMonitoring -Namespace root/SMS/site_$sitecode -Filter "PackageGuid='$($updatepack.PackageGuid)'" | Where-Object { $_.Progress -and $_.Progress -lt 100 }
            }
            catch {
                Write-DscStatus "Detailed update progress unavailable this poll: $_" -NoLog
            }
            if ($instance) {
                Write-DscStatus "$($instance[0].MessageTime.ToShortDateString()) $($instance[0].MessageTime.ToLongTimeString()) $($instance[0].Description)" -NoLog
            }
            start-sleep -seconds 60

            try {
                $updatepack = Get-CmSiteUpdateByPackageGuid -PackageGuid $updatePackageGuid -PackageName $updatePackageName -MaximumAttempts 1 -RetrySeconds 0 -SuppressFailureStatus
                $stateReadOk = $true
            }
            catch {
                $stateReadOk = $false
                Write-DscStatus "WARNING: could not refresh update state for '$($updatepack.Name)': $_. Every State value reported below is the last SUCCESSFUL read, not a current one."
            }
        }

        if ($updatepack.State -eq 196612) {
            Write-DscStatus "'$($updatepack.Name)' update completed. Current State: $($state[$updatepack.State])"

            # we need waiting the copying files finished if there is only one site
            $toplevelsite = Get-CMSite | Where-Object { $_.ReportingSiteCode -eq "" }
            if ((Get-CMSite).count -eq 1) {

                Write-DscStatus "'$($updatepack.Name)' update completed. Current State: $($state[$updatepack.State]). Waiting for file copy to finish."

                $path = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Setup' -Name 'Installation Directory'
                $fileversion = (Get-Item ($path + '\cd.latest\SMSSETUP\BIN\X64\setup.exe')).VersionInfo.FileVersion.split('.')[2]

                while ($fileversion -ne $toplevelsite.BuildNumber) {
                    Start-Sleep 60
                    $fileversion = (Get-Item ($path + '\cd.latest\SMSSETUP\BIN\X64\setup.exe')).VersionInfo.FileVersion.split('.')[2]
                }

                # Wait for copying files finished
                Start-Sleep 120
                $updateCompleted = $true
            }
        }

        if ($updatepack.state -eq 199612 ) {
            $updateCompleted = $true
            break
        }

        if ($updatepack.State -eq 196607 -or $updatepack.State -eq 262143 ) {
            $retrytimes++
            $terminalStateName = "$($state[$updatepack.State])"
            $terminalStateCode = [int]$updatepack.State
            if ($retrytimes -ge 3) {
                $upgradingfailed = $true
                $upgradeFailureReason = "Update '$($updatepack.Name)' reached terminal state $terminalStateName [$terminalStateCode] on attempt $retrytimes of 3."
                Write-DscStatus "$upgradeFailureReason No retries remain." -Warning
                break
            }

            Write-DscStatus "Update '$($updatepack.Name)' reached terminal state $terminalStateName [$terminalStateCode] on attempt $retrytimes of 3. Capturing retry evidence, then retrying in 300 seconds." -Warning
            try {
                $cmSetup = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\SMS\Setup' -ErrorAction Stop
                $retryLogDir = Join-Path "$($cmSetup.'Installation Directory')" 'Logs'
                foreach ($retryLogName in @('cmupdate.log', 'hman.log', 'dmpdownloader.log')) {
                    $retryLogPath = Join-Path $retryLogDir $retryLogName
                    if (-not (Test-Path -LiteralPath $retryLogPath -PathType Leaf)) { continue }
                    foreach ($retryLogLine in @(Get-Content -LiteralPath $retryLogPath -Tail 20 -ErrorAction Stop)) {
                        if ([string]::IsNullOrWhiteSpace("$retryLogLine")) { continue }
                        Write-DscStatus "[CMUpdateRetry][$retryLogName][$terminalStateName/$terminalStateCode] $("$retryLogLine".Trim())" -NoStatus -Warning
                    }
                }
            }
            catch {
                Write-DscStatus "[CMUpdateRetry] Could not capture product-log tails before retry: $($_.Exception.Message)" -NoStatus -Warning
            }
            Start-Sleep 300
            continue
        }
    }

    if ($upgradingfailed -eq $true -or $downloadretrycount -ge 2) {
        $failedUpdateName = if ($updatePackageName) { $updatePackageName } elseif ($updatepack.Name) { "$($updatepack.Name)" } else { "Configuration Manager $($cmo.version)" }
        if (-not $upgradeFailureReason) {
            $upgradeFailureReason = "Upgrade to '$failedUpdateName' failed after exhausting the bounded retry policy."
        }

        if ($failedUpdateName.ToLowerInvariant().Contains("hotfix")) {
            Write-DscStatus "$upgradeFailureReason The failed package is a hotfix; recording the failure as a warning and continuing." -Warning
            $Configuration.UpgradeSCCM.Status = 'Completed'
        }
        else {
            $Configuration.UpgradeSCCM.Status = 'Error'
            $Configuration.UpgradeSCCM.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
            Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
            Write-DscStatus "$upgradeFailureReason Stopping before primary-site and dependent-role configuration. Host failure collection will pull cmupdate.log, hman.log, dmpdownloader.log, provider state, and the workflow transcript." -Failure
            throw $upgradeFailureReason
        }
    }
    else {
        $Configuration.UpgradeSCCM.Status = 'Completed'
    }
}
else {

    # Write action completed, PS can start when UpgradeSCCM.EndTime is not empty
    $Configuration.UpgradeSCCM.Status = 'Completed'
    $Configuration.UpgradeSCCM.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    $Configuration.UpgradeSCCM.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
}

if ($installAction -eq "InstallPrimarySite") {

    # We're done, Update Actions file
    $Configuration.UpgradeSCCM.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile

}
else {

    # Write action completed, PS can start when UpgradeSCCM.EndTime is not empty
    $Configuration.UpgradeSCCM.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile

    if ($PSVMs) {

        #Set each Primary to Started
        foreach ($PSVM in $PSVMs) {

            # Set Delegation for CMPivot
            try {
                if ($SQLVM) {
                    if ($SQLVM.SqlServiceAccount) {
                        if ($SQLVM.SqlServiceAccount -ne "LocalSystem") {
                            $SQLServiceAccountCAS = Get-ADUser -Identity $SQLVM.SqlServiceAccount -Properties PrincipalsAllowedToDelegateToAccount
                        }
                        else {
                            $SQLServiceAccountCAS = Get-ADComputer -Identity $SQLVM.vmName -Properties PrincipalsAllowedToDelegateToAccount
                        }
                    }
                    else {
                        $SQLServiceAccountCAS = Get-ADComputer -Identity $SQLVM.vmName -Properties PrincipalsAllowedToDelegateToAccount
                    }
                }
                else {
                    $SQLServiceAccountCAS = Get-ADComputer -Identity $ThisVM.vmName -Properties PrincipalsAllowedToDelegateToAccount

                }

                $user = $false
                if ($PSVM.remoteSQLVM) {
                    $PriSQLVM = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $($PSVM.remoteSQLVM) }
                    if ($PriSQLVM.SqlServiceAccount) {
                        if ($PriSQLVM.SqlServiceAccount -ne "LocalSystem") {
                            $SQLServiceAccountPRI = Get-ADUser -Identity $PriSQLVM.SqlServiceAccount -Properties PrincipalsAllowedToDelegateToAccount
                            $user = $true
                        }
                        else {
                            $SQLServiceAccountPRI = Get-ADComputer -Identity $PriSQLVM.vmName -Properties PrincipalsAllowedToDelegateToAccount
                        }
                    }
                    else {
                        $SQLServiceAccountPRI = Get-ADComputer -Identity $PriSQLVM.vmName -Properties PrincipalsAllowedToDelegateToAccount
                    }
                }
                else {
                    $SQLServiceAccountPRI = Get-ADComputer -Identity $PSVM.vmName -Properties PrincipalsAllowedToDelegateToAccount
                }

                if ($user) {
                    Set-ADUser -Identity $SQLServiceAccountPRI -PrincipalsAllowedToDelegateToAccount $SQLServiceAccountCAS
                }
                else {
                    Set-ADComputer -Identity $SQLServiceAccountPRI -PrincipalsAllowedToDelegateToAccount $SQLServiceAccountCAS
                }
            }
            catch {
                Write-DscStatus "Delegation failed $_"
                start-sleep -seconds 60
            }
            $propName = "PSReadyToUse" + $PSVM.VmName
            if (-not $Configuration.$propName) {
                $PSReadytoUse = @{
                    Status    = 'NotStart'
                    StartTime = ''
                    EndTime   = ''
                }
                $Configuration | Add-Member -MemberType NoteProperty -Name  $propName  -Value  $PSReadytoUse -Force

            }
            if ($Configuration.$propName -is [System.Collections.IDictionary]) {
                $Configuration.$propName['ReplicationVerified'] = $false
            }
            else {
                $Configuration.$propName | Add-Member -NotePropertyName ReplicationVerified -NotePropertyValue $false -Force
            }
            $Configuration.$propName.Status = 'Running'
            $Configuration.$propName.StartTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
            $Configuration.$propName.EndTime = ''
            Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
        }

        # A previous timeout could have written Completed without an active link.
        $waitList = @()
        foreach ($PSVM in $PSVMs) {
            $waitList += $PSVM.vmName
        }

        if ($waitList.Count -eq 0) {
            Write-DscStatus "All replication links already active. Skipping wait."
        }
        else {
            #Wait for primaries that still need verification
            foreach ($PSVM in $PSVMs) {
                if ($waitList -notcontains $PSVM.vmName) { continue }
                $PSSiteCode = $PSVM.siteCode
                $PSSystemServer = Get-CMSiteSystemServer -SiteCode $PSSiteCode
                $psWaitStart = Get-Date
                $psRegistrationWaitSeconds = 14400
                $psWorkflowRoot = "FileSystem::\\$($PSVM.vmName)\$(Split-Path $LogPath -Leaf)"
                Write-DscStatus "Waiting for Primary site $PSSiteCode ($($PSVM.vmName)) installation to finish"
                while (!$PSSystemServer) {
                    Assert-ScriptWorkflowDependencyCanContinue -MachineName $PSVM.vmName -Root $psWorkflowRoot
                    # Elapsed goes in the TEXT: the host only records status CHANGES, and this
                    # poll is also the only guest-log evidence that the wait is still alive.
                    $psWaitElapsed = (Get-Date) - $psWaitStart
                    $psWaitMin = [int]$psWaitElapsed.TotalMinutes
                    if ($psWaitElapsed.TotalSeconds -ge $psRegistrationWaitSeconds) {
                        throw "Primary site $PSSiteCode ($($PSVM.vmName)) was not visible via Get-CMSiteSystemServer within $psRegistrationWaitSeconds seconds. Workflow receipts: $psWorkflowRoot. Primary installation readiness is unverified."
                    }
                    Write-DscStatus "Waiting for Primary site $PSSiteCode ($($PSVM.vmName)) to show up via Get-CMSiteSystemServer (${psWaitMin}m elapsed)" -RetrySeconds 30
                    Start-Sleep -Seconds 30
                    $PSSystemServer = Get-CMSiteSystemServer -SiteCode $PSSiteCode
                }
                Write-DscStatus "Primary site $PSSiteCode ($($PSVM.vmName)) is visible via Get-CMSiteSystemServer ($([int]((Get-Date) - $psWaitStart).TotalMinutes)m elapsed)."
            }

            Write-DscStatus "Primary is installed. Waiting for replication link to be 'Active'"
        }

        # --- DRS stale-status self-heal helpers (force-send the primary's global changes) ---
        # The wedge: a child primary finishes init and flips its OWN ServerData.SiteStatus to
        # ReplicationActive(125), but the CAS reads the primary's status from its own replicated copy
        # of ServerData, which can lag ~50 min. While stale, the CAS logs "Publisher not active" and the
        # link sits NotStarted - and the built-in reinit below only fires on Failed/Degraded/Error, so it
        # never triggers. spDRSSendChangesForGroup run on the PRIMARY flushes its pending global changes
        # (including that status row) up to the CAS - exactly what the DRS message builder calls internally
        # (guarded by context_info), idempotent, and a no-op when nothing is pending. Proven on cstest8 to
        # collapse the ~50-min dead-wait to ~20s. Requires the wait-loop account to have rights on the
        # primary's SQL; on any failure we log and fall back to the existing wait (no worse than today).
        function Get-PrimarySqlDataSourceForResync {
            param($PrimaryVM, $DeployCfg, $DomainFqdn)
            return Get-VmSqlConnectionTarget -SiteVm $PrimaryVM -DeployConfig $DeployCfg -DomainFullName $DomainFqdn
        }
        function Test-DrsForceSendProbeDue {
            param(
                [datetime]$Now,
                [int]$StuckMinutes,
                [int]$ThresholdMinutes,
                [int]$Attempts,
                [int]$MaxAttempts,
                [AllowNull()][object]$LastSend,
                [int]$SendCooldownMinutes,
                [AllowNull()][object]$LastProbe,
                [int]$ProbeCooldownMinutes
            )
            if ($StuckMinutes -lt $ThresholdMinutes -or $Attempts -ge $MaxAttempts) { return $false }
            if ($null -ne $LastSend -and ($Now - [datetime]$LastSend).TotalMinutes -lt $SendCooldownMinutes) { return $false }
            if ($null -ne $LastProbe -and ($Now - [datetime]$LastProbe).TotalMinutes -lt $ProbeCooldownMinutes) { return $false }
            return $true
        }
        function Invoke-DrsForceSendOnPrimary {
            param($PrimaryVM, $PrimarySiteCode, $DeployCfg, $DomainFqdn)
            $r = [pscustomobject]@{ DataSource = $null; Database = $null; Groups = 0; Sent = 0; Failed = 0; Error = $null; SelfStatus = $null; Skipped = $false; SkipReason = $null }
            try {
                $ds = Get-PrimarySqlDataSourceForResync -PrimaryVM $PrimaryVM -DeployCfg $DeployCfg -DomainFqdn $DomainFqdn
                $db = "CM_$PrimarySiteCode"
                $r.DataSource = $ds
                $r.Database = $db
                $cs = "Data Source=$ds;Initial Catalog=$db;Integrated Security=True;Connect Timeout=15;Encrypt=False;TrustServerCertificate=True"
                $conn = New-Object System.Data.SqlClient.SqlConnection $cs
                $conn.Open()
                try {
                    # Self-active precheck: the force-send only does real work when the primary has already
                    # flipped its OWN ServerData.SiteStatus to ReplicationActive(125) but the CAS hasn't yet
                    # observed it (the stale-status wedge). On fabrikam the gate could fire while the primary
                    # was still in ReplicationMaintenance(120) / "Site is NOT active" - at which point there is
                    # no status row to flush and the sproc is a pure no-op. Read the primary's own status row
                    # first and only force-send when it is genuinely self-active.
                    $statusCmd = $conn.CreateCommand()
                    $statusCmd.CommandText = "SELECT SiteStatus FROM ServerData WHERE SiteCode = @sc"
                    $statusCmd.CommandTimeout = 30
                    [void]$statusCmd.Parameters.AddWithValue("@sc", $PrimarySiteCode)
                    $statusVal = $statusCmd.ExecuteScalar()
                    if ($null -ne $statusVal -and $statusVal -isnot [System.DBNull]) { $r.SelfStatus = [int]$statusVal }
                    if ($r.SelfStatus -ne 125) {
                        # Not self-active yet (e.g. 120 ReplicationMaintenance / 115 ReplicationInitializing).
                        # Nothing to flush - skip the send so we don't fire prematurely.
                        $r.Skipped = $true
                        $r.SkipReason = 'PrimaryNotSelfActive'
                        return $r
                    }
                    $listCmd = $conn.CreateCommand()
                    $listCmd.CommandText = "SELECT ReplicationGroup FROM ReplicationData WHERE ReplicationPattern = 'global' ORDER BY ReplicationGroup"
                    $listCmd.CommandTimeout = 30
                    $groups = @()
                    $rdr = $listCmd.ExecuteReader()
                    while ($rdr.Read()) { $groups += [string]$rdr['ReplicationGroup'] }
                    $rdr.Close()
                    $r.Groups = $groups.Count
                    if ($r.Groups -eq 0) {
                        $r.Skipped = $true
                        $r.SkipReason = 'NoGlobalGroups'
                        return $r
                    }
                    foreach ($grp in $groups) {
                        try {
                            $execCmd = $conn.CreateCommand()
                            $execCmd.CommandText = "EXEC dbo.spDRSSendChangesForGroup @ReplicationGroup = @rg"
                            $execCmd.CommandTimeout = 120
                            [void]$execCmd.Parameters.AddWithValue("@rg", $grp)
                            [void]$execCmd.ExecuteNonQuery()
                            $r.Sent++
                        }
                        catch { $r.Failed++ }
                    }
                }
                finally { $conn.Close() }
            }
            catch { $r.Error = $_.Exception.Message }
            return $r
        }
        # --- DRS ground-truth health check (trust SQL data, NOT the lagging monitoring summary) ---
        # Get-CMDatabaseReplicationStatus reads the RCM link-summary view ("Summarizing all replication links
        # for monitoring UI"), which is recomputed lazily and can sit at Failed/NotStarted for many minutes
        # AFTER replication has actually recovered. The authoritative truth lives in the CAS's own site DB:
        #   * ServerData.SiteStatus = ReplicationActive for BOTH the CAS site and this child primary, AND
        #   * no DRS_MessageActivity_Send row for the primary has LastSendResult < 0 (a real send error).
        # ReplicationActive is 125 on a child primary; the CAS reports its OWN status as 225 (the top-level /
        # central-administration site uses the 200-series), though some hierarchies show the CAS at 125 too -
        # so we treat BOTH 125 and 225 as active and don't assume which side reports which. When this holds the
        # link is functionally Active regardless of what the summary still says. Proven on fabrikam (2026-06-22):
        # summary stuck Link=Failed for 45m while ServerData was active on both sides and every send result was
        # >= 0. Runs against the CAS's own CM_<CAS> over the already-resolved CAS SQL data source; on any error
        # it returns Healthy=$false so the loop falls back to the normal wait.
        $drsActiveStatuses = @(125, 225)  # ReplicationActive: 125 (child primary), 225 (CAS / top-level)
        function Test-DrsLinkHealthyViaSql {
            param($CasSqlDataSource, $CasDbName, $CasSiteCode, $PriSiteCode, $ActiveStatuses)
            $h = [pscustomobject]@{ Healthy = $false; CasStatus = $null; PriStatus = $null; NegativeSends = $null; Error = $null }
            try {
                $cs = "Data Source=$CasSqlDataSource;Initial Catalog=$CasDbName;Integrated Security=True;Connect Timeout=15;Encrypt=False;TrustServerCertificate=True"
                $conn = New-Object System.Data.SqlClient.SqlConnection $cs
                $conn.Open()
                try {
                    $sdCmd = $conn.CreateCommand()
                    $sdCmd.CommandText = "SELECT SiteCode, SiteStatus FROM ServerData WHERE SiteCode IN (@cas, @pri)"
                    $sdCmd.CommandTimeout = 30
                    [void]$sdCmd.Parameters.AddWithValue("@cas", $CasSiteCode)
                    [void]$sdCmd.Parameters.AddWithValue("@pri", $PriSiteCode)
                    $rdr = $sdCmd.ExecuteReader()
                    while ($rdr.Read()) {
                        $sc = [string]$rdr['SiteCode']
                        $st = [int]$rdr['SiteStatus']
                        if ($sc -eq $CasSiteCode) { $h.CasStatus = $st }
                        elseif ($sc -eq $PriSiteCode) { $h.PriStatus = $st }
                    }
                    $rdr.Close()
                    $negCmd = $conn.CreateCommand()
                    $negCmd.CommandText = "SELECT COUNT(*) FROM DRS_MessageActivity_Send WHERE SiteCode = @pri AND LastSendResult < 0"
                    $negCmd.CommandTimeout = 30
                    [void]$negCmd.Parameters.AddWithValue("@pri", $PriSiteCode)
                    $h.NegativeSends = [int]$negCmd.ExecuteScalar()
                    if (($h.CasStatus -in $ActiveStatuses) -and ($h.PriStatus -in $ActiveStatuses) -and $h.NegativeSends -eq 0) {
                        $h.Healthy = $true
                    }
                }
                finally { $conn.Close() }
            }
            catch { $h.Error = $_.Exception.Message }
            return $h
        }

        function ConvertTo-MemLabsDrsInitializationPercent {
            param([AllowNull()][object]$Value)

            $text = [Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)
            if ($text.Trim() -ieq 'N/A') { return $null }
            if ($text -notmatch '^\s*(\d+(?:\.\d+)?)\s*%?\s*$') {
                throw "Unrecognized DRS initialization percentage '$text'."
            }
            $percent = 0.0
            if (-not [double]::TryParse($Matches[1], [Globalization.NumberStyles]::Float,
                    [Globalization.CultureInfo]::InvariantCulture, [ref]$percent) -or
                $percent -lt 0 -or $percent -gt 100) {
                throw "DRS initialization percentage '$text' is outside 0-100."
            }
            return $percent
        }

        function Get-MemLabsFailedDrsLinkGroups {
            param(
                [Parameter(Mandatory)][string]$CasSqlDataSource,
                [Parameter(Mandatory)][string]$CasDbName,
                [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9]{3}$')][string]$CasSiteCode,
                [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9]{3}$')][string]$PriSiteCode
            )

            $groups = [Collections.Generic.List[object]]::new()
            $seen = [Collections.Generic.HashSet[int]]::new()
            $connection = New-Object System.Data.SqlClient.SqlConnection "Data Source=$CasSqlDataSource;Initial Catalog=$CasDbName;Integrated Security=True;Connect Timeout=15;Encrypt=False;TrustServerCertificate=True"
            $command = $null
            $reader = $null
            try {
                $connection.Open()
                $command = $connection.CreateCommand()
                $command.CommandTimeout = 30
                $command.CommandText = @'
SELECT DISTINCT rd.ID, rd.ReplicationGroup, links.SiteSending, links.SiteReceiving, links.Status AS LinkStatus
FROM dbo.RCM_ReplicationLinkStatus AS links
INNER JOIN dbo.ReplicationData AS rd ON rd.ID = links.ReplicationID
WHERE ((links.SiteSending = @cas AND links.SiteReceiving = @pri)
    OR (links.SiteSending = @pri AND links.SiteReceiving = @cas))
  AND links.Status IN (6, 8, 9)
ORDER BY rd.ID
'@
                [void]$command.Parameters.AddWithValue('@cas', $CasSiteCode)
                [void]$command.Parameters.AddWithValue('@pri', $PriSiteCode)
                $reader = $command.ExecuteReader()
                while ($reader.Read()) {
                    $group = [pscustomobject]@{
                        ID = [int]$reader['ID']
                        ReplicationGroup = "$($reader['ReplicationGroup'])"
                        SiteSending = "$($reader['SiteSending'])"
                        SiteReceiving = "$($reader['SiteReceiving'])"
                        LinkStatus = [int]$reader['LinkStatus']
                    }
                    $samePair = ($group.SiteSending -eq $CasSiteCode -and $group.SiteReceiving -eq $PriSiteCode) -or
                        ($group.SiteSending -eq $PriSiteCode -and $group.SiteReceiving -eq $CasSiteCode)
                    if (-not $samePair -or $group.LinkStatus -notin 6, 8, 9 -or
                        $group.ID -le 0 -or -not $group.ReplicationGroup) {
                        throw 'Failed-link SQL query returned unverified or out-of-scope replication data; no reinitialization is safe.'
                    }
                    if ($seen.Add($group.ID)) { $groups.Add($group) }
                }
            }
            finally {
                if ($reader) { $reader.Dispose() }
                if ($command) { $command.Dispose() }
                $connection.Dispose()
            }
            return $groups.ToArray()
        }

        function Invoke-MemLabsDrsGroupReinitialization {
            param(
                [Parameter(Mandatory)][object]$Group,
                [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9]{3}$')][string]$CasSiteCode,
                [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9]{3}$')][string]$PriSiteCode,
                [ValidateRange(1, 60)][int]$OperationTimeoutSeconds = 60
            )

            $samePair = ($Group.SiteSending -eq $CasSiteCode -and $Group.SiteReceiving -eq $PriSiteCode) -or
                ($Group.SiteSending -eq $PriSiteCode -and $Group.SiteReceiving -eq $CasSiteCode)
            [uint32]$groupId = 0
            if (-not $samePair -or $Group.LinkStatus -notin 6, 8, 9 -or
                -not [uint32]::TryParse("$($Group.ID)", [ref]$groupId) -or $groupId -eq 0) {
                throw 'InitializeData requires a verified failed group from the requested site pair.'
            }
            $result = Invoke-CimMethod -Namespace "root\SMS\site_$CasSiteCode" -ClassName SMS_ReplicationGroup `
                -MethodName InitializeData -Arguments @{
                    ReplicationGroupID = $groupId
                    SiteCode1 = $CasSiteCode
                    SiteCode2 = $PriSiteCode
                } -OperationTimeoutSec $OperationTimeoutSeconds -ErrorAction Stop
            if (-not $result -or $null -eq $result.ReturnValue -or
                ($result.ReturnValue -isnot [int] -and $result.ReturnValue -isnot [uint32])) {
                throw "InitializeData for group $groupId returned no valid result."
            }
            if ($result.ReturnValue -ne 0) {
                throw "InitializeData for '$($Group.ReplicationGroup)' ($groupId), $CasSiteCode -> $PriSiteCode failed with ReturnValue=$($result.ReturnValue)."
            }
            [pscustomobject]@{
                ID = $groupId; ReplicationGroup = "$($Group.ReplicationGroup)"
                SiteCode1 = $CasSiteCode; SiteCode2 = $PriSiteCode; ReturnValue = $result.ReturnValue
            }
        }

        # Replication wait with timeout, failure detection, and reinit
        $drsStartTime = Get-Date
        $drsTimeoutSec = 120 * 60  # 2 hours
        $drsLastObservation = @{}
        # Get-CMDatabaseReplicationStatus LinkStatus / GlobalState / SiteState enum. Authoritative source:
        # AdminConsole SMS_ReplicationLinkSummary-LinkStatus.resx (the SAME table backs all four columns):
        #   0=Deleted, 1=Tombstoned, 2=Active, 3=Interim, 4=Initializing, 5=NotStarted(being configured),
        #   6=Error, 7=Unknown, 8=Degraded, 9=Failed, 99=N/A
        # Only 6/8/9 are genuine failures the InitializeData reinit can recover; 3/4/5 are healthy in-progress
        # states (4=Initializing was previously mislabeled "Failed" by $stateMap, which is what made a healthy
        # link print as "Link=Failed" while the gate correctly treated it as not-failed).
        $failedStates = @(6, 8, 9)  # Error, Degraded, Failed -> reinit territory
        $failedSinceTime = @{}     # per-primary tracking
        $reinitAttempted = @{}
        $drsReinitHistory = @{}
        $reinitCooldownMin = 10
        $sleepSeconds = 30

        # DRS stale-status force-send self-heal (tunables + per-primary tracking)
        $forceSendThresholdMin = 3      # link stuck at 100% init / not-active / not-failed this long -> force-send
        $forceSendMaxAttempts = 2       # cap force-send attempts per primary
        $forceSendCooldownMin = 5       # minimum gap between attempts
        $forceSendProbeCooldownMin = 2  # minimum gap between self-active SQL probes
        $forceSendStuckSince = @{}      # when the non-failed stuck window started, per primary
        $forceSendCount = @{}           # attempts made, per primary
        $forceSendLastAttempt = @{}     # timestamp of last real force-send, per primary
        $forceSendLastProbe = @{}       # timestamp of last primary self-active probe

        # Display labels for the four replication state columns - values match the authoritative
        # SMS_ReplicationLinkSummary-LinkStatus.resx enum above (do NOT diverge from it).
        $stateMap = @{ 0 = "Deleted"; 1 = "Tombstoned"; 2 = "Active"; 3 = "Interim"; 4 = "Initializing"; 5 = "NotStarted"; 6 = "Error"; 7 = "Unknown"; 8 = "Degraded"; 9 = "Failed"; 99 = "N/A" }

        # CAS's own site DB data source (for the SQL ground-truth health check below). Mirrors the CAS SQL
        # resolution used elsewhere in this script (honors named instance / non-default or SQLAO port).
        $casSqlDataSource = $sqlServerName
        if ($sqlInstanceName -and $sqlInstanceName -ine 'MSSQLSERVER') { $casSqlDataSource = "$sqlServerName\$sqlInstanceName" }
        if ($sqlPort -and $sqlPort -ne 1433) { $casSqlDataSource = "$sqlServerName,$sqlPort" }
        $casDbName = "CM_$SiteCode"

        while ($waitList.Count -gt 0) {
            foreach ($PSVM in $PSVMs) {
                if ($waitList -notcontains $PSVM.VmName) {
                    continue
                }
                $PSSiteCode = $PSVM.siteCode
                $drsElapsed = [int]((Get-Date) - $drsStartTime).TotalSeconds
                $drsElapsedMin = [int]($drsElapsed / 60)

                if ($drsElapsed -ge $drsTimeoutSec) {
                    $propName = "PSReadyToUse" + $PSVM.VmName
                    $drsFailureReason = "DRS replication readiness for $SiteCode -> $PSSiteCode timed out after ${drsElapsedMin}m. The Primary is NOT ready; inspect DRSReadinessFailure.json and both sites' rcmctrl.log."
                    $Configuration.$propName.Status = 'Error'
                    $Configuration.$propName.ReplicationVerified = $false
                    $Configuration.$propName.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
                    $Configuration.InstallSCCM.Status = 'Error'
                    $Configuration.InstallSCCM.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
                    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
                    try {
                        [ordered]@{
                            CapturedAtUtc = [datetime]::UtcNow.ToString('o')
                            SourceSite = $SiteCode
                            TargetSite = $PSSiteCode
                            Primary = $PSVM.VmName
                            ElapsedSeconds = $drsElapsed
                            Error = $drsFailureReason
                            LastObservations = $drsLastObservation
                        } | ConvertTo-Json -Depth 6 -ErrorAction Stop |
                            Set-Content -LiteralPath (Join-Path $LogPath 'DRSReadinessFailure.json') -Encoding UTF8 -ErrorAction Stop
                    }
                    catch { Write-DscStatus "DRS readiness failure snapshot could not be written: $($_.Exception.Message)" -Warning }
                    Write-DscStatus $drsFailureReason -Failure -MachineName $PSVM.VmName
                    throw $drsFailureReason
                }

                # Wait for replication ready
                $replicationStatus = Get-CMDatabaseReplicationStatus -Site2 $PSSiteCode
                $initializationPercent = $null
                $percentageError = ''
                try {
                    $initializationPercent = ConvertTo-MemLabsDrsInitializationPercent -Value $replicationStatus.GlobalInitPercentage
                    if ($null -eq $initializationPercent) {
                        Write-DscStatus "DRS initialization percentage is not applicable yet; numeric 100-percent recovery remains disabled. Link readiness is checked independently." -MachineName $PSVM.VmName
                    }
                }
                catch {
                    $percentageError = $_.Exception.Message
                    Write-DscStatus "DRS initialization percentage was NOT measured: $percentageError. The 100-percent recovery gate is suppressed." -Warning -MachineName $PSVM.VmName
                }
                $drsLastObservation[$PSVM.VmName] = [ordered]@{
                    CapturedAtUtc = [datetime]::UtcNow.ToString('o')
                    StatusReturned = $null -ne $replicationStatus
                    LinkStatus = $replicationStatus.LinkStatus
                    CasToPrimaryGlobal = $replicationStatus.Site1ToSite2GlobalState
                    PrimaryToCasGlobal = $replicationStatus.Site2ToSite1GlobalState
                    PrimaryToCasSite = $replicationStatus.Site2ToSite1SiteState
                    GlobalInitPercentage = $replicationStatus.GlobalInitPercentage
                    InitializationPercent = $initializationPercent
                    PercentageError = $percentageError
                    SqlHealth = $null
                    Reinitialization = $drsReinitHistory[$PSVM.VmName]
                }

                if ( $replicationStatus.LinkStatus -ne 2 -or $replicationStatus.Site1ToSite2GlobalState -ne 2 -or $replicationStatus.Site2ToSite1GlobalState -ne 2 -or $replicationStatus.Site2ToSite1SiteState -ne 2 ) {
                    $linkName = $stateMap[[int]$replicationStatus.LinkStatus]; if (-not $linkName) { $linkName = "$($replicationStatus.LinkStatus)" }
                    $g12Name = $stateMap[[int]$replicationStatus.Site1ToSite2GlobalState]; if (-not $g12Name) { $g12Name = "$($replicationStatus.Site1ToSite2GlobalState)" }
                    $g21Name = $stateMap[[int]$replicationStatus.Site2ToSite1GlobalState]; if (-not $g21Name) { $g21Name = "$($replicationStatus.Site2ToSite1GlobalState)" }
                    $s21Name = $stateMap[[int]$replicationStatus.Site2ToSite1SiteState]; if (-not $s21Name) { $s21Name = "$($replicationStatus.Site2ToSite1SiteState)" }

                    # AUTHORITATIVE GROUND TRUTH: before trusting the (lagging) monitoring summary's Failed/
                    # NotStarted verdict - which would trigger a needless reinit and a long false wait - ask the
                    # CAS's own site DB directly. If ServerData shows BOTH the CAS and this primary at
                    # ReplicationActive (125 child / 225 CAS) and there are no failed sends for the primary, the
                    # link is functionally Active and we complete now, regardless of the stale summary.
                    $sqlHealth = Test-DrsLinkHealthyViaSql -CasSqlDataSource $casSqlDataSource -CasDbName $casDbName -CasSiteCode $SiteCode -PriSiteCode $PSSiteCode -ActiveStatuses $drsActiveStatuses
                    $drsLastObservation[$PSVM.VmName].SqlHealth = $sqlHealth
                    if ($sqlHealth.Healthy) {
                        Write-DscStatus "Replication link is Active per SQL ground truth (ServerData: $SiteCode=$($sqlHealth.CasStatus), $PSSiteCode=$($sqlHealth.PriStatus); 0 failed sends) - the monitoring summary still lags (Link=$linkName, CAS->PRI=$g12Name, PRI->CAS=$g21Name, Site=$s21Name) (${drsElapsedMin}m elapsed)" -MachineName $PSVM.VmName
                        Write-DscStatus "$SiteCode -> $PSSiteCode replication link Active (SQL ground truth)"
                        $waitList = @($waitList | Where-Object { $_ -ne $PSVM.vmName })
                        $propName = "PSReadyToUse" + $PSVM.VmName
                        $Configuration.$propName.Status = 'Completed'
                        $Configuration.$propName.ReplicationVerified = $true
                        $Configuration.$propName.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
                        Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
                        continue
                    }

                    # Detect failed/degraded link and attempt reinit
                    $linkInFailedState = [int]$replicationStatus.LinkStatus -in $failedStates -or `
                        [int]$replicationStatus.Site1ToSite2GlobalState -in $failedStates -or `
                        [int]$replicationStatus.Site2ToSite1GlobalState -in $failedStates -or `
                        [int]$replicationStatus.Site2ToSite1SiteState -in $failedStates
                    # The force-send self-heal targets the *idle* NotStarted/Unknown wedge only. If any column is
                    # actively progressing (Interim=3 / Initializing=4) the link is moving on its own, so a
                    # force-send would be premature noise - track that so the gate below can hold off.
                    $progressingStates = @(3, 4)  # Interim, Initializing
                    $linkIsProgressing = [int]$replicationStatus.LinkStatus -in $progressingStates -or `
                        [int]$replicationStatus.Site1ToSite2GlobalState -in $progressingStates -or `
                        [int]$replicationStatus.Site2ToSite1GlobalState -in $progressingStates -or `
                        [int]$replicationStatus.Site2ToSite1SiteState -in $progressingStates
                    if ($linkInFailedState) {
                        if (-not $failedSinceTime[$PSVM.VmName]) {
                            $failedSinceTime[$PSVM.VmName] = Get-Date
                            Write-DscStatus "DRS link is in a failed/degraded state (Link=$linkName, CAS->PRI=$g12Name, PRI->CAS=$g21Name, Site=$s21Name). Will attempt reinit after $reinitCooldownMin minutes." -MachineName $PSVM.VmName
                        }
                        $failedMin = [int]((Get-Date) - $failedSinceTime[$PSVM.VmName]).TotalMinutes
                        if ($failedMin -ge $reinitCooldownMin -and -not $reinitAttempted[$PSVM.VmName]) {
                            $reinitAttempted[$PSVM.VmName] = $true
                            Write-DscStatus "DRS link has been failed for $failedMin minutes. Attempting reinitialization via SMS_ReplicationGroup.InitializeData..." -MachineName $PSVM.VmName
                            $recovery = [ordered]@{
                                AttemptedAtUtc = [datetime]::UtcNow.ToString('o')
                                Groups = @(); Requests = @(); Error = ''
                            }
                            $drsReinitHistory[$PSVM.VmName] = $recovery
                            $drsLastObservation[$PSVM.VmName].Reinitialization = $recovery
                            try {
                                # Group.Status is global catalog data, not the per-link failure state.
                                $failedGroups = @(Get-MemLabsFailedDrsLinkGroups -CasSqlDataSource $casSqlDataSource `
                                    -CasDbName $casDbName -CasSiteCode $SiteCode -PriSiteCode $PSSiteCode)
                                $recovery.Groups = $failedGroups
                                if ($failedGroups.Count) {
                                    foreach ($group in $failedGroups) {
                                        $remainingRecoverySeconds = [math]::Floor($drsTimeoutSec - ((Get-Date) - $drsStartTime).TotalSeconds)
                                        if ($remainingRecoverySeconds -le 0) { throw 'DRS deadline reached before submitting another recovery request.' }
                                        $request = Invoke-MemLabsDrsGroupReinitialization -Group $group -CasSiteCode $SiteCode -PriSiteCode $PSSiteCode `
                                            -OperationTimeoutSeconds ([int][math]::Min(60, $remainingRecoverySeconds))
                                        $recovery.Requests += $request
                                        Write-DscStatus "InitializeData accepted '$($group.ReplicationGroup)' (ID=$($group.ID)) for $SiteCode -> $PSSiteCode. This is a recovery request, not verified readiness; waiting for the link to become Active." -MachineName $PSVM.VmName
                                    }
                                }
                                else {
                                    Write-DscStatus "No current failed replication groups were measured for $SiteCode -> $PSSiteCode in SQL; no InitializeData request was submitted. The readiness gate remains in place." -Warning -MachineName $PSVM.VmName
                                }
                            }
                            catch {
                                $recovery.Error = $_.Exception.Message
                                Write-DscStatus "DRS recovery failed: $($recovery.Error). Readiness is NOT inferred from this failure; evidence is retained for the deadline capture." -Warning -MachineName $PSVM.VmName
                            }
                        }
                    }
                    else {
                        if ($failedSinceTime[$PSVM.VmName]) {
                            Write-DscStatus "DRS link is no longer in a failed state (Link=$linkName). Continuing to wait for Active." -MachineName $PSVM.VmName
                            $failedSinceTime[$PSVM.VmName] = $null
                            $reinitAttempted[$PSVM.VmName] = $false
                        }
                    }

                    # The idle-stuck window must be continuous. Reset it on any
                    # progress/failure or percentage regression, not only while the
                    # summary happens to report 100%.
                    if ($linkInFailedState -or $linkIsProgressing -or $null -eq $initializationPercent -or $initializationPercent -lt 100) {
                        $forceSendStuckSince[$PSVM.VmName] = $null
                        $forceSendLastProbe[$PSVM.VmName] = $null
                    }

                    if ($null -ne $initializationPercent -and $initializationPercent -ge 100) {
                        # Init complete but link not yet active - show which states are pending
                        $pending = @()
                        if ($replicationStatus.LinkStatus -ne 2) { $pending += "Link=$linkName" }
                        if ($replicationStatus.Site1ToSite2GlobalState -ne 2) { $pending += "Global($SiteCode->$PSSiteCode)=$g12Name" }
                        if ($replicationStatus.Site2ToSite1GlobalState -ne 2) { $pending += "Global($PSSiteCode->$SiteCode)=$g21Name" }
                        if ($replicationStatus.Site2ToSite1SiteState -ne 2) { $pending += "Site($PSSiteCode->$SiteCode)=$s21Name" }
                        $pendingStr = $pending -join ", "
                        Write-DscStatus "Init 100% complete, waiting for link activation. Pending: $pendingStr (${drsElapsedMin}m elapsed)" -RetrySeconds $sleepSeconds -MachineName $PSVM.VmName

                        # DRS stale-status self-heal: 100% init done, link NOT active, NOT failed, and NOT actively
                        # progressing - i.e. genuinely idle-stuck at NotStarted(5)/Unknown(7) (the "Publisher not
                        # active" wedge the reinit path above does not cover, since reinit only fires on
                        # Failed/Degraded/Error). A link that is Interim(3)/Initializing(4) is moving on its own and
                        # is intentionally left alone. Force-send the primary's global changes to flush its
                        # ReplicationActive status up to the CAS. Gated, bounded, and fully logged.
                        if (-not $linkInFailedState -and -not $linkIsProgressing) {
                            if (-not $forceSendStuckSince[$PSVM.VmName]) { $forceSendStuckSince[$PSVM.VmName] = Get-Date }
                            $stuckMin = [int]((Get-Date) - $forceSendStuckSince[$PSVM.VmName]).TotalMinutes
                            $attemptsSoFar = [int]$forceSendCount[$PSVM.VmName]
                            $now = Get-Date
                            $probeDue = Test-DrsForceSendProbeDue -Now $now -StuckMinutes $stuckMin `
                                -ThresholdMinutes $forceSendThresholdMin -Attempts $attemptsSoFar `
                                -MaxAttempts $forceSendMaxAttempts -LastSend $forceSendLastAttempt[$PSVM.VmName] `
                                -SendCooldownMinutes $forceSendCooldownMin -LastProbe $forceSendLastProbe[$PSVM.VmName] `
                                -ProbeCooldownMinutes $forceSendProbeCooldownMin
                            if ($probeDue) {
                                $forceSendLastProbe[$PSVM.VmName] = $now
                                try {
                                    $fsResult = Invoke-DrsForceSendOnPrimary -PrimaryVM $PSVM -PrimarySiteCode $PSSiteCode -DeployCfg $deployConfig -DomainFqdn $DomainFullName
                                    if ($fsResult.Error) {
                                        Write-DscStatus "DRS self-active probe could NOT run on the primary's SQL ($($fsResult.DataSource) / $($fsResult.Database)): $($fsResult.Error). No change made; next probe is eligible in $forceSendProbeCooldownMin minute(s)." -MachineName $PSVM.VmName
                                    }
                                    elseif ($fsResult.Skipped) {
                                        if ($fsResult.SkipReason -eq 'NoGlobalGroups') {
                                            Write-DscStatus "DRS force-send deferred: primary $PSSiteCode is self-active but returned no global replication groups. Nothing was sent and no attempt was consumed; next probe is eligible in $forceSendProbeCooldownMin minute(s)." -MachineName $PSVM.VmName
                                        }
                                        else {
                                            # Primary has not yet flipped its own ServerData.SiteStatus to ReplicationActive(125)
                                            # - there is nothing pending to flush, so the send would be a no-op (this is what
                                            # happened on fabrikam PS2, which was still in ReplicationMaintenance when the gate
                                            # first fired). The probe has its own short cooldown and does not consume a
                                            # real force-send attempt.
                                            Write-DscStatus "DRS force-send deferred: primary $PSSiteCode is not self-active yet (its own ServerData.SiteStatus=$($fsResult.SelfStatus); ReplicationActive is 125). Nothing was sent; next self-active probe is eligible in $forceSendProbeCooldownMin minute(s)." -MachineName $PSVM.VmName
                                        }
                                    }
                                    else {
                                        $forceSendCount[$PSVM.VmName] = $attemptsSoFar + 1
                                        $forceSendLastAttempt[$PSVM.VmName] = $now
                                        Write-DscStatus "DRS stale-status self-heal: link idle-stuck ${stuckMin}m at 100% init (Pending: $pendingStr). Force-send attempt $($attemptsSoFar + 1)/$forceSendMaxAttempts completed on $($fsResult.DataSource) / $($fsResult.Database) (primary self-active, SiteStatus=$($fsResult.SelfStatus)): $($fsResult.Sent)/$($fsResult.Groups) global groups sent ($($fsResult.Failed) failed). Watching for the CAS to see the primary active." -MachineName $PSVM.VmName
                                    }
                                }
                                catch {
                                    Write-DscStatus "DRS self-active probe/force-send threw unexpectedly: $_. Continuing the normal wait; next probe is eligible in $forceSendProbeCooldownMin minute(s)." -MachineName $PSVM.VmName
                                }
                            }
                        }
                        # Log SQL Broker diagnostics every 5 minutes when stuck at 100% init
                        if ($drsElapsedMin -gt 0 -and $drsElapsedMin % 5 -eq 0) {
                            try {
                                $sqlQuery = @"
SELECT s.name AS [Queue], p.rows AS [Messages]
FROM sys.service_queues s
JOIN sys.partitions p ON s.object_id = p.object_id AND p.index_id = 1
WHERE s.name LIKE '%Rcm%' OR s.name LIKE '%Drs%'
ORDER BY p.rows DESC
"@
                                $sqlDs = $casSqlDataSource
                                $cs = "Data Source=$sqlDs;Initial Catalog=CM_$SiteCode;Integrated Security=True;Connect Timeout=10;Encrypt=False;TrustServerCertificate=True"
                                $conn = New-Object System.Data.SqlClient.SqlConnection $cs
                                $conn.Open()
                                try {
                                    $cmd = $conn.CreateCommand()
                                    $cmd.CommandText = $sqlQuery
                                    $reader = $cmd.ExecuteReader()
                                    $queueParts = @()
                                    while ($reader.Read()) {
                                        $queueParts += "$($reader['Queue'])=$($reader['Messages'])"
                                    }
                                    $reader.Close()
                                    if ($queueParts.Count -gt 0) {
                                        Write-DscStatus "SQL Broker queue depths: $($queueParts -join ', ')" -MachineName $PSVM.VmName
                                    }
                                }
                                finally {
                                    $conn.Close()
                                }
                            }
                            catch { }
                            # Check rcmctrl.log for errors
                            try {
                                $rcmLog = Join-Path $SMSInstallDir "Logs\rcmctrl.log"
                                if (Test-Path $rcmLog) {
                                    $lastErrors = Get-Content $rcmLog -Tail 20 | Where-Object { $_ -match 'ERROR|WARN|failed' } | Select-Object -Last 3
                                    if ($lastErrors) {
                                        foreach ($err in $lastErrors) {
                                            $errTrimmed = $err.Substring(0, [Math]::Min(200, $err.Length))
                                            Write-DscStatus "rcmctrl.log: $errTrimmed" -MachineName $PSVM.VmName
                                        }
                                    }
                                }
                            }
                            catch { }
                        }

                        Write-DscStatus "$SiteCode -> $PSSiteCode replication init done, finalizing link ($pendingStr)" -NoLog -RetrySeconds $sleepSeconds
                    }
                    else {
                        $pctText = if ($null -eq $initializationPercent) { "unmeasured (raw='$($replicationStatus.GlobalInitPercentage)')" } else { "$initializationPercent%" }
                        Write-DscStatus "$SiteCode -> $PSSiteCode global data init: $pctText (${drsElapsedMin}m elapsed)" -RetrySeconds $sleepSeconds -MachineName $PSVM.VmName
                        Write-DscStatus "$SiteCode -> $PSSiteCode replication init: $pctText" -NoLog -RetrySeconds $sleepSeconds
                    }
                }
                else {
                    Write-DscStatus "Replication link is Active (${drsElapsedMin}m elapsed)" -MachineName $PSVM.VmName
                    Write-DscStatus "$SiteCode -> $PSSiteCode replication link Active"
                    $waitList = @($waitList | Where-Object { $_ -ne $PSVM.vmName })
                    $propName = "PSReadyToUse" + $PSVM.VmName
                    $Configuration.$propName.Status = 'Completed'
                    $Configuration.$propName.ReplicationVerified = $true
                    $Configuration.$propName.EndTime = Get-Date -format "yyyy-MM-dd HH:mm:ss"
                    Write-ScriptWorkFlowData -Configuration $Configuration -ConfigurationFile $ConfigurationFile
                }
            }
            # One sleep per PASS, not per primary. With the sleep inside the foreach each pending
            # primary was only polled every (pending count) x $sleepSeconds - measured at 60s on
            # fabrikam while PS1 and PS2 both waited, halving back to 30s the moment PS1 completed.
            if ($waitList.Count -gt 0) {
                Start-Sleep -Seconds $sleepSeconds
            }
        }

        Write-DscStatus "Primary installation complete. Replication link is 'Active'."

    }
}
