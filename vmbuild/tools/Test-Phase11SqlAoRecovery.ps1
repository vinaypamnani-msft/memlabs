#requires -Version 5.1
<#
.SYNOPSIS
    Exercises guarded SQLAO rejoin and Phase 11 health verdicts without guest changes.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Extracted production scriptblocks consume fixture variables dynamically.')]
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$sourcePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'common\Common.Validation.Functional.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "$sourcePath parse errors: $($errors -join '; ')" }

$script:Assertions = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:Assertions++
    if (-not $Condition) { throw $Message }
}
function Get-TestFunction {
    param([string]$Name)
    $definitions = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    Assert-True ($definitions.Count -eq 1) "Expected one $Name definition."
    return $definitions[0]
}

$sqlAoDefinition = Get-TestFunction 'Invoke-SQLAOFunctionality'
$jobSource = Join-Path (Split-Path -Parent $PSScriptRoot) 'common\Common.ScriptBlocks.ps1'
$jobAst = [Management.Automation.Language.Parser]::ParseFile($jobSource, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'Phase 11 job source did not parse.'
$jobAssignments = @($jobAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -eq '$global:Phase11Job'
}, $true))
Assert-True ($jobAssignments.Count -eq 1) 'Expected exactly one shipped Phase 11 job.'
$jobExpression = $jobAssignments[0].Find({
    param($node)
    $node -is [Management.Automation.Language.ScriptBlockExpressionAst]
}, $false)
$phase11FixtureText = $jobExpression.ScriptBlock.GetScriptBlock().ToString().
    Replace('$using:PSScriptRoot', '$fixtureScriptRoot').
    Replace('$using:currentItem', '$currentItemFixture').
    Replace('$using:deployConfigCopy', '$deployConfigFixture').
    Replace('$using:enableVerbose', '$false').
    Replace('$using:devBranchValue', "'fixture'")
$fixtureAst = [Management.Automation.Language.Parser]::ParseInput($phase11FixtureText, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0 -and @($fixtureAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.UsingExpressionAst]
}, $true)).Count -eq 0) 'Phase 11 fixture has an unbound captured variable.'
. ([scriptblock]::Create((Get-TestFunction 'Repair-SqlAoReplicaJoin').Extent.Text))
. ([scriptblock]::Create((Get-TestFunction 'Test-SqlAoReplicaHealth').Extent.Text))

function Invoke-RejoinScenario {
    param([string]$Mode)

    $state = [pscustomobject]@{
        Mode = $Mode; Reads = 0; Joins = 0; PrimaryReads = 0
        Queries = [Collections.Generic.List[string]]::new()
    }
    $groupId = [guid]'11111111-1111-1111-1111-111111111111'
    $replicaId = [guid]'22222222-2222-2222-2222-222222222222'
    $details = [Collections.Generic.List[string]]::new()
    $groupName = "Lab ] AG's"
    function Invoke-Sqlcmd {
        param($ServerInstance, $Query, $ConnectionTimeout, $QueryTimeout, [switch]$TrustServerCertificate, $ErrorAction)

        Assert-True ($ConnectionTimeout -eq 10 -and $QueryTimeout -eq 30 -and
            $TrustServerCertificate -and $ErrorAction -eq 'Stop') 'Rejoin lost bounded SQL calls or explicit error handling.'
        Assert-True ($Query -notmatch '\b(DROP|RESTORE|FAILOVER|SEEDING_MODE)\b') 'Rejoin attempted destructive recovery or reseeding.'
        $state.Queries.Add($Query)
        if ($Query -match 'AS PrimaryRole') {
            $state.PrimaryReads++
            Assert-True ($ServerInstance -eq 'NODE1.lab.test\LAB,5143') 'Primary confirmation did not use the physical partner instance and port.'
            Assert-True ($Query.Contains("ag.name = N'Lab ] AG''s'") -and
                $Query.Contains("ar.replica_server_name = N'NODE2\LAB'") -and
                $Query.Contains('rs.is_local = 1')) 'Primary confirmation is not scoped to the exact AG and secondary.'
            if ($Mode -eq 'PrimaryQueryFailure') { throw 'synthetic primary query failure' }
            if ($Mode -eq 'NoPrimary') { return }
            $role = if ($Mode -eq 'PartnerSecondary') { 'SECONDARY' } else { 'PRIMARY' }
            $primaryName = if ($Mode -eq 'WrongPartner') { 'OTHER\LAB' } else { 'NODE1\LAB' }
            $confirmedGroup = if ($Mode -eq 'WrongGroup') { [guid]::Empty } else { $groupId }
            $confirmedReplica = if ($Mode -eq 'WrongReplica') { [guid]::Empty } else { $replicaId }
            $row = [pscustomobject]@{
                GroupId = $confirmedGroup; ReplicaId = $confirmedReplica
                PrimaryRole = $role; PrimaryReplica = $primaryName
            }
            if ($Mode -eq 'DuplicatePrimary') { return @($row, $row) }
            return $row
        }
        Assert-True ($ServerInstance -eq 'localhost\LAB') 'Membership or JOIN used a different local SQL instance.'
        if ($Query -match 'ALTER AVAILABILITY GROUP') {
            $state.Joins++
            Assert-True ($state.PrimaryReads -eq 1 -and $state.Reads -eq 1) 'JOIN ran before both independent membership checks.'
            Assert-True ($Query.Contains("group_id = '$groupId'") -and
                $Query.Contains("replica_id = '$replicaId' AND join_state = 0") -and
                $Query.Contains("SERVERPROPERTY('ServerName')") -and
                $Query.Contains("is_local = 1 AND role_desc = 'PRIMARY'") -and
                $Query.Contains("ALTER AVAILABILITY GROUP [Lab ]] AG's] JOIN;")) 'JOIN lost its identifiers, concurrent-state guard, or escaped AG identifier.'
            if ($Mode -eq 'JoinFailure') { throw 'synthetic JOIN failure' }
            return
        }
        $state.Reads++
        Assert-True ($Query.Contains('sys.availability_groups_cluster') -and
            $Query.Contains('sys.dm_hadr_availability_replica_cluster_states') -and
            $Query.Contains("ag.name = N'Lab ] AG''s'") -and
            $Query.Contains("SERVERPROPERTY('ServerName')")) 'Membership query is not bound to the configured AG and actual SQL instance.'
        if ($Mode -eq 'MembershipQueryFailure') { throw 'synthetic membership query failure' }
        if ($Mode -eq 'NoMembership' -or ($Mode -eq 'NoReadback' -and $state.Reads -gt 1)) { return }
        $joinState = if ($Mode -eq 'Joined' -or ($state.Reads -gt 1 -and $Mode -ne 'Unchanged')) { 1 } else { 0 }
        if ($Mode -eq 'JoinedFci') { $joinState = 2 }
        if ($Mode -eq 'NullState') { $joinState = $null }
        if ($Mode -eq 'DbNullState') { $joinState = [DBNull]::Value }
        if ($Mode -eq 'UnknownState') { $joinState = 3 }
        $localRole = if ($Mode -eq 'LocalPrimary') { 'PRIMARY' } else { $null }
        $name = if ($Mode -eq 'WrongLocal') { 'OTHER\LAB' } else { 'NODE2\LAB' }
        $readbackGroup = if ($Mode -eq 'ChangedGroup' -and $state.Reads -gt 1) { [guid]::Empty } else { $groupId }
        $row = [pscustomobject]@{
            GroupId = $readbackGroup; ReplicaId = $replicaId; Replica = $name
            JoinState = $joinState; JoinStateDescription = "state=$joinState"; LocalRole = $localRole
        }
        if ($Mode -eq 'DuplicateMembership') { return @($row, $row) }
        return $row
    }

    $failure = ''
    $output = @()
    try {
        $output = @(Repair-SqlAoReplicaJoin -ServerInstance 'localhost\LAB' -ReplicaName 'NODE2\LAB' `
            -PartnerServerInstance 'NODE1.lab.test\LAB,5143' -PartnerReplicaName 'NODE1\LAB' `
            -GroupName $groupName -Details $details)
    }
    catch { $failure = $_.Exception.Message }
    Assert-True ($output.Count -eq 0) "$Mode polluted the validation output stream."
    if ($Mode -in @('Joined', 'JoinedFci')) {
        Assert-True (-not $failure -and $state.Reads -eq 1 -and $state.PrimaryReads -eq 0 -and
            $state.Joins -eq 0) "$Mode unnecessarily changed an existing membership: $failure"
    }
    elseif ($Mode -eq 'Rejoin') {
        Assert-True (-not $failure -and $state.Joins -eq 1 -and $state.Reads -eq 2 -and
            @($details | Where-Object { $_ -like 'RECOVERED:*synchronization health still requires validation*' }).Count -eq 1) "Confirmed NOT_JOINED membership was not repaired and read back: $failure"
    }
    else {
        Assert-True ([bool]$failure -and @($details | Where-Object { $_ -like 'RECOVERED:*' }).Count -eq 0) "$Mode was accepted as repaired."
        $expectedJoins = if ($Mode -in @('JoinFailure', 'Unchanged', 'NoReadback', 'ChangedGroup')) { 1 } else { 0 }
        Assert-True ($state.Joins -eq $expectedJoins) "$Mode attempted an unconfirmed or repeated JOIN."
        if ($Mode -like '*QueryFailure' -or $Mode -eq 'JoinFailure') {
            Assert-True ($failure -match 'synthetic') "$Mode lost the original SQL error."
        }
    }
}
foreach ($mode in @('Joined', 'JoinedFci', 'Rejoin', 'NoMembership', 'DuplicateMembership',
        'NullState', 'DbNullState', 'UnknownState', 'WrongLocal', 'LocalPrimary', 'NoPrimary',
        'DuplicatePrimary', 'PartnerSecondary', 'WrongPartner', 'WrongGroup', 'WrongReplica',
        'MembershipQueryFailure', 'PrimaryQueryFailure', 'JoinFailure', 'Unchanged', 'NoReadback', 'ChangedGroup')) {
    Invoke-RejoinScenario -Mode $mode
}

function New-TestReplica {
    param([string]$Name, [string]$Role, [int]$IsLocal, [string]$Connection = 'CONNECTED', [string]$Health = 'HEALTHY', [int]$JoinState = 1)
    [pscustomobject]@{ GroupName = 'Lab AG'; Replica = $Name; Role = $Role; IsLocal = $IsLocal; ConnState = $Connection; Health = $Health; JoinState = $JoinState }
}
$primary = New-TestReplica 'NODE1\LAB' 'PRIMARY' 1
$secondary = New-TestReplica 'NODE2\LAB' 'SECONDARY' 0
$localSecondary = New-TestReplica 'NODE1\LAB' 'SECONDARY' 1
Assert-True (Test-SqlAoReplicaHealth -Replicas @($primary, $secondary) -LocalReplica 'NODE1\LAB' -PartnerReplica 'NODE2\LAB') 'Healthy primary coverage was rejected.'
Assert-True (Test-SqlAoReplicaHealth -Replicas @($localSecondary) -LocalReplica 'NODE1\LAB' -PartnerReplica 'NODE2\LAB') 'A secondary must validate its local DMV row, not require remote DMV rows.'
foreach ($rows in @(
        @{ Rows = @() },
        @{ Rows = @($primary) },
        @{ Rows = @($secondary) },
        @{ Rows = @($primary, $primary) },
        @{ Rows = @($primary, (New-TestReplica 'OTHER\LAB' 'SECONDARY' 0)) },
        @{ Rows = @($primary, (New-TestReplica 'NODE2\LAB' 'PRIMARY' 0)) },
        @{ Rows = @($primary, (New-TestReplica 'NODE2\LAB' 'SECONDARY' 0 'DISCONNECTED' 'HEALTHY')) },
        @{ Rows = @($primary, (New-TestReplica 'NODE2\LAB' 'SECONDARY' 0 'CONNECTED' 'NOT_HEALTHY')) },
        @{ Rows = @($primary, (New-TestReplica 'NODE2\LAB' 'SECONDARY' 0 'CONNECTED' 'HEALTHY' 0)) },
        @{ Rows = @((New-TestReplica 'NODE1\LAB' 'RESOLVING' 1)) },
        @{ Rows = @($localSecondary, $secondary) }
    )) {
    Assert-True (-not (Test-SqlAoReplicaHealth -Replicas $rows.Rows -LocalReplica 'NODE1\LAB' -PartnerReplica 'NODE2\LAB')) 'Missing, unexpected, disconnected, or unhealthy replica coverage was accepted.'
}

$healthQuery = @($sqlAoDefinition.FindAll({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$healthQuery'
        }, $true))
$healthLoop = @($sqlAoDefinition.FindAll({
            param($node)
            $node -is [Management.Automation.Language.ForStatementAst] -and
            $node.Initializer.Extent.Text -eq '$attempt = 1' -and $node.Extent.Text.Contains('Test-SqlAoReplicaHealth')
        }, $true))
$restart = @($sqlAoDefinition.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '-not $healthy' -and $node.Extent.Text.Contains('$stillDisconnected')
        }, $true))
$finalVerdict = @($sqlAoDefinition.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '-not $healthy' -and $node.Extent.Text.Contains('$dbStateQuery')
        }, $true))
Assert-True ($healthQuery.Count -eq 1 -and $healthLoop.Count -eq 1 -and $restart.Count -eq 1 -and
    $finalVerdict.Count -eq 1) 'Expected one shipped health loop, restart recovery, and final verdict.'
$healthPath = [scriptblock]::Create(@"
$($healthQuery[0].Extent.Text)
`$maxRetries = 5
`$healthy = `$false
$($healthLoop[0].Extent.Text)
$($restart[0].Extent.Text)
$($finalVerdict[0].Extent.Text)
"@)

function Invoke-HealthScenario {
    param([string]$Mode, [bool]$InitiallyPassed = $true)

    $state = [pscustomobject]@{ Reads = 0; Restarts = 0; Sleeps = 0 }
    $results = @{ Passed = $InitiallyPassed; Details = [Collections.Generic.List[string]]::new() }
    if (-not $InitiallyPassed) { $results.Details.Add('FAIL: independent cluster resource check') }
    $localSqlTarget = 'localhost\LAB'
    $localReplicaName = 'NODE1\LAB'
    $otherReplicaName = 'NODE2\LAB'
    $sqlServiceName = 'MSSQL$LAB'
    $otherNode = 'NODE2'
    $agName = "Lab AG's"
    $escapedAgName = $agName.Replace("'", "''")
    function Write-Progress { param($Activity, $Status) }
    function Start-Sleep { param($Seconds) $state.Sleeps++ }
    function Restart-Service {
        param($Name, [switch]$Force, $ErrorAction)
        Assert-True ($Name -eq 'MSSQL$LAB' -and $Force -and $ErrorAction -eq 'Stop') 'Recovery restarted the default instance instead of the configured service.'
        if ($Mode -eq 'RestartFailure') { throw 'synthetic restart failure' }
        $state.Restarts++
    }
    function Invoke-Command {
        param($ComputerName, [scriptblock]$ScriptBlock, [object[]]$ArgumentList, $ErrorAction)
        Assert-True ($ComputerName -eq 'NODE2' -and $ErrorAction -eq 'Stop') 'Recovery targeted an unexpected node.'
        & $ScriptBlock @ArgumentList
    }
    function Invoke-Sqlcmd {
        param($ServerInstance, $Query, $QueryTimeout, [switch]$TrustServerCertificate, $ErrorAction)
        Assert-True ($ServerInstance -eq 'localhost\LAB' -and $QueryTimeout -eq 30 -and
            $TrustServerCertificate -and $ErrorAction -eq 'Stop') 'Health/recovery query lost its instance, timeout, or explicit error handling.'
        Assert-True ($Query.Contains("ag.name = N'Lab AG''s'")) 'Health or diagnostic query is not scoped to the configured AG.'
        if ($Query -match 'suspend_reason_desc') { return }
        $state.Reads++
        if ($Mode -eq 'InitiallyEmpty' -and $state.Reads -eq 1) { return }
        if ($Mode -eq 'AlwaysEmpty' -or ($Mode -eq 'EmptyAfterRestart' -and $state.Restarts -gt 0)) { return }
        if ($Mode -eq 'PartialCoverage') { return $primary }
        if ($Mode -in @('InitiallyEmpty', 'InitiallyHealthy') -or
            ($Mode -eq 'Recovered' -and $state.Restarts -gt 0)) { return @($primary, $secondary) }
        if ($Mode -eq 'LocalRestart') {
            if ($state.Restarts -gt 0) { return $localSecondary }
            return New-TestReplica 'NODE1\LAB' 'SECONDARY' 1 'DISCONNECTED' 'NOT_HEALTHY'
        }
        if ($Mode -eq 'UnjoinedPartner') { return @($primary, (New-TestReplica 'NODE2\LAB' 'SECONDARY' 0 'DISCONNECTED' 'NOT_HEALTHY' 0)) }
        return @($primary, (New-TestReplica 'NODE2\LAB' 'SECONDARY' 0 'DISCONNECTED' 'NOT_HEALTHY'))
    }
    . $healthPath
    $shouldRecover = $Mode -in @('InitiallyEmpty', 'InitiallyHealthy', 'Recovered', 'LocalRestart')
    Assert-True ($healthy -eq $shouldRecover -and $results.Passed -eq ($InitiallyPassed -and $shouldRecover)) "$Mode produced an incorrect verdict or erased a prior failure."
    $failures = @($results.Details | Where-Object { $_ -like 'FAIL:*' })
    $expectedFailures = [int](-not $InitiallyPassed) + [int](-not $shouldRecover)
    Assert-True ($failures.Count -eq $expectedFailures) "$Mode logged stale or missing failure verdicts."
    if ($Mode -eq 'InitiallyEmpty') { Assert-True ($state.Reads -eq 2 -and $state.Sleeps -eq 1) 'A transient empty DMV result did not use the bounded retry.' }
    if ($Mode -in @('AlwaysEmpty', 'PartialCoverage', 'UnjoinedPartner')) {
        Assert-True ($state.Reads -eq 5 -and $state.Restarts -eq 0) 'Missing state caused success or a speculative restart.'
    }
    if ($Mode -eq 'EmptyAfterRestart') { Assert-True ($state.Reads -eq 10 -and $state.Restarts -eq 1) 'Empty post-restart state was not retried and failed closed.' }
    if ($Mode -eq 'RestartFailure') { Assert-True (($results.Details -join ' ') -match 'synthetic restart failure') 'The original restart failure was lost.' }
}
foreach ($mode in @('InitiallyHealthy', 'InitiallyEmpty', 'AlwaysEmpty', 'PartialCoverage',
        'Recovered', 'EmptyAfterRestart', 'StillDisconnected', 'RestartFailure', 'LocalRestart', 'UnjoinedPartner')) {
    Invoke-HealthScenario -Mode $mode
}
Invoke-HealthScenario -Mode 'Recovered' -InitiallyPassed $false

$membershipCheck = @($sqlAoDefinition.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$agName' -and $node.Extent.Text.Contains('$localTestDb')
        }, $true))
Assert-True ($membershipCheck.Count -eq 1) 'Required local TESTDB membership is not verified.'
& {
    $agName = "Lab AG's"
    $escapedAgName = $agName.Replace("'", "''")
    $localSqlTarget = 'localhost\LAB'
    $progressActivity = 'fixture'
    function Write-Progress { param($Activity, $Status) }
    function Invoke-Sqlcmd {
        param($ServerInstance, $Query, $QueryTimeout, [switch]$TrustServerCertificate, $ErrorAction)
        Assert-True ($ServerInstance -eq 'localhost\LAB' -and $Query.Contains('drs.is_local = 1') -and
            $Query.Contains("ag.name = N'Lab AG''s'")) 'TESTDB membership is not local to the configured AG/instance.'
        if ($Mode -eq 'Missing') { return }
        $id = if ($Mode -eq 'Local') { 5 } elseif ($Mode -eq 'ClusterOnly') { [DBNull]::Value } else { $null }
        [pscustomobject]@{ database_name = 'TESTDB'; LocalDatabaseId = $id }
    }
    foreach ($mode in @('Local', 'ClusterOnly', 'NullLocal', 'Missing')) {
        $results = @{ Passed = $true; Details = [Collections.Generic.List[string]]::new() }
        . ([scriptblock]::Create($membershipCheck[0].Extent.Text))
        Assert-True ($results.Passed -eq ($mode -eq 'Local')) "$mode confused cluster-wide TESTDB metadata with local database membership."
    }
}

$guestAssignment = @($sqlAoDefinition.FindAll({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$scriptBlock'
        }, $true))
Assert-True ($guestAssignment.Count -eq 1) 'Expected one shipped SQLAO guest block.'
$guest = & ([scriptblock]::Create("$($guestAssignment[0].Extent.Text)`n`$scriptBlock"))
$firstHelper = $guest.Ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] } | Select-Object -First 1
$initializationText = ($guest.Ast.EndBlock.Statements | Where-Object {
        $_.Extent.StartOffset -lt $firstHelper.Extent.StartOffset
    } | ForEach-Object { $_.Extent.Text }) -join "`n"
$targetStart = $guest.ToString().IndexOf('$domain = (Get-CimInstance Win32_ComputerSystem).Domain', [StringComparison]::Ordinal)
$targetEnd = $guest.ToString().IndexOf('$dnsCandidates = @(', $targetStart, [StringComparison]::Ordinal)
Assert-True ($targetStart -ge 0 -and $targetEnd -gt $targetStart) 'Physical partner SQL target setup was not found.'
$targetSetup = [scriptblock]::Create($guest.ToString().Substring($targetStart, $targetEnd - $targetStart))
& {
    function Get-CimInstance { param($ClassName) [pscustomobject]@{ Domain = 'lab.test' } }
    $otherNode = 'NODE2'
    $agName = 'Lab AG'
    foreach ($case in @(
            @{ Instance = 'MSSQLSERVER'; Port = ''; Local = 'localhost'; Partner = 'NODE2.lab.test'; Service = 'MSSQLSERVER' },
            @{ Instance = 'MSSQLSERVER'; Port = '5143'; Local = 'localhost'; Partner = 'NODE2.lab.test,5143'; Service = 'MSSQLSERVER' },
            @{ Instance = 'LAB'; Port = '5144'; Local = 'localhost\LAB'; Partner = 'NODE2.lab.test\LAB,5144'; Service = 'MSSQL$LAB' }
        )) {
        $sqlInstName = $case.Instance
        $otherSqlPort = $case.Port
        . ([scriptblock]::Create($initializationText))
        . $targetSetup
        Assert-True ($localSqlTarget -eq $case.Local -and $otherSqlTarget -eq $case.Partner -and
            $sqlServiceName -eq $case.Service) 'The shipped target setup lost a named instance or physical partner port.'
    }
}

$policyChecks = @($guest.Ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$validateDnsPolicy'
        }, $true))
Assert-True ($policyChecks.Count -eq 1) 'Expected one owner-only DNS policy probe.'
$policyCheck = [scriptblock]::Create($policyChecks[0].Extent.Text)
& {
    $clusterName = 'LAB-CLUSTER'
    $listenerName = 'LISTENER'
    $domain = 'lab.test'
    function Get-ClusterResource {
        param($ErrorAction)
        if ($policyCase -eq 'ReadFailure') { throw 'synthetic policy read failure' }
        $policyResources
    }
    function Get-ClusterParameter {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline)]$InputObject, [string]$Name)
        process { [pscustomobject]@{ Value = $InputObject.Parameters[$Name] } }
    }
    foreach ($policyCase in @('Converged','StringValues','CoreDrift','ListenerDrift','MissingTtl','ReadFailure','Ambiguous','Secondary')) {
        $validateDnsPolicy = $policyCase -ne 'Secondary'
        $policyResources = @(
            [pscustomobject]@{ ResourceType = 'Network Name'; Parameters = @{ DnsName = $clusterName; RegisterAllProvidersIP = 0; HostRecordTTL = 300 } },
            [pscustomobject]@{ ResourceType = 'Network Name'; Parameters = @{ DnsName = "$listenerName.$domain"; RegisterAllProvidersIP = 0; HostRecordTTL = 300 } }
        )
        if ($policyCase -eq 'StringValues') {
            foreach ($resource in $policyResources) {
                $resource.Parameters.RegisterAllProvidersIP = '0'
                $resource.Parameters.HostRecordTTL = '300'
            }
        }
        if ($policyCase -eq 'CoreDrift') { $policyResources[0].Parameters.HostRecordTTL = 1200 }
        if ($policyCase -eq 'ListenerDrift') { $policyResources[1].Parameters.RegisterAllProvidersIP = 1 }
        if ($policyCase -eq 'MissingTtl') { $policyResources[1].Parameters.HostRecordTTL = $null }
        if ($policyCase -eq 'Ambiguous') { $policyResources += $policyResources[0] }
        $results = @{ Passed = $true; Details = [Collections.Generic.List[string]]::new() }
        . $policyCheck
        $drift = $policyCase -in @('CoreDrift','ListenerDrift')
        Assert-True ($results.Passed -eq ($policyCase -in @('Converged','StringValues','Secondary'))) "$policyCase produced an incorrect DNS policy verdict."
        Assert-True (($results.DnsPolicyRecoveryRequired -eq $true) -eq $drift) "$policyCase attempted recovery without measured policy drift."
    }
    $policyCase = 'InvalidValue'
    $validateDnsPolicy = $true
    $invalidValues = @(
        @{ Label = 'null'; Value = $null },
        @{ Label = 'DBNull'; Value = [DBNull]::Value },
        @{ Label = 'blank'; Value = '' },
        @{ Label = 'whitespace'; Value = ' ' },
        @{ Label = 'text'; Value = 'unknown' },
        @{ Label = 'negative'; Value = '-1' },
        @{ Label = 'overflow'; Value = '4294967296' },
        @{ Label = 'fraction'; Value = '0.5' },
        @{ Label = 'array'; Value = @(0, 0) }
    )
    foreach ($parameterName in @('RegisterAllProvidersIP','HostRecordTTL')) {
        foreach ($invalid in $invalidValues) {
            $policyResources = @(
                [pscustomobject]@{ ResourceType = 'Network Name'; Parameters = @{ DnsName = $clusterName; RegisterAllProvidersIP = 0; HostRecordTTL = 1200 } },
                [pscustomobject]@{ ResourceType = 'Network Name'; Parameters = @{ DnsName = $listenerName; RegisterAllProvidersIP = 0; HostRecordTTL = 300 } }
            )
            $policyResources[1].Parameters[$parameterName] = $invalid.Value
            $results = @{ Passed = $true; Details = [Collections.Generic.List[string]]::new() }
            . $policyCheck
            Assert-True (-not $results.Passed -and $results.DnsPolicyRecoveryRequired -ne $true -and
                @($results.Details | Where-Object { $_ -like "OK: '$listenerName' DNS policy*" }).Count -eq 0) "$parameterName $($invalid.Label) accepted unreadable policy or permitted repair after a late read failure."
        }
    }
}

. $sourcePath
$coordinationRoot = Join-Path ([IO.Path]::GetTempPath()) ("MemLabs-SqlAoTests-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $coordinationRoot -ErrorAction Stop
Set-Content -LiteralPath (Join-Path $coordinationRoot 'Common.ps1') -Value 'param([switch]$InJob, [switch]$VerboseEnabled, [string]$DevBranch)' -Encoding UTF8 -ErrorAction Stop
try {
& {
    $Common = [pscustomobject]@{ TempPath = $coordinationRoot; LogPath = $null }
    $state = [pscustomobject]@{ Calls = 0; Arguments = @(); Guest = $null }
    function Test-SQLFunctionality { param($VMName, $CurrentItem, $DeployConfig) return $true }
    function Write-Log { param($Message, [switch]$LogOnly, [switch]$Warning) }
    function Invoke-VmCommand {
        param($VmName, $VmDomainName, [scriptblock]$ScriptBlock, [string[]]$ArgumentList,
            $DisplayName, [switch]$SuppressLog, [switch]$AsJob, $TimeoutSeconds, [switch]$PollProgress)
        Assert-True ($AsJob -and $TimeoutSeconds -eq 600 -and $PollProgress) 'The SQLAO guest call lost its bounded monitored execution.'
        $state.Calls++
        $state.Arguments = $ArgumentList
        $state.Guest = $ScriptBlock
        [pscustomobject]@{ ScriptBlockOutput = @{ Passed = $true; DnsDiagnostics = $null } }
    }
    function Format-TestResult { param($VMName, $RoleLabel, $Result) return $Result.ScriptBlockOutput.Passed }
    $node1 = [pscustomobject]@{
        vmName = 'NODE1'; role = 'SQLAO'; OtherNode = 'NODE2'; sqlInstanceName = 'LAB'; sqlPort = 5143
        AlwaysOnListenerName = 'LISTENER'; AlwaysOnGroupName = 'Lab AG'; AGIPAddress = '192.0.2.20'
        ClusterName = 'LAB-CLUSTER'; ClusterIPAddress = '192.0.2.21'; FileServerVM = 'FS1'
    }
    $node2 = [pscustomobject]@{ vmName = 'NODE2'; role = 'SQLAO'; sqlInstanceName = 'LAB'; sqlPort = 5144 }
    $config = [pscustomobject]@{
        vmOptions = [pscustomobject]@{ domainName = 'lab.test'; prefix = 'LAB-' }
        virtualMachines = @($node1, $node2)
    }
    foreach ($node in @($node1, $node2)) {
        Assert-True (Test-SQLAOFunctionality -VMName $node.vmName -CurrentItem $node -DeployConfig $config) 'The host-to-guest result handoff changed.'
        $partnerPort = if ($node.vmName -eq 'NODE1') { '5144' } else { '5143' }
        Assert-True ($state.Arguments.Count -eq 12 -and $state.Arguments[10] -eq $partnerPort -and
            $state.Arguments[11] -eq [string]($node.vmName -eq 'NODE1') -and
            $state.Guest.Ast.ParamBlock.Parameters.Count -eq 12 -and
            $state.Guest.Ast.ParamBlock.Parameters[10].Name.VariablePath.UserPath -eq 'otherSqlPort' -and
            $state.Guest.ToString().Contains('Repair-SqlAoReplicaJoin -ServerInstance $localSqlTarget')) 'The actual host call dropped the physical partner port or guarded recovery.'
    }
    $config.virtualMachines = @($node2)
    Assert-True (Test-SQLAOFunctionality -VMName 'NODE2' -CurrentItem $node2 -DeployConfig $config) 'A retained single-node instance no longer uses basic SQL validation.'
    Assert-True ($state.Calls -eq 2) 'The single-node path attempted to repair an absent partner.'

    $config.virtualMachines = @($node1, $node2)
    $dnsState = [pscustomobject]@{
        Mode = ''; Validations = 0; Repairs = 0; Formats = 0
        Messages = [Collections.Generic.List[string]]::new()
    }
    function Add-Phase11Output { param($Text, $Level) $dnsState.Messages.Add([string]$Text) }
    function Format-TestResult {
        param($VMName, $RoleLabel, $Result)
        $dnsState.Formats++
        return $Result.ScriptBlockOutput.Passed
    }
    function Invoke-VmCommand {
        param($VmName, $VmDomainName, [scriptblock]$ScriptBlock, [object[]]$ArgumentList,
            $DisplayName, [switch]$SuppressLog, [switch]$AsJob, $TimeoutSeconds, [switch]$PollProgress)
        if ($DisplayName -eq 'Phase11-SQLAO-Test') {
            $dnsState.Validations++
            Assert-True ($ArgumentList[11] -eq ($dnsState.Mode -notin @('Secondary','Legacy'))) 'DNS policy probe was not scoped to the configured owner and supported topology.'
            $drift = $dnsState.Mode -ne 'NoDrift' -and ($dnsState.Validations -eq 1 -or $dnsState.Mode -eq 'Persistent')
            [pscustomobject]@{
                ScriptBlockFailed = $false
                ScriptBlockOutput = @{
                    Passed = -not $drift -and $dnsState.Mode -ne 'PriorFailure'
                    DnsPolicyRecoveryRequired = $drift; DnsDiagnostics = $null
                    Details = @("FAIL: original validation $($dnsState.Validations)")
                }
            }
        }
        elseif ($DisplayName -eq 'Phase11-SQLAO-DnsPolicy-Recovery') {
            $dnsState.Repairs++
            Assert-True ($VmName -eq 'NODE1' -and $AsJob -and $TimeoutSeconds -eq 900 -and
                $ArgumentList.Count -eq 7 -and $ArgumentList[3] -eq '192.0.2.21' -and
                $ArgumentList[4] -eq '192.0.2.20' -and $ArgumentList[5] -eq 'False' -and
                $ArgumentList[6] -eq 300) 'DNS recovery lost its exact owner, scalar IPs, policy, or bounded execution.'
            [pscustomobject]@{
                TimedOut = $dnsState.Mode -eq 'Timeout'
                ScriptBlockFailed = $dnsState.Mode -eq 'TransportFailure'
                ScriptBlockOutput = if ($dnsState.Mode -eq 'Malformed') { 'unexpected' } else {
                    [pscustomobject]@{
                        Success = $dnsState.Mode -ne 'Failure'; Details = @('verified DNS policy')
                        Errors = @('synthetic repair failure')
                    }
                }
            }
        }
        else { throw "Unexpected invocation '$DisplayName'." }
    }
    foreach ($mode in @('Once','Persistent','PriorFailure','Failure','Malformed','TransportFailure','Timeout','NoDrift','Secondary','Legacy','Retry')) {
        $dnsState.Mode = $mode
        $dnsState.Validations = 0
        $dnsState.Repairs = 0
        $dnsState.Formats = 0
        $dnsState.Messages.Clear()
        $node1.ClusterIPAddress = if ($mode -eq 'Legacy') { '10.250.250.21' } else { '192.0.2.21' }
        $target = if ($mode -eq 'Secondary') { $node2 } else { $node1 }
        $passed = Test-SQLAOFunctionality -VMName $target.vmName -CurrentItem $target -DeployConfig $config -RecoveryRetry:($mode -eq 'Retry')
        $repaired = $mode -notin @('NoDrift','Secondary','Legacy','Retry')
        $retried = $mode -in @('Once','Persistent','PriorFailure')
        Assert-True ($passed -eq ($mode -in @('Once','NoDrift'))) "$mode produced the wrong complete-validation verdict."
        Assert-True ($dnsState.Repairs -eq [int]$repaired -and $dnsState.Validations -eq (1 + [int]$retried)) "$mode was not bounded to one owner repair and one complete retry."
        if ($mode -in @('Failure','Malformed','TransportFailure')) {
            Assert-True ($dnsState.Formats -eq 0 -and
                ($dnsState.Messages -join '; ') -like '*PRE-RECOVERY (not revalidated): FAIL: original validation 1*') "$mode replayed stale findings as current or hid the recovery failure."
        }
        if ($mode -eq 'Timeout') {
            Assert-True ($dnsState.Formats -eq 0 -and
                ($dnsState.Messages -join '; ') -like '*cleanup is unconfirmed*') 'Timeout hid outstanding guest cleanup or formatted stale findings.'
        }
        $blocked = $mode -in @('Failure','Malformed','TransportFailure','Timeout')
        $markers = @(Get-ChildItem -LiteralPath $coordinationRoot -Filter 'SqlAoValidation-*.blocked')
        Assert-True (($script:SqlAoRecoveryCleanupUnconfirmed -eq $blocked) -and $markers.Count -eq [int]$blocked) "$mode did not retain/clear the cluster cleanup blocker correctly."
        foreach ($marker in $markers) { Remove-Item -LiteralPath $marker.FullName -ErrorAction Stop }
    }
}
& {
    $Common = [pscustomobject]@{ TempPath = $coordinationRoot; LogPath = $null }
    $node1 = [pscustomobject]@{
        vmName = 'NODE1'; role = 'SQLAO'; OtherNode = 'NODE2'
        AlwaysOnListenerName = 'LISTENER'; AlwaysOnGroupName = 'Lab AG'; AGIPAddress = '192.0.2.20'
        ClusterName = 'LAB-CLUSTER'; ClusterIPAddress = '192.0.2.21'; FileServerVM = 'FS1'
    }
    $node2 = [pscustomobject]@{ vmName = 'NODE2'; role = 'SQLAO' }
    $config = [pscustomobject]@{
        vmOptions = [pscustomobject]@{ domainName = "$(Split-Path $coordinationRoot -Leaf).test"; prefix = 'LAB-' }
        virtualMachines = @($node1, $node2)
    }
    Add-Type -TypeDefinition @'
using System;
using System.Threading;
public static class MemLabsSqlAoTestMutex {
    public static void Abandon(string name) {
        Exception failure = null;
        Thread thread = new Thread(delegate() {
            try {
                using (Mutex mutex = new Mutex(false, name)) {
                    if (!mutex.WaitOne(10000)) throw new TimeoutException("Fixture mutex was busy.");
                    // End this fixture thread without releasing ownership.
                }
            } catch (Exception error) { failure = error; }
        });
        thread.IsBackground = true;
        thread.Start();
        if (!thread.Join(15000)) throw new TimeoutException("Fixture thread did not finish.");
        if (failure != null) throw failure;
    }
}
'@
    $dispatch = [pscustomobject]@{
        Mode = ''; After = $false; LaterCalls = 0; Repairs = 0; Validations = 0
        EntryCalls = 0; GuestCalls = 0; Emitted = [Collections.Generic.List[string]]::new()
    }
    function Write-Log {
        param($Message, [switch]$LogOnly, [switch]$Warning, [switch]$Failure, [switch]$OutputStream)
        if ($OutputStream) { $dispatch.Emitted.Add([string]$Message) }
    }
    function Flush-LogBuffer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '', Justification = 'Mocks the existing Phase 11 logging API.')]
        [CmdletBinding()]
        param([switch]$All)
    }
    function Clear-VmSessionCache { }
    function Repair-VmPSDirectChannel {
        param($VmName, $VmDomainName, $Phase)
        $dispatch.EntryCalls++
        if ($dispatch.After) { $dispatch.LaterCalls++ }
    }
    function Write-ValidationStep { param($VMName, $RoleLabel, $Activity, $Status) }
    function Stop-ValidationStep { param($VMName, $RoleLabel) }
    function Write-Progress2 { param($Activity, [switch]$Completed) }
    function Test-VmIsLinux { param($Vm) return $false }
    function Repair-StoppedSQLServices { param($VMName, $Domain) return $true }
    function Test-SQLFunctionality { param($VMName, $CurrentItem, $DeployConfig) return $true }
    function Format-TestResult { param($VMName, $RoleLabel, $Result) return $Result.ScriptBlockOutput.Passed }
    function Test-ClientScriptFunctionality {
        param($VMName, $CurrentItem, $DeployConfig)
        $dispatch.LaterCalls++
        return $true
    }
    function Restart-UnresponsiveVm {
        param($VmName, $MaxRetries, $WaitTimeSeconds)
        $dispatch.LaterCalls++
        return $false
    }
    function Invoke-VmCommand {
        param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, $DisplayName,
            [switch]$SuppressLog, [switch]$AsJob, $TimeoutSeconds, [switch]$PollProgress,
            [switch]$RebootIfUnresponsive, $SessionMaxRetries)
        $dispatch.GuestCalls++
        if ($dispatch.After) { $dispatch.LaterCalls++ }
        switch ($DisplayName) {
            'Phase11-LivenessGate' { return [pscustomobject]@{ ScriptBlockOutput = 'NODE1' } }
            'Phase11-CimGate' { return [pscustomobject]@{ ScriptBlockOutput = 'NODE1' } }
            'Phase11-UptimeGate' { return [pscustomobject]@{ ScriptBlockOutput = 10 } }
            'Phase11-SQLAO-Test' {
                $dispatch.Validations++
                if ($dispatch.Mode -eq 'InitialThrow') {
                    $dispatch.After = $true
                    throw 'synthetic initial transport exception'
                }
                if ($dispatch.Mode -in @('InitialNull','InitialScriptBlockFailed')) {
                    $dispatch.After = $true
                    if ($dispatch.Mode -eq 'InitialNull') { return $null }
                    return [pscustomobject]@{ ScriptBlockFailed = $true }
                }
                if ($dispatch.Mode -eq 'InitialTimeout') {
                    $dispatch.After = $true
                    return [pscustomobject]@{ TimedOut = $true; ScriptBlockFailed = $true }
                }
                $normalFailure = $dispatch.Mode -eq 'NormalFailure'
                $dispatch.After = $normalFailure
                return [pscustomobject]@{
                    ScriptBlockOutput = @{
                        Passed = $false; DnsPolicyRecoveryRequired = -not $normalFailure
                        Details = @('FAIL: original finding')
                    }
                }
            }
            'Phase11-SQLAO-DnsPolicy-Recovery' {
                $dispatch.Repairs++
                $dispatch.After = $true
                if ($dispatch.Mode -eq 'TransportFailure') { throw 'synthetic transport exception' }
                if ($dispatch.Mode -eq 'RepairNull') { return $null }
                if ($dispatch.Mode -eq 'RepairMalformed') { return [pscustomobject]@{ ScriptBlockOutput = 'unexpected' } }
                if ($dispatch.Mode -eq 'RepairScriptBlockFailed') { return [pscustomobject]@{ ScriptBlockFailed = $true } }
                return [pscustomobject]@{
                    TimedOut = $dispatch.Mode -like 'Timeout*'
                    ScriptBlockOutput = [pscustomobject]@{ Success = $false; Errors = @('synthetic repair failure') }
                }
            }
            'Phase11-PSDirect-SmokeTest' {
                if ($dispatch.Mode -eq 'TimeoutHealthySmoke') { return [pscustomobject]@{ ScriptBlockOutput = 'NODE1' } }
                return $null
            }
            default { throw "Unexpected dispatcher invocation '$DisplayName'." }
        }
    }
    $lockName = ''
    $fixtureScriptRoot = Join-Path $coordinationRoot 'common'
    $currentItemFixture = $node1
    $deployConfigFixture = $config
    $phase11JobFixture = [scriptblock]::Create($phase11FixtureText)
    & {
        function Test-VmFunctionality { param($VMName, $CurrentItem, $DeployConfig) return $false }
        $currentItemFixture = [pscustomobject]@{ vmName = 'MEMBER'; role = 'Member' }
        $dispatch.EntryCalls = 0
        $dispatch.GuestCalls = 0
        $null = & $phase11JobFixture -vm $currentItemFixture -Dummy @() -Dummy1 $true -Dummy2 $false -ScriptRoot $fixtureScriptRoot
        Assert-True ($dispatch.EntryCalls -eq 1 -and $dispatch.GuestCalls -eq 0) 'The Phase 11 job removed or duplicated the existing non-SQLAO entry preflight.'
    }
    foreach ($entry in @('Dispatcher','Job')) {
    foreach ($mode in @('TimeoutHealthySmoke','TimeoutBrokenSmoke','FailedRepair','TransportFailure',
            'InitialTimeout','InitialNull','InitialScriptBlockFailed','InitialThrow','ExistingMarker',
            'AbandonedMutex','RepairNull','RepairMalformed','RepairScriptBlockFailed','NormalFailure')) {
        $dispatch.Mode = $mode
        $dispatch.After = $false
        $dispatch.LaterCalls = 0
        $dispatch.Repairs = 0
        $dispatch.Validations = 0
        $dispatch.EntryCalls = 0
        $dispatch.GuestCalls = 0
        $dispatch.Emitted.Clear()
        $lockProbe = $null
        try {
            if ($lockName) { $lockProbe = [Threading.Mutex]::new($false, $lockName) }
            if ($mode -eq 'AbandonedMutex') { [MemLabsSqlAoTestMutex]::Abandon($lockName) }
            if ($entry -eq 'Job') {
                $output = @(& $phase11JobFixture -vm $node1 -Dummy @() -Dummy1 $true -Dummy2 $false -ScriptRoot $fixtureScriptRoot)
            }
            else {
                $output = @(Test-VmFunctionality -VMName 'NODE1' -CurrentItem $node1 -DeployConfig $config)
            }
            if ($lockProbe) {
                $released = $lockProbe.WaitOne(0)
                Assert-True $released "$mode did not release its coordination mutex."
                if ($released) { $lockProbe.ReleaseMutex() }
            }
        }
        finally { if ($lockProbe) { $lockProbe.Dispose() } }
        $terminal = $mode -ne 'NormalFailure'
        if ($entry -eq 'Job') {
            Assert-True ($output.Count -eq 0 -and
                ($dispatch.Emitted -join '; ') -like '*Functional validation FAILED for SQLAO*') "$mode was not consumed as failure by the shipped Phase 11 job."
        }
        else {
            Assert-True ($output.Count -eq 1 -and $output[0] -is [bool] -and -not $output[0]) "$mode lost its scalar failure through the actual dispatcher."
        }
        Assert-True ($dispatch.LaterCalls -eq $(if ($terminal) { 0 } else { 3 })) "$mode started downstream guest validation, smoke testing, or reboot after unconfirmed cleanup, or suppressed normal recovery."
        if ($terminal) {
            Assert-True (($script:Phase11OutputBuffer.Text -join '; ') -like '*cleanup*unconfirmed*' -and
                ($script:Phase11OutputBuffer.Text -join '; ') -like '*Verify*replicas*cluster/listener/AG*remove*.blocked*retrying*') "$mode lost its terminal diagnostic or verify-before-removal guidance."
        }
        if ($mode -in @('ExistingMarker','AbandonedMutex')) {
            Assert-True ($dispatch.GuestCalls -eq 0 -and $dispatch.EntryCalls -eq 0) "$entry $mode started a preflight or guest operation before coordination permitted it."
        }
        else {
            Assert-True ($dispatch.EntryCalls -eq 1) "$entry $mode omitted or duplicated the coordinated entry preflight."
        }
        if ($entry -eq 'Job' -and $terminal) {
            Assert-True (($dispatch.Emitted -join '; ') -like '*Verify*replicas*cluster/listener/AG*remove*.blocked*retrying*') "$mode did not emit recovery instructions from the shipped Phase 11 job."
        }
        $markers = @(Get-ChildItem -LiteralPath $coordinationRoot -Filter 'SqlAoValidation-*.blocked')
        Assert-True ($markers.Count -eq [int]$terminal) "$mode lost its durable cleanup blocker or blocked a normal failure."
        foreach ($marker in $markers) {
            $lockName = "Global\MemLabs.SqlAoValidation.$($marker.BaseName.Substring('SqlAoValidation-'.Length))"
            if ($mode -ne 'InitialThrow') { Remove-Item -LiteralPath $marker.FullName -ErrorAction Stop }
        }
    }
    }
}

$concurrentWorker = {
    param($Source, $Root, $VmName, $Outcome, $JobText)
    $ErrorActionPreference = 'Stop'
    . $Source
    $Common = [pscustomobject]@{ TempPath = $Root; LogPath = $null }
    $script:Phase11OutputBuffer = [Collections.Generic.List[hashtable]]::new()
    $node1 = [pscustomobject]@{
        vmName = 'NODE1'; role = 'SQLAO'; OtherNode = 'NODE2'
        AlwaysOnListenerName = 'LISTENER'; AlwaysOnGroupName = 'Lab AG'; AGIPAddress = '192.0.2.20'
        ClusterName = 'LAB-CLUSTER'; ClusterIPAddress = '192.0.2.21'; FileServerVM = 'FS1'
    }
    $node2 = [pscustomobject]@{ vmName = 'NODE2'; role = 'SQLAO' }
    $config = [pscustomobject]@{
        vmOptions = [pscustomobject]@{ domainName = "$(Split-Path (Split-Path $Root -Parent) -Leaf).test"; prefix = 'LAB-' }
        virtualMachines = @($node1, $node2)
    }
    if ($VmName -eq 'NODE2') {
        $config.vmOptions.domainName = $config.vmOptions.domainName.ToUpperInvariant()
        $node1.ClusterName = 'lab-cluster'
    }
    $state = [pscustomobject]@{
        Validations = 0; Repairs = 0; EntryCalls = 0; JobPassed = $false
        Failures = [Collections.Generic.List[string]]::new()
    }
    function Write-Log {
        param($Message, [switch]$LogOnly, [switch]$Warning, [switch]$Failure, [switch]$Success, [switch]$OutputStream)
        if ($Message -like '*Functional validation PASSED for SQLAO*') { $state.JobPassed = $true }
        if ($Failure) { $state.Failures.Add([string]$Message) }
        if ($Message -like '*Waiting for this cluster*') {
            Set-Content -LiteralPath (Join-Path $Root 'secondary-waiting') -Value 'waiting' -ErrorAction Stop
        }
    }
    function Flush-LogBuffer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '', Justification = 'Mocks the existing Phase 11 logging API.')]
        [CmdletBinding()]
        param([switch]$All)
    }
    function Clear-VmSessionCache { }
    function Write-ValidationStep { param($VMName, $RoleLabel, $Activity, $Status) }
    function Stop-ValidationStep { param($VMName, $RoleLabel) }
    function Write-Progress2 { param($Activity, [switch]$Completed) }
    function Test-VmIsLinux { param($Vm) return $false }
    function Repair-StoppedSQLServices { param($VMName, $Domain) return $true }
    function Test-ClientScriptFunctionality { param($VMName, $CurrentItem, $DeployConfig) return $true }
    function Test-MaintenanceTasks { param($VMName, $Domain) return $true }
    function Test-DscIdle { param($VMName, $Domain) }
    function Test-VmUsesProxy { param($Vm, $DeployConfig) return $false }
    function Get-VMNote { param($VMName) }
    function Update-VmRdpCertNote { param($VMName, $VmDomainName, [switch]$Force) }
    function Update-VMNoteProperty { param($VMName, $PropertyName, $PropertyValue) }
    function Set-VmBgInfoConfig { param($DeployConfig, $CurrentItem, $Status) }
    function Repair-VmPSDirectChannel {
        param($VmName, $VmDomainName, $Phase)
        $state.EntryCalls++
        if ($VmName -eq 'NODE2') {
            Set-Content -LiteralPath (Join-Path $Root 'secondary-preflight') -Value 'preflight' -ErrorAction Stop
        }
    }
    function Test-SQLFunctionality { param($VMName, $CurrentItem, $DeployConfig) return $true }
    function Format-TestResult { param($VMName, $RoleLabel, $Result) return $Result.ScriptBlockOutput.Passed }
    function Invoke-VmCommand {
        param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, $DisplayName,
            [switch]$SuppressLog, [switch]$AsJob, $TimeoutSeconds, [switch]$PollProgress,
            [switch]$RebootIfUnresponsive, $SessionMaxRetries)
        if ($DisplayName -in @('Phase11-LivenessGate','Phase11-CimGate')) {
            return [pscustomobject]@{ ScriptBlockOutput = $VmName }
        }
        if ($DisplayName -eq 'Phase11-UptimeGate') { return [pscustomobject]@{ ScriptBlockOutput = 10 } }
        if ($DisplayName -in @('Phase11: Remove DSC shortcuts','Phase11: Revert WU lockdown')) { return $null }
        if ($DisplayName -eq 'Phase11-SQLAO-DnsPolicy-Recovery') {
            $state.Repairs++
            Set-Content -LiteralPath (Join-Path $Root 'owner-repair-active') -Value 'offline' -ErrorAction Stop
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while (-not (Test-Path -LiteralPath (Join-Path $Root 'release-owner'))) {
                if ($watch.Elapsed.TotalSeconds -gt 20) { throw 'Fixture owner release timed out.' }
                Start-Sleep -Milliseconds 20
            }
            Set-Content -LiteralPath (Join-Path $Root 'owner-restored') -Value 'online' -ErrorAction Stop
            return [pscustomobject]@{
                TimedOut = $Outcome -eq 'Timeout'
                ScriptBlockOutput = [pscustomobject]@{ Success = $true; Details = @('fixture restored') }
            }
        }
        if ($DisplayName -ne 'Phase11-SQLAO-Test') { throw "Unexpected concurrent invocation '$DisplayName'." }
        $state.Validations++
        if ($VmName -eq 'NODE2') {
            Set-Content -LiteralPath (Join-Path $Root 'secondary-probed') -Value 'listener probe' -ErrorAction Stop
            $passed = Test-Path -LiteralPath (Join-Path $Root 'owner-restored')
            return [pscustomobject]@{ ScriptBlockOutput = @{ Passed = $passed } }
        }
        $drift = $state.Validations -eq 1
        return [pscustomobject]@{
            ScriptBlockOutput = @{ Passed = -not $drift; DnsPolicyRecoveryRequired = $drift; Details = @('FAIL: fixture drift') }
        }
    }
    $target = if ($VmName -eq 'NODE1') { $node1 } else { $node2 }
    $fixtureScriptRoot = Join-Path $Root 'common'
    $currentItemFixture = $target
    $deployConfigFixture = $config
    $null = & ([scriptblock]::Create($JobText)) -vm $target -Dummy @() -Dummy1 $true -Dummy2 $false -ScriptRoot $fixtureScriptRoot
    [pscustomobject]@{
        Passed = $state.JobPassed; Validations = $state.Validations; Repairs = $state.Repairs
        EntryCalls = $state.EntryCalls
        Failures = @($state.Failures)
        Unconfirmed = $script:SqlAoRecoveryCleanupUnconfirmed
        Messages = @($script:Phase11OutputBuffer.Text)
    }
}
function Wait-TestSignal {
    param([string]$Path, [Management.Automation.Job]$Job)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $Path) -and $watch.Elapsed.TotalSeconds -lt 15) {
        if ($Job -and $Job.State -in @('Completed','Failed','Stopped')) { break }
        Start-Sleep -Milliseconds 20
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        $diagnostic = if ($Job) { Receive-Job -Job $Job -Keep -ErrorAction Stop | ConvertTo-Json -Depth 5 -Compress }
        throw "Concurrent fixture signal missing: $Path. Worker: $diagnostic"
    }
    Assert-True $true "Concurrent fixture signal received: $Path"
}
foreach ($outcome in @('Success','Timeout')) {
    $root = Join-Path $coordinationRoot $outcome
    $null = New-Item -ItemType Directory -Path $root -ErrorAction Stop
    Set-Content -LiteralPath (Join-Path $root 'Common.ps1') -Value 'param([switch]$InJob, [switch]$VerboseEnabled, [string]$DevBranch)' -Encoding UTF8 -ErrorAction Stop
    $jobs = @()
    try {
        $ownerJob = Start-Job -ScriptBlock $concurrentWorker -ArgumentList $sourcePath, $root, 'NODE1', $outcome, $phase11FixtureText
        $jobs += $ownerJob
        Wait-TestSignal -Path (Join-Path $root 'owner-repair-active') -Job $ownerJob
        $secondaryJob = Start-Job -ScriptBlock $concurrentWorker -ArgumentList $sourcePath, $root, 'NODE2', $outcome, $phase11FixtureText
        $jobs += $secondaryJob
        Wait-TestSignal -Path (Join-Path $root 'secondary-waiting') -Job $secondaryJob
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'secondary-probed'))) "$outcome allowed the secondary listener probe while owner recovery was paused."
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'secondary-preflight'))) "$outcome allowed an entry preflight before owner recovery completed."
        Set-Content -LiteralPath (Join-Path $root 'release-owner') -Value 'release' -ErrorAction Stop
        $completed = @($jobs | Wait-Job -Timeout 30)
        Assert-True ($completed.Count -eq 2) "$outcome concurrent fixture jobs did not finish."
        $owner = Receive-Job -Job $ownerJob -ErrorAction Stop
        $secondary = Receive-Job -Job $secondaryJob -ErrorAction Stop
        $success = $outcome -eq 'Success'
        Assert-True ($owner.Passed -eq $success -and $owner.Repairs -eq 1 -and
            $owner.Validations -eq (1 + [int]$success)) "$outcome lost the owner's bounded repair/retry verdict."
        Assert-True ($secondary.Passed -eq $success -and $secondary.Validations -eq [int]$success -and
            $secondary.Repairs -eq 0) "$outcome skipped partner checks after success or ran them after unconfirmed cleanup."
        Assert-True ($owner.EntryCalls -eq 1 -and $secondary.EntryCalls -eq [int]$success) "$outcome bypassed the full Phase 11 job's preflight barrier."
        Assert-True ($secondary.Unconfirmed -eq (-not $success) -and
            @(Get-ChildItem -LiteralPath $root -Filter 'SqlAoValidation-*.blocked').Count -eq [int](-not $success)) "$outcome lost its cross-process cleanup blocker."
    }
    finally {
        foreach ($job in $jobs) {
            if ($job.State -notin @('Completed','Failed','Stopped')) { Stop-Job -Job $job -ErrorAction Stop }
            Remove-Job -Job $job -ErrorAction Stop
        }
    }
}
}
finally {
    Remove-Item -LiteralPath $coordinationRoot -Recurse -Force -ErrorAction Stop
}

Write-Host "PASS -- $script:Assertions SQLAO assertions: guarded rejoin, replica health, named instances, prior failures, owner-only DNS recovery, bounded retry, and historical failure reporting."
