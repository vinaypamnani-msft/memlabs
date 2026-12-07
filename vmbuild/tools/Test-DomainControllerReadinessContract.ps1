<#
.SYNOPSIS
    Verifies domain-controller readiness handles exact-main BDCs without DNS.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$phasesPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'common\Common.Phases.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($phasesPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) {
    throw "Common.Phases.ps1 has parse errors: $($parseErrors -join '; ')"
}
foreach ($functionName in @('Get-MemLabsDomainControllerReadinessProbe',
        'Wait-MemLabsPhase8DomainController', 'Get-MemLabsPhase8SqlAdminPreflightProbe')) {
    $definitions = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq $functionName
            }, $true))
    if ($definitions.Count -ne 1) { throw "Expected one $functionName definition." }
    . ([scriptblock]::Create($definitions[0].Extent.Text))
}

$script:ServiceStates = @{}
function Get-Service {
    param([string] $Name, [Parameter(ValueFromRemainingArguments = $true)] $Remaining)
    if (-not $script:ServiceStates.ContainsKey($Name)) { return $null }
    [pscustomobject]@{ Name = $Name; Status = $script:ServiceStates[$Name] }
}
function Invoke-ReadinessProbe {
    param([string] $Role, [hashtable] $Services)
    $script:ServiceStates = $Services
    & (Get-MemLabsDomainControllerReadinessProbe) $Role
}
function Assert-Ready {
    param([bool] $Expected, [object] $Actual, [string] $Message)
    if ([bool]$Actual.Ready -ne $Expected) {
        throw "$Message`nExpected Ready=$Expected`nActual: $($Actual | ConvertTo-Json -Compress)"
    }
}

$runningDirectory = @{ Netlogon = 'Running'; NTDS = 'Running' }
Assert-Ready $true (Invoke-ReadinessProbe -Role BDC -Services $runningDirectory) `
    'An exact-main BDC without DNS must satisfy directory-service readiness.'
Assert-Ready $false (Invoke-ReadinessProbe -Role DC -Services $runningDirectory) `
    'A primary DC without DNS must not satisfy readiness.'
Assert-Ready $true (Invoke-ReadinessProbe -Role BDC -Services ($runningDirectory + @{ DNS = 'Running' })) `
    'A modern BDC with running DNS must satisfy readiness.'
Assert-Ready $false (Invoke-ReadinessProbe -Role BDC -Services ($runningDirectory + @{ DNS = 'Stopped' })) `
    'An installed but stopped BDC DNS service must fail readiness.'
Assert-Ready $false (Invoke-ReadinessProbe -Role BDC -Services @{ Netlogon = 'Running'; NTDS = 'Stopped' }) `
    'A BDC with stopped AD DS must fail readiness.'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Invoke-Phase8DcWaitFixture {
    param([Parameter(Mandatory)][string]$Scenario, [string]$Role = 'DC')

    & {
        $fixtureState = @{ Calls = 0; Sleeps = 0; Failures = [Collections.Generic.List[string]]::new() }
        function Invoke-VmCommand {
            param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, [switch]$AsJob, $TimeoutSeconds,
                $SessionMaxRetries, [switch]$SkipDomainFallback, [switch]$SuppressLog, $DisplayName)
            $fixtureState.Calls++
            Assert-True ($AsJob -and $TimeoutSeconds -eq 30 -and $SessionMaxRetries -eq 1 -and
                $SkipDomainFallback -and $ArgumentList -eq $Role) 'DC startup probes lost their bounded transport or actual DC role.'
            [pscustomobject]@{
                ScriptBlockFailed = $Scenario -eq 'TransportFailure'
                ScriptBlockOutput = [pscustomobject]@{
                    Ready = if ($Scenario -eq 'Malformed') { 'True' }
                        else { $Scenario -eq 'Ready' -and $fixtureState.Calls -ge 3 }
                    Netlogon = 'Running'; NTDS = 'Running'; DNS = 'Running'
                }
                ErrorDetails = @()
            }
        }
        function Start-Sleep {
            param($Seconds)
            $fixtureState.Sleeps++
        }
        function Write-Log {
            param($Message, [switch]$LogOnly, [switch]$Failure)
            if ($Failure) { $fixtureState.Failures.Add("$Message") }
        }
        $ready = Wait-MemLabsPhase8DomainController -VmName DC1 -DomainName example.test -Role $Role
        [pscustomobject]@{ Ready = $ready; State = $fixtureState }
    }
}
$case = Invoke-Phase8DcWaitFixture -Scenario Ready
Assert-True ($case.Ready -eq $true -and $case.State.Calls -eq 3 -and $case.State.Sleeps -eq 2) `
    'Phase 8 did not wait for the DC instead of trusting its Running VM state.'
$case = Invoke-Phase8DcWaitFixture -Scenario Ready -Role BDC
Assert-True ($case.Ready -eq $true) 'Phase 8 replaced a legacy no-DNS BDC role with a primary-DC DNS requirement.'
foreach ($scenario in @('NotReady', 'Malformed', 'TransportFailure')) {
    $case = Invoke-Phase8DcWaitFixture -Scenario $scenario
    Assert-True ($case.Ready -eq $false -and $case.State.Calls -eq 30 -and
        $case.State.Sleeps -eq 29 -and $case.State.Failures.Count -eq 1) `
        "$scenario did not fail closed after the bounded DC readiness wait."
}

$probeText = (Get-MemLabsPhase8SqlAdminPreflightProbe).ToString()
$nativeAdapter = '[ADSI]"WinNT://$env:COMPUTERNAME/$grpName,group"'
Assert-True ($probeText.Contains($nativeAdapter)) 'The expected native ADSI dependency was not found.'
$probeText = $probeText.Replace($nativeAdapter, '(Get-FixtureAdministratorsGroup)')
function Invoke-SqlTrustFixture {
    param([Parameter(Mandatory)][string]$Scenario)

    & {
        $fixtureState = @{ Tests = 0; Repairs = 0; GroupReads = 0; Adds = 0; Member = $Scenario -eq 'AlreadyMember' }
        $credential = [pscredential]::new('operator@example.test',
            (ConvertTo-SecureString 'fixture-only-not-a-real-password' -AsPlainText -Force))
        function Get-CimInstance {
            [CmdletBinding()]
            param($ClassName, $OperationTimeoutSec, $Filter)
            if ($ClassName -eq 'Win32_ComputerSystem') {
                return [pscustomobject]@{
                    PartOfDomain = $true
                    Domain = if ($Scenario -eq 'WrongDomain') { 'other.test' } else { 'example.test' }
                    DomainRole = if ($Scenario -eq 'DomainController') { 5 } else { 3 }
                }
            }
            Assert-True ($ClassName -eq 'Win32_Group' -and $Filter -match 'S-1-5-32-544') `
                'SQL preflight stopped resolving the localized Administrators group by SID.'
            $fixtureState.GroupReads++
            [pscustomobject]@{ Name = 'Administratoren' }
        }
        function Test-ComputerSecureChannel {
            [CmdletBinding()]
            param([string]$Server, [switch]$Repair, [pscredential]$Credential, [switch]$Confirm)
            Assert-True ($Server -eq 'DC1.example.test') 'Trust preflight did not use the selected DC.'
            if ($Repair) {
                $fixtureState.Repairs++
                Assert-True ($Credential -and $Credential.UserName -eq 'operator@example.test' -and
                    $Confirm -eq $false) 'Repair relied on a cached/local PSDirect token or could prompt.'
                if ($Scenario -eq 'RepairThrows') { throw 'Fixture repair denied.' }
                return $Scenario -ne 'RepairFalse'
            }
            $fixtureState.Tests++
            if ($Scenario -eq 'TestThrows') { throw 'Fixture DC lookup unavailable.' }
            if ($Scenario -eq 'MalformedTest') { return 'False' }
            if ($Scenario -in @('Healthy', 'AlreadyMember', 'AddNoOp')) { return $true }
            return $fixtureState.Tests -gt 1 -and $Scenario -ne 'VerifyFalse'
        }
        function Get-FixtureAdministratorsGroup {
            $group = [pscustomobject]@{ State = $fixtureState }
            $group | Add-Member ScriptMethod IsMember { param($Path) return $this.State.Member }
            $group | Add-Member ScriptMethod Add {
                param($Path)
                $this.State.Adds++
                if ($Scenario -ne 'AddNoOp') { $this.State.Member = $true }
            }
            return $group
        }
        $output = & ([scriptblock]::Create($probeText)) 'EXAMPLE\SITE1$' $credential 'DC1.example.test' 'example.test'
        [pscustomobject]@{ Output = $output; State = $fixtureState }
    }
}
$case = Invoke-SqlTrustFixture -Scenario Healthy
Assert-True ($case.Output -eq 'added' -and $case.State.Repairs -eq 0 -and $case.State.Adds -eq 1) `
    'A healthy secure channel was reset or missing membership was not added and verified.'
$case = Invoke-SqlTrustFixture -Scenario AlreadyMember
Assert-True ($case.Output -eq 'already-member' -and $case.State.Repairs -eq 0 -and $case.State.Adds -eq 0) `
    'Healthy existing membership was not preserved.'
$case = Invoke-SqlTrustFixture -Scenario Repair
Assert-True ($case.Output -like 'added*repaired and verified*' -and $case.State.Repairs -eq 1 -and
    $case.State.Tests -eq 2 -and $case.State.Adds -eq 1) `
    'A broken channel was not repaired with explicit credentials and independently verified before the add.'
foreach ($scenario in @('RepairFalse', 'RepairThrows', 'VerifyFalse', 'TestThrows',
        'MalformedTest', 'WrongDomain', 'DomainController')) {
    $case = Invoke-SqlTrustFixture -Scenario $scenario
    Assert-True ($case.Output -like 'error:*' -and $case.State.Adds -eq 0 -and $case.State.GroupReads -eq 0) `
        "$scenario allowed group membership to conceal unverified trust or invalid repair scope."
}
$case = Invoke-SqlTrustFixture -Scenario AddNoOp
Assert-True ($case.Output -like 'error:*IsMember still false*' -and $case.State.Adds -eq 1) `
    'An ADSI no-op was accepted without verifying the resulting membership.'

Write-Host 'PASS -- Phase8 waits for bounded DC service readiness, repairs only verified member trust with explicit credentials, verifies repair before localized group changes, and preserves fail-closed behavior.'
