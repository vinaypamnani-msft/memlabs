#requires -Version 7.4
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if (-not $RootPath) {$RootPath=Split-Path -Parent $PSScriptRoot}
. (Join-Path $RootPath 'control\Common.Control.ps1')
. (Join-Path $RootPath 'control\Common.ControlDeployment.ps1')
$script:Assertions=0
function Assert-Pki {
    param([bool]$Condition,[string]$Message)
    $script:Assertions++
    if (-not $Condition) {throw $Message}
}
function Assert-PkiThrows {
    param([scriptblock]$Action,[string]$Pattern)
    $failure=$null
    try {& $Action | Out-Null} catch {$failure=$_}
    $detail=if($failure){$failure.Exception.Message}else{'no exception'}
    Assert-Pki ($null -ne $failure -and $failure.Exception.Message -match $Pattern) "Expected '$Pattern'; received '$detail'."
}
$fixture=Join-Path $env:TEMP ('memlabs-pki-domain-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixture)
$switchId=[guid]::NewGuid();$dcId=[guid]::NewGuid();$dhcpId=[guid]::NewGuid()
$clock=[Diagnostics.Stopwatch]::StartNew()
$state=@{}
function Reset-Pki {
    $state.Clear()
    $state.Lease=$false;$state.Writes=0;$state.SkipStamp=$false
    $state.SlowReadMilliseconds=0
    $state.Snapshots=@();$state.DiskPaths=@{};$state.Parents=@{};$state.DiskIds=@{};$state.DiskSizes=@{};$state.BeforePost=$null
    $state.VMs=@(
        [pscustomobject]@{Id=$dcId;Name='OLD-DC1';State='Off';Generation=2;Path=(Join-Path $fixture 'vms\old.lab\OLD-DC1');Uptime=[timespan]::Zero
            Notes='{"role":"DC","domain":"old.lab","infrastructureType":""}';Switch='10.220.206.0'},
        [pscustomobject]@{Id=$dhcpId;Name='MemLabs-DHCP-01';State='Running';Generation=2;Path=(Join-Path $fixture 'dhcp');Uptime=[timespan]::FromDays(5)
            Notes='{"role":"DHCPAppliance","domain":"memlabs.infrastructure","infrastructureType":"MemLabsDhcpAppliance","ownedScopeIds":["10.220.205.0","10.220.206.0"]}';Switch='10.220.205.0'}
    )
    $state.VMs[1].PSObject.Properties.Remove('Uptime')
    $uptimeClock=$clock
    $state.VMs[1] | Add-Member -MemberType ScriptProperty -Name Uptime -Value ({[timespan]::FromDays(5)+$uptimeClock.Elapsed}.GetNewClosure())
    $state.Switch=[pscustomobject]@{Id=$switchId;Name='10.220.205.0';SwitchType='Internal';Notes=''}
    $state.Nat='10.220.205.0/24';$state.Forwarding='Enabled';$state.AddressCount=1
}
function Get-VM {
    [CmdletBinding()]param([guid]$Id,[string]$Name)
    if ($PSBoundParameters.ContainsKey('Id')) {
        $found=@($state.VMs | Where-Object Id -EQ $Id)
        if ($found.Count -ne 1) {throw 'Fixture VM identity is absent.'}
        return $found[0]
    }
    if ($Name) {return @($state.VMs | Where-Object Name -EQ $Name)}
    $state.VMs
}
function Get-VMSwitch {
    [CmdletBinding()]param($Name,$Id)
    if (($Name -and $Name -cne $state.Switch.Name) -or ($Id -and $Id -ne $state.Switch.Id)) {throw 'Unexpected switch selector.'}
    $state.Switch
}
function Get-VMNetworkAdapter {
    [CmdletBinding()]param($VM,$VMSnapshot)
    $owner=if($VMSnapshot){$VMSnapshot.Owner}else{$VM}
    [pscustomobject]@{Id=([string]$owner.Id+'-nic');MacAddress=$owner.Id.ToString('N').Substring(0,12);SwitchName=$owner.Switch}
}
function Get-VMSnapshot {[CmdletBinding()]param($VM) $state.Snapshots | Where-Object {$_.Owner.Id -eq $VM.Id}}
function Get-VMHardDiskDrive {
    [CmdletBinding()]param($VM,$VMSnapshot)
    $owner=if($VMSnapshot){$VMSnapshot.Owner}else{$VM}
    $key=if($VMSnapshot){$VMSnapshot.Id.ToString()}else{$owner.Id.ToString()}
    $path=if($state.DiskPaths.ContainsKey($key)){$state.DiskPaths[$key]}else{Join-Path $owner.Path 'os.vhdx'}
    [pscustomobject]@{Path=$path;ControllerType='SCSI';ControllerNumber=0;ControllerLocation=0}
}
function Get-VMDvdDrive {[CmdletBinding()]param($VM,$VMSnapshot)}
function Get-VHD {
    [CmdletBinding()]param($Path)
    if ($state.SlowReadMilliseconds) {
        $delay=$state.SlowReadMilliseconds;$state.SlowReadMilliseconds=0
        Start-Sleep -Milliseconds $delay
    }
    if (-not $state.DiskIds.ContainsKey($Path)) {$state.DiskIds[$Path]=[guid]::NewGuid()}
    $disk=[pscustomobject]@{Path=$Path;DiskIdentifier=$state.DiskIds[$Path];ParentPath=$(if($state.Parents.ContainsKey($Path)){$state.Parents[$Path]}else{''});Size=64GB}
    if ($state.DiskSizes.ContainsKey($Path)) {$disk.Size=$state.DiskSizes[$Path]}
    $disk
}
function Get-NetNat {[CmdletBinding()]param($Name) [pscustomobject]@{InternalIPInterfaceAddressPrefix=$state.Nat}}
function Get-NetIPAddress {
    [CmdletBinding()]param($AddressFamily,$IPAddress)
    foreach($index in 1..$state.AddressCount) {[pscustomobject]@{InterfaceAlias='vEthernet (10.220.205.0)';InterfaceIndex=10;PrefixLength=24}}
}
function Get-NetIPInterface {[CmdletBinding()]param($AddressFamily,$InterfaceIndex) [pscustomobject]@{Forwarding=$state.Forwarding}}
function Set-VMSwitch {
    [CmdletBinding()]param($VMSwitch,$Notes)
    if (-not $state.Lease -or $VMSwitch.Id -ne $switchId) {throw 'Switch mutation escaped the exact lease/ID.'}
    $state.Writes++
    if (-not $state.SkipStamp) {$VMSwitch.Notes=$Notes}
}
function Stop-VM {throw 'PKI creation must not stop existing VMs.'}
function Start-VM {throw 'PKI creation must not start existing VMs.'}
function Remove-VM {throw 'PKI creation must never delete VMs.'}
$request=@{domain='rsa3072.lab';prefix='R3-';network='10.220.205.0';keyLength=3072;confirm=$true}
try {
    foreach($length in @(3072,4096)) {
        Reset-Pki
        $arguments=$request.Clone();$arguments.keyLength=$length
        Assert-MemLabsControlArguments -Method deploy_pki_test_domain -Arguments $arguments
        $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $arguments.domain -Prefix $arguments.prefix -Network $arguments.network -KeyLength $length
        Assert-Pki ($plan.Configuration.virtualMachines.Count -eq 2 -and -not $plan.Configuration.Contains('cmOptions') -and
            $plan.Configuration.pkiOptions.KeyLength -eq $length -and $plan.PreservedVms.Count -eq 2) 'The fixed profile must preserve existing VMs and explicitly propagate the selected RSA size without ConfigMgr.'
        Assert-Pki ($state.Writes -eq 0) 'Preflight must not claim or repair a network.'
    }
    foreach($change in @(@{keyLength='3072'},@{keyLength=2048},@{keyLength=3072.5},@{confirm=$false},@{confirm='true'},
            @{network='Internet'},@{network='10.220.205.0/24'},@{domain='..\escape'},@{prefix='TOOLONGGG-'},@{path='C:\Windows'})) {
        $arguments=$request.Clone()
        foreach($key in $change.Keys) {$arguments[$key]=$change[$key]}
        Assert-PkiThrows {Assert-MemLabsControlArguments -Method deploy_pki_test_domain -Arguments $arguments} '.'
    }
    foreach($case in @('running-old','domain-exists','occupied-network','stamped-network','dhcp-off','dhcp-not-owner',
            'wrong-nat','forwarding-off','duplicate-gateway','storage-exists','name-exists','invalid-metadata')) {
        Reset-Pki
        switch($case) {
            'running-old' {$state.VMs[0].State='Running'}
            'domain-exists' {$state.VMs[0].Notes='{"role":"DC","domain":"rsa3072.lab","infrastructureType":""}'}
            'occupied-network' {$state.VMs[0].Switch='10.220.205.0'}
            'stamped-network' {$state.Switch.Notes='old.lab'}
            'dhcp-off' {$state.VMs[1].State='Off'}
            'dhcp-not-owner' {$state.VMs[1].Notes='{"role":"DHCPAppliance","domain":"memlabs.infrastructure","infrastructureType":"MemLabsDhcpAppliance","ownedScopeIds":["10.220.206.0"]}'}
            'wrong-nat' {$state.Nat='10.220.204.0/24'}
            'forwarding-off' {$state.Forwarding='Disabled'}
            'duplicate-gateway' {$state.AddressCount=2}
            'storage-exists' {$null=[IO.Directory]::CreateDirectory((Join-Path $fixture 'vms\rsa3072.lab'))}
            'name-exists' {$state.VMs[0].Name='R3-DC1'}
            'invalid-metadata' {$state.VMs[0].Notes='{'}
        }
        Assert-PkiThrows {Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072} '.'
        Assert-Pki ($state.Writes -eq 0) "$case reached a mutation."
        $domainPath=Join-Path $fixture 'vms\rsa3072.lab'
        if (Test-Path -LiteralPath $domainPath) {[IO.Directory]::Delete($domainPath)}
    }
    $wrapper=Join-Path $fixture 'Invoke-MemLabsLiveOperation.ps1'
    [IO.File]::WriteAllText($wrapper,@'
param($Mode,$Intent,$TargetType,$Target,$SessionId,$Operation,$Postcondition,$FailureDiagnostics)
if ($Mode -ne 'Mutate' -or $TargetType -ne 'HostResource' -or $Target.Count -ne 1) {throw 'Wrong coordination contract.'}
$state.Lease=$true
try {
    & $Operation | Out-Null
    if ($state.BeforePost) {& $state.BeforePost}
    $proof=@(& $Postcondition)
    if ($proof.Count -ne 1 -or $proof[0] -isnot [bool] -or -not $proof[0]) {throw 'Fixture postcondition failed.'}
    [pscustomobject]@{OperationId='fixture';PostconditionPassed=$true}
} finally {$state.Lease=$false}
'@)
    Reset-Pki
    $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072
    Set-MemLabsControlPkiTestNetwork -Plan $plan -PackagePath $fixture -RequestId ([guid]::NewGuid())
    Assert-Pki ($state.Writes -eq 1 -and $state.Switch.Notes -eq $request.domain -and
        $state.VMs[0].State -eq 'Off' -and $state.VMs[1].State -eq 'Running' -and -not $state.Lease) 'Only the unused switch note may change under the mutation lease.'
    Reset-Pki
    $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072
    $state.VMs[0].State='Running'
    Assert-PkiThrows {Set-MemLabsControlPkiTestNetwork -Plan $plan -PackagePath $fixture -RequestId ([guid]::NewGuid())} 'Stop existing lab'
    Assert-Pki ($state.Writes -eq 0 -and -not $state.Lease) 'A changed preserved VM must block network claim before mutation.'
    $worker=[pscustomobject]@{Active=$null;Runtime=@{pkiTestDomainSupported=$false}}
    Assert-PkiThrows {Invoke-MemLabsControlDispatch -State $worker -Method deploy_pki_test_domain -Arguments $request} 'upgrade'
    $worker.Active=[pscustomobject]@{Id='busy'}
    Assert-PkiThrows {Invoke-MemLabsControlDispatch -State $worker -Method deploy_pki_test_domain -Arguments $request} 'busy'

    foreach($kind in @('path','disk','parent','checkpoint','checkpoint-path','note','nic')) {
        Reset-Pki
        if ($kind -eq 'checkpoint-path') {
            $state.Snapshots=@([pscustomobject]@{Id=[guid]::NewGuid();Owner=$state.VMs[0];ConfigurationLocation=(Join-Path $fixture 'snapshots')})
        }
        $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072
        Assert-Pki (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc) 'The unchanged deep baseline must pass its positive control.'
        switch($kind) {
            'path' {$state.VMs[0].Path=Join-Path $fixture 'moved'}
            'disk' {$state.DiskPaths[$dcId.ToString()]=Join-Path $fixture 'changed.vhdx'}
            'parent' {$state.Parents[(Join-Path $state.VMs[0].Path 'os.vhdx')]=Join-Path $fixture 'parent.vhdx'}
            'checkpoint' {$state.Snapshots=@([pscustomobject]@{Id=[guid]::NewGuid();Owner=$state.VMs[0];ConfigurationLocation=(Join-Path $fixture 'snapshots')})}
            'checkpoint-path' {$state.Snapshots[0].ConfigurationLocation=Join-Path $fixture 'moved-snapshot'}
            'note' {$state.VMs[0].Notes+=' '}
            'nic' {$state.VMs[0].Switch='10.220.204.0'}
        }
        Assert-Pki (-not (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc)) "$kind drift cannot be reported preserved."
    }

    Reset-Pki
    $state.SlowReadMilliseconds=6000
    $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072
    Assert-Pki (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc) 'Slow storage sampling must not misalign the running DHCP uptime baseline.'

    foreach($ownerKind in @('VM','Snapshot')) {
        Reset-Pki
        $fields=@('Path','ConfigurationLocation','CheckpointFileLocation','SnapshotFileLocation','SmartPagingFilePath')
        $owner=$state.VMs[0]
        if ($ownerKind -eq 'Snapshot') {
            $owner=[pscustomobject]@{Id=[guid]::NewGuid();Owner=$state.VMs[0]}
            $state.Snapshots=@($owner)
        }
        foreach($field in $fields) {
            if (-not $owner.PSObject.Properties[$field]) {
                $owner | Add-Member -NotePropertyName $field -NotePropertyValue (Join-Path $fixture ($ownerKind+'\'+$field))
            }
        }
        $state.DiskPaths[$dcId.ToString()]=Join-Path $fixture 'stable-os.vhdx'
        $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072
        Assert-Pki (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc) "$ownerKind field bindings must pass unchanged."
        for($left=0;$left -lt $fields.Count;$left++) {
            for($right=$left+1;$right -lt $fields.Count;$right++) {
                $first=$fields[$left];$second=$fields[$right]
                $original=$owner.$first;$owner.$first=$owner.$second;$owner.$second=$original
                Assert-Pki (-not (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc)) "$ownerKind storage field reassignment ($first/$second) cannot be preserved."
                $owner.$second=$owner.$first;$owner.$first=$original
                Assert-Pki (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc) "$ownerKind restored field bindings must recover."
            }
        }
    }
    foreach($diskKind in @('attached','parent','checkpoint')) {
        Reset-Pki
        $diskPath=Join-Path $state.VMs[0].Path 'os.vhdx'
        if ($diskKind -eq 'parent') {
            $parent=Join-Path $fixture 'base.vhdx'
            $state.Parents[$diskPath]=$parent
            $diskPath=$parent
        }
        elseif ($diskKind -eq 'checkpoint') {
            $state.Snapshots=@([pscustomobject]@{Id=[guid]::NewGuid();Owner=$state.VMs[0];ConfigurationLocation=(Join-Path $fixture 'snapshots')})
            $diskPath=Join-Path $fixture 'checkpoint-os.vhdx'
            $state.DiskPaths[$state.Snapshots[0].Id.ToString()]=$diskPath
        }
        $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072
        foreach($size in @(80GB,32GB)) {
            $state.DiskSizes[$diskPath]=$size
            Assert-Pki (-not (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc)) "$diskKind VHD capacity changes cannot be preserved."
        }
        foreach($size in @(0,-1,'68719476736',@(64GB))) {
            $state.DiskSizes[$diskPath]=$size
            Assert-PkiThrows {Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc} 'capacity'
        }
        $state.DiskSizes.Remove($diskPath)
        Assert-Pki (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc) "$diskKind restored capacity must recover."
    }

    function New-PkiProof {
        [pscustomobject]@{caKeyLength=3072;caThumbprint=('A'*40);templates=@(
            [pscustomobject]@{name='ConfigMgrClientCertificate';minimumKeyLength=3072},
            [pscustomobject]@{name='ConfigMgrWebServerCertificate';minimumKeyLength=3072},
            [pscustomobject]@{name='ConfigMgrClientDistributionPointCertificate';minimumKeyLength=3072}
        )}
    }
    foreach($kind in @('valid','reordered','null-rows','duplicate','unrelated','wrong-minimum','string-minimum','array-minimum',
            'array-ca','zero-ca','string-ca','missing-thumbprint','bad-thumbprint','wrong-count','string-rows')) {
        $proof=New-PkiProof
        switch($kind) {
            'reordered' {$proof.templates=@($proof.templates[2],$proof.templates[0],$proof.templates[1])}
            'null-rows' {$proof.templates=@($null,$null,$null)}
            'duplicate' {$proof.templates[1].name=$proof.templates[0].name}
            'unrelated' {$proof.templates[1].name='Unrelated'}
            'wrong-minimum' {$proof.templates[1].minimumKeyLength=2048}
            'string-minimum' {$proof.templates[1].minimumKeyLength='3072'}
            'array-minimum' {$proof.templates[1].minimumKeyLength=@(3072)}
            'array-ca' {$proof.caKeyLength=@(0)}
            'zero-ca' {$proof.caKeyLength=0}
            'string-ca' {$proof.caKeyLength='3072'}
            'missing-thumbprint' {$proof.PSObject.Properties.Remove('caThumbprint')}
            'bad-thumbprint' {$proof.caThumbprint='invalid'}
            'wrong-count' {$proof.templates=@($proof.templates[0])}
            'string-rows' {$proof.templates=@('one','two','three')}
        }
        if ($kind -in @('valid','reordered')) {
            Assert-MemLabsControlPkiProof -Report $proof -KeyLength 3072
            Assert-Pki $true "$kind typed proof must be accepted."
        }
        else {Assert-PkiThrows {Assert-MemLabsControlPkiProof -Report $proof -KeyLength 3072} '.'}
    }

    Reset-Pki
    $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $request.domain -Prefix $request.prefix -Network $request.network -KeyLength 3072
    $runtime=Join-Path $fixture 'runtime'
    $operationId=[guid]::NewGuid()
    $jobRoot=Join-Path $runtime ('Deployments\'+$operationId.ToString('D'))
    $vmBuild=Join-Path $jobRoot 'vmbuild'
    $configPath=Join-Path $vmBuild ('config\mcp-'+$operationId.ToString('N')+'.json')
    $ownership=Join-Path $jobRoot 'Ownership'
    foreach($directory in @((Split-Path $configPath -Parent),$ownership)) {$null=[IO.Directory]::CreateDirectory($directory)}
    Write-MemLabsControlJson -Path $configPath -Value $plan.Configuration
    function Get-MemLabsControlPaths {param($ClientSid) [pscustomobject]@{RuntimeRoot=$runtime}}
    function Assert-MemLabsControlProtectedPath {
        param($Path,$Boundary)
        if (-not [IO.Path]::GetFullPath($Path).StartsWith([IO.Path]::GetFullPath($Boundary)+'\',[StringComparison]::OrdinalIgnoreCase) -or
            -not (Test-Path -LiteralPath $Path)) {throw 'Fixture private receipt boundary failed.'}
    }
    function Write-Log {param($Message,[switch]$LogOnly)}
    $tokens=$null;$errors=$null
    $monitorAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1'),[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'Receipt writer source failed parsing.'}
    $writer=$monitorAst.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-MemLabsCreatedDeploymentReceipt'},$true)
    . ([scriptblock]::Create($writer.Extent.Text))
    foreach($target in $plan.Configuration.virtualMachines) {
        $name=$plan.Configuration.vmOptions.prefix+$target.vmName
        $directory=Join-Path $plan.TargetPath $name
        $null=[IO.Directory]::CreateDirectory($directory)
        $vm=[pscustomobject]@{Id=[guid]::NewGuid();Name=$name;State='Running';Generation=2;Path=$directory
            CreationTime=(Get-Date);Uptime=[timespan]::FromSeconds(10);Switch=$plan.Network
            Notes=(@{role=$target.role;domain=$plan.Domain;operatingSystem='Server 2025';success=$true;inProgress=$false;lastPhaseComplete=11}|ConvertTo-Json -Compress)}
        $state.VMs+=$vm
        Write-MemLabsCreatedDeploymentReceipt -Path (Join-Path $ownership ($name+'.json')) -ConfigurationPath $configPath `
            -Name $name -DomainName $plan.Domain -OperationId $operationId -StartedUtc ((Get-Date).AddMinutes(-1)) -PkiTest
    }
    $created=@(Get-MemLabsControlPkiCreatedVms -Plan $plan -ClientSid 'fixture' -RequestId $operationId -ConfigurationPath $configPath)
    Assert-Pki ($created.Count -eq 2) 'The actual monitor writer must bind both lease-created identities.'
    $mutationMarker=Join-Path $fixture 'guest-mutations.txt'
    $proofPath=Join-Path $fixture 'proof.json'
    New-PkiProof | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $proofPath
    $common=@'
param([switch]$DevBranch,[switch]$SkipHostPreparation,[switch]$SkipMaintenanceRefresh,[switch]$SkipVmCacheRefresh,
    [switch]$SkipEnvironmentDetection,[switch]$DisableInitContextCache)
$global:init_failed=$false
function Install-PKICertificateTemplates {
    param($CAVMName,$DomainName,$DeployConfig,$LogPrefix,$TemplateNames,$EnrollmentComputerNames)
    [IO.File]::AppendAllText('__MARKER__',"mutation`n")
    $true
}
function Invoke-VmCommand {
    param($VmName,$VmDomainName,[switch]$AsJob,$TimeoutSeconds,$DisplayName,$ScriptBlock,$ArgumentList)
    $proof=Get-Content -LiteralPath '__PROOF__' -Raw | ConvertFrom-Json
    if (-not $ArgumentList[1]) {$proof.templates=@()}
    $result=$true;$failed=$false
    if ($proof.PSObject.Properties['fixtureTransport']) {
        $result=$proof.fixtureTransport.CommandResult;$failed=$proof.fixtureTransport.ScriptBlockFailed
    }
    [pscustomobject]@{CommandResult=$result;ScriptBlockFailed=$failed;ScriptBlockOutput=$proof}
}
'@
    $common=$common.Replace('__MARKER__',$mutationMarker.Replace("'","''")).Replace('__PROOF__',$proofPath.Replace("'","''"))
    [IO.File]::WriteAllText((Join-Path $vmBuild 'Common.ps1'),$common)
    $arguments=@{Plan=$plan;VmBuildRoot=$vmBuild;ConfigurationPath=$configPath;PackagePath=$fixture;RequestId=$operationId;ClientSid='fixture'}
    $result=Complete-MemLabsControlPkiTestDomain @arguments
    Assert-Pki ($result.vms.Count -eq 2 -and $result.caKeyLength -eq 3072 -and -not $result.certificateIssuanceVerified) 'The real completion helper returns only its typed CA/template and exact VM proofs.'
    [IO.File]::Delete($mutationMarker)
    foreach($name in @('R3-DC1','R3-MEMBER1')) {
        $receiptPath=Join-Path $ownership ($name+'.json')
        $original=[IO.File]::ReadAllBytes($receiptPath)
        foreach($field in @('ConfigurationHash','OperationId','Path','Network','KeyLength','Role')) {
            $receipt=[Text.Encoding]::UTF8.GetString($original) | ConvertFrom-Json -AsHashtable
            $receipt[$field]=switch($field) {
                'ConfigurationHash' {'0'*64}
                'OperationId' {[guid]::NewGuid().ToString('D')}
                'Path' {Join-Path $fixture 'foreign'}
                'Network' {'10.220.206.0'}
                'KeyLength' {4096}
                'Role' {'Unrelated'}
            }
            Write-MemLabsControlJson -Path $receiptPath -Value $receipt
            Assert-PkiThrows {Complete-MemLabsControlPkiTestDomain @arguments} 'creation receipt'
            Assert-Pki (-not (Test-Path -LiteralPath $mutationMarker)) "$field drift in either private receipt must block guest mutation."
            [IO.File]::WriteAllBytes($receiptPath,$original)
        }
    }
    foreach($transport in @(
        @{CommandResult='true';ScriptBlockFailed=$false},
        @{CommandResult=$true;ScriptBlockFailed='false'},
        @{CommandResult=$false;ScriptBlockFailed=$false},
        @{CommandResult=$true;ScriptBlockFailed=$true}
    )) {
        $proof=New-PkiProof
        $proof | Add-Member -NotePropertyName fixtureTransport -NotePropertyValue $transport
        $proof | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $proofPath
        Assert-PkiThrows {Complete-MemLabsControlPkiTestDomain @arguments} 'transport'
        Assert-Pki (-not (Test-Path -LiteralPath $mutationMarker)) 'Malformed or failed CA transport must not reach template mutation.'
    }
    New-PkiProof | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $proofPath
    foreach($targetIndex in @(2,3)) {
        foreach($kind in @('id','path','network','phase')) {
            $vm=$state.VMs[$targetIndex]
            $before=@{Id=$vm.Id;Path=$vm.Path;Switch=$vm.Switch;Notes=$vm.Notes}
            switch($kind) {
                'id' {$vm.Id=[guid]::NewGuid()}
                'path' {$vm.Path=Join-Path $fixture 'substituted'}
                'network' {$vm.Switch='10.220.204.0'}
                'phase' {$note=$vm.Notes|ConvertFrom-Json;$note.lastPhaseComplete=3;$vm.Notes=$note|ConvertTo-Json -Compress}
            }
            Assert-PkiThrows {Complete-MemLabsControlPkiTestDomain @arguments} '.'
            Assert-Pki (-not (Test-Path -LiteralPath $mutationMarker)) "$kind substitution for either new VM must block all guest mutations."
            foreach($key in $before.Keys) {$vm.$key=$before[$key]}
        }
    }
    $oldPath=$state.VMs[0].Path
    $state.VMs[0].Path=Join-Path $fixture 'old-moved'
    Assert-PkiThrows {Complete-MemLabsControlPkiTestDomain @arguments} 'changed before PKI verification'
    Assert-Pki (-not (Test-Path -LiteralPath $mutationMarker)) 'Old storage drift must block guest writes before completion, not just fail afterward.'
    $state.VMs[0].Path=$oldPath
    & {
        $tokens=$null;$errors=$null
        $runner=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Invoke-ControlDeployment.ps1'),[ref]$tokens,[ref]$errors)
        if($errors.Count){throw 'The shipped PKI runner did not parse.'}
        $memory=@($runner.FindAll({param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Clauses[0].Item1.Extent.Text -eq '$pkiTest' -and
                $node.Extent.Text.Contains('Invoke-MemLabsControlLabValidation') -and $node.Extent.Text.Contains('Set-MemLabsControlPkiTestNetwork')
        },$true))
        Assert-Pki ($memory.Count -eq 1) 'The full shipped PKI resource admission boundary must be measured.'
        $probe=@{Memory=7.99;Claims=0}
        function Write-ControlDeploymentProgress {param($Stage,$VmName)}
        function Write-MemLabsControlJson {param($Path,$Value)}
        function Invoke-MemLabsControlLabValidation {
            param($VmBuildRoot,$ConfigurationPath,[AllowEmptyCollection()]$RetiringVmIds)
            if($RetiringVmIds.Count){throw 'Additive validation cannot retire existing VMs.'}
            [pscustomobject]@{ProjectedAvailableMemoryGB=$probe.Memory}
        }
        function Set-MemLabsControlPkiTestNetwork {param($Plan,$PackagePath,$RequestId) $probe.Claims++}
        $pkiTest=$true;$configuration=$configPath;$RequestId=$operationId
        $admission=[scriptblock]::Create($memory[0].Extent.Text)
        Assert-PkiThrows {& $admission} 'requires 8 GiB'
        Assert-Pki ($probe.Claims -eq 0) 'Memory rejection must precede every network claim.'
        $probe.Memory=8
        & $admission
        Assert-Pki ($probe.Claims -eq 1) 'The healthy resource control must reach the exact network admission boundary.'
        $argumentBlocks=@($runner.FindAll({param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Clauses[0].Item1.Extent.Text -eq '$pkiTest' -and $node.Clauses[0].Item2.Extent.Text.Contains("'-OwnershipReceiptDirectory'")
        },$true))
        Assert-Pki ($argumentBlocks.Count -eq 1) 'The native PKI launch arguments must have one measured source boundary.'
        function New-MemLabsControlPrivateDirectory {param($Path) $null=[IO.Directory]::CreateDirectory($Path)}
        $info=[Diagnostics.ProcessStartInfo]::new()
        & ([scriptblock]::Create($argumentBlocks[0].Extent.Text))
        Assert-Pki ($info.ArgumentList.Contains('-RequireNewVMs') -and $info.ArgumentList.Contains('PkiRsaTest') -and
            $info.ArgumentList.Contains('-OwnershipReceiptDirectory') -and $info.ArgumentList.Contains($operationId.ToString('D'))) `
            'The shipped runner must forward new-only mode, fixed profile, private receipts and original operation identity.'
        $replay=$runner.Find({param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and $node.Extent.Text.Contains('deployment operation directory already exists')
        },$true)
        Assert-Pki ($null -ne $replay) 'The private request-directory replay guard must exist.'
        Assert-PkiThrows {& ([scriptblock]::Create($replay.Extent.Text))} 'no accepted request was replayed'
        $receiptLoops=@($monitorAst.FindAll({param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Clauses[0].Item1.Extent.Text -eq '$OwnershipReceiptDirectory' -and
                $node.Extent.Text.Contains('Write-MemLabsCreatedDeploymentReceipt')
        },$true))
        Assert-Pki ($receiptLoops.Count -eq 1) 'The actual monitor receipt-directory boundary must be measured.'
        $config=Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
        $OwnershipReceiptDirectory=$ownership;$prefix=$plan.Configuration.vmOptions.prefix
        $configurationPath=$configPath;$domainName=$plan.Domain;$McpOperationId=$operationId;$startedUtc=(Get-Date).AddMinutes(-1)
        $receiptCalls=[Collections.Generic.List[string]]::new()
        function Write-MemLabsCreatedDeploymentReceipt {
            param($Path,$ConfigurationPath,$Name,$DomainName,$OperationId,$StartedUtc,[switch]$PkiTest)
            if (-not $state.Lease -or -not $PkiTest -or $OperationId -ne $operationId) {throw 'PKI receipts escaped coordination or their original operation.'}
            $receiptCalls.Add($Name)
        }
        $loop=[scriptblock]::Create($receiptLoops[0].Extent.Text)
        try {$state.Lease=$true;& $loop} finally {$state.Lease=$false}
        Assert-Pki ($receiptCalls.Count -eq 2 -and $receiptCalls.Contains('R3-DC1') -and $receiptCalls.Contains('R3-MEMBER1')) `
            'The shipped lease-held monitor finally block must certify both the DC and member, not only domain members.'
        Assert-PkiThrows {& $loop} 'escaped coordination'
    }
    $state.BeforePost={ $state.VMs[3].Id=[guid]::NewGuid() }
    Assert-PkiThrows {Complete-MemLabsControlPkiTestDomain @arguments} '.'
    Assert-Pki (Test-Path -LiteralPath $mutationMarker) 'A post-operation substitution control must actually reach the guest boundary before failing its final identity proof.'
    Write-Output "PASS -- $script:Assertions non-destructive PKI domain assertions; no live Hyper-V or worker operations."
}
finally {[IO.Directory]::Delete($fixture,$true)}
