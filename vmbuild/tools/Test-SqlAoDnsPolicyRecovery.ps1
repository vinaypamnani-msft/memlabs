#requires -Version 5.1
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$repair = [scriptblock]::Create([IO.File]::ReadAllText((Join-Path $RootPath 'tools\Repair-SqlAoDnsPolicy.ps1')))

# Script-function binding unwraps PSObject strings differently from native cmdlets.
Add-Type -TypeDefinition @'
using System.Collections.Specialized;
using System.Management.Automation;
namespace MemLabs.SqlAoRecoveryTest {
    [Cmdlet(VerbsDiagnostic.Test, "SqlAoClusterResourceName")]
    public sealed class ResourceNameCommand : PSCmdlet {
        [Parameter] public StringCollection Name { get; set; }
        protected override void ProcessRecord() {
            foreach (string name in Name) { WriteObject(name); }
        }
    }
}
'@
Microsoft.PowerShell.Core\Import-Module -Assembly ([MemLabs.SqlAoRecoveryTest.ResourceNameCommand].Assembly)

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    Write-Host "PASS: $Message"
}
function New-Record {
    param([string]$Ip, [int]$Ttl)
    $record = [pscustomobject]@{
        RecordData = [pscustomobject]@{ IPv4Address = [Net.IPAddress]::Parse($Ip) }
        TimeToLive = [timespan]::FromSeconds($Ttl)
    }
    $record | Add-Member ScriptMethod Clone { New-Record $this.RecordData.IPv4Address.IPAddressToString ([int]$this.TimeToLive.TotalSeconds) }
    $record
}
function Reset-Fixture {
    param([switch]$MultiSubnet, [switch]$Converged, [switch]$WrappedNames)
    $script:Failure = ''
    $script:Mutations = [Collections.Generic.List[string]]::new()
    $script:Stops = 0
    $script:Sleeps = 0
    $script:FailureKey = ''
    $script:DnsReads = @{}
    $script:RegistrationReads = @{}
    $script:Starts = [Collections.Generic.List[string]]::new()
    $script:Clock = [datetime]'2026-01-01T00:00:00'
    $script:ClockOffsets = [Collections.Generic.Queue[int]]::new()
    $script:Resources = @(
        [pscustomobject]@{ Name = 'Localized core name'; ResourceType = 'Network Name'; State = 'Online'; OwnerGroup = [pscustomobject]@{ Name = 'Core' }; Parameters = @{ DnsName = 'FAB-SQLCLUSTER'; RegisterAllProvidersIP = 0; HostRecordTTL = 1200; StatusDNS = 0 } },
        [pscustomobject]@{ Name = 'Core IP'; ResourceType = 'IP Address'; State = 'Online'; OwnerGroup = [pscustomobject]@{ Name = 'Core' }; Parameters = @{ Address = '192.168.4.201' } },
        [pscustomobject]@{ Name = 'CS1 Availability Group_FAB-ALWAYSON'; ResourceType = 'Network Name'; State = 'Online'; OwnerGroup = [pscustomobject]@{ Name = 'AG' }; Parameters = @{ DnsName = 'FAB-ALWAYSON'; RegisterAllProvidersIP = 1; HostRecordTTL = 1200; StatusDNS = 9005 } },
        [pscustomobject]@{ Name = 'Listener IP'; ResourceType = 'IP Address'; State = 'Online'; OwnerGroup = [pscustomobject]@{ Name = 'AG' }; Parameters = @{ Address = '192.168.4.202' } },
        [pscustomobject]@{ Name = 'CS1 Availability Group'; ResourceType = 'SQL Server Availability Group'; State = 'Online'; OwnerGroup = [pscustomobject]@{ Name = 'AG' }; Parameters = @{} },
        [pscustomobject]@{ Name = 'Previously offline'; ResourceType = 'Generic Service'; State = 'Offline'; OwnerGroup = [pscustomobject]@{ Name = 'AG' }; Parameters = @{} }
    )
    $script:Records = @{}
    $script:Acls = @{}
    foreach ($dc in @('DC1.fixture.test', 'DC2.fixture.test')) {
        foreach ($name in @('FAB-SQLCLUSTER','FAB-ALWAYSON')) {
            $ip = if ($name -eq 'FAB-SQLCLUSTER') { '192.168.4.201' } else { '192.168.4.202' }
            $script:Records["$dc/$name"] = @(New-Record $ip 1200)
            $acl = [DirectoryServices.ActiveDirectorySecurity]::new()
            $acl.AddAccessRule([DirectoryServices.ActiveDirectoryAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new('S-1-5-21-1-2-3-999'),
                [DirectoryServices.ActiveDirectoryRights]::Delete,
                [Security.AccessControl.AccessControlType]::Deny))
            $script:Acls["$dc/$name"] = $acl
        }
    }
    if ($MultiSubnet) {
        foreach ($kind in @('Core','Listener')) {
            $ip = if ($kind -eq 'Core') { '192.168.5.201' } else { '192.168.5.202' }
            $group = if ($kind -eq 'Core') { 'Core' } else { 'AG' }
            $script:Resources += [pscustomobject]@{
                Name = "$kind standby"; ResourceType = 'IP Address'; State = 'Offline'
                OwnerGroup = [pscustomobject]@{ Name = $group }; Parameters = @{ Address = $ip }
            }
        }
    }
    if ($Converged) {
        foreach ($resource in @($script:Resources | Where-Object ResourceType -eq 'Network Name')) {
            $resource.Parameters.HostRecordTTL = 300
            $resource.Parameters.RegisterAllProvidersIP = 0
            $resource.Parameters.StatusDNS = 0
        }
    }
    if ($WrappedNames) {
        foreach ($resource in $script:Resources) { $resource.Name = [psobject]::new([string]$resource.Name) }
    }
}
function Import-Module { param($Name, $ErrorAction) }
function Get-Cluster { param($ErrorAction) [pscustomobject]@{ Name = 'FAB-SQLCLUSTER' } }
function Get-ClusterResource {
    param($Name, $ErrorAction)
    if ($PSBoundParameters.ContainsKey('Name')) {
        $nativeNames = @(Test-SqlAoClusterResourceName -Name $Name -ErrorAction Stop)
        $script:Resources | Where-Object { [string]$_.Name -in $nativeNames }
    }
    else { $script:Resources }
}
function Get-ClusterParameter {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject, [string]$Name)
    process {
        if ($Name -eq 'StatusDNS' -and $script:Failure -eq 'DelayedRegistration') {
            $key = $InputObject.Name
            $script:RegistrationReads[$key]++
            if ($script:RegistrationReads[$key] -ge 3) { $InputObject.Parameters.StatusDNS = 0 }
        }
        [pscustomobject]@{ Value = $InputObject.Parameters[$Name] }
    }
}
function Set-ClusterParameter {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject, [hashtable]$Multiple)
    process {
        $script:Mutations.Add("Policy/$($InputObject.Name)")
        foreach ($key in $Multiple.Keys) { $InputObject.Parameters[$key] = $Multiple[$key] }
    }
}
function Stop-ClusterResource {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject, [int]$Wait)
    process {
        Assert ($Wait -eq 30) 'resource stop has a finite wait'
        $script:Stops++
        $InputObject.State = 'Offline'
        if ($InputObject.OwnerGroup.Name -eq 'AG') { ($script:Resources | Where-Object Name -eq 'CS1 Availability Group').State = 'Offline' }
        if ($script:Failure -eq 'Stop') { throw 'injected stop failure after taking resource offline' }
    }
}
function Start-ClusterResource {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject, [int]$Wait)
    process {
        Assert ($Wait -eq 60) 'resource start has a finite wait'
        $script:Starts.Add($InputObject.Name)
        if ($script:Failure -eq 'RestoreAG' -and $InputObject.Name -eq 'CS1 Availability Group') { throw 'injected AG restore failure' }
        if ($InputObject.Name -eq 'CS1 Availability Group' -and
            ($script:Resources | Where-Object Name -eq 'CS1 Availability Group_FAB-ALWAYSON').State -ne 'Online') {
            throw 'AG depends on online listener'
        }
        if ($script:Failure -eq 'TransientStart' -and $InputObject.Name -eq 'CS1 Availability Group_FAB-ALWAYSON' -and
            @($script:Starts | Where-Object { $_ -eq $InputObject.Name }).Count -eq 1) { throw 'injected transient listener start failure' }
        $InputObject.State = 'Online'
    }
}
function Update-ClusterNetworkNameResource {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$InputObject)
    process { $InputObject.Parameters.StatusDNS = if ($script:Failure -in @('Registration','DelayedRegistration')) { 9005 } else { 0 } }
}
function Get-ADComputer {
    param($Identity, $Server, $ErrorAction)
    $rid = if ($Identity -eq 'FAB-SQLCLUSTER') { 1001 } else { 1002 }
    [pscustomobject]@{ SID = [Security.Principal.SecurityIdentifier]::new("S-1-5-21-1-2-3-$rid") }
}
function Get-ADDomainController {
    param($Filter, $Server, $ErrorAction)
    @('DC1.fixture.test','DC2.fixture.test') | ForEach-Object { [pscustomobject]@{ HostName = $_ } }
}
function Get-DnsServerZone {
    param($Name, $ComputerName, $ErrorAction)
    [pscustomobject]@{ IsDsIntegrated = $true; DirectoryPartitionName = 'DomainDnsZones.fixture.test' }
}
function Get-DnsServerResourceRecord {
    param($ZoneName, $Name, $RRType, $ComputerName, $ErrorAction)
    $key = "$ComputerName/$Name"
    $script:DnsReads[$key]++
    if ($script:Failure -eq 'DnsRead' -and $key -eq $script:FailureKey) { throw 'injected DNS read error' }
    if ($script:Failure -eq 'Readback' -and $key -eq $script:FailureKey -and $script:DnsReads[$key] -gt 1) {
        New-Record '192.168.4.99' 1200
    }
    else { $script:Records[$key] }
}
function Set-DnsServerResourceRecord {
    param($ZoneName, $OldInputObject, $NewInputObject, $ComputerName, $ErrorAction)
    $script:Mutations.Add("DNS/Set/$ComputerName")
    foreach ($key in @($script:Records.Keys | Where-Object { $_ -like "$ComputerName/*" })) {
        $script:Records[$key] = @($script:Records[$key] | ForEach-Object {
            if ([object]::ReferenceEquals($_, $OldInputObject)) {
                if ($script:Failure -eq 'DnsSet' -and $key -eq $script:FailureKey) { throw 'injected DNS set failure' }
                $NewInputObject
            }
            else { $_ }
        })
    }
}
function Add-DnsServerResourceRecordA {
    param($ZoneName, $Name, $IPv4Address, $TimeToLive, $ComputerName, $ErrorAction)
    $script:Mutations.Add("DNS/Add/$ComputerName/$Name")
    if ($script:Failure -eq 'DnsAdd' -and "$ComputerName/$Name" -eq $script:FailureKey) { throw 'injected DNS add failure' }
    $script:Records["$ComputerName/$Name"] += New-Record $IPv4Address ([int]$TimeToLive.TotalSeconds)
}
function Remove-DnsServerResourceRecord {
    param($ZoneName, $InputObject, $ComputerName, [switch]$Force, $ErrorAction)
    $script:Mutations.Add("DNS/Remove/$ComputerName")
    foreach ($key in @($script:Records.Keys | Where-Object { $_ -like "$ComputerName/*" })) {
        if ($script:Failure -eq 'DnsRemove' -and $key -eq $script:FailureKey -and
            @($script:Records[$key] | Where-Object { [object]::ReferenceEquals($_, $InputObject) }).Count) { throw 'injected DNS remove failure' }
        $script:Records[$key] = @($script:Records[$key] | Where-Object { -not [object]::ReferenceEquals($_, $InputObject) })
    }
}
function Get-ADObject {
    param($Identity, $Server, $Properties, $ErrorAction)
    Assert ($Identity -match '^DC=(FAB-SQLCLUSTER|FAB-ALWAYSON),DC=fixture.test,CN=MicrosoftDNS,DC=DomainDnsZones,DC=fixture,DC=test$') 'AD access targets only the exact configured DNS node'
    $name = ($Identity -split ',')[0] -replace '^DC=', ''
    if ($script:Failure -eq 'AclRead' -and "$Server/$name" -eq $script:FailureKey) { throw 'injected ACL read error' }
    $copy = [DirectoryServices.ActiveDirectorySecurity]::new()
    $copy.SetSecurityDescriptorBinaryForm($script:Acls["$Server/$name"].GetSecurityDescriptorBinaryForm())
    [pscustomobject]@{ nTSecurityDescriptor = $copy }
}
function Set-ADObject {
    param($Identity, $Server, $Replace, $ErrorAction)
    if ($script:Failure -eq 'Acl') { throw 'injected ACL failure' }
    $script:Mutations.Add("ACL/$Server/$Identity")
    Assert ($Replace.nTSecurityDescriptor -is [byte[]]) 'AD descriptor write uses binary attribute data'
    $name = ($Identity -split ',')[0] -replace '^DC=', ''
    if ($script:Failure -ne 'AclNotPersisted') {
        $copy = [DirectoryServices.ActiveDirectorySecurity]::new()
        $copy.SetSecurityDescriptorBinaryForm($Replace.nTSecurityDescriptor)
        $script:Acls["$Server/$name"] = $copy
    }
}
function Start-Sleep { param($Seconds) $script:Sleeps++; $script:Clock = $script:Clock.AddSeconds($Seconds) }
function Get-Date {
    if ($script:ClockOffsets.Count) { $script:Clock = ([datetime]'2026-01-01T00:00:00').AddSeconds($script:ClockOffsets.Dequeue()) }
    $script:Clock
}
function Assert-MutexAvailable {
    $probe = [powershell]::Create()
    try {
        $null = $probe.AddScript({
            $mutex = [Threading.Mutex]::new($false, 'Global\MemLabs.SqlAoDnsPolicy.FAB-SQLCLUSTER')
            $taken = $false
            try { $taken = $mutex.WaitOne(0); $taken }
            finally { if ($taken) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
        })
        $output = @($probe.Invoke())
        Assert ($output.Count -eq 1 -and $output[0] -eq $true -and -not $probe.HadErrors) 'failed DNS mutation releases mutex for another thread'
    }
    finally { $probe.Dispose() }
}

$argsForRepair = @{
    ClusterName = 'FAB-SQLCLUSTER'; ListenerName = 'FAB-ALWAYSON'; DomainName = 'fixture.test'
    ClusterIpCsv = '192.168.4.201'; ListenerIpCsv = '192.168.4.202'
    RegisterAllProvidersIP = 'False'; HostRecordTTL = 300
}
$wrappedName = [psobject]::new('Cluster IP Address')
$bindingRejected = $false
try { $null = Test-SqlAoClusterResourceName -Name $wrappedName -ErrorAction Stop }
catch [Management.Automation.ParameterBindingException] { $bindingRejected = $_.Exception.Message -like '*PSObject*' }
Assert $bindingRejected 'compiled StringCollection contract reproduces the archived wrapped-name binding failure'

Reset-Fixture -WrappedNames
$result = & $repair @argsForRepair
Assert $result.Success "wrapped native resource names recover: $($result.Errors -join '; ')"
Assert ($script:Stops -eq 2 -and @($script:Resources | Where-Object { $_.Name -ne 'Previously offline' -and $_.State -ne 'Online' }).Count -eq 0) 'wrapped-name recovery completes both cycles and restores the dependent AG'
Assert (($script:Resources | Where-Object Name -eq 'Previously offline').State -eq 'Offline') 'wrapped-name recovery leaves previously-offline resources unchanged'
Reset-Fixture -WrappedNames -Converged
$result = & $repair @argsForRepair
Assert ($result.Success -and $script:Stops -eq 0) "wrapped-name policy readback also works without a restart: $($result.Errors -join '; ')"

Reset-Fixture
$result = & $repair @argsForRepair
Assert $result.Success "archive-shaped single-subnet drift recovers: $($result.Errors -join '; ')"
Assert ($script:Stops -eq 2 -and @($script:Resources | Where-Object { $_.Name -eq 'CS1 Availability Group' -and $_.State -eq 'Online' }).Count -eq 1) 'both names cycle and the dependent AG returns online'
Assert (($script:Resources | Where-Object Name -eq 'Previously offline').State -eq 'Offline') 'recovery does not start previously-offline resources'
foreach ($key in $script:Records.Keys) {
    Assert (@($script:Records[$key] | Where-Object { $_.TimeToLive.TotalSeconds -ne 300 }).Count -eq 0) "authoritative TTL converges on $key"
    $acl = $script:Acls[$key]
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    Assert (@($rules | Where-Object AccessControlType -eq 'Deny').Count -eq 1) "existing deny ACE is preserved on $key"
    $allows = @($rules | Where-Object AccessControlType -eq 'Allow')
    $expectedGrantCount = if ($key -like '*/FAB-ALWAYSON') { 2 } else { 1 }
    Assert ($allows.Count -eq $expectedGrantCount) "only the intended computer grants persist on $key"
    Assert (@($allows | Where-Object { $_.InheritanceType -ne 'None' -or $_.ActiveDirectoryRights -ne 'GenericWrite' }).Count -eq 0) "new permissions are non-inheriting write-only grants on $key"
}
$result = & $repair @argsForRepair
Assert ($result.Success -and $script:Stops -eq 2) 'second recovery is idempotent and does not cycle converged names'

Reset-Fixture -MultiSubnet
$multiArgs = $argsForRepair.Clone()
$multiArgs.ClusterIpCsv += ',192.168.5.201'
$multiArgs.ListenerIpCsv += ',192.168.5.202'
$multiArgs.RegisterAllProvidersIP = 'True'
$multiArgs.HostRecordTTL = 600
$result = & $repair @multiArgs
Assert $result.Success "multi-subnet/custom TTL recovery succeeds: $($result.Errors -join '; ')"
Assert (@($script:Records['DC1.fixture.test/FAB-ALWAYSON']).Count -eq 2 -and @($script:Records['DC1.fixture.test/FAB-SQLCLUSTER']).Count -eq 1) 'multi-subnet DNS publishes all listener providers but only the active core provider'
Assert (@($script:Resources | Where-Object { $_.Name -like '*standby' -and $_.State -ne 'Offline' }).Count -eq 0) 'inactive-subnet providers remain offline'

foreach ($failureCase in @('Stop','RestoreAG','Registration','Acl','AclNotPersisted')) {
    Reset-Fixture
    $script:Failure = $failureCase
    $result = & $repair @argsForRepair
    Assert (-not $result.Success -and $result.Errors.Count -gt 0) "$failureCase fails explicitly"
    if ($failureCase -eq 'Stop') { Assert (($script:Resources | Where-Object Name -eq 'Localized core name').State -eq 'Online') 'failed stop still restores the original online resource' }
    if ($failureCase -eq 'Registration') { Assert ($script:Sleeps -eq 4) 'persistent registration denial exhausts exactly five reads' }
    if ($failureCase -eq 'AclNotPersisted') { Assert ($script:Stops -eq 0 -and ($result.Errors -join '; ') -like '*did not persist*') 'silently dropped ACL writes cannot pass or cycle resources' }
}
foreach ($failureCase in @('DnsRead','AclRead')) {
    foreach ($key in @('DC1.fixture.test/FAB-SQLCLUSTER','DC2.fixture.test/FAB-SQLCLUSTER','DC1.fixture.test/FAB-ALWAYSON','DC2.fixture.test/FAB-ALWAYSON')) {
        Reset-Fixture
        $script:Failure = $failureCase
        $script:FailureKey = $key
        $result = & $repair @argsForRepair
        Assert (-not $result.Success -and $script:Mutations.Count -eq 0 -and $script:Stops -eq 0) "$failureCase at $key fails preflight without DNS/ACL/policy writes or stops"
    }
}
foreach ($failureCase in @('DnsAdd','DnsSet','DnsRemove')) {
    foreach ($key in @('DC1.fixture.test/FAB-SQLCLUSTER','DC2.fixture.test/FAB-SQLCLUSTER','DC1.fixture.test/FAB-ALWAYSON','DC2.fixture.test/FAB-ALWAYSON')) {
        Reset-Fixture
        $script:Failure = $failureCase
        $script:FailureKey = $key
        $unrelated = New-Record '192.168.4.77' 777
        $script:Records['DC1.fixture.test/UNRELATED'] = @($unrelated)
        if ($failureCase -eq 'DnsAdd') { $script:Records[$key] = @() }
        if ($failureCase -eq 'DnsRemove') { $script:Records[$key] += New-Record '192.168.4.99' 1200 }
        $result = & $repair @argsForRepair
        Assert (-not $result.Success -and ($result.Errors -join '; ') -like '*injected DNS*failure*' -and $script:Stops -eq 0) "$failureCase at $key fails explicitly before any resource cycle"
        Assert (@($script:Resources | Where-Object { $_.Name -ne 'Previously offline' -and $_.State -ne 'Online' }).Count -eq 0) "$failureCase at $key preserves original online states"
        Assert ($script:Records['DC1.fixture.test/UNRELATED'].Count -eq 1 -and
            [object]::ReferenceEquals($script:Records['DC1.fixture.test/UNRELATED'][0], $unrelated) -and $unrelated.TimeToLive.TotalSeconds -eq 777) "$failureCase at $key leaves unrelated RRsets untouched"
        if ($key -ne 'DC1.fixture.test/FAB-SQLCLUSTER') {
            Assert ($script:Records['DC1.fixture.test/FAB-SQLCLUSTER'][0].TimeToLive.TotalSeconds -eq 300) "$failureCase covers failure after an earlier successful DNS write without claiming rollback"
        }
        Assert-MutexAvailable
        $script:Failure = ''
        $result = & $repair @argsForRepair
        Assert $result.Success "$failureCase at $key permits subsequent successful recovery"
    }
}
Reset-Fixture
$script:Resources = @($script:Resources | Sort-Object { if ($_.Name -eq 'CS1 Availability Group') { 0 } else { 1 } })
$script:Failure = 'TransientStart'
$result = & $repair @argsForRepair
Assert (-not $result.Success) 'transient start error is reported even after successful cleanup'
Assert (($script:Resources | Where-Object Name -eq 'CS1 Availability Group').State -eq 'Online' -and
    ($script:Resources | Where-Object Name -eq 'CS1 Availability Group_FAB-ALWAYSON').State -eq 'Online') 'cleanup restores listener before dependent AG despite reversed enumeration and an initial start failure'

Reset-Fixture
$script:Failure = 'DelayedRegistration'
$result = & $repair @argsForRepair
Assert ($result.Success -and $script:Sleeps -eq 4) 'asynchronous registration can clear on the third bounded read for each name'

Reset-Fixture
foreach ($key in @($script:Records.Keys)) {
    $ip = $script:Records[$key][0].RecordData.IPv4Address.IPAddressToString
    $script:Records[$key] += @(New-Record $ip 600) + @(New-Record '192.168.4.99' 1200)
}
$result = & $repair @argsForRepair
Assert $result.Success 'duplicate and stale DNS rows converge'
Assert (@($script:Records.Keys | Where-Object { $script:Records[$_].Count -ne 1 }).Count -eq 0) 'each authoritative single-subnet RRset contains exactly one expected record'

foreach ($key in @('DC1.fixture.test/FAB-SQLCLUSTER','DC2.fixture.test/FAB-SQLCLUSTER','DC1.fixture.test/FAB-ALWAYSON','DC2.fixture.test/FAB-ALWAYSON')) {
    Reset-Fixture
    $script:Failure = 'Readback'
    $script:FailureKey = $key
    $result = & $repair @argsForRepair
    Assert (-not $result.Success -and $script:DnsReads[$key] -eq 6 -and $script:Sleeps -eq 4) "authoritative readback exhaustion on $key is bounded and fatal"
}
Reset-Fixture
foreach ($offset in @(0,181)) { $script:ClockOffsets.Enqueue($offset) }
$result = & $repair @argsForRepair
Assert (-not $result.Success -and $script:Mutations.Count -eq 0 -and $script:Stops -eq 0) 'expired preflight budget permits no mutation'
Reset-Fixture
foreach ($offset in @(0,0,0,181)) { $script:ClockOffsets.Enqueue($offset) }
$result = & $repair @argsForRepair
Assert (-not $result.Success -and $script:Stops -eq 1 -and
    ($script:Resources | Where-Object Name -eq 'Localized core name').State -eq 'Online') 'work budget expiry after first cycle prevents a late listener cycle'
Reset-Fixture
foreach ($index in 1..12) {
    $script:Resources += [pscustomobject]@{ Name = "Extra online $index"; ResourceType = 'Generic Service'; State = 'Online'; OwnerGroup = [pscustomobject]@{ Name = 'Core' }; Parameters = @{} }
}
$result = & $repair @argsForRepair
Assert (-not $result.Success -and $script:Stops -eq 0) 'insufficient cleanup reserve prevents a resource cycle'

Reset-Fixture
$ready = [Threading.ManualResetEvent]::new($false)
$release = [Threading.ManualResetEvent]::new($false)
$holder = [powershell]::Create()
$null = $holder.AddScript({
    param($Ready, $Release)
    $mutex = [Threading.Mutex]::new($false, 'Global\MemLabs.SqlAoDnsPolicy.FAB-SQLCLUSTER')
    $taken = $false
    try {
        $taken = $mutex.WaitOne(0)
        if (-not $taken) { throw 'Fixture could not acquire recovery mutex.' }
        $null = $Ready.Set()
        if (-not $Release.WaitOne(30000)) { throw 'Fixture mutex release timed out.' }
    }
    finally { if ($taken) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
}).AddArgument($ready).AddArgument($release)
$pending = $holder.BeginInvoke()
try {
    Assert ($ready.WaitOne(10000)) 'separate-thread fixture holds recovery mutex'
    foreach ($clusterSpelling in @('FAB-SQLCLUSTER','fab-sqlcluster','Fab-SqlCluster')) {
        $caseArgs = $argsForRepair.Clone()
        $caseArgs.ClusterName = $clusterSpelling
        $result = & $repair @caseArgs
        Assert (-not $result.Success -and $script:Mutations.Count -eq 0 -and $script:Stops -eq 0 -and
            ($result.Errors -join '; ') -like '*still running*') "concurrent guest recovery for $clusterSpelling is rejected without mutation"
    }
}
finally {
    $null = $release.Set()
    $null = $holder.EndInvoke($pending)
    $holder.Dispose()
    $ready.Dispose()
    $release.Dispose()
}
foreach ($clusterSpelling in @('FAB-SQLCLUSTER','fab-sqlcluster','Fab-SqlCluster')) {
    $caseArgs = $argsForRepair.Clone()
    $caseArgs.ClusterName = $clusterSpelling
    $result = & $repair @caseArgs
    Assert $result.Success "mutex is available for $clusterSpelling after contention owner exits"
}
Reset-Fixture
$argsForRepair.ClusterIpCsv = '192.168.4.99'
$result = & $repair @argsForRepair
Assert (-not $result.Success -and $script:Mutations.Count -eq 0 -and $script:Stops -eq 0) 'wrong cluster topology fails before any mutation'
Write-Host 'All SQLAO DNS policy recovery tests passed.'
