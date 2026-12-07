#requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','volumes',Justification='Consumed by the executed production action dispatch extracted from its AST.')]
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if (-not $RootPath) { $RootPath=Split-Path -Parent $PSScriptRoot }
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Common.ControlDpExperiment.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw 'The shipped experiment guest implementation does not parse.' }
$guest=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Invoke-MemLabsControlDpGuestAction'},$true))
if ($guest.Count -ne 1) { throw 'The fixed guest entrypoint is missing or ambiguous.' }
function Import-DpExperimentGuestFunction {
    param([string]$Name)
    $nodes=@($guest[0].FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name},$true))
    if ($nodes.Count -ne 1) { throw "A shipped guest helper is missing or ambiguous: $Name" }
    [scriptblock]::Create($nodes[0].Extent.Text)
}
$switches=@($guest[0].FindAll({param($n)$n -is [Management.Automation.Language.SwitchStatementAst] -and $n.Condition.Extent.Text -ceq '$Work.Action'},$true))
if ($switches.Count -ne 1) { throw 'The fixed guest action dispatch is missing or ambiguous.' }
$dispatch=[scriptblock]::Create($switches[0].Extent.Text)
$contractAssignment=@($guest[0].FindAll({param($n)
    $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$contracts'
},$true))
$contractLoop=@($guest[0].FindAll({param($n)
    $n -is [Management.Automation.Language.ForEachStatementAst] -and $n.Condition.Extent.Text -ceq '$contracts.Keys'
},$true))
if($contractAssignment.Count -ne 1 -or $contractLoop.Count -ne 1){throw 'The installed-command preflight contract is missing or ambiguous.'}
$checkContracts=[scriptblock]::Create($contractAssignment[0].Extent.Text+"`n"+$contractLoop[0].Extent.Text)
$script:assertions=0
function Assert-DpExperimentGuest {
    param([bool]$Condition,[string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:assertions++
    Write-Output "PASS: $Message"
}
function Assert-DpExperimentGuestThrows {
    param([scriptblock]$Action,[string]$Message)
    $failure=$null
    try { & $Action|Out-Null } catch { $failure=$_ }
    Assert-DpExperimentGuest ($null -ne $failure) $Message
}
foreach ($name in @('Assert-DpGuestPath','Get-DpGuestVolume','Assert-DpGuestVolumes','Initialize-DpGuestNative',
    'Get-DpGuestFileProof','Get-DpGuestHeader','Assert-DpGuestFileOwner','Write-DpGuestPayload','Assert-DpGuestRoot','Get-DpGuestStatusSchema','New-DpGuestDirectory','Get-DpGuestRole')) {
    . (Import-DpExperimentGuestFunction $name)
}
$probe=@{Mode='normal'}
function Get-Volume {
    [CmdletBinding()]param([string]$DriveLetter)
    [pscustomobject]@{
        FileSystem=$(if($probe.Mode -ceq 'filesystem'){'ReFS'}else{'NTFS'})
        UniqueId=$(if($probe.Mode -ceq 'volume'){'foreign'}else{'volume-'+$DriveLetter})
        Size=$(if($DriveLetter -ceq 'G'){8GB-16MB}else{2GB-16MB});SizeRemaining=1GB
    }
}
function Get-Partition {
    [CmdletBinding()]param([string]$DriveLetter)
    [pscustomobject]@{DiskNumber=$(if($probe.Mode -ceq 'os'){0}elseif($DriveLetter -ceq 'C'){0}elseif($DriveLetter -ceq 'F'){1}else{2})}
}
function Get-Disk {
    [CmdletBinding()]param([int]$Number)
    [pscustomobject]@{
        Number=$Number;UniqueId=$(if($probe.Mode -ceq 'disk'){'foreign'}else{'disk-'+$Number})
        Size=$(if($probe.Mode -ceq 'capacity'){3GB}elseif($Number -eq 2){8GB}else{2GB})
        IsBoot=($Number -eq 0);IsSystem=($Number -eq 0)
        BusType=$(if($probe.Mode -ceq 'bus'){'USB'}else{'SAS'})
    }
}
$Work=@{
    TargetKind='Fixture';ExpectedVolumes=@(Get-DpGuestVolume F;Get-DpGuestVolume G);ExpectedSourceVolume=$null
    ExperimentId=[guid]::NewGuid().ToString('D');ArtifactId=[guid]::NewGuid().ToString('D')
    Token=[guid]::NewGuid().ToString('D');RootToken=[guid]::NewGuid().ToString('D')
    ExpectedFileId='';ExpectedHash='';RootFileId='';Action=''
    RootRetirementAuthorized=$false
}
Assert-DpExperimentGuest (@(Assert-DpGuestVolumes).Count -eq 2) 'The actual write-time guard accepts the measured SAS-backed exact F/G fixture identities'
foreach ($mode in @('filesystem','volume','disk','os','capacity','bus')) {
    $probe.Mode=$mode
    Assert-DpExperimentGuestThrows { Assert-DpGuestVolumes } "$mode changes stop the actual write-time guest volume guard"
}
$probe.Mode='normal'
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('memlabs-dp-guest-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixture)
try {
    & {
        $Work=@{}+$Work;$Work.TargetKind='Fixture';$Work.Case='A';$Work.Action='CreateMarker'
        $Work.MarkerLetter='F';$Work.PlacementScenario=$false
        function Assert-DpGuestPath {param([string]$Path)}
        function Get-DpGuestHeader {[byte[]]@(1,2,3)}
        function Write-DpGuestPayload {param([string]$Path,[long]$Bytes)[pscustomobject]@{path=$Path;length=$Bytes}}
        Assert-DpExperimentGuestThrows {& $dispatch} 'Ordinary preparation cannot create an F exclusion marker'
        $Work.PlacementScenario=$true
        $created=& $dispatch
        Assert-DpExperimentGuest ($created.file.path -ceq 'F:\NO_SMS_ON_DRIVE.SMS') 'The fixed placement scenario creates only the exact F marker on an existing F-staging fixture'
        $Work.Case='B';$created=& $dispatch
        Assert-DpExperimentGuest ($created.file.path -ceq 'F:\NO_SMS_ON_DRIVE.SMS') 'Automatic-F uses the same fixed F marker path'
        $Work.Case='G'
        Assert-DpExperimentGuestThrows {& $dispatch} 'The new F-marker permission cannot expand to the G-control fixture'
        $Work.Case='A';$Work.PlacementScenario='true'
        Assert-DpExperimentGuestThrows {& $dispatch} 'A string cannot authorize the private placement scenario'
    }
    & {
        $Work=@{}+$Work;$Work.TargetKind='Site';$Work.Action='GetPrimarySetupIdentity'
        $Work.ExpectedNetwork='10.220.206.0';$Work.SiteCode='P01';$Work.Domain='dpstaging.lab';$Work.Netbios='DPSTAGING'
        $Work.FixtureFqdn='DP-DPF.dpstaging.lab'
        $machineSid=[Security.Principal.SecurityIdentifier]::new('S-1-5-21-1-2-3-1001')
        $groupSid=[Security.Principal.SecurityIdentifier]::new('S-1-5-21-1-2-3-515')
        $bytes=[byte[]]::new($groupSid.BinaryLength);$groupSid.GetBinaryForm($bytes,0)
        $groups=[Collections.Generic.List[object]]::new();$groups.Add($bytes);$groups.Add($groupSid)
        $identityProbe=@{Mode=1}
        function Get-DpGuestSite {[pscustomobject]@{siteCode='P01'}}
        function Import-Module {[CmdletBinding()]param($Name)if($Name -cne 'ActiveDirectory'){throw 'Unexpected module.'}}
        function Get-ADComputer {
            [CmdletBinding()]param($Identity,$Server,$Properties,$LDAPFilter,$SearchBase,$SearchScope)
            if('tokenGroups' -in @($Properties) -and ($SearchScope -cne 'Base' -or
                $SearchBase -cne 'CN=DP-PS1SITE,DC=dpstaging,DC=lab')){throw 'Constructed tokenGroups require the exact base search.'}
            [pscustomobject]@{
                Enabled=$true;SamAccountName='DP-PS1SITE$';DNSHostName='DP-PS1SITE.dpstaging.lab'
                DistinguishedName='CN=DP-PS1SITE,DC=dpstaging,DC=lab';SID=$machineSid;tokenGroups=$groups
            }
        }
        function Get-NetIPAddress {[CmdletBinding()]param($AddressFamily)[pscustomobject]@{IPAddress='10.220.206.10';AddressState='Preferred'}}
        function Get-CimInstance {
            [CmdletBinding()]param($Namespace,$ClassName,$Filter,$InputObject)
            if($InputObject){return $InputObject}
            [pscustomobject]@{NetworkOSPath='\\DP-DPF.dpstaging.lab';Props=@([pscustomobject]@{PropertyName='UseMachineAccount';Value=$identityProbe.Mode})}
        }
        $originalComputer=$env:COMPUTERNAME
        try {
            $env:COMPUTERNAME='DP-PS1SITE'
            $result=& $dispatch
            Assert-DpExperimentGuest ($result.sid -ceq $machineSid.Value -and $groupSid.Value -in $result.tokenSids -and
                $result.addresses[0] -ceq '10.220.206.10' -and $result.installationAccountMode -ceq 'SiteServerComputer') `
                'Prerequisite authorization derives the exact computer SID, transitive token evidence, private subnet address and configured machine-account mode'
            $identityProbe.Mode=0
            Assert-DpExperimentGuestThrows {& $dispatch} 'An alternate/unverified existing installation account is never silently replaced or granted machine-account access'
            $identityProbe.Mode=1;$groups.Add('S-1-5-21-1-2-3-515')
            Assert-DpExperimentGuestThrows {& $dispatch} 'Unknown token-group representations are rejected rather than cast or silently treated as missing membership'
        }
        finally {$env:COMPUTERNAME=$originalComputer}
    }
    & {
        $Work=@{}+$Work;$Work.TargetKind='Fixture';$Work.Action='EnsureSetupPrerequisites'
        $Work.Prefix='DP-';$Work.Netbios='DPSTAGING';$Work.ExpectedNetwork='10.220.206.0'
        $computerSid=[Security.Principal.SecurityIdentifier]::new('S-1-5-21-1-2-3-1001')
        $Work.PrimarySetupIdentity=@{
            computer='DP-PS1SITE';account='DPSTAGING\DP-PS1SITE$';sid=$computerSid.Value
            tokenSids=@($computerSid.Value);addresses=@('10.220.206.10');installationAccountMode='SiteServerComputer'
        }
        $repair=@{Rdc=$false;Rules=@{};CustomRules=@{};CustomCreates=0;Drift='';Registry='Stopped';StartType='Disabled';Member=$false;FeatureWrites=0;RuleWrites=0;GroupWrites=0;Category='DomainAuthenticated'}
        function Get-DpGuestFirewallState {[pscustomobject]@{profiles='Unchanged';customRuleCount=$repair.CustomRules.Count}}
        function Get-NetConnectionProfile {[CmdletBinding()]param()[pscustomobject]@{NetworkCategory=$repair.Category}}
        function Get-WindowsFeature {
            [CmdletBinding()]param([string[]]$Name)
            foreach($item in $Name){[pscustomobject]@{Name=$item;Installed=($item -ine 'RDC' -or $repair.Rdc)}}
        }
        function Install-WindowsFeature {
            [CmdletBinding()]param([string[]]$Name)
            if($Name.Count -ne 1 -or $Name[0] -ine 'RDC'){throw 'Only the measured missing feature should be installed.'}
            $repair.FeatureWrites++;$repair.Rdc=$true
            [pscustomobject]@{Success=$true;RestartNeeded='No'}
        }
        function Get-NetFirewallRule {
            [CmdletBinding()]param($Name,$PolicyStore)
            $names=if($Name){@($Name)}else{@('WMI-RPCSS-In-TCP','WMI-WINMGMT-In-TCP','FPS-SMB-In-TCP')+@($repair.CustomRules.Keys)}
            foreach($item in $names){
                if($item -like 'MemLabs-*'){if($repair.CustomRules.ContainsKey($item)){$repair.CustomRules[$item]};continue}
                [pscustomobject]@{Name=$item;Enabled=$(if($repair.Rules.ContainsKey($item)){'True'}else{'False'});Direction='Inbound';Action='Allow';Profile='Domain'}
            }
        }
        function Set-NetFirewallRule {
            [CmdletBinding()]param($Name,$PolicyStore,$Enabled,[Alias('Profile')]$NetworkProfile,[string[]]$RemoteAddress)
            if($NetworkProfile -cne 'Domain' -or $RemoteAddress.Count -ne 1 -or $RemoteAddress[0] -cne '10.220.206.10' -or
                $Name -cnotin @('WMI-RPCSS-In-TCP','WMI-WINMGMT-In-TCP','FPS-SMB-In-TCP')){throw 'Repair expanded firewall scope.'}
            $repair.Rules[$Name]=$RemoteAddress;$repair.RuleWrites++
        }
        function Get-NetFirewallAddressFilter {
            [CmdletBinding()]param([Parameter(ValueFromPipeline)]$InputObject)
            process {[pscustomobject]@{
                RemoteAddress=$(if($InputObject.Name -like 'MemLabs-*'){$InputObject.RemoteAddress}else{$repair.Rules[$InputObject.Name]})
                LocalAddress=$(if($repair.Drift -ceq 'local-address'){'127.0.0.1'}else{'Any'})
            }}
        }
        function New-NetFirewallRule {
            [CmdletBinding()]param($Name,$DisplayName,$Group,$Description,$PolicyStore,$Enabled,$Direction,$Action,[Alias('Profile')]$NetworkProfile,$Protocol,$LocalPort,$RemoteAddress,$Program,$Service,$LocalAddress,$RemotePort)
            if($NetworkProfile -cne 'Any' -or $RemoteAddress -cne 'LocalSubnet' -or $Direction -cne 'Inbound' -or
                $Action -cne 'Allow' -or $Program -cne 'Any' -or $Service -cne 'Any' -or $PolicyStore -cne 'PersistentStore' -or
                $LocalAddress -cne 'Any' -or $RemotePort -cne 'Any'){
                throw 'The DP prerequisite expanded beyond native-equivalent inbound local-subnet scope.'
            }
            $repair.CustomRules[$Name]=[pscustomobject]@{
                Name=$Name;Group=$Group;Description=$Description;Enabled=$Enabled;Direction=$Direction;Action=$Action
                Profile=$NetworkProfile;Protocol=$Protocol;LocalPort=$LocalPort;RemoteAddress=$RemoteAddress
            }
            $repair.CustomCreates++
        }
        function Get-NetFirewallPortFilter {
            [CmdletBinding()]param([Parameter(ValueFromPipeline)]$InputObject)
            process{[pscustomobject]@{Protocol=$InputObject.Protocol;LocalPort=$InputObject.LocalPort;RemotePort=$(if($repair.Drift -ceq 'remote-port'){'135'}else{'Any'})}}
        }
        function Get-NetFirewallApplicationFilter {
            [CmdletBinding()]param([Parameter(ValueFromPipeline)]$InputObject)
            process{[pscustomobject]@{Program=$(if($repair.Drift -ceq 'application'){'notepad.exe'}else{'Any'})}}
        }
        function Get-NetFirewallServiceFilter {
            [CmdletBinding()]param([Parameter(ValueFromPipeline)]$InputObject)
            process{[pscustomobject]@{Service=$(if($repair.Drift -ceq 'service'){'ForeignService'}else{'Any'})}}
        }
        function Get-Service {[CmdletBinding()]param($Name)if($Name -cne 'RemoteRegistry'){throw 'Unexpected service change.'};[pscustomobject]@{Status=$repair.Registry;StartType=$repair.StartType}}
        function Set-Service {[CmdletBinding()]param($Name,$StartupType)if($Name -cne 'RemoteRegistry' -or $StartupType -cne 'Automatic'){throw 'Unexpected service configuration.'};$repair.StartType=$StartupType}
        function Start-Service {[CmdletBinding()]param($Name)if($Name -cne 'RemoteRegistry'){throw 'Unexpected service start.'};$repair.Registry='Running'}
        function Get-LocalGroupMember {
            [CmdletBinding()]param($SID)
            if($SID -cne 'S-1-5-32-544'){throw 'Unexpected local group.'}
            if($repair.Member){[pscustomobject]@{SID=$computerSid}}
        }
        function Add-LocalGroupMember {
            [CmdletBinding()]param($SID,$Member)
            if($SID -cne 'S-1-5-32-544' -or $Member -isnot [string] -or $Member -cne $computerSid.Value){throw 'Repair must bind only the exact verified canonical SID string.'}
            $memberType=(Get-Command 'Microsoft.PowerShell.LocalAccounts\Add-LocalGroupMember' -CommandType Cmdlet -ErrorAction Stop).Parameters['Member'].ParameterType
            $principals=@([Management.Automation.LanguagePrimitives]::ConvertTo($Member,$memberType))
            if($principals.Count -ne 1){throw 'The actual native LocalPrincipal parameter conversion failed.'}
            $repair.GroupWrites++;$repair.Member=$true
        }
        $result=& $dispatch
        Assert-DpExperimentGuest ($result.siteComputerAdministratorVerified -and $repair.FeatureWrites -eq 1 -and $repair.RuleWrites -eq 3 -and
            $repair.GroupWrites -eq 1 -and $result.firewallSourceAddresses[0] -ceq '10.220.206.10' -and
            $repair.CustomCreates -eq 2 -and $repair.StartType -ceq 'Automatic' -and
            '1024-65535' -in $repair.CustomRules['MemLabs-DpStaging-RemoteTcp'].LocalPort) `
            'Owned fixture setup supplies native-equivalent local-subnet RPC/SMB/HTTP, missing RDC, automatic RemoteRegistry and the exact site-computer prerequisite'
        $null=& $dispatch
        Assert-DpExperimentGuest ($repair.FeatureWrites -eq 1 -and $repair.RuleWrites -eq 3 -and $repair.GroupWrites -eq 1 -and $repair.CustomCreates -eq 2) 'Already satisfied setup prerequisites are measured rather than blindly repeated'
        foreach($drift in @('application','service','local-address','remote-port')){
            $repair.Drift=$drift
            Assert-DpExperimentGuestThrows {& $dispatch} "$drift restrictions cannot masquerade as an effective DP remote-management rule"
        }
        $repair.Drift=''
        $repair.CustomRules['MemLabs-DpStaging-RemoteTcp'].Group='Foreign'
        Assert-DpExperimentGuestThrows {& $dispatch} 'A conflicting administrator firewall rule cannot be silently adopted or overwritten'
        $repair.CustomRules['MemLabs-DpStaging-RemoteTcp'].Group='MemLabs DP Staging Setup'
        $repair.Category='Public'
        Assert-DpExperimentGuestThrows {& $dispatch} 'A non-domain network cannot acquire relaxed firewall access'
        $repair.Category='DomainAuthenticated';$saved=$Work.PrimarySetupIdentity.computer;$Work.PrimarySetupIdentity.computer='FOREIGN'
        Assert-DpExperimentGuestThrows {& $dispatch} 'A foreign primary computer descriptor cannot receive a fixture administrator grant'
        $Work.PrimarySetupIdentity.computer=$saved
        $Work.PrimarySetupIdentity.addresses=@('10.1.1.1')
        Assert-DpExperimentGuestThrows {& $dispatch} 'An address outside the original private lab subnet is rejected before setup mutation'
    }
    & {
        $assignment=@($guest[0].FindAll({param($n)
            $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$networkProbe'
        },$true))
        if($assignment.Count -ne 1){throw 'The production SYSTEM network probe is missing or ambiguous.'}
        $body=@($assignment[0].Right.FindAll({param($n)$n -is [Management.Automation.Language.ScriptBlockExpressionAst]},$true))[0].ScriptBlock
        $statements=@($body.EndBlock.Statements|Where-Object {$_ -isnot [Management.Automation.Language.FunctionDefinitionAst]}|ForEach-Object {$_.Extent.Text})
        $network=[scriptblock]::Create($body.ParamBlock.Extent.Text+"`n"+($statements -join "`n"))
        $networkState=@{Mode='success';CimCalls=0;Removed=0}
        function Test-FixedDpTcp {
            param($Computer,$Port)
            [pscustomobject]@{port=$Port;succeeded=($networkState.Mode -cne 'tcp-failure');sourceAddress='10.220.206.10';remoteAddress='10.220.206.20'}
        }
        function Resolve-DnsName {
            [CmdletBinding()]param($Name,[switch]$DnsOnly,[switch]$QuickTimeout)
            if($networkState.Mode -ceq 'dns-failure'){throw 'DNS failed.'}
            [pscustomobject]@{Type='A';IPAddress='10.220.206.20'}
        }
        function New-CimSessionOption {
            [CmdletBinding()]param($Protocol)
            if($Protocol -cne 'Dcom'){throw 'The network gate must exercise DCOM, not WSMan.'}
            [pscustomobject]@{Protocol=$Protocol}
        }
        function New-CimSession {
            [CmdletBinding()]param($ComputerName,$SessionOption,$OperationTimeoutSec)
            if($ComputerName -cne 'DP-DPF.dpstaging.lab' -or $OperationTimeoutSec -ne 10){throw 'The network gate escaped its fixed target or time budget.'}
            [pscustomobject]@{Name='Owned probe'}
        }
        function Get-CimInstance {
            [CmdletBinding()]param($CimSession,$ClassName,$OperationTimeoutSec)
            $networkState.CimCalls++
            if($networkState.Mode -ceq 'wmi-failure'){throw 'RPC unavailable.'}
            [pscustomobject]@{Name=$(if($networkState.Mode -ceq 'wrong-computer'){'FOREIGN'}elseif($networkState.Mode -ceq 'same-computer-case'){'dp-dpf'}else{'DP-DPF'});Domain='dpstaging.lab';PartOfDomain=$true}
        }
        function Remove-CimSession {[CmdletBinding()]param($CimSession)$networkState.Removed++}
        $savedComputer=$env:COMPUTERNAME
        try {
            $env:COMPUTERNAME='DP-PS1SITE'
            foreach($mode in @('success','same-computer-case','tcp-failure','dns-failure','wmi-failure','wrong-computer')){
                $networkState.Mode=$mode;$networkState.CimCalls=0;$networkState.Removed=0
                $proof=& $network 'DP-DPF.dpstaging.lab' 'DP-DPF' 'dpstaging.lab' 'DP-PS1SITE' 'DPSTAGING'
                Assert-DpExperimentGuest ($proof.success -eq ($mode -cin @('success','same-computer-case')) -and
                    ($mode -notin @('tcp-failure','dns-failure') -or $networkState.CimCalls -eq 0) -and
                    ($networkState.CimCalls -eq 0 -or $networkState.Removed -eq 1)) `
                    "$mode cannot substitute rule presence, an open endpoint port, or a foreign machine for a real identity-bound DCOM/WMI observation"
            }
        }finally{$env:COMPUTERNAME=$savedComputer}
    }
    & {
        $Work=@{}+$Work;$Work.Action='ObserveNetworkIdentity';$Work.ExpectedNetwork='10.220.206.0';$Work.Domain='dpstaging.lab'
        $identityState=@{Mode='success';CacheClears=0}
        function Get-NetConnectionProfile {
            [CmdletBinding()]param()
            [pscustomobject]@{InterfaceIndex=5;NetworkCategory=$(if($identityState.Mode -ceq 'wrong-profile'){'Public'}else{'DomainAuthenticated'})}
        }
        function Get-NetIPAddress {
            [CmdletBinding()]param($InterfaceIndex,$AddressFamily,$AddressState)
            [pscustomobject]@{IPAddress=$(if($identityState.Mode -ceq 'wrong-subnet'){'192.168.1.20'}else{'10.220.206.198'});PrefixLength=24}
            if($identityState.Mode -ceq 'duplicate'){[pscustomobject]@{IPAddress='10.220.206.20';PrefixLength=24}}
        }
        function Clear-DnsClientCache {[CmdletBinding()]param()$identityState.CacheClears++}
        Assert-DpExperimentGuest ((& $dispatch).ipv4 -ceq '10.220.206.198') 'DNS repair uses the actual identity-bound guest address, not a planned or stale DNS address'
        foreach($mode in @('wrong-profile','wrong-subnet','duplicate')){
            $identityState.Mode=$mode
            Assert-DpExperimentGuestThrows {& $dispatch} "$mode cannot supply an authoritative lab DNS address"
        }
        $Work.Action='RefreshDnsCache'
        Assert-DpExperimentGuest ((& $dispatch).cleared -and $identityState.CacheClears -eq 1) 'The fixed cache refresh invalidates stale primary/fixture resolver entries without restarting a VM'
    }
    & {
        $Work=@{}+$Work;$Work.SiteCode='P01';$Work.FixtureFqdn='DP-DPF.dpstaging.lab'
        $roleProbe=@{Missing='Version';Duplicate=$false}
        function Get-CimInstance {
            [CmdletBinding()]param($Namespace,$ClassName,$Filter,$InputObject)
            if($InputObject){return $InputObject}
            $props=@(foreach($name in @('DPDrive','DPShareDrive','AvailableContentLibDrivesList','AvailablePkgShareDrivesList','Version')){
                if($name -ceq $roleProbe.Missing){continue}
                [pscustomobject]@{PropertyName=$name;Value1=$(if($name -ceq 'Version'){'5.00.9141.1000'}elseif($name -like 'Available*'){'FG'}else{'F:'})}
            })
            $props+=@(foreach($name in @('MinFreeSpace','IsPullDP','PreStagingAllowed','IsPXE','SslState')){
                [pscustomobject]@{PropertyName=$name;Value=$(if($name -ceq 'MinFreeSpace'){1024}else{0})}
            })
            $props+=[pscustomobject]@{PropertyName='Certificate';Value1='NEVER-SERIALIZE-CERTIFICATE-BLOB'}
            $role=[pscustomobject]@{NetworkOSPath='\\DP-DPF.dpstaging.lab';NALPath='verified-nal';Props=$props}
            $role
            if($roleProbe.Duplicate){$role}
        }
        $partial=Get-DpGuestRole
        Assert-DpExperimentGuest (-not$partial.ready -and $partial.missingProperty -ceq 'Version' -and
            $partial.strings.DPDrive -ceq 'F:' -and $partial.numbers.MinFreeSpace -eq 1024 -and
            ($partial|ConvertTo-Json -Depth 8) -notmatch 'NEVER-SERIALIZE') 'A missing readiness field retains every other allowlisted fact without serializing certificate properties'
        $roleProbe.Missing=''
        Assert-DpExperimentGuest (Get-DpGuestRole).ready 'A complete exact role projection still reaches readiness'
        $roleProbe.Duplicate=$true
        Assert-DpExperimentGuestThrows {Get-DpGuestRole} 'An ambiguous role is not converted into a partial or successful observation'
    }
    & {
        $Work=@{}+$Work;$Work.TargetKind='Fixture';$Work.Action='ObserveFixture';$Work.InspectSetup=$true
        $volumes=@(Assert-DpGuestVolumes)
        function Get-SmbShare {[CmdletBinding()]param()}
        function Test-Path {[CmdletBinding()]param($LiteralPath,$PathType)$false}
        function Get-WindowsFeature {
            [CmdletBinding()]param([string[]]$Name)
            foreach($item in $Name){[pscustomobject]@{Name=$item;Installed=$false;InstallState='Available'}}
        }
        function Get-Service {
            [CmdletBinding()]param()
            foreach($name in @('Winmgmt','LanmanServer','RemoteRegistry')){
                [pscustomobject]@{Name=$name;Status='Running'}
            }
        }
        function Get-CimClass {[CmdletBinding()]param($Namespace,$ClassName)throw 'Fixture provider metadata is unavailable.'}
        function Get-DpGuestFirewallState {[pscustomobject]@{profiles=@();missingRules=@('MemLabs-DpStaging-RemoteTcp')}}
        $result=& $dispatch
        Assert-DpExperimentGuest ($result.setup.features.Count -eq 7 -and
            @($result.setup.features|Where-Object installed).Count -eq 0 -and
            'W3SVC' -in $result.setup.missingServices -and $result.shares.Count -eq 0 -and
            $result.setup.provider.queryStatus -ceq 'QueryFailed' -and $result.setup.provider.errorType) `
            'Read-only fixture setup inspection reports absent IIS/service prerequisites explicitly without attempting installation or repair'
    }
    & {
        $Work=@{}+$Work;$Work.TargetKind='Fixture';$Work.Action='ObserveFixture';$Work.InspectSetup=$false
        $volumes=@(Assert-DpGuestVolumes)
        function Get-SmbShare {[CmdletBinding()]param()[pscustomobject]@{Name='SMS_DP$';Path='C:\FixtureStaging'}}
        function Test-Path {[CmdletBinding()]param($LiteralPath,$PathType)$false}
        function Get-ChildItem {
            [CmdletBinding()]param($LiteralPath,[switch]$Recurse,[switch]$Force)
            foreach($name in @('smsdp.dll','smsdpprov.log','smsdpprov.dll')){
                [pscustomobject]@{Name=$name;FullName=('C:\FixtureStaging\sms\bin\'+$name);Attributes=0
                    VersionInfo=@{FileVersion='5.00.9141.1002';ProductVersion='5.00.9141.1002'}}
            }
        }
        $observation=& $dispatch
        Assert-DpExperimentGuest ($observation.binaries.Count -eq 1 -and $observation.binaries[0].path -like '*\smsdp.dll' -and
            $observation.logs.Count -eq 1 -and $observation.logs[0] -like '*\smsdpprov.log') `
            'Physical readiness discovers the actual smsdp.dll provider independently from its differently named smsdpprov.log'
    }
    & {
        $install=Join-Path $fixture 'setup-log-inspection';$logs=Join-Path $install 'Logs'
        $null=[IO.Directory]::CreateDirectory($logs)
        $path=Join-Path $logs 'sitecomp.log'
        $lines=@(1..1600|ForEach-Object {'unrelated installation detail '+('x'*60)})
        $lines+=@(1..20|ForEach-Object {"DP-DPF setup diagnostic $_"})
        [IO.File]::WriteAllText($path,($lines -join "`r`n"),[Text.UTF8Encoding]::new($false))
        $before=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        $Work=@{}+$Work;$Work.TargetKind='Site';$Work.Action='InspectSetupLogs';$Work.FixtureVmName='DP-DPF'
        function Get-DpGuestSite {[pscustomobject]@{install=$install}}
        $result=& $dispatch
        $captured=@($result.logs|Where-Object status -CEQ 'Read')
        Assert-DpExperimentGuest ($captured.Count -eq 1 -and $captured[0].bytesRead -le 65536 -and
            $captured[0].lines.Count -eq 12 -and $captured[0].matchingLineCount -eq 20 -and
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ceq $before) 'Fixed setup-log inspection reads a bounded tail, filters the exact fixture and never changes the producer file'
        Assert-DpExperimentGuest (@($result.logs|Where-Object status -CEQ 'NotCreated').Count -eq 1) 'A not-yet-created setup log remains explicit evidence, not a successful empty read'
    }
    & {
        $Work=@{}+$Work;$Work.TargetKind='Site';$Work.Action='RefreshOwnedRole'
        $Work.SiteCode='P01';$Work.FixtureFqdn='DP-DPF.dpstaging.lab'
        $refresh=@{Present=$true;DescriptionAvailable=$true;Calls=[Collections.Generic.List[object]]::new()}
        function Get-DpGuestRole {[pscustomobject]@{present=$refresh.Present}}
        function Initialize-DpGuestModule {}
        function Get-Command {
            [CmdletBinding()]param($Name,$Module)
            if($Name -cne 'Set-CMDistributionPoint' -or $Module -cne 'ConfigurationManager'){throw 'Unexpected refresh command lookup.'}
            $parameters=@{}
            if($refresh.DescriptionAvailable){$parameters.Description=[pscustomobject]@{Name='Description'}}
            [pscustomobject]@{Parameters=$parameters}
        }
        function Set-CMDistributionPoint {
            [CmdletBinding(SupportsShouldProcess=$true)]param([string]$SiteSystemServerName,[string]$SiteCode,[string]$Description)
            $refresh.Calls.Add(@{}+$PSBoundParameters)
        }
        $result=& $dispatch
        $submitted=$refresh.Calls[0]
        Assert-DpExperimentGuest ($result.submitted -and -not$result.drivePreferencesChanged -and
            $submitted.SiteSystemServerName -ceq $Work.FixtureFqdn -and $submitted.SiteCode -ceq 'P01' -and
            $submitted.Description -clike ('MemLabsDpStaging-refresh|'+$Work.ExperimentId+'|*') -and
            -not$submitted.ContainsKey('MinimumFreeSpaceMB')) 'Owned-role refresh uses the supported description update without changing drive preferences or reserve'
        $refresh.Present=$false
        Assert-DpExperimentGuestThrows {& $dispatch} 'Supported refresh cannot create or adopt an absent role'
        $refresh.Present=$true;$refresh.DescriptionAvailable=$false
        Assert-DpExperimentGuestThrows {& $dispatch} 'Missing supported refresh metadata fails before an update'
        Assert-DpExperimentGuest ($refresh.Calls.Count -eq 1) 'Rejected refreshes execute zero additional role updates'
    }
    & {
        $Work=@{}+$Work;$Work.TargetKind='Site';$Work.Action='ObserveFixturePackages';$Work.SiteCode='P01';$Work.NalPath='verified-nal'
        $nativeInventory=@{Type=258;Mode='normal'}
        function Get-DpGuestSite {}
        function Get-DpGuestNativePackage {
            param($PackageId)
            if($PackageId -cne 'P0100003' -or $nativeInventory.Mode -ceq 'missing-sql'){throw 'Independent native package SQL metadata is unverified.'}
            [pscustomobject]@{packageId=$PackageId;name=('Native type '+$nativeInventory.Type);packageType=$nativeInventory.Type
                sourceVersion=$(if($nativeInventory.Mode -ceq 'version-mismatch'){3}else{2});actionInProgress=0}
        }
        function Get-CimInstance {
            [CmdletBinding()]param($Namespace,$ClassName,$Filter,$InputObject,$Query)
            if($InputObject){return $InputObject}
            if($Query){
                if($Query -cne "SELECT * FROM SMS_PackageBaseclass WHERE PackageID='P0100003'"){throw 'Native inventory escaped its exact keyed polymorphic query.'}
                if($nativeInventory.Mode -cne 'provider-hidden'){
                    [pscustomobject]@{PackageID='P0100003';Name=('Native type '+$nativeInventory.Type);PackageType=$nativeInventory.Type;SourceVersion=2;StoredPkgVersion=2}
                }
                return
            }
            switch($ClassName){
                SMS_DistributionPoint {[pscustomobject]@{PackageID='P0100003';ServerNALPath='verified-nal';SiteCode='P01'}}
                SMS_PackageBaseclass {throw 'Abstract-base enumeration cannot replace the polymorphic keyed query.'}
                SMS_PackageStatusDistPointsSummarizer {
                    $summary=[pscustomobject]@{PackageID='P0100003';ServerNALPath='verified-nal';SiteCode='P01';State=0;SourceVersion=2}
                    $summary
                    if($nativeInventory.Mode -ceq 'duplicate-summary'){$summary}
                }
                default {throw 'Native assignment inventory must use the polymorphic package base class.'}
            }
        }
        foreach($type in @(258,5,0)){
            $nativeInventory.Type=$type
            $inventory=& $dispatch
            Assert-DpExperimentGuest ($inventory.rows.Count -eq 1 -and $inventory.rows[0].installed -and
                $inventory.rows[0].name -ceq ('Native type '+$type)) "$type native assignments are preserved through the actual typed package-base inventory"
        }
        $nativeInventory.Mode='provider-hidden'
        $inventory=& $dispatch
        Assert-DpExperimentGuest ($inventory.rows[0].installed -and -not$inventory.rows[0].providerObjectVisible -and
            $inventory.rows[0].metadataSource -ceq 'SqlPublicViewAndPerDpSummary' -and $null -eq $inventory.rows[0].storedPkgVersion) `
            'A provider visibility gap is explicit and requires independent exact SQL identity/current version plus installed per-DP evidence'
        foreach($mode in @('missing-sql','version-mismatch','duplicate-summary')){
            $nativeInventory.Mode=$mode
            Assert-DpExperimentGuestThrows {& $dispatch} "$mode remains an explicit unverified native inventory rather than an empty baseline"
        }
    }
    & {
        $commandNames=@{
            'New-CMSiteSystemServer'=@('SiteSystemServerName','SiteCode')
            'Get-CMSiteSystemServer'=@('SiteSystemServerName','SiteCode')
            'Set-CMDistributionPoint'=@('SiteSystemServerName','SiteCode','Description','Confirm')
            'Add-CMDistributionPoint'=@('SiteSystemServerName','SiteCode','CertificateExpirationTimeUtc','ClientConnectionType',
                'MinimumFreeSpaceMB','PrimaryContentLibraryLocation','SecondaryContentLibraryLocation','PrimaryPackageShareLocation','SecondaryPackageShareLocation','Force')
            'New-CMPackage'=@('Name','Path','Description')
            'Start-CMContentDistribution'=@('PackageId','DistributionPointName')
            'Remove-CMPackage'=@('Id','Force')
        }
        $contractProbe=@{MissingUsed=$false;MissingRefresh=$false;Incompatible=''}
        function Get-Command {
            [CmdletBinding()]param($Name,$Module)
            $parameters=@{}
            foreach($parameter in $commandNames[$Name]){
                if($contractProbe.MissingUsed -and $parameter -ceq 'MinimumFreeSpaceMB'){continue}
                if($contractProbe.MissingRefresh -and $Name -ceq 'Set-CMDistributionPoint' -and $parameter -ceq 'Description'){continue}
                $parameters[$parameter]=[pscustomobject]@{Name=$parameter}
            }
            $setParameters=@(foreach($parameter in @($commandNames[$Name])+@('ErrorAction')){
                [pscustomobject]@{Name=$parameter;IsMandatory=$false}
            })
            if($contractProbe.Incompatible -ceq $Name){$setParameters+=@([pscustomobject]@{Name='UnexpectedMandatory';IsMandatory=$true})}
            [pscustomobject]@{Parameters=$parameters;ParameterSets=@([pscustomobject]@{Parameters=$setParameters})}
        }
        $null=& $checkContracts
        Assert-DpExperimentGuest $true 'Installed-command preflight requires only arguments actually used, not a nonexistent unused prestaging switch'
        $contractProbe.MissingUsed=$true
        Assert-DpExperimentGuestThrows {& $checkContracts} 'A missing actually-used reserve parameter still blocks supported role creation'
        $contractProbe.MissingUsed=$false;$contractProbe.MissingRefresh=$true
        Assert-DpExperimentGuestThrows {& $checkContracts} 'The actual existing-role refresh contract is verified during preflight before guest mutation'
        $contractProbe.MissingRefresh=$false
        foreach($name in $commandNames.Keys){
            $contractProbe.Incompatible=$name
            Assert-DpExperimentGuestThrows {& $checkContracts} "$name cannot pass preflight with an incompatible mandatory parameter set"
        }
    }
    $path=Join-Path $fixture 'allocated.bin'
    $proof=Write-DpGuestPayload -Path $path -Bytes 1MB
    Assert-DpExperimentGuest ($proof.length -eq 1MB -and $proof.allocatedBytes -ge 1MB -and $proof.hash -cmatch '^[A-F0-9]{64}$') 'The shipped allocator writes and hashes real non-sparse, noncompressed bytes and measures native allocation'
    Assert-DpExperimentGuestThrows { Write-DpGuestPayload -Path $path -Bytes 1MB } 'CreateNew refuses a preexisting synthetic-path collision'
    $Work.ExpectedFileId='foreign'
    Assert-DpExperimentGuestThrows { Assert-DpGuestFileOwner -Path $path -MaximumBytes 2GB } 'Cleanup cannot substitute a different NTFS file identity'
    $Work.ExpectedFileId=''
    $saved=$Work.Token;$Work.Token=[guid]::NewGuid().ToString('D')
    Assert-DpExperimentGuestThrows { Assert-DpGuestFileOwner -Path $path -MaximumBytes 2GB } 'A matching filename without the private token is not ownership'
    $Work.Token=$saved
    $marker=Join-Path $fixture 'marker.sms'
    $markerProof=Write-DpGuestPayload -Path $marker -Bytes (Get-DpGuestHeader).Length
    Assert-DpExperimentGuest ($markerProof.length -eq (Get-DpGuestHeader).Length -and $markerProof.allocatedBytes -le 4096) 'Small ownership markers do not inherit the physical-allocation floor required for filler'
    & {
        foreach($index in 1..4){
            $root=Join-Path $fixture ('retirement-'+$index);$ownerPath=Join-Path $root 'owner.txt'
            $null=[IO.Directory]::CreateDirectory($root)
            $Work=@{}+$Work;$Work.Action='RemoveRoot';$Work.TargetKind='Fixture'
            [IO.File]::WriteAllText($ownerPath,$Work.RootToken)
            $Work.RootFileId=(Get-DpGuestFileProof $root).fileId
            $Work.RootRetirementAuthorized=$true
            $held=[MemLabs.DpExperiment.Native]::CreateFileW($root,[uint32]2147483648,3,[IntPtr]::Zero,3,0x02000000,[IntPtr]::Zero)
            try {
                if($held.IsInvalid){throw 'The isolated directory-retirement fault could not be established.'}
                Assert-DpExperimentGuestThrows { & $dispatch } 'A directory-delete fault is surfaced after retiring its ownership marker'
                Assert-DpExperimentGuest ((Test-Path -LiteralPath $root) -and -not(Test-Path -LiteralPath $ownerPath)) 'The exercised fault leaves a real partially retired root'
            }
            finally {$held.Dispose()}
            $volumes=@(Assert-DpGuestVolumes)
            $rootIdentity=$Work.RootFileId
            $Work.TargetKind=if($index -eq 1){'Site'}else{'Fixture'}
            $Work.Action=if($index -eq 1){'RemoveSource'}else{'RemoveFiller'}
            $result=& $dispatch
            Assert-DpExperimentGuest $result.removed 'Historical absent source/filler cleanup can reach an exactly bound ownerless retiring root'
            $Work.RootFileId='foreign'
            Assert-DpExperimentGuestThrows {& $dispatch} 'Retirement-aware absence does not adopt a foreign directory identity'
            $Work.RootFileId=$rootIdentity
            $Work.RootRetirementAuthorized=$false
            Assert-DpExperimentGuestThrows {& $dispatch} 'A missing ownership marker without a private retirement intent cannot authorize even absence recovery'
            $Work.RootRetirementAuthorized=$true;$Work.Action='RemoveRoot'
            $result=& $dispatch
            Assert-DpExperimentGuest ($result.removed -and -not(Test-Path -LiteralPath $root)) 'Retirement resumes using the private exact directory ID without recreating or adopting a root by name'
        }
    }
    & {
        $root=Join-Path $fixture 'source-test'
        $null=[IO.Directory]::CreateDirectory($root)
        $Work=@{}+$Work;$Work.Action='CreateSource';$Work.TargetKind='Site'
        $volumes=@([pscustomobject]@{freeBytes=8GB})
        $calls=[Collections.Generic.List[object]]::new()
        function Assert-DpGuestRoot { [pscustomobject]@{directory=$true} }
        function Assert-DpGuestNoDedup { param($Letter) }
        function Write-DpGuestPayload {
            param($Path,[long]$Bytes)
            $calls.Add([pscustomobject]@{Path=$Path;Bytes=$Bytes})
            [pscustomobject]@{length=$Bytes;allocatedBytes=$Bytes}
        }
        $result=& $dispatch
        Assert-DpExperimentGuest ($calls.Count -eq 1 -and $calls[0].Bytes -eq 536870912 -and $result.file.length -eq 536870912) 'The actual source action requests exactly one fresh 536870912-byte file'
        Assert-DpExperimentGuestThrows { & $dispatch } 'The actual source action cannot silently reuse a preexisting run directory'
    }
    & {
        $root=Join-Path $fixture 'pressure-test'
        $null=[IO.Directory]::CreateDirectory($root)
        [IO.File]::WriteAllText((Join-Path $root 'owner.txt'),'fixture')
        $Work=@{}+$Work;$Work.Action='CreateFiller';$Work.TargetKind='Fixture'
        $allocation=@{Calls=0;Reads=0;Free=2GB;Bytes=0}
        function Assert-DpGuestRoot { [pscustomobject]@{directory=$true} }
        function Assert-DpGuestNoDedup { param($Letter) }
        function Get-DpGuestVolume {
            param($Letter)
            $allocation.Reads++
            [pscustomobject]@{freeBytes=$(if($allocation.Reads -eq 1){$allocation.Free}else{192MB})}
        }
        function Assert-DpGuestVolumes { @([pscustomobject]@{letter='F';freeBytes=192MB},[pscustomobject]@{letter='G';freeBytes=8GB}) }
        function Write-DpGuestPayload {
            param($Path,[long]$Bytes)
            $allocation.Calls++;$allocation.Bytes=$Bytes
            [pscustomobject]@{length=$Bytes;allocatedBytes=$Bytes}
        }
        $null=& $dispatch
        Assert-DpExperimentGuest ($allocation.Calls -eq 1 -and $allocation.Bytes -eq (2GB-192MB)) 'The actual pressure action sizes real filler from freshly measured free bytes'
        $allocation.Reads=0;$allocation.Free=3GB;$allocation.Calls=0
        Assert-DpExperimentGuestThrows { & $dispatch } 'The actual allocator rejects pressure exceeding the aggregate 2GiB fixture cap'
        Assert-DpExperimentGuest ($allocation.Calls -eq 0) 'An over-cap request never reaches a file write'
        [IO.File]::WriteAllText((Join-Path $root 'unrelated.bin'),'retain')
        $allocation.Reads=0;$allocation.Free=2GB
        Assert-DpExperimentGuestThrows { & $dispatch } 'Unknown existing root contents prevent a second allocation'
    }
    & {
        $root=Join-Path $fixture 'cleanup-test';$ownerPath=Join-Path $root 'owner.txt'
        $null=[IO.Directory]::CreateDirectory($root)
        $Work=@{}+$Work;$Work.TargetKind='Fixture';$Work.Action='RemoveFiller'
        [IO.File]::WriteAllText($ownerPath,$Work.RootToken)
        $Work.RootFileId=(Get-DpGuestFileProof $root).fileId
        $path=Join-Path $root ($Work.ArtifactId+'.bin')
        $null=Write-DpGuestPayload -Path $path -Bytes 1MB
        $Work.ExpectedFileId=(Get-DpGuestFileProof $path).fileId
        $stream=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try { $stream.SetLength(128KB) } finally { $stream.Dispose() }
        $unrelated=Join-Path $root 'unrelated.bin';[IO.File]::WriteAllText($unrelated,'retain')
        $volumes=@(Assert-DpGuestVolumes)
        $result=& $dispatch
        Assert-DpExperimentGuest ($result.removed -and -not(Test-Path -LiteralPath $path) -and [IO.File]::ReadAllText($unrelated) -ceq 'retain') 'Partial filler cleanup validates the original token/file/volume binding and preserves unrelated files'
        $Work.Action='RemoveRoot'
        Assert-DpExperimentGuestThrows { & $dispatch } 'Root cleanup refuses unrelated files rather than recursively deleting them'
    }
    & {
        $Work=@{}+$Work;$Work.Action='ObservePackage';$Work.TargetKind='Site';$Work.SiteCode='P01'
        $Work.PackageId='P0100001';$Work.PackageName='MemLabs-DP-'+[guid]::NewGuid().ToString('N')
        $Work.NalPath='verified-nal';$Work.FixtureFqdn='DP-DPF.dpstaging.lab';$Work.FixtureVmName='DP-DPF'
        $schemaProbe=@{Profile='Nal';Duplicates=$false}
        function Get-DpGuestSite { [pscustomobject]@{siteCode='P01'} }
        function Get-DpGuestPackage { [pscustomobject]@{packageId='P0100001';sourceVersion=1;storedPkgVersion=1} }
        function Get-CimClass {
            [CmdletBinding()]param($Namespace,$ClassName)
            $fields=switch($ClassName){
                SMS_DistributionDPStatus {
                    $names=@{PackageID='String';SiteCode='String';MessageState='UInt32';MessageID='UInt32'}
                    if($schemaProbe.Profile -cin @('Nal','Both')){$names.Name='String';$names.NalPath='String';$names.LastUpdateDate='DateTime'}
                    if($schemaProbe.Profile -cin @('Host','Both')){$names.DPName='String';$names.MessageTime='DateTime'}
                    $names
                }
                SMS_DistributionPoint {@{PackageID='String';ServerNALPath='String';SiteCode='String';Status='UInt32'}}
                SMS_PackageStatusDistPointsSummarizer {@{PackageID='String';ServerNALPath='String';SiteCode='String';State='UInt32';SourceVersion='UInt32'}}
                SMS_Package {@{PackageID='String';SourceVersion='UInt32';StoredPkgVersion='UInt32'}}
            }
            [pscustomobject]@{CimClassProperties=@(foreach($name in $fields.Keys){[pscustomobject]@{Name=$name;CimType=$fields[$name]}})}
        }
        function Get-CimInstance {
            [CmdletBinding()]param($Namespace,$ClassName,$Filter)
            switch($ClassName){
                SMS_PackageStatusDistPointsSummarizer {[pscustomobject]@{PackageID='P0100001';ServerNALPath='verified-nal';SiteCode='P01';State=0;SourceVersion=1}}
                SMS_DistributionDPStatus {
                    foreach($name in @('DP-DPF.dpstaging.lab','FOREIGN.dpstaging.lab')){
                        $row=@{PackageID='P0100001';SiteCode='P01';MessageState=1;MessageID=1}
                        if($schemaProbe.Profile -ceq 'Nal'){$row.Name=$name;$row.NalPath='verified-nal';$row.LastUpdateDate=[datetime]::UtcNow}
                        else{$row.DPName=$name;$row.MessageTime=[datetime]::UtcNow}
                        [pscustomobject]$row
                        if($schemaProbe.Duplicates -and $name -like 'DP-DPF*'){[pscustomobject]$row}
                    }
                }
                SMS_PackageToContent {[pscustomobject]@{PackageID='P0100001';ContentID=1;ContentUniqueID='fresh-content'}}
                SMS_DistributionPoint {[pscustomobject]@{PackageID='P0100001';ServerNALPath='verified-nal';SiteCode='P01';Status=0}}
            }
        }
        foreach($schemaName in @('Nal','Host')){
            $schemaProbe.Profile=$schemaName
            $result=& $dispatch
            Assert-DpExperimentGuest ($result.detail.Count -eq 1 -and $result.detail[0].dpName -ceq $Work.FixtureFqdn -and
                $result.detail[0].nalPath -ceq $Work.NalPath -and $result.targets.Count -eq 1) 'The shipped collector validates actual supported class metadata and binds only the exact DP name/NAL identity'
            $schemaProbe.Duplicates=$true
            Assert-DpExperimentGuestThrows {& $dispatch} 'Duplicate exact DP status rows cannot be selected arbitrarily'
            $schemaProbe.Duplicates=$false
        }
        $schemaProbe.Profile='Both'
        Assert-DpExperimentGuestThrows {& $dispatch} 'Conflicting runtime status profiles are refused rather than guessed'
    }
    & {
        $tryNode=@($guest[0].Body.EndBlock.Statements|Where-Object {$_ -is [Management.Automation.Language.TryStatementAst]})
        if($tryNode.Count -ne 1 -or $tryNode[0].CatchClauses.Count -ne 1){throw 'The fixed guest failure boundary is missing or ambiguous.'}
        $wrapped=[scriptblock]::Create("`$submissionState='NotSubmitted';try {"+$switches[0].Extent.Text+'}catch'+$tryNode[0].CatchClauses[0].Body.Extent.Text)
        $Work=@{}+$Work;$Work.Action='RemovePackage';$Work.TargetKind='Site';$Work.SiteCode='P01'
        $Work.PackageId='P0100001';$Work.PackageName='MemLabs-DP-'+[guid]::NewGuid().ToString('N')
        $submission=@{BeforeApi=$true;Calls=0}
        function Get-DpGuestSite {if($submission.BeforeApi){throw 'Known failure before supported API submission.'};[pscustomobject]@{siteCode='P01'}}
        function Get-DpGuestPackage {[pscustomobject]@{packageId='P0100001'}}
        function Initialize-DpGuestModule {}
        function Remove-CMPackage {
            [CmdletBinding()]param($Id,[switch]$Force)
            $submission.Calls++;throw 'Supported API returned an uncertain failure.'
        }
        $result=& $wrapped
        Assert-DpExperimentGuest ($result.dpGuestFailure -and $result.submissionState -ceq 'NotSubmitted' -and $submission.Calls -eq 0) 'The shipped guest boundary explicitly proves failure before API submission'
        $submission.BeforeApi=$false
        $result=& $wrapped
        Assert-DpExperimentGuest ($result.dpGuestFailure -and $result.submissionState -ceq 'Uncertain' -and $submission.Calls -eq 1) 'A supported-API failure is conservatively uncertain rather than falsely safe to replay'
    }
    & {
        $Work=@{}+$Work;$Work.TargetKind='Site';$Work.Action='InstallRole';$Work.SiteCode='P01'
        $Work.FixtureFqdn='DP-DPF.dpstaging.lab'
        $captured=@{Arguments=$null}
        function Get-DpGuestSite { [pscustomobject]@{siteCode='P01'} }
        function Get-DpGuestRole { [pscustomobject]@{present=$false} }
        function Initialize-DpGuestModule {}
        function Get-CMSiteSystemServer { [CmdletBinding()]param($SiteSystemServerName,$SiteCode) [pscustomobject]@{Name=$SiteSystemServerName} }
        function Add-CMDistributionPoint {
            [CmdletBinding()]param($SiteSystemServerName,$SiteCode,[datetime]$CertificateExpirationTimeUtc,$ClientConnectionType,
                $MinimumFreeSpaceMB,$PrimaryContentLibraryLocation,$SecondaryContentLibraryLocation,$PrimaryPackageShareLocation,
                $SecondaryPackageShareLocation,[switch]$EnablePullDP,[switch]$EnablePreStaging,[switch]$EnablePxe,[switch]$EnableSsl,[switch]$Force)
            $captured.Arguments=@{}+$PSBoundParameters
        }
        foreach ($case in @('A','B','G')) {
            $Work.Case=$case;$null=& $dispatch
            $arguments=$captured.Arguments
            $drives=@($arguments.Keys|Where-Object { $_ -match '^(?:Primary|Secondary)(?:ContentLibrary|PackageShare)Location$' })
            if ($case -ceq 'B') {
                Assert-DpExperimentGuest ($drives.Count -eq 0) 'Automatic uses a fresh splat and omits all four drive-location arguments even after explicit-F'
            }
            else {
                $expected=if($case -ceq 'A'){'F'}else{'G'}
                Assert-DpExperimentGuest ($drives.Count -eq 2 -and $arguments.PrimaryContentLibraryLocation -ceq $expected -and
                    $arguments.PrimaryPackageShareLocation -ceq $expected) "Explicit $case uses supported F/G enum text, not colon strings"
            }
            Assert-DpExperimentGuest ($arguments.MinimumFreeSpaceMB -eq 1024 -and $arguments.CertificateExpirationTimeUtc.Kind -eq [DateTimeKind]::Utc -and
                $arguments.ClientConnectionType -ceq 'Intranet' -and -not $arguments.ContainsKey('EnablePullDP') -and -not $arguments.ContainsKey('EnablePreStaging') -and
                -not $arguments.ContainsKey('EnablePxe') -and -not $arguments.ContainsKey('EnableSsl')) 'The actual role call preserves UTC/intranet/1024MiB and does not accidentally select a pull/PXE/SSL parameter set with false switches'
        }
    }
}
finally { Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction Stop }
Write-Output "DP experiment guest assertions: $script:assertions; engine: $($PSVersionTable.PSVersion)"
