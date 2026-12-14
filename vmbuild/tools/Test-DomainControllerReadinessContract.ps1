<#
.SYNOPSIS
    Verifies bounded authenticated Phase 8 directory readiness and safe member trust repair.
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
$fixtureCredential = [pscredential]::new('operator@example.test',
    (ConvertTo-SecureString 'fixture-only-not-a-real-password' -AsPlainText -Force))
$directoryProbeText = (Get-MemLabsDomainControllerReadinessProbe).ToString()
$ldapAdapter = '[DirectoryServices.Protocols.LdapConnection]::new($DomainController)'
Assert-True ($directoryProbeText.Contains($ldapAdapter)) 'The expected native LDAP dependency was not found.'
$directoryProbeText = $directoryProbeText.Replace($ldapAdapter, '(New-FixtureDirectoryConnection -Server $DomainController)')
function Invoke-DirectoryReadinessFixture {
    param([Parameter(Mandatory)][string]$Scenario)

    & {
        $script:ServiceStates = @{ Netlogon = 'Running'; NTDS = 'Running'; DNS = 'Running' }
        if ($Scenario -eq 'LegacyBDC') { $script:ServiceStates.Remove('DNS') }
        if ($Scenario -eq 'ServicesStopped') { $script:ServiceStates.NTDS = 'Stopped' }
        $fixtureState = @{ Binds = 0; Searches = 0; Disposals = 0; Connection = $null }
        function New-FixtureDirectoryConnection {
            param($Server)
            Assert-True ($Server -eq 'DC1.example.test') 'LDAP did not target the selected DC FQDN.'
            $connection = [pscustomobject]@{
                AuthType = $null; Credential = $null; Timeout = $null
                SessionOptions = [pscustomobject]@{
                    ProtocolVersion = 2; Signing = $false; Sealing = $false; ReferralChasing = $null
                }
                State = $fixtureState
            }
            $connection | Add-Member ScriptMethod Bind {
                $this.State.Binds++
                if ($Scenario -eq 'BadCredential') {
                    throw [DirectoryServices.Protocols.LdapException]::new(49, 'Fixture credential rejected.')
                }
                if ($Scenario -eq 'DirectoryUnavailable') {
                    throw [DirectoryServices.Protocols.LdapException]::new(81, 'Fixture directory not available yet.')
                }
            }
            $connection | Add-Member ScriptMethod SendRequest {
                param($Request, $Timeout)
                $this.State.Searches++
                Assert-True ($Timeout.TotalSeconds -eq 10 -and
                    $Request.Scope -eq [DirectoryServices.Protocols.SearchScope]::Base -and
                    $Request.DistinguishedName -eq '' -and
                    $Request.Attributes.Contains('defaultNamingContext') -and
                    $Request.Attributes.Contains('dnsHostName') -and
                    $Request.Attributes.Contains('isSynchronized')) 'LDAP lost its bounded RootDSE proof.'
                $domain = if ($Scenario -eq 'WrongDomain') { 'DC=other,DC=test' } else { 'DC=example,DC=test' }
                $server = if ($Scenario -eq 'WrongDC') { 'DC2.example.test' } else { 'DC1.example.test' }
                $synchronized = if ($Scenario -eq 'NotSynchronized') { 'FALSE' } else { 'TRUE' }
                $attributes = @{
                    defaultNamingContext = [DirectoryServices.Protocols.DirectoryAttribute]::new('defaultNamingContext', $domain)
                    dnsHostName = [DirectoryServices.Protocols.DirectoryAttribute]::new('dnsHostName', $server)
                    isSynchronized = [DirectoryServices.Protocols.DirectoryAttribute]::new('isSynchronized', $synchronized)
                }
                if ($Scenario -eq 'MissingProof') { $attributes.Remove('isSynchronized') }
                [pscustomobject]@{
                    ResultCode = if ($Scenario -eq 'AccessDenied') { 50 } else { 0 }
                    Entries = @([pscustomobject]@{ Attributes = $attributes })
                }
            }
            $connection | Add-Member ScriptMethod Dispose { $this.State.Disposals++ }
            $fixtureState.Connection = $connection
            return $connection
        }
        $role = if ($Scenario -eq 'LegacyBDC') { 'BDC' } else { 'DC' }
        $output = & ([scriptblock]::Create($directoryProbeText)) $role example.test DC1.example.test $fixtureCredential
        [pscustomobject]@{ Output = $output; State = $fixtureState }
    }
}
foreach ($scenario in @('Healthy', 'LegacyBDC')) {
    $case = Invoke-DirectoryReadinessFixture -Scenario $scenario
    Assert-True ($case.Output.Ready -eq $true -and $case.Output.DirectoryChecked -eq $true -and
        $case.Output.DirectoryReady -eq $true -and $case.State.Binds -eq 1 -and $case.State.Searches -eq 1 -and
        $case.State.Disposals -eq 1 -and $case.State.Connection.SessionOptions.Signing -and
        $case.State.Connection.SessionOptions.Sealing -and $case.State.Connection.SessionOptions.ProtocolVersion -eq 3 -and
        $case.State.Connection.SessionOptions.ReferralChasing -eq [DirectoryServices.Protocols.ReferralChasingOptions]::None -and
        $case.State.Connection.AuthType -eq [DirectoryServices.Protocols.AuthType]::Negotiate -and
        $case.State.Connection.Credential.UserName -eq 'operator@example.test' -and
        $case.State.Connection.Timeout.TotalSeconds -eq 10) `
        "$scenario lost authenticated, signed/sealed, bounded directory readiness."
}
foreach ($scenario in @('DirectoryUnavailable', 'NotSynchronized', 'MissingProof', 'WrongDomain', 'WrongDC',
        'BadCredential', 'AccessDenied')) {
    $case = Invoke-DirectoryReadinessFixture -Scenario $scenario
    $permanent = $scenario -in @('WrongDomain', 'WrongDC', 'BadCredential', 'AccessDenied')
    Assert-True ($case.Output.Ready -eq $false -and $case.Output.DirectoryReady -eq $false -and
        $case.Output.PermanentFailure -eq $permanent -and $case.Output.DirectoryError -and $case.State.Disposals -eq 1) `
        "$scenario was accepted as ready, lost its diagnostic, or misclassified a permanent failure."
}
$case = Invoke-DirectoryReadinessFixture -Scenario ServicesStopped
Assert-True ($case.Output.Ready -eq $false -and $case.Output.DirectoryChecked -eq $false -and
    $case.State.Binds -eq 0) 'Stopped directory services were accepted or caused an unnecessary LDAP operation.'

function Invoke-Phase8DcWaitFixture {
    param([Parameter(Mandatory)][string]$Scenario, [string]$Role = 'DC')

    & {
        $fixtureState = @{ Calls = 0; Sleeps = 0; Failures = [Collections.Generic.List[string]]::new() }
        function Invoke-VmCommand {
            param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, [switch]$AsJob, $TimeoutSeconds,
                $SessionMaxRetries, [switch]$SkipDomainFallback, [switch]$SuppressLog, $DisplayName)
            $fixtureState.Calls++
            Assert-True ($AsJob -and $TimeoutSeconds -eq 30 -and $SessionMaxRetries -eq 1 -and
                $SkipDomainFallback -and $ArgumentList.Count -eq 4 -and $ArgumentList[0] -eq $Role -and
                $ArgumentList[1] -eq 'example.test' -and $ArgumentList[2] -eq 'DC1.example.test' -and
                $ArgumentList[3] -is [pscredential] -and
                $ArgumentList[3].UserName -eq 'operator@example.test') `
                'DC startup probes lost their bounded transport, actual DC role, or explicit directory identity.'
            [pscustomobject]@{
                ScriptBlockFailed = $Scenario -eq 'TransportFailure'
                ScriptBlockOutput = [pscustomobject]@{
                    Ready = if ($Scenario -eq 'Malformed') { 'True' }
                        else { ($Scenario -eq 'Ready' -and $fixtureState.Calls -ge 3) -or $Scenario -eq 'NoDirectoryProof' }
                    Netlogon = 'Running'; NTDS = 'Running'; DNS = 'Running'
                    DirectoryChecked = $Scenario -ne 'NoDirectoryProof'
                    DirectoryReady = ($Scenario -eq 'Ready' -and $fixtureState.Calls -ge 3) -or $Scenario -eq 'Malformed'
                    DirectoryError = 'Fixture directory state.'
                    PermanentFailure = $Scenario -eq 'PermanentFailure'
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
        $ready = Wait-MemLabsPhase8DomainController -VmName DC1 -DomainName example.test `
            -Credential $fixtureCredential -Role $Role
        [pscustomobject]@{ Ready = $ready; State = $fixtureState }
    }
}
$case = Invoke-Phase8DcWaitFixture -Scenario Ready
Assert-True ($case.Ready -eq $true -and $case.State.Calls -eq 3 -and $case.State.Sleeps -eq 2) `
    'Phase 8 did not wait for the DC instead of trusting its Running VM state.'
$case = Invoke-Phase8DcWaitFixture -Scenario Ready -Role BDC
Assert-True ($case.Ready -eq $true) 'Phase 8 replaced a legacy no-DNS BDC role with a primary-DC DNS requirement.'
foreach ($scenario in @('NotReady', 'Malformed', 'TransportFailure', 'NoDirectoryProof')) {
    $case = Invoke-Phase8DcWaitFixture -Scenario $scenario
    Assert-True ($case.Ready -eq $false -and $case.State.Calls -eq 30 -and
        $case.State.Sleeps -eq 29 -and $case.State.Failures.Count -eq 1) `
        "$scenario did not fail closed after the bounded DC readiness wait."
}
$case = Invoke-Phase8DcWaitFixture -Scenario PermanentFailure
Assert-True ($case.Ready -eq $false -and $case.State.Calls -eq 1 -and
    $case.State.Sleeps -eq 0 -and $case.State.Failures.Count -eq 1) `
    'Known credential/scope failures consumed retries instead of stopping before any trust repair.'

$probeText = (Get-MemLabsPhase8SqlAdminPreflightProbe).ToString()
$nativeAdapter = '[ADSI]"WinNT://$env:COMPUTERNAME/$grpName,group"'
Assert-True ($probeText.Contains($nativeAdapter)) 'The expected native ADSI dependency was not found.'
$probeText = $probeText.Replace($nativeAdapter, '(Get-FixtureAdministratorsGroup)')
$processAdapter = '[Diagnostics.Process]::Start($startInfo)'
Assert-True ($probeText.Contains($processAdapter)) 'The expected native process dependency was not found.'
$probeText = $probeText.Replace($processAdapter, '(Start-FixtureNetlogonProcess -StartInfo $startInfo)')
function Invoke-SqlTrustFixture {
    param([Parameter(Mandatory)][string]$Scenario)

    & {
        $fixtureState = @{
            Tests = 0; Repairs = 0; GroupReads = 0; Adds = 0; Sleeps = 0; Stops = 0
            Member = $Scenario -eq 'AlreadyMember'
            NetlogonCalls = [Collections.Generic.List[string]]::new()
            ProcessId = $null
        }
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
                if ($Scenario -eq 'MalformedRepair') { return 'False' }
                return $Scenario -notin @('RepairFalse', 'Rediscover', 'RediscoverUnverified', 'RediscoverTimeout')
            }
            $fixtureState.Tests++
            if ($Scenario -eq 'TestThrows') { throw 'Fixture DC lookup unavailable.' }
            if ($Scenario -eq 'MalformedTest') { return 'False' }
            if ($Scenario -in @('Healthy', 'AlreadyMember', 'AddNoOp')) { return $true }
            if ($Scenario -eq 'Rediscover') { return $fixtureState.Tests -ge 4 }
            return $fixtureState.Tests -gt 1 -and $Scenario -notin @('VerifyFalse', 'RediscoverUnverified')
        }
        function Start-Sleep {
            param($Seconds)
            Assert-True ($Seconds -eq 5) 'Trust verification lost its bounded retry interval.'
            $fixtureState.Sleeps++
        }
        function Start-FixtureNetlogonProcess {
            param($StartInfo)
            Assert-True ($StartInfo.FileName -eq (Join-Path $env:SystemRoot 'System32\nltest.exe') -and
                -not $StartInfo.UseShellExecute -and $StartInfo.CreateNoWindow -and
                $StartInfo.RedirectStandardOutput -and $StartInfo.RedirectStandardError) `
                'Netlogon commands lost isolated execution or native stream capture.'
            Assert-True ($StartInfo.Arguments -in @('/sc_reset:example.test\DC1.example.test', '/sc_query:example.test')) `
                'Netlogon reset was not pinned to the selected domain/controller or diagnostics changed scope.'
            $fixtureState.NetlogonCalls.Add($StartInfo.Arguments)
            $worker = "[Console]::Out.WriteLine('fixture native stdout'); exit 0"
            if ($Scenario -eq 'RepairFalse') {
                $worker = "[Console]::Out.WriteLine('fixture native stdout'); [Console]::Error.WriteLine('fixture Netlogon unavailable'); exit 1355"
            }
            elseif ($Scenario -eq 'RediscoverTimeout') { $worker = 'Start-Sleep -Seconds 60' }
            $StartInfo.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $StartInfo.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' +
                [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($worker))
            $process = [Diagnostics.Process]::Start($StartInfo)
            $fixtureState.ProcessId = $process.Id
            return $process
        }
        function Stop-Process {
            [CmdletBinding()]
            param([int]$Id, [switch]$Force)
            Assert-True ($Id -eq $fixtureState.ProcessId -and $Force) 'Timeout cleanup targeted the wrong process.'
            $fixtureState.Stops++
            Microsoft.PowerShell.Management\Stop-Process -Id $Id -Force -ErrorAction Stop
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
    $case.State.Tests -eq 2 -and $case.State.Adds -eq 1 -and $case.State.NetlogonCalls.Count -eq 0) `
    'A broken channel was not repaired with explicit credentials and independently verified before the add.'
$case = Invoke-SqlTrustFixture -Scenario Rediscover
Assert-True ($case.Output -like 'added*verified after selected-DC Netlogon reset*' -and
    $case.State.Repairs -eq 1 -and $case.State.Tests -eq 4 -and $case.State.Sleeps -eq 2 -and
    $case.State.NetlogonCalls.Count -eq 1 -and $case.State.Adds -eq 1) `
    'A False repair result did not rebuild the channel against the selected DC and wait for independent verification.'
$case = Invoke-SqlTrustFixture -Scenario RepairFalse
Assert-True ($case.Output -like 'error:*exit=1355*fixture native stdout*fixture Netlogon unavailable*' -and
    $case.State.Adds -eq 0 -and $case.State.GroupReads -eq 0 -and $case.State.Tests -eq 1) `
    'Native reset failure lost its exit code/stdout/stderr or was accepted without a verified trust.'
$case = Invoke-SqlTrustFixture -Scenario RediscoverUnverified
Assert-True ($case.Output -like 'error:*independent verification after 6 samples*nltest /sc_query exit=0*' -and
    $case.State.Tests -eq 7 -and $case.State.Sleeps -eq 5 -and $case.State.NetlogonCalls.Count -eq 2 -and
    $case.State.Adds -eq 0 -and $case.State.GroupReads -eq 0) `
    'Successful native reset/query concealed a channel that never passed independent verification.'
$timeoutTimer = [Diagnostics.Stopwatch]::StartNew()
$case = Invoke-SqlTrustFixture -Scenario RediscoverTimeout
Assert-True ($case.Output -like 'error:*nltest timed out after 15 seconds*' -and
    $timeoutTimer.Elapsed.TotalSeconds -ge 15 -and $timeoutTimer.Elapsed.TotalSeconds -lt 25 -and
    $case.State.Stops -eq 1 -and $case.State.Adds -eq 0 -and $case.State.GroupReads -eq 0) `
    'A timed-out Netlogon command was not terminated or permitted a membership change.'
foreach ($scenario in @('RepairThrows', 'VerifyFalse', 'TestThrows',
        'MalformedTest', 'MalformedRepair', 'WrongDomain', 'DomainController')) {
    $case = Invoke-SqlTrustFixture -Scenario $scenario
    Assert-True ($case.Output -like 'error:*' -and $case.State.Adds -eq 0 -and $case.State.GroupReads -eq 0) `
        "$scenario allowed group membership to conceal unverified trust or invalid repair scope."
}
$case = Invoke-SqlTrustFixture -Scenario AddNoOp
Assert-True ($case.Output -like 'error:*IsMember still false*' -and $case.State.Adds -eq 1) `
    'An ADSI no-op was accepted without verifying the resulting membership.'

Write-Host 'PASS -- Phase8 requires authenticated/synchronized RootDSE readiness, bounds selected-DC Netlogon recovery with native failure details, requires independently verified member trust, and preserves localized group behavior.'
