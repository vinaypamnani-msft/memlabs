#requires -Version 5.1
<#
.SYNOPSIS
    Converges DNS policy on an existing SQLAO cluster without rebuilding it.
.DESCRIPTION
    Runs inside the configured owner VM. May briefly interrupt the cluster and
    listener names. Restores resources that were online before a name restart.
    Grants only the cluster/listener computer accounts write access to their
    exact AD-integrated DNS nodes; never changes zone ACLs or removes deny ACEs.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]{0,62}$')][string]$ClusterName,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9-]{0,62}$')][string]$ListenerName,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9.-]+$')][string]$DomainName,
    [Parameter(Mandatory)][string]$ClusterIpCsv,
    [Parameter(Mandatory)][string]$ListenerIpCsv,
    [Parameter(Mandatory)][ValidateSet('True','False')][string]$RegisterAllProvidersIP,
    [Parameter(Mandatory)][ValidateRange(30,86400)][int]$HostRecordTTL
)

$ErrorActionPreference = 'Stop'
$details = [Collections.Generic.List[string]]::new()
$errors = [Collections.Generic.List[string]]::new()
$startedAt = Get-Date
$mutex = [Threading.Mutex]::new($false, "Global\MemLabs.SqlAoDnsPolicy.$($ClusterName.ToUpperInvariant())")
$lockTaken = $false
try {
    try { $lockTaken = $mutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $lockTaken = $true }
    if (-not $lockTaken) { throw "DNS recovery for '$ClusterName' is still running; no concurrent repair will be started." }
    Import-Module FailoverClusters -ErrorAction Stop
    Import-Module DnsServer -ErrorAction Stop
    Import-Module ActiveDirectory -ErrorAction Stop
    $cluster = Get-Cluster -ErrorAction Stop
    if ($cluster.Name -ine $ClusterName) { throw "Local cluster '$($cluster.Name)' is not configured cluster '$ClusterName'." }
    if ($ClusterName -ieq $ListenerName) { throw 'Cluster and listener names must differ.' }
    $resources = @(Get-ClusterResource -ErrorAction Stop)
    $plans = @()
    foreach ($kind in @('Cluster', 'Listener')) {
        $name = if ($kind -eq 'Cluster') { $ClusterName } else { $ListenerName }
        $addresses = @(($(if ($kind -eq 'Cluster') { $ClusterIpCsv } else { $ListenerIpCsv })) -split ',' | Where-Object { $_ })
        if ($addresses.Count -eq 0 -or @($addresses | Sort-Object -Unique).Count -ne $addresses.Count) {
            throw "$kind has empty or duplicate configured addresses."
        }
        foreach ($address in $addresses) {
            if ([Net.IPAddress]::Parse($address).AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw "Not an IPv4 address: $address" }
        }
        $nameResources = @($resources | Where-Object {
            if ($_.ResourceType -ne 'Network Name') { return $false }
            $dnsName = ($_ | Get-ClusterParameter -Name DnsName -ErrorAction Stop).Value
            $dnsName -ieq $name -or $dnsName -ieq "$name.$DomainName"
        })
        if ($nameResources.Count -ne 1) { throw "Expected one Network Name for '$name'; found $($nameResources.Count)." }
        $resource = $nameResources[0]
        if ($resource.State -ne 'Online' -or -not $resource.OwnerGroup.Name) { throw "Network Name '$name' is not online in a known group." }
        $groupResources = @($resources | Where-Object { $_.OwnerGroup.Name -eq $resource.OwnerGroup.Name })
        $providers = @($groupResources | Where-Object { $_.ResourceType -eq 'IP Address' })
        $providerAddresses = @($providers | ForEach-Object { ($_ | Get-ClusterParameter -Name Address -ErrorAction Stop).Value })
        if ((($providerAddresses | Sort-Object) -join ',') -cne (($addresses | Sort-Object) -join ',')) {
            throw "IP providers for '$name' do not exactly match its configured addresses."
        }
        $active = @($providers | Where-Object { $_.State -eq 'Online' })
        if ($active.Count -ne 1 -or @($providers | Where-Object { $_.State -notin @('Online', 'Offline') }).Count) {
            throw "IP providers for '$name' do not have one healthy active provider."
        }
        $registerAll = if ($kind -eq 'Cluster') { $false } else { $RegisterAllProvidersIP -eq 'True' }
        $expectedDns = if ($registerAll) { $addresses } else { @($active | ForEach-Object { ($_ | Get-ClusterParameter -Name Address -ErrorAction Stop).Value }) }
        $currentRegAll = ($resource | Get-ClusterParameter -Name RegisterAllProvidersIP -ErrorAction Stop).Value
        $currentTtl = ($resource | Get-ClusterParameter -Name HostRecordTTL -ErrorAction Stop).Value
        if ($null -eq $currentRegAll -or $null -eq $currentTtl) { throw "DNS policy for '$name' could not be read." }
        $plans += [pscustomobject]@{
            Name = $name; Resource = $resource; ExpectedDns = @($expectedDns)
            RegisterAll = [uint32]$registerAll
            NeedsRestart = [uint32]$currentRegAll -ne [uint32]$registerAll -or [uint32]$currentTtl -ne $HostRecordTTL
            OnlineResources = @($groupResources | Where-Object { $_.State -eq 'Online' } | ForEach-Object { $_.Name })
            Computer = Get-ADComputer -Identity $name -Server $DomainName -ErrorAction Stop
        }
    }
    if ($plans[0].Resource.OwnerGroup.Name -eq $plans[1].Resource.OwnerGroup.Name) { throw 'Cluster and listener unexpectedly share a resource group.' }
    $dcs = @(Get-ADDomainController -Filter * -Server $DomainName -ErrorAction Stop | Select-Object -ExpandProperty HostName)
    if ($dcs.Count -eq 0) { throw "No authoritative DCs found for '$DomainName'." }
    # Resolve every zone before making any change.
    $zones = @{}
    foreach ($dc in $dcs) {
        $zone = Get-DnsServerZone -Name $DomainName -ComputerName $dc -ErrorAction Stop
        if (-not $zone.IsDsIntegrated -or -not $zone.DirectoryPartitionName) { throw "DNS zone on '$dc' is not in a known AD directory partition." }
        $zones[$dc] = ($zone.DirectoryPartitionName -split '\.' | ForEach-Object { "DC=$_" }) -join ','
    }

    $dnsPlans = @()
    foreach ($plan in $plans) {
        foreach ($dc in $dcs) {
            $records = @(Get-DnsServerResourceRecord -ZoneName $DomainName -Name $plan.Name -RRType A -ComputerName $dc -ErrorAction Stop)
            $nodeDn = "DC=$($plan.Name),DC=$DomainName,CN=MicrosoftDNS,$($zones[$dc])"
            $node = Get-ADObject -Identity $nodeDn -Server $dc -Properties nTSecurityDescriptor -ErrorAction Stop
            if (-not $node.nTSecurityDescriptor) { throw "DNS node '$nodeDn' has no readable security descriptor on '$dc'." }
            $dnsPlans += [pscustomobject]@{
                Plan = $plan; Dc = $dc; Records = $records; NodeDn = $nodeDn
                Acl = $node.nTSecurityDescriptor
            }
        }
    }
    if (((Get-Date) - $startedAt).TotalSeconds -ge 180) { throw 'DNS recovery preflight exceeded its 180-second work budget; no changes were made.' }
    foreach ($dnsPlan in $dnsPlans) {
            $plan = $dnsPlan.Plan
            $dc = $dnsPlan.Dc
            $records = $dnsPlan.Records
            foreach ($ip in $plan.ExpectedDns) {
                if (-not @($records | Where-Object { $_.RecordData.IPv4Address.IPAddressToString -eq $ip }).Count) {
                    Add-DnsServerResourceRecordA -ZoneName $DomainName -Name $plan.Name -IPv4Address $ip -TimeToLive ([TimeSpan]::FromSeconds($HostRecordTTL)) -ComputerName $dc -ErrorAction Stop
                }
            }
            $retained = [Collections.Generic.HashSet[string]]::new()
            foreach ($record in $records) {
                $ip = $record.RecordData.IPv4Address.IPAddressToString
                if ($ip -notin $plan.ExpectedDns -or -not $retained.Add($ip)) {
                    Remove-DnsServerResourceRecord -ZoneName $DomainName -InputObject $record -ComputerName $dc -Force -ErrorAction Stop
                }
                elseif ([int]$record.TimeToLive.TotalSeconds -ne $HostRecordTTL) {
                    $updated = $record.Clone()
                    $updated.TimeToLive = [TimeSpan]::FromSeconds($HostRecordTTL)
                    Set-DnsServerResourceRecord -ZoneName $DomainName -OldInputObject $record -NewInputObject $updated -ComputerName $dc -ErrorAction Stop
                }
            }
            $nodeDn = $dnsPlan.NodeDn
            $acl = $dnsPlan.Acl
            # CNO and, for the listener, its VCO may issue secure DNS updates.
            $accounts = @($plans[0].Computer, $plan.Computer) | Sort-Object { $_.SID.Value } -Unique
            foreach ($account in $accounts) {
                $rule = [DirectoryServices.ActiveDirectoryAccessRule]::new(
                    $account.SID, [DirectoryServices.ActiveDirectoryRights]::GenericWrite,
                    [Security.AccessControl.AccessControlType]::Allow,
                    [DirectoryServices.ActiveDirectorySecurityInheritance]::None)
                $acl.AddAccessRule($rule)
            }
            Set-ADObject -Identity $nodeDn -Server $dc -Replace @{ nTSecurityDescriptor = $acl.GetSecurityDescriptorBinaryForm() } -ErrorAction Stop
            $persistedAcl = (Get-ADObject -Identity $nodeDn -Server $dc -Properties nTSecurityDescriptor -ErrorAction Stop).nTSecurityDescriptor
            $rules = @($persistedAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
            foreach ($account in $accounts) {
                $grants = @($rules | Where-Object {
                    $_.IdentityReference.Value -eq $account.SID.Value -and $_.AccessControlType -eq 'Allow' -and
                    ($_.ActiveDirectoryRights -band [DirectoryServices.ActiveDirectoryRights]::GenericWrite) -eq [DirectoryServices.ActiveDirectoryRights]::GenericWrite -and
                    $_.ObjectType -eq [guid]::Empty
                })
                if ($grants.Count -eq 0) { throw "DNS write grant for '$($account.SID)' did not persist on '$dc/$($plan.Name)'." }
            }
    }
    foreach ($plan in $plans) {
        if ($plan.NeedsRestart) {
            $elapsed = ((Get-Date) - $startedAt).TotalSeconds
            $cleanupReserve = 90 + 60 * ($plan.OnlineResources.Count + 1) + 30
            if ($elapsed -ge 180 -or 900 - $elapsed -lt $cleanupReserve) { throw "Insufficient work/cleanup budget to cycle '$($plan.Name)' safely." }
            $plan.Resource | Set-ClusterParameter -Multiple @{
                RegisterAllProvidersIP = $plan.RegisterAll; HostRecordTTL = [uint32]$HostRecordTTL
            } -ErrorAction Stop
            $cycleErrors = [Collections.Generic.List[string]]::new()
            try {
                $plan.Resource | Stop-ClusterResource -Wait 30 -ErrorAction Stop | Out-Null
                $plan.Resource | Start-ClusterResource -Wait 60 -ErrorAction Stop | Out-Null
            }
            catch { $cycleErrors.Add($_.Exception.Message) }
            finally {
                # A listener can have an AG dependent. Starting only the name
                # leaves that previously-online AG offline.
                $restoreOrder = @($plan.Resource.Name) + @($plan.OnlineResources | Where-Object { $_ -ne $plan.Resource.Name })
                foreach ($resourceName in $restoreOrder) {
                    try {
                        $restore = Get-ClusterResource -Name ([string]$resourceName) -ErrorAction Stop
                        if ($restore.State -ne 'Online') { $restore | Start-ClusterResource -Wait 60 -ErrorAction Stop | Out-Null }
                        if ((Get-ClusterResource -Name ([string]$resourceName) -ErrorAction Stop).State -ne 'Online') { throw "'$resourceName' did not return online." }
                    }
                    catch { $cycleErrors.Add("Restore '$resourceName': $($_.Exception.Message)") }
                }
            }
            if ($cycleErrors.Count) { throw "Restart '$($plan.Name)': $($cycleErrors -join '; ')" }
            $details.Add("Applied DNS policy to '$($plan.Name)' and restored its previously-online resources.")
        }
        $plan.Resource | Update-ClusterNetworkNameResource -ErrorAction Stop | Out-Null
        $registered = $false
        foreach ($attempt in 1..5) {
            $applied = Get-ClusterResource -Name ([string]$plan.Resource.Name) -ErrorAction Stop
            $regAll = ($applied | Get-ClusterParameter -Name RegisterAllProvidersIP -ErrorAction Stop).Value
            $ttl = ($applied | Get-ClusterParameter -Name HostRecordTTL -ErrorAction Stop).Value
            $dnsStatus = ($applied | Get-ClusterParameter -Name StatusDNS -ErrorAction Stop).Value
            if ($applied.State -eq 'Online' -and $null -ne $regAll -and $null -ne $ttl -and $null -ne $dnsStatus -and
                [uint32]$regAll -eq $plan.RegisterAll -and [uint32]$ttl -eq $HostRecordTTL -and [int]$dnsStatus -eq 0) {
                $registered = $true
                break
            }
            if ($attempt -lt 5) { Start-Sleep -Seconds 3 }
        }
        if (-not $registered) {
            throw "Network Name '$($plan.Name)' did not verify online with expected DNS policy and successful registration (StatusDNS='$dnsStatus')."
        }
        foreach ($dc in $dcs) {
            $verified = $false
            foreach ($attempt in 1..5) {
                $records = @(Get-DnsServerResourceRecord -ZoneName $DomainName -Name $plan.Name -RRType A -ComputerName $dc -ErrorAction Stop)
                $actual = @($records | ForEach-Object { $_.RecordData.IPv4Address.IPAddressToString } | Sort-Object)
                $wrongTtl = @($records | Where-Object { [int]$_.TimeToLive.TotalSeconds -ne $HostRecordTTL })
                if ($actual.Count -eq $plan.ExpectedDns.Count -and ($actual -join ',') -eq (($plan.ExpectedDns | Sort-Object) -join ',') -and $wrongTtl.Count -eq 0) {
                    $verified = $true
                    break
                }
                if ($attempt -lt 5) { Start-Sleep -Seconds 3 }
            }
            if (-not $verified) { throw "Authoritative DNS for '$($plan.Name)' on '$dc' did not converge to '$($plan.ExpectedDns -join ',')' at TTL $HostRecordTTL." }
            $details.Add("Verified '$($plan.Name)' on '$dc': $($plan.ExpectedDns -join ','), TTL $HostRecordTTL.")
        }
    }
}
catch { $errors.Add($_.Exception.Message) }
finally {
    if ($lockTaken) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}

[pscustomobject]@{ Success = $errors.Count -eq 0; Details = @($details); Errors = @($errors) }
