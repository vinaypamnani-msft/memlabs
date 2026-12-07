#requires -Version 7.4
[CmdletBinding()]
param([string]$RootPath = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $RootPath 'control\Common.Control.ps1')
. (Join-Path $RootPath 'control\Common.ControlDeployment.ps1')
$script:assertions=0
function Assert-Lab {
    param([bool]$Condition,[string]$Message)
    $script:assertions++
    if(-not $Condition){throw "FAIL: $Message"}
    Write-Output "PASS: $Message"
}
function Assert-LabThrows {
    param([scriptblock]$Operation,[string]$Pattern,[string]$Message)
    $failure=$null
    try{& $Operation|Out-Null}catch{$failure=$_}
    Assert-Lab ($null -ne $failure -and $failure.Exception.Message -match $Pattern) $Message
}
function Import-LabFunction {
    param([string]$Path,[string]$Name)
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'A required production function cannot be parsed.'}
    $nodes=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name},$true))
    if($nodes.Count -ne 1){throw "Required production helper is missing or ambiguous: $Name"}
    [scriptblock]::Create($nodes[0].Extent.Text)
}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('memlabs-control-lab-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixture)
$repo=Join-Path $fixture 'repo'
$runtime=Join-Path $fixture 'runtime'
$package=Join-Path $fixture 'package'
$owner='S-1-5-21-1-2-3-1001'
$dcId=[guid]::NewGuid();$primaryId=[guid]::NewGuid();$memberId=[guid]::NewGuid();$dhcpId=[guid]::NewGuid();$qualifiedId=[guid]::NewGuid()
$targets=@($dcId,$primaryId,$memberId,$qualifiedId)
$switchId=[guid]::NewGuid()
$scenario=@{}
$clock=[Diagnostics.Stopwatch]::StartNew()

function Assert-MemLabsControlNoReparsePoint {
    param([string]$Path)
    if($scenario.ContainsKey('Reparse') -and $scenario.Reparse -and $Path -like '*OLD-DC1*'){throw 'Fixture reparse point rejected.'}
}
function Assert-MemLabsControlProtectedPath {
    param([string]$Path,[string]$Boundary)
    if(-not $Path.StartsWith($Boundary.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $Path)){throw 'Fixture private boundary refused the path.'}
}
function New-MemLabsControlPrivateDirectory {
    param([string]$Path)
    if(-not $Path.StartsWith($fixture+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Fixture escaped temporary storage.'}
    $null=[IO.Directory]::CreateDirectory($Path)
}
function Get-MemLabsControlPaths {
    param([string]$ClientSid)
    if($ClientSid -ne $owner){throw 'Different authenticated owner.'}
    [pscustomobject]@{RuntimeRoot=$runtime;PowerShell=(Get-Process -Id $PID -ErrorAction Stop).Path}
}
function Get-ChildItem {
    [CmdletBinding()]
    param([string]$LiteralPath,[switch]$Recurse,[switch]$Force,[switch]$File,[string]$Filter)
    if($LiteralPath.StartsWith('C:\MemLabs-VMs\',[StringComparison]::OrdinalIgnoreCase) -or $LiteralPath -like '*\BaseImageQualification-*\Compare-*\Control\*'){return @()}
    Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters
}
function Get-VM {
    [CmdletBinding()]
    param([guid]$Id)
    $scenario.VmReads++
    $scenario.Dhcp.Uptime=[timespan]::FromSeconds(10000+$clock.Elapsed.TotalSeconds)
    $all=@($scenario.Vms|Where-Object {$_.Id.ToString('D') -notin $scenario.Removed})
    if($PSBoundParameters.ContainsKey('Id')){
        $found=@($all|Where-Object Id -EQ $Id)
        if($found.Count -ne 1){throw 'Fixture VM identity is missing.'}
        return $found[0]
    }
    return $all
}
function Get-VMSwitch {
    [CmdletBinding()]
    param([string]$Name,[guid]$Id)
    $items=@($scenario.Switch)
    if($scenario.DuplicateSwitch){$items+= $scenario.Switch}
    return $items
}
function Get-VMNetworkAdapter {
    [CmdletBinding()]
    param($VM)
    $network=if($VM.Id -eq $dhcpId -and $scenario.MissingDhcpNic){'other'}else{'10.220.206.0'}
    [pscustomobject]@{SwitchName=$network;MacAddress=('0015'+$VM.Id.ToString('N').Substring(0,8))}
}
function Get-VMSnapshot {
    [CmdletBinding()]
    param($VM)
    if($VM.Id -eq $dhcpId -and ($scenario.SharedSnapshot -or $scenario.PreservedSnapshotLocation)){
        [pscustomobject]@{Id=[guid]'11111111-1111-4111-8111-111111111111';Owner=$dhcpId;ConfigurationLocation=$scenario.PreservedSnapshotLocation}
    }
    if($VM.Id -eq $dcId -and $scenario.TargetSnapshot){
        [pscustomobject]@{Id=[guid]'22222222-2222-4222-8222-222222222222';Owner=$dcId;ConfigurationLocation=$VM.Path}
    }
}
function Get-VMHardDiskDrive {
    [CmdletBinding()]
    param($VM,$VMSnapshot)
    $vmOwner=if($null -ne $VMSnapshot){@($scenario.Vms|Where-Object Id -EQ $VMSnapshot.Owner)[0]}else{$VM}
    $path=if($vmOwner.Id -eq $qualifiedId -or $vmOwner.Id -eq $scenario.SecondQualificationId){$scenario.QualificationDisk}else{Join-Path $vmOwner.Path 'os.vhdx'}
    if($vmOwner.Id -eq $dhcpId -and $scenario.SharedDisk){$path=Join-Path $scenario.Dc.Path 'os.vhdx'}
    if($vmOwner.Id -eq $dhcpId -and $scenario.SharedQualification){$path=$scenario.QualificationDisk}
    if($null -ne $VMSnapshot -and $scenario.SharedSnapshot){$path=Join-Path $scenario.Dc.Path 'os.vhdx'}
    if($vmOwner.Id -eq $dcId -and $scenario.ChainGraph){$path=Join-Path $scenario.Dc.Path 'leaf.vhdx'}
    if($vmOwner.Id -eq $memberId -and $scenario.CrossTargetParent){$path=Join-Path $scenario.Member.Path 'child.vhdx'}
    [pscustomobject]@{Path=$path;Owner=$vmOwner.Id;ControllerType='SCSI';ControllerNumber=0;ControllerLocation=$scenario.DiskSlot}
}
function Get-VMDvdDrive {
    [CmdletBinding()]
    param($VM,$VMSnapshot)
    $id=if($null -ne $VMSnapshot){$VMSnapshot.Owner}else{$VM.Id}
    if($id -eq $dhcpId -and $scenario.SharedDvd){[pscustomobject]@{Path=(Join-Path $scenario.Dc.Path 'shared.iso');ControllerType='SCSI';ControllerNumber=0;ControllerLocation=1}}
    if($id -eq $dcId -and $scenario.TargetMedia -eq 'DVD' -and ($null -ne $VMSnapshot) -eq $scenario.MediaInSnapshot){
        [pscustomobject]@{Path="D:\media\$($scenario.MediaRevision).iso";ControllerType='SCSI';ControllerNumber=0;ControllerLocation=$scenario.MediaSlot}
    }
}
function Get-VMFloppyDiskDrive {
    [CmdletBinding()]param($VM,$VMSnapshot)
    $id=if($null -ne $VMSnapshot){$VMSnapshot.Owner}else{$VM.Id}
    if($id -eq $dcId -and $scenario.TargetMedia -eq 'Floppy' -and ($null -ne $VMSnapshot) -eq $scenario.MediaInSnapshot){
        [pscustomobject]@{Path="D:\media\$($scenario.MediaRevision).vfd"}
    }
}
function Get-VHD {
    [CmdletBinding()]
    param([string]$Path)
    if($scenario.VhdFailure){throw 'Fixture VHD inspection failed.'}
    $parent=if($scenario.ExternalParent -and $Path -like '*OLD-DC1*'){'C:\external\base.vhdx'}else{''}
    if($scenario.Cycle -and $Path -like '*OLD-DC1*'){$parent=$Path}
    if($scenario.ChainGraph -and $Path -like '*OLD-DC1*'){
        $leaf=[IO.Path]::GetFileName($Path)
        $next=if($scenario.ChainGraph -eq 'A'){@{ 'leaf.vhdx'='a.vhdx';'a.vhdx'='b.vhdx';'b.vhdx'='' }}else{@{ 'leaf.vhdx'='b.vhdx';'b.vhdx'='a.vhdx';'a.vhdx'='' }}
        $parent=if($next.ContainsKey($leaf) -and $next[$leaf]){Join-Path $scenario.Dc.Path $next[$leaf]}else{''}
    }
    if($scenario.CrossTargetParent -and $Path -like '*OLD-CLIENT\child.vhdx'){$parent=Join-Path $scenario.Dc.Path 'os.vhdx'}
    [pscustomobject]@{Path=$Path;ParentPath=$parent}
}
function Reset-Lab {
    $scenario.Clear()
    foreach($entry in @{
        VmReads=0;Removed=@();Reparse=$false;DuplicateSwitch=$false;MissingDhcpNic=$false;SharedDisk=$false
        SharedQualification=$false;SharedSnapshot=$false;SharedDvd=$false;VhdFailure=$false;ExternalParent=$false;Cycle=$false
        PreservedSnapshotLocation='';TargetSnapshot=$false;TargetMedia='';MediaInSnapshot=$false;MediaRevision='original';MediaSlot=1
        DiskSlot=0;ChainGraph='';CrossTargetParent=$false
        SecondQualificationId=[guid]::Empty
    }.GetEnumerator()){$scenario[$entry.Key]=$entry.Value}
    $scenario.Switch=[pscustomobject]@{Id=$switchId;Name='10.220.206.0';SwitchType='Internal';Notes='old.test'}
    $scenario.Dc=[pscustomobject]@{
        Id=$dcId;Name='OLD-DC1';State='Running';Generation=2;Path='C:\MemLabs-VMs\old.test\OLD-DC1'
        CheckpointFileLocation='C:\MemLabs-VMs\old.test\OLD-DC1';SmartPagingFilePath='C:\MemLabs-VMs\old.test\OLD-DC1'
        Notes='{"role":"DC","domain":"old.test","network":"10.220.206.0","inProgress":false}'
    }
    $scenario.Primary=[pscustomobject]@{
        Id=$primaryId;Name='OLD-PS1';State='Running';Generation=2;Path='C:\MemLabs-VMs\old.test\OLD-PS1'
        CheckpointFileLocation='C:\MemLabs-VMs\old.test\OLD-PS1';SmartPagingFilePath='C:\MemLabs-VMs\old.test\OLD-PS1'
        Notes='{"role":"Primary","domain":"old.test","network":"10.220.206.0","inProgress":false}'
    }
    $scenario.Member=[pscustomobject]@{
        Id=$memberId;Name='OLD-CLIENT';State='Off';Generation=2;Path='C:\MemLabs-VMs\old.test\OLD-CLIENT'
        CheckpointFileLocation='C:\MemLabs-VMs\old.test\OLD-CLIENT';SmartPagingFilePath='C:\MemLabs-VMs\old.test\OLD-CLIENT'
        Notes='{"role":"DomainMember","domain":"old.test","network":"10.220.206.0","inProgress":false}'
    }
    $qualificationRoot=Join-Path $repo 'vmbuild\temp\BaseImageQualification-0123456789abcdef0123456789abcdef\Compare-0123456789abcdef0123456789abcdef\Control'
    $qualificationPath=Join-Path $qualificationRoot 'ML-OOBE-C-fixture'
    $scenario.Qualification=[pscustomobject]@{
        Id=$qualifiedId;Name='ML-OOBE-C-fixture';State='Off';Generation=2;Path=$qualificationPath
        CheckpointFileLocation=$qualificationPath;SmartPagingFilePath=$qualificationPath;Notes=''
    }
    $scenario.QualificationDisk=Join-Path $qualificationRoot 'Control.vhdx'
    $scenario.Dhcp=[pscustomobject]@{
        Id=$dhcpId;Name='MemLabs-DHCP-01';State='Running';Generation=2;Path=(Join-Path $fixture 'infrastructure')
        CheckpointFileLocation=(Join-Path $fixture 'infrastructure');SmartPagingFilePath=(Join-Path $fixture 'infrastructure')
        Notes='{"infrastructureType":"MemLabsDhcpAppliance","ownedScopeIds":["10.220.206.0","172.31.250.0"]}';Uptime=[timespan]::FromSeconds(10000)
    }
    $scenario.Vms=@($scenario.Dc,$scenario.Primary,$scenario.Member,$scenario.Qualification,$scenario.Dhcp)
}

try {
    & {
        $definition=Import-LabFunction -Path (Join-Path $RootPath 'Common.ps1') -Name 'Set-TitleBar'
        $hadAutomation=Microsoft.PowerShell.Management\Test-Path -LiteralPath Env:\MEMLABS_AUTOMATION
        $savedAutomation=[Environment]::GetEnvironmentVariable('MEMLABS_AUTOMATION','Process')
        try {
            foreach($automated in @($false,$true)){
                $shell=[PowerShell]::Create()
                try {
                    $null=$shell.AddScript({
                        param($TitleDefinition,$Automated)
                        $ErrorActionPreference='Stop'
                        $env:MEMLABS_AUTOMATION=$(if($Automated){'1'}else{''})
                        $global:Common=@{MemLabsVersion='headless-fixture';OfflineMode=$false}
                        Set-Variable -Name devBranch -Value $false -Scope Local
                        $global:ConfigFile=$null
                        . ([scriptblock]::Create($TitleDefinition))
                        try {Set-TitleBar 'Init Phase';[pscustomobject]@{Succeeded=$true;Message=''}}
                        catch {[pscustomobject]@{Succeeded=$false;Message=$_.Exception.Message}}
                    }).AddArgument($definition.ToString()).AddArgument($automated)
                    $records=@($shell.Invoke())
                    Assert-Lab ($records.Count -eq 1 -and $records[0].Succeeded -eq $automated -and
                        ($automated -or $records[0].Message -match 'interaction|host program|not support')) "A real default-host runspace reproduces the title failure but automation=$automated avoids RawUI access"
                }finally{$shell.Dispose()}
            }
        }finally{
            if($hadAutomation){Microsoft.PowerShell.Management\Set-Item -LiteralPath Env:\MEMLABS_AUTOMATION -Value $savedAutomation}
            elseif(Microsoft.PowerShell.Management\Test-Path -LiteralPath Env:\MEMLABS_AUTOMATION){
                Microsoft.PowerShell.Management\Remove-Item -LiteralPath Env:\MEMLABS_AUTOMATION
            }
        }
        $restoredAutomation=[Environment]::GetEnvironmentVariable('MEMLABS_AUTOMATION','Process')
        Assert-Lab ((Microsoft.PowerShell.Management\Test-Path -LiteralPath Env:\MEMLABS_AUTOMATION) -eq $hadAutomation -and
            (-not $hadAutomation -or $restoredAutomation -ceq $savedAutomation)) 'The headless runspace probe restores the original process environment presence and value'
    }
    Reset-Lab
    $inventory=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
    Assert-Lab ($inventory.Retire.Count -eq 4 -and $inventory.Preserve.Count -eq 1 -and $inventory.Preserve[0].Id -eq $dhcpId.ToString('D')) 'The fixed replacement inventory freezes every non-DHCP VM and its exact storage, including bounded qualification disks'
    $hash=Get-MemLabsControlLabInventoryHash -Inventory $inventory
    $roundtrip=$inventory|ConvertTo-Json -Depth 12|ConvertFrom-Json -AsHashtable
    $roundtrip.Preserve[0].UptimeSeconds+=60
    Assert-Lab ((Get-MemLabsControlLabInventoryHash -Inventory $roundtrip) -ceq $hash) 'The private plan fingerprint survives JSON transport and ordinary uptime progression'
    $roundtrip.Retire[0].DiskFiles+='C:\foreign.vhdx'
    Assert-Lab ((Get-MemLabsControlLabInventoryHash -Inventory $roundtrip) -cne $hash) 'An added disk dependency changes the approval fingerprint'
    foreach($case in @('omitted-member','includes-dhcp','changed-owner','foreign-domain','bad-directory','reparse','duplicate-switch',
            'foreign-switch','missing-dhcp-nic','missing-dhcp-scope','shared-disk','shared-qualified-disk','shared-checkpoint',
            'shared-dvd','external-parent','vhd-cycle','vhd-failure','cross-target-parent',
            'dhcp-config-equal','dhcp-config-nested','dhcp-checkpoint-equal','dhcp-checkpoint-nested','dhcp-paging-equal','dhcp-paging-nested','dhcp-snapshot-config')){
        Reset-Lab
        $ids=@($targets)
        switch($case){
            'omitted-member' {$ids=@($dcId,$primaryId,$qualifiedId)}
            'includes-dhcp' {$ids+= $dhcpId}
            'changed-owner' {$scenario.Dhcp.Notes='{}'}
            'foreign-domain' {$scenario.Member.Notes='{"role":"DomainMember","domain":"other.test","network":"10.220.206.0"}';$scenario.Member.Path='C:\MemLabs-VMs\other.test\OLD-CLIENT';$scenario.Member.CheckpointFileLocation=$scenario.Member.Path;$scenario.Member.SmartPagingFilePath=$scenario.Member.Path}
            'bad-directory' {$scenario.Dc.Path='C:\Windows\old.test\OLD-DC1'}
            'reparse' {$scenario.Reparse=$true}
            'duplicate-switch' {$scenario.DuplicateSwitch=$true}
            'foreign-switch' {$scenario.Switch.Notes='foreign.test'}
            'missing-dhcp-nic' {$scenario.MissingDhcpNic=$true}
            'missing-dhcp-scope' {$scenario.Dhcp.Notes='{"infrastructureType":"MemLabsDhcpAppliance","ownedScopeIds":["172.31.250.0"]}'}
            'shared-disk' {$scenario.SharedDisk=$true}
            'shared-qualified-disk' {$scenario.SharedQualification=$true}
            'shared-checkpoint' {$scenario.SharedSnapshot=$true}
            'shared-dvd' {$scenario.SharedDvd=$true}
            'external-parent' {$scenario.ExternalParent=$true}
            'vhd-cycle' {$scenario.Cycle=$true}
            'vhd-failure' {$scenario.VhdFailure=$true}
            'cross-target-parent' {$scenario.CrossTargetParent=$true}
            'dhcp-config-equal' {$scenario.Dhcp.Path=$scenario.Dc.Path}
            'dhcp-config-nested' {$scenario.Dhcp.Path=Join-Path $scenario.Dc.Path 'preserved'}
            'dhcp-checkpoint-equal' {$scenario.Dhcp.CheckpointFileLocation=$scenario.Dc.Path}
            'dhcp-checkpoint-nested' {$scenario.Dhcp.CheckpointFileLocation=Join-Path $scenario.Dc.Path 'checkpoints'}
            'dhcp-paging-equal' {$scenario.Dhcp.SmartPagingFilePath=$scenario.Dc.Path}
            'dhcp-paging-nested' {$scenario.Dhcp.SmartPagingFilePath=Join-Path $scenario.Dc.Path 'paging'}
            'dhcp-snapshot-config' {$scenario.PreservedSnapshotLocation=Join-Path $scenario.Dc.Path 'snapshot-config'}
        }
        Assert-LabThrows {Get-MemLabsControlLabInventory -RetireVmIds $ids -RepositoryRoot $repo} '.' "Replacement preflight rejects $case before any mutation"
    }
    foreach($twinId in @([guid]'00000000-0000-4000-8000-000000000001',[guid]'ffffffff-ffff-4fff-8fff-ffffffffffff')){
        Reset-Lab
        $scenario.SecondQualificationId=$twinId
        $path=Join-Path ([IO.Path]::GetDirectoryName($scenario.Qualification.Path)) 'ML-OOBE-C-fixture-2'
        $scenario.Vms += [pscustomobject]@{
            Id=$twinId;Name='ML-OOBE-C-fixture-2';State='Off';Generation=2;Path=$path
            CheckpointFileLocation=$path;SmartPagingFilePath=$path;Notes=''
        }
        Assert-LabThrows {Get-MemLabsControlLabInventory -RetireVmIds @($targets+$twinId) -RepositoryRoot $repo} 'share an external qualification disk' 'Shared qualification disk cleanup is rejected independent of GUID order'
    }
    foreach($kind in @('DVD','Floppy')){
            foreach($snapshot in @($false,$true)){
                Reset-Lab
                $scenario.TargetMedia=$kind;$scenario.MediaInSnapshot=$snapshot;$scenario.TargetSnapshot=$snapshot
                if($kind -eq 'Floppy'){$scenario.Dc.Generation=1}
                $first=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
                $scenario.MediaRevision='different'
                $second=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
                Assert-Lab ((Get-MemLabsControlLabInventoryHash -Inventory $first) -cne (Get-MemLabsControlLabInventoryHash -Inventory $second)) "$kind attachment identity is bound for checkpoint=$snapshot without deleting external media"
            }
        }
        Reset-Lab
        $scenario.ChainGraph='A'
        $first=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
        $scenario.ChainGraph='B'
        $second=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
        Assert-Lab (($first.Retire|Where-Object Id -EQ $dcId.ToString('D')).DiskFiles.Count -eq 3 -and
            (($first.Retire|Where-Object Id -EQ $dcId.ToString('D')).DiskFiles -join '|') -ceq (($second.Retire|Where-Object Id -EQ $dcId.ToString('D')).DiskFiles -join '|') -and
            (Get-MemLabsControlLabInventoryHash -Inventory $first) -cne (Get-MemLabsControlLabInventoryHash -Inventory $second)) 'Rewiring an unchanged VHD filename set changes the approved parent-edge graph'
        Reset-Lab
        $first=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
        $scenario.DiskSlot=2
        $second=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
        Assert-Lab ((Get-MemLabsControlLabInventoryHash -Inventory $first) -cne (Get-MemLabsControlLabInventoryHash -Inventory $second)) 'Disk controller location is part of the approval identity'
    Reset-Lab
    $inventory=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
    $config=Get-MemLabsControlStandaloneConfiguration -Domain 'cm2609.lab' -Prefix 'CM-' -SiteCode 'P01' -Inventory $inventory
    Assert-Lab ($config.virtualMachines.Count -eq 3 -and $config.cmOptions.version -ceq '2609' -and $config.cmOptions.UsePKI -and
        $config.pkiOptions.IssuingCAVM -ceq 'DC1' -and -not $config.pkiOptions.UseOfflineRoot -and
        $config.virtualMachines[1].sqlVersion -ceq 'SQL Server 2022' -and $config.virtualMachines[1].installMP -and $config.virtualMachines[1].installDP -and
        $config.virtualMachines[2].operatingSystem -ceq 'Windows 11 25H2') 'The replacement emits exactly the approved standalone 2609/SQL2022/single-enterprise-CA/Win11 profile'
    foreach($case in @(@{Domain='old.test';Prefix='CM-';SiteCode='P01'},@{Domain='..\escape';Prefix='CM-';SiteCode='P01'},
            @{Domain='cm2609.lab';Prefix='CM-';SiteCode='CON'},@{Domain='cm2609.lab';Prefix='TOOLONGGG-';SiteCode='P01'})){
        Assert-LabThrows {Get-MemLabsControlStandaloneConfiguration @case -Inventory $inventory} 'requires' 'Existing-domain reuse, traversal, reserved site codes and invalid prefixes cannot alter the fixed profile'
    }

    $planId=[guid]::NewGuid()
    $job=Join-Path $runtime ("Deployments\$planId")
    $null=[IO.Directory]::CreateDirectory((Join-Path $job 'vmbuild\config'))
    $configurationPath=Join-Path $job 'vmbuild\config\control-lab.json'
    Write-MemLabsControlJson -Path $configurationPath -Value $config
    $plan=@{
        SchemaVersion=1;Profile='StandalonePki2609';PlanId=$planId.ToString('D');PackageHash=('a'*64)
        ExpiresUtc=[datetimeoffset]::UtcNow.AddHours(1).ToString('o');ConfigurationHash=(Get-FileHash -LiteralPath $configurationPath -Algorithm SHA256).Hash
        ExpectedCmBuild=9152;ExpectedCmSetupVersion='5.0.9152.1000'
    }
    $planPath=Join-Path $job 'lab-plan.json'
    Write-MemLabsControlJson -Path $planPath -Value $plan
    $read=Read-MemLabsControlLabPlan -ClientSid $owner -PlanId $planId -PackageHash ('a'*64)
    Assert-Lab ($read.PlanId -eq $planId.ToString('D')) 'A protected unconsumed plan with a typed JSON expiry binds the approved package and configuration'
    Assert-LabThrows {Read-MemLabsControlLabPlan -ClientSid 'S-1-5-18' -PlanId $planId -PackageHash ('a'*64)} 'Different authenticated owner' 'Prepared plans cannot cross account boundaries'
    foreach($shape in @('array-with-null','singleton-array','numeric-string','null','fractional','nonpositive','oversized-integer','boolean','version-array','version-null','version-empty','wrong-profile-family')){
        $candidatePlan=$plan.Clone()
        switch($shape){
            'array-with-null' {$candidatePlan.ExpectedCmBuild=@(9152,$null)}
            'singleton-array' {$candidatePlan.ExpectedCmBuild=@(9152)}
            'numeric-string' {$candidatePlan.ExpectedCmBuild='9152'}
            'null' {$candidatePlan.ExpectedCmBuild=$null}
            'fractional' {$candidatePlan.ExpectedCmBuild=9152.5}
            'nonpositive' {$candidatePlan.ExpectedCmBuild=0}
            'oversized-integer' {$candidatePlan.ExpectedCmBuild=1L+[int]::MaxValue}
            'boolean' {$candidatePlan.ExpectedCmBuild=$true}
            'version-array' {$candidatePlan.ExpectedCmSetupVersion=@('5.0.9152.1000',$null)}
            'version-null' {$candidatePlan.ExpectedCmSetupVersion=$null}
            'version-empty' {$candidatePlan.ExpectedCmSetupVersion=''}
            'wrong-profile-family' {$candidatePlan.Profile='DpStaging2509Http'}
        }
        Write-MemLabsControlJson -Path $planPath -Value $candidatePlan
        Assert-LabThrows {Read-MemLabsControlLabPlan -ClientSid $owner -PlanId $planId -PackageHash ('a'*64)} 'measurement requires|approved profile' "$shape private media evidence cannot authorize teardown"
    }
    Write-MemLabsControlJson -Path $planPath -Value $plan
    foreach($case in @('expired','package','configuration','consumed')){
        Write-MemLabsControlJson -Path $configurationPath -Value $config
        $plan.ExpiresUtc=[datetimeoffset]::UtcNow.AddHours(1).ToString('o')
        Write-MemLabsControlJson -Path $planPath -Value $plan
        $packageHash='a'*64
        switch($case){
            'expired' {$plan.ExpiresUtc=[datetimeoffset]::UtcNow.AddMinutes(-1).ToString('o');Write-MemLabsControlJson -Path $planPath -Value $plan}
            'package' {$packageHash='b'*64}
            'configuration' {[IO.File]::AppendAllText($configurationPath,' ')}
            'consumed' {Write-MemLabsControlJson -Path (Join-Path $job 'replacement-started.json') -Value @{operationId=[guid]::NewGuid().ToString('D')}}
        }
        Assert-LabThrows {Read-MemLabsControlLabPlan -ClientSid $owner -PlanId $planId -PackageHash $packageHash} 'expired|consumed|changed' "A $case plan cannot authorize teardown or replay"
    }

    & {
        . (Import-LabFunction -Path (Join-Path $RootPath 'New-Lab.ps1') -Name 'Assert-NewLabAutomationNetwork')
        $probe=@{FastPath=0;Scope=$true;Domain='cm2609.lab'}
        function Get-MemLabsRequestedDeploymentVMs {param($DeployConfig) $DeployConfig.virtualMachines}
        function Test-MemLabsUsesDhcpAppliance {$true}
        function Test-MemLabsDhcpApplianceScopeReady {param($ScopeId) $probe.Scope}
        function Test-NetworkFastPath {param($NetworkName,$NetworkSubnet,$Cache,$DomainName,$DNSServer,[switch]$SkipDhcpScopeValidation)
            $probe.FastPath++;if($DomainName -cne $probe.Domain -or -not $SkipDhcpScopeValidation){throw 'Wrong scoped network verification.'};$true}
        function Write-Log {param($Message,[switch]$LogOnly)}
        $candidate=$config|ConvertTo-Json -Depth 10|ConvertFrom-Json
        $candidate|Add-Member -NotePropertyName parameters -NotePropertyValue ([pscustomobject]@{})
        foreach($vm in $candidate.virtualMachines){$vm|Add-Member -NotePropertyName network -NotePropertyValue ''}
        $cache=@{Switches=@([pscustomobject]@{Name='10.220.206.0';Notes='cm2609.lab'})}
        Assert-NewLabAutomationNetwork -DeployConfig $candidate -Cache $cache -DNSServer '10.220.206.1' -DeploymentProfile StandalonePki2609
        Assert-Lab ($probe.FastPath -eq 1) 'The explicit standalone profile uses existing scoped networking and DHCP without reconciliation or rebuild'
        $cache.Switches[0].Notes=''
        Assert-LabThrows {Assert-NewLabAutomationNetwork -DeployConfig $candidate -Cache $cache -DNSServer '10.220.206.1' -DeploymentProfile StandalonePki2609} 'explicitly stamped' 'New-domain automation cannot silently adopt an unstamped switch'
        $cache.Switches[0].Notes='foreign.test'
        Assert-LabThrows {Assert-NewLabAutomationNetwork -DeployConfig $candidate -Cache $cache -DNSServer '10.220.206.1' -DeploymentProfile StandalonePki2609} 'another domain' 'New-domain automation refuses another domain network stamp'
        $cache.Switches[0].Notes='cm2609.lab';$candidate.cmOptions.UsePKI=$false
        Assert-LabThrows {Assert-NewLabAutomationNetwork -DeployConfig $candidate -Cache $cache -DNSServer '10.220.206.1' -DeploymentProfile StandalonePki2609} 'fixed three-VM' 'A caller cannot turn the new profile into an arbitrary non-PKI topology'
        $candidate.cmOptions.UsePKI=$true
        Assert-LabThrows {Assert-NewLabAutomationNetwork -DeployConfig $candidate -Cache $cache -DNSServer '10.220.206.1'} 'one new DomainMember' 'The legacy automation profile remains single-member only'
    }
    $preserved=[pscustomobject]@{Id=$dhcpId.ToString('D');Name='MemLabs-DHCP-01';State='Running';UptimeSeconds=$scenario.Dhcp.Uptime.TotalSeconds}
    Assert-Lab (Test-MemLabsControlPreservedLabVms -Baseline @($preserved) -ObservedUtc ([datetimeoffset]::UtcNow)) 'Independent DHCP identity/state/uptime preservation accepts continuity'
    $preserved.UptimeSeconds+=120
    Assert-Lab (-not(Test-MemLabsControlPreservedLabVms -Baseline @($preserved) -ObservedUtc ([datetimeoffset]::UtcNow))) 'A preserved appliance reboot cannot be hidden behind its unchanged VM ID and Running state'

    & {
        $tokens=$null;$errors=$null
        $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Common.ControlDeployment.ps1'),[ref]$tokens,[ref]$errors)
        if($errors.Count){throw 'The production workflow cannot be parsed.'}
        $blocks=@{}
        foreach($variable in @('$labRetirement','$labRetiredPostcondition')){
            $assignments=@($ast.FindAll({param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq $variable
            },$true))
            if($assignments.Count -ne 1){throw 'Expected one shipped retirement/postcondition callback.'}
            $expressions=@($assignments[0].FindAll({param($node)$node -is [Management.Automation.Language.ScriptBlockExpressionAst]},$true))
            $blocks[$variable]=[scriptblock]::Create($expressions[0].ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}'))
        }
        $failureCatches=@($ast.FindAll({param($node)
            $node -is [Management.Automation.Language.CatchClauseAst] -and $node.Extent.Text.Contains('Guarded lab workflow failed during')
        },$true))
        if($failureCatches.Count -ne 1){throw 'Expected one outer lab-workflow failure reporter.'}
        $blocks['FailureReport']=[scriptblock]::Create($failureCatches[0].Body.Extent.Text.TrimStart('{').TrimEnd('}'))
        $originalInventory=${function:Get-MemLabsControlLabInventory}
        $probe=@{InLease=$false;Calls=0;Stops=0;Detaches=0;Removes=0;Files=0;StoppedJobs=0;Case='';Alive=@{};PreparedChecks=0;SecretChecks=0;SwitchCalls=0;PostconditionActive=$false}
        $originalVm=${function:Get-VM}
        function Get-VM {
            [CmdletBinding()]param([guid]$Id)
            if($probe.PostconditionActive -and $probe.Case -eq 'postcondition-query-failure'){throw 'Fixture teardown postcondition inventory query failure.'}
            $value=@(& $originalVm @PSBoundParameters)
            if($probe.PostconditionActive -and $probe.Case -eq 'postcondition-false'){
                $value+=[pscustomobject]@{Id=[guid]::NewGuid();Name='Unplanned VM';State='Off'}
            }
            return $value
        }
        $originalSwitch=${function:Get-VMSwitch}
        function Get-VMSwitch {
            [CmdletBinding()]param([string]$Name,[guid]$Id)
            if($probe.Case -eq 'switch-lookup-failure' -and $probe.Removes -eq 4){throw 'Fixture reused-switch lookup failure.'}
            & $originalSwitch @PSBoundParameters
        }
        function Assert-MemLabsControlPreparedLabFiles {
            param($PackagePath,$JobRoot)
            if(-not $probe.InLease){throw 'Boundary media/source validation escaped the lease.'}
            $probe.PreparedChecks++
            if($probe.Case -eq 'input-drift'){throw 'Fixture prepared source/media drift at lease entry.'}
        }
        function Test-MemLabsControlRedactionInventory {
            param($RuntimeRoot,$JobRoot)
            if(-not $probe.InLease){throw 'Boundary secret validation escaped the lease.'}
            $probe.SecretChecks++
            return $probe.Case -ne 'secret-drift'
        }
        function Invoke-MemLabsControlLabValidation {
            param($VmBuildRoot,$ConfigurationPath,$RetiringVmIds)
            if(-not $probe.InLease -or $RetiringVmIds.Count -ne 4){throw 'Fresh boundary resource validation escaped the exact retirement lease.'}
            if($probe.Case -eq 'resource-pressure'){throw 'Fixture projected-memory pressure at lease entry.'}
            [pscustomobject]@{Valid=$true}
        }
        function Get-MemLabsControlLabInventory {
            param($RetireVmIds,$RepositoryRoot)
            $value=& $originalInventory -RetireVmIds $RetireVmIds -RepositoryRoot $RepositoryRoot
            $probe.Calls++
            if($probe.Calls -eq 2 -and $probe.Case -eq 'resumed-before-detach'){$scenario.Primary.State='Running'}
            if($probe.Calls -eq 2 -and $probe.Case -eq 'dependency-inspection-failure'){throw 'Fixture member dependency inspection failure.'}
            return $value
        }
        function Read-MemLabsControlLabPlan {
            param($ClientSid,$PlanId,$PackageHash)
            if(Test-Path -LiteralPath (Join-Path $labPreparedRoot 'replacement-started.json')){throw 'Consumed plan.'}
            $labPlan
        }
        function Stop-VM {
            [CmdletBinding(SupportsShouldProcess=$true)]
            param($VM,[switch]$AsJob)
            if(-not $probe.InLease -or $VM.Id -eq $dhcpId){throw 'Shutdown escaped the exact target lease.'}
            $probe.Stops++
            $probe.Job=[pscustomobject]@{State=$(if($probe.Case -eq 'timeout-disconnected-cleanup'){'Disconnected'}else{'Running'});Target=$VM;StopAttempted=$false}
            $probe.Job
        }
        function Wait-Job {
            [CmdletBinding()]param($Job,[int]$Timeout)
            if(-not $probe.InLease){throw 'Shutdown wait escaped coordination.'}
            if($Job.StopAttempted -and $Job.State -notin @('Completed','Failed','Stopped')){
                $probe.CleanupWaits++;$Job.State='Stopped';return $Job
            }
            if($probe.Case -eq 'shutdown-timeout' -or $probe.Case -like 'timeout-*-cleanup'){return}
            $Job.Target.State='Off';$Job.State='Completed'
            if($probe.Case -eq 'shared-parent-after-stop'){$scenario.SharedDisk=$true}
            return $Job
        }
        function Receive-Job {[CmdletBinding()]param($Job) }
        function Stop-Job {
            [CmdletBinding()]param($Job)
            if(-not $probe.InLease){throw 'Shutdown cancellation escaped coordination.'}
            $probe.StoppedJobs++
            $Job.StopAttempted=$true
            if($probe.Case -in @('timeout-stop-cleanup','timeout-both-cleanup','timeout-disconnected-cleanup')){throw 'Fixture Stop-Job cleanup failure.'}
            $Job.State='Stopped'
        }
        function Remove-Job {
            [CmdletBinding()]param($Job,[switch]$Force)
            if(-not $probe.InLease){throw 'Shutdown removal escaped coordination.'}
            if($probe.Case -in @('timeout-remove-cleanup','timeout-both-cleanup','timeout-disconnected-cleanup','remove-cleanup-after-success')){throw 'Fixture Remove-Job cleanup failure.'}
            if($Job.State -notin @('Completed','Failed','Stopped')){$Job.State='Stopped'}
        }
        function Remove-VMHardDiskDrive {
            [CmdletBinding()]param($VMHardDiskDrive)
            if(-not $probe.InLease -or $VMHardDiskDrive.Owner -eq $dhcpId){throw 'Detach escaped the exact target lease.'}
            if($probe.Case -eq 'detach-failure'){throw 'Fixture disk detach failure.'}
            $probe.Detaches++
        }
        function Remove-VM {
            [CmdletBinding()]param($VM,[switch]$Force)
            if(-not $probe.InLease -or $VM.Id -eq $dhcpId -or $VM.State -ne 'Off'){throw 'Unregistration escaped the exact Off targets/lease.'}
            if($probe.Case -eq 'unregister-failure' -and $probe.Removes -eq 1){throw 'Fixture unregistration failure.'}
            $probe.Removes++;$scenario.Removed+= $VM.Id.ToString('D')
        }
        function Remove-Item {
            [CmdletBinding()]param([string]$LiteralPath,[switch]$Recurse,[switch]$Force)
            if(-not $probe.InLease -or @($scenario.Vms|Where-Object {$_.Id -ne $dhcpId -and $_.Id.ToString('D') -notin $scenario.Removed}).Count){
                throw 'Private files were deleted before every target was absent under lease.'
            }
            if(-not $probe.Alive.ContainsKey($LiteralPath)){throw 'An unapproved file/directory was selected.'}
            if($probe.Case -eq 'directory-removal-failure' -and $Recurse){throw 'Fixture private-directory cleanup failure.'}
            if($probe.Case -eq 'external-disk-removal-failure' -and -not $Recurse){throw 'Fixture explicit qualification disk cleanup failure.'}
            $probe.Files++;$probe.Alive[$LiteralPath]=$false
        }
        function Test-Path {
            [CmdletBinding()]param([string]$LiteralPath,[string]$PathType)
            if($probe.Alive.ContainsKey($LiteralPath)){return $probe.Alive[$LiteralPath]}
            if($probe.Case -eq 'destination-collision' -and $LiteralPath -like '*\cm2609.lab\CM-DC1'){return $true}
            Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
        }
        function Set-VMSwitch {
            [CmdletBinding()]param($VMSwitch,[string]$Notes)
            if(-not $probe.InLease -or $VMSwitch.Id -ne $switchId){throw 'Network stamp escaped its exact approved switch/lease.'}
            $probe.SwitchCalls++
            if($probe.Case -eq 'switch-stamp-failure'){throw 'Fixture reused-switch stamp failure.'}
            $VMSwitch.Notes=$Notes
        }
        foreach($case in @('success','shutdown-timeout','shared-parent-after-stop','resumed-before-detach','unregister-failure',
                'destination-collision','input-drift','secret-drift','dvd-change','vhd-rewire','disk-slot-change','preserved-config-overlap',
                'detach-failure','directory-removal-failure','external-disk-removal-failure','switch-lookup-failure','switch-stamp-failure',
                'dependency-inspection-failure','timeout-stop-cleanup','timeout-remove-cleanup','timeout-both-cleanup','timeout-disconnected-cleanup','remove-cleanup-after-success',
                'postcondition-query-failure','postcondition-false','resource-pressure')){
            Reset-Lab
            $probe.Case='';$probe.Removes=0
            if($case -eq 'dvd-change'){$scenario.TargetMedia='DVD'}
            if($case -eq 'vhd-rewire'){$scenario.ChainGraph='A'}
            $labCurrent=Get-MemLabsControlLabInventory -RetireVmIds $targets -RepositoryRoot $repo
            $labPlan=@{Profile='StandalonePki2609';Inventory=$labCurrent;InventoryHash=(Get-MemLabsControlLabInventoryHash -Inventory $labCurrent);ObservedUtc=[datetimeoffset]::UtcNow;Configuration=$config}
            switch($case){
                'dvd-change' {$scenario.MediaRevision='different'}
                'vhd-rewire' {$scenario.ChainGraph='B'}
                'disk-slot-change' {$scenario.DiskSlot=2}
                'preserved-config-overlap' {$scenario.Dhcp.CheckpointFileLocation=$scenario.Dc.Path}
            }
            $labSettings=@{repositoryRoot=$repo};$ClientSid=$owner;$PlanId=[guid]::NewGuid();$PackageHash='a'*64;$RequestId=[guid]::NewGuid();$labDomain='cm2609.lab'
            $labPaths=[pscustomobject]@{RuntimeRoot=$runtime};$PackagePath=$package
            $labVmBuild=Join-Path $fixture 'prepared-vmbuild';$labConfigPath=Join-Path $labVmBuild 'config\control-lab.json'
            $labPreparedRoot=Join-Path $fixture "callback-$RequestId"
            $null=[IO.Directory]::CreateDirectory($labPreparedRoot)
            $labContext=@{Stage='Teardown';Retired=@();TeardownVerified=$false;TeardownStep='';FailureTarget='';FailureMessage='';SecondaryFailures=@()}
            foreach($key in @('Calls','Stops','Detaches','Removes','Files','StoppedJobs','PreparedChecks','SecretChecks','SwitchCalls','CleanupWaits')){$probe[$key]=0}
            $probe.Case=$case;$probe.Alive=@{}
            foreach($row in $labCurrent.Retire){$probe.Alive[$row.Directory]=$true;foreach($disk in $row.DiskFiles){$probe.Alive[$disk]=$true}}
            $failure=$null
            $lease=[IO.File]::Open((Join-Path $labPreparedRoot 'fixture.lock'),[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::Read)
            try{
                $probe.InLease=$true
                try{& $blocks['$labRetirement']}catch{$failure=$_}
                if($case -like 'postcondition-*'){
                    foreach($row in $labCurrent.Retire){foreach($disk in $row.DiskFiles){$probe.Alive[$disk]=$false}}
                    $probe.PostconditionActive=$true
                    try{
                        $post=@(& $blocks['$labRetiredPostcondition'])
                        if($post.Count -ne 1 -or $post[0] -ne $false){throw 'The negative postcondition fixture did not produce False.'}
                        throw 'Coordinator-only postcondition failure wrapper.'
                    }catch{$failure=$_}
                    finally{$probe.PostconditionActive=$false}
                }
                if($case -eq 'success'){
                    foreach($row in $labCurrent.Retire){foreach($disk in $row.DiskFiles){$probe.Alive[$disk]=$false}}
                    $post=@(& $blocks['$labRetiredPostcondition'])
                    Assert-Lab ($null -eq $failure -and $post.Count -eq 1 -and $post[0] -is [bool] -and $post[0] -and
                        $labContext.TeardownVerified -and $labContext.Retired.Count -eq 4 -and $probe.Removes -eq 4 -and
                        $scenario.Switch.Notes -ceq 'cm2609.lab') 'The actual retirement callbacks delete only the confirmed complete set, verify scalar absence, preserve DHCP and stamp only the reused switch'
                }else{
                    Assert-Lab ($null -ne $failure) "$case remains an explicit retirement failure"
                    if($case -like 'postcondition-*'){
                        Assert-Lab ($probe.Removes -eq 4 -and $labContext.TeardownStep -ceq 'TeardownPostcondition' -and
                            -not $labContext.FailureTarget -and -not $labContext.TeardownVerified) "$case preserves its original postcondition cause, measured failure and inventory-wide attribution"
                    }elseif($case -in @('directory-removal-failure','external-disk-removal-failure')){
                        Assert-Lab ($probe.Removes -eq 4 -and $probe.SwitchCalls -eq 0 -and
                            $labContext.TeardownStep -ceq 'PrivateStorageRemoval' -and
                            $labContext.FailureTarget -in $labPlan.Inventory.Retire.Id) "$case identifies the affected VM/storage step and never attempts a network stamp"
                    }elseif($case -in @('switch-lookup-failure','switch-stamp-failure')){
                        Assert-Lab ($probe.Removes -eq 4 -and $probe.Files -ge 5 -and
                            $labContext.TeardownStep -ceq 'NetworkStamp' -and -not $labContext.FailureTarget) "$case is attributed to the reused switch only after every storage cleanup"
                    }elseif($case -ne 'unregister-failure'){
                        Assert-Lab ($probe.Detaches -eq 0 -and $probe.Removes -eq 0 -and $probe.Files -eq 0) "$case cannot reach the first destructive detach or file deletion"
                    }else{Assert-Lab ($probe.Removes -eq 1 -and $probe.Files -eq 0 -and $labContext.Retired.Count -eq 1) 'Partial unregistration retains exact progress and cannot proceed to any directory cleanup'}
                    Assert-Lab (-not [string]::IsNullOrWhiteSpace($labContext.FailureMessage) -and $labContext.TeardownStep) "$case retains its original private cause and bounded failure step before coordinator wrapping"
                    if($case -like 'timeout-*-cleanup'){
                        Assert-Lab ($labContext.FailureMessage -match 'shutdown timed out' -and $labContext.SecondaryFailures.Count -gt 0) "$case cannot replace the primary shutdown timeout with secondary cleanup errors"
                        Assert-Lab ($probe.Job.State -in @('Completed','Failed','Stopped') -and $probe.InLease) "$case is terminal while the caller still owns coordination"
                        if($case -in @('timeout-both-cleanup','timeout-disconnected-cleanup')){
                            Assert-Lab ($probe.CleanupWaits -eq 1) "$case waits under the lease when cancellation and removal both fail"
                        }
                    }
                    if($case -in @('shared-parent-after-stop','dependency-inspection-failure')){
                        Assert-Lab ($labContext.TeardownStep -ceq 'DependencyRevalidation' -and -not $labContext.FailureTarget) "$case clears the stale per-VM shutdown target before inventory-wide dependency checks"
                    }
                    $labRoot=Join-Path $fixture ('reported-'+$RequestId.ToString('N'))
                    $null=[IO.Directory]::CreateDirectory($labRoot)
                    try{throw [InvalidOperationException]::new('Live operation failed: correlation-only wrapper, no inner exception')}
                    catch{$reported=@(& $blocks['FailureReport'])}
                    $privateLine=Get-Content -LiteralPath (Join-Path $labRoot 'vmbuild\logs\VMBuild.control.jsonl') -Raw|ConvertFrom-Json
                    Assert-Lab ($reported.Count -eq 1 -and -not $reported[0].success -and
                        $reported[0].failureStep -ceq $labContext.TeardownStep -and
                        $privateLine.msg.Contains($labContext.FailureMessage) -and
                        -not (($reported[0]|ConvertTo-Json -Depth 6).Contains($labContext.FailureMessage))) "$case original cause reaches private diagnostics while the completion exposes only a safe step/target"
                    if($case -in @('destination-collision','input-drift','secret-drift','dvd-change','vhd-rewire','disk-slot-change','preserved-config-overlap','resource-pressure')){
                        Assert-Lab ($probe.Stops -eq 0 -and -not(Microsoft.PowerShell.Management\Test-Path -LiteralPath (Join-Path $labPreparedRoot 'replacement-started.json'))) "$case leaves the plan unconsumed and every VM running state unchanged"
                    }
                }
                Assert-Lab ($scenario.Dhcp.State -eq 'Running' -and $dhcpId.ToString('D') -notin $scenario.Removed) "$case never targets the shared appliance"
                if($case -eq 'success'){Assert-Lab ($probe.PreparedChecks -eq 1 -and $probe.SecretChecks -eq 1) 'Prepared source/media and secret proofs are both checked while the destructive lease is held'}
            }finally{$probe.InLease=$false;$lease.Dispose()}
            $released=[IO.File]::Open((Join-Path $labPreparedRoot 'fixture.lock'),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
            $released.Dispose()
        }
    }

    & {
        $tokens=$null;$errors=$null
        $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Common.ControlDeployment.ps1'),[ref]$tokens,[ref]$errors)
        if($errors.Count){throw 'Cannot parse the production media callbacks.'}
        $mediaBlocks=@{}
        foreach($variable in @('$labMediaOperation','$labMediaPostcondition')){
            $assignments=@($ast.FindAll({param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq $variable
            },$true))
            if($assignments.Count -ne 1){throw 'Expected one production media callback.'}
            $expressions=@($assignments[0].FindAll({param($node)$node -is [Management.Automation.Language.ScriptBlockExpressionAst]},$true))
            $mediaBlocks[$variable]=[scriptblock]::Create($expressions[0].ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}'))
        }
        $failureCatches=@($ast.FindAll({param($node)
            $node -is [Management.Automation.Language.CatchClauseAst] -and $node.Extent.Text.Contains('Guarded lab workflow failed during')
        },$true))
        $report=[scriptblock]::Create($failureCatches[0].Body.Extent.Text.TrimStart('{').TrimEnd('}'))
        $mediaProbe=@{}
        function Get-DiskImage {
            [CmdletBinding()]param([string]$ImagePath)
            if($mediaProbe.Case -eq 'release-query-failure' -and $mediaProbe.DismountCalls -eq 1){throw 'Fixture released-mount query failure.'}
            [pscustomobject]@{Attached=$mediaProbe.Mounted}
        }
        function Mount-DiskImage {
            [CmdletBinding()]param([string]$ImagePath,[string]$StorageType,[string]$Access,[switch]$PassThru)
            if($StorageType -cne 'ISO' -or $Access -cne 'ReadOnly'){throw 'Media preflight did not request a read-only ISO mount.'}
            $mediaProbe.Mounted=$true;$mediaProbe.MountCalls++
            [pscustomobject]@{Mounted=$true}
        }
        function Dismount-DiskImage {
            [CmdletBinding()]param([string]$ImagePath)
            $mediaProbe.DismountCalls++
            if($mediaProbe.Case -in @('signature-and-unmount-failure','unmount-failure')){throw 'Fixture private ISO unmount failure.'}
            $mediaProbe.Mounted=$false
            if($mediaProbe.Case -eq 'quiet-cleanup'){return}
            if($mediaProbe.Case -eq 'null-cleanup'){return $null}
            [pscustomobject]@{Attached=$false;ImagePath=$ImagePath}
            if($mediaProbe.Case -eq 'multiple-cleanup'){[pscustomobject]@{Attached=$false;ImagePath=$ImagePath}}
        }
        function Get-Volume {
            [CmdletBinding()]param([Parameter(ValueFromPipeline)]$InputObject)
            process {[pscustomobject]@{DriveLetter='X'}}
        }
        function Get-AuthenticodeSignature {
            [CmdletBinding()]param([string]$LiteralPath)
            [pscustomobject]@{
                Status=$(if($mediaProbe.Case -in @('invalid-signature','signature-and-unmount-failure')){'NotTrusted'}else{'Valid'})
                SignerCertificate=[pscustomobject]@{Subject='CN=fixture, O=Microsoft Corporation'}
            }
        }
        function Get-Item {
            [CmdletBinding()]param([string]$LiteralPath)
            if($LiteralPath -ceq 'X:\SMSSETUP\BIN\X64\setup.exe'){
                return [pscustomobject]@{VersionInfo=[pscustomobject]@{FileMajorPart=5;FileBuildPart=9999;FileVersion='5.0.9999.1000'}}
            }
            Microsoft.PowerShell.Management\Get-Item @PSBoundParameters
        }
        foreach($case in @('success','quiet-cleanup','null-cleanup','multiple-cleanup','already-mounted','invalid-signature','signature-and-unmount-failure','unmount-failure','release-query-failure','postcondition-false','postcondition-exception')){
            $mediaProbe.Clear()
            $mediaProbe.Case=$case;$mediaProbe.Mounted=$case -eq 'already-mounted';$mediaProbe.MountCalls=0;$mediaProbe.DismountCalls=0
            $labContext=@{Stage='Preflight';Retired=@();TeardownVerified=$false;TeardownStep='';FailureTarget='';FailureMessage='';SecondaryFailures=@()}
            $labBuildState=@{Value=$null;Unmounted=$false}
            $labIso=Join-Path $fixture 'readonly-fixture.iso'
            $failure=$null
            try{
                & $mediaBlocks['$labMediaOperation']
                if($case -eq 'postcondition-false'){$labBuildState.Unmounted=$false}
                if($case -eq 'postcondition-exception'){$labBuildState.Value=$null}
                $post=@(& $mediaBlocks['$labMediaPostcondition'])
                if($post.Count -ne 1 -or $post[0] -isnot [bool] -or -not $post[0]){throw 'Coordinator-only media postcondition wrapper.'}
            }catch{$failure=$_}
            if($case -in @('success','quiet-cleanup','null-cleanup','multiple-cleanup')){
                Assert-Lab ($null -eq $failure -and @($labBuildState.Value).Count -eq 1 -and
                    $labBuildState.Value.Build -is [int] -and $labBuildState.Value.Build -eq 9999 -and $mediaProbe.MountCalls -eq 1 -and
                    $mediaProbe.DismountCalls -eq 1 -and -not $mediaProbe.Mounted) "$case actual signed-build helper returns exactly one typed measurement after releasing its read-only mount"
            }else{
                Assert-Lab ($null -ne $failure -and $labContext.FailureMessage -and
                    $labContext.TeardownStep -in @('MediaInspection','MediaPostcondition')) "$case retains the original media/postcondition failure before a coordinator-only wrapper"
                if($case -eq 'signature-and-unmount-failure'){
                    Assert-Lab ($labContext.FailureMessage -match 'not validly Microsoft-signed' -and
                        $labContext.FailureMessage -match 'also failed to release') 'An ISO unmount failure cannot hide the original invalid-signature cause'
                }
                if($case -eq 'already-mounted'){Assert-Lab ($mediaProbe.DismountCalls -eq 0) 'Preflight never releases a mount it did not create'}
                $RequestId=[guid]::NewGuid();$PlanId=[guid]::Empty
                $labRoot=Join-Path $fixture ('media-report-'+$RequestId.ToString('N'))
                $null=[IO.Directory]::CreateDirectory($labRoot)
                try{throw [InvalidOperationException]::new('Coordinator correlation-only media wrapper.')}
                catch{$result=@(& $report)}
                $private=Get-Content -LiteralPath (Join-Path $labRoot 'vmbuild\logs\VMBuild.control.jsonl') -Raw|ConvertFrom-Json
                Assert-Lab ($result.Count -eq 1 -and -not $result[0].success -and $private.msg.Contains($labContext.FailureMessage) -and
                    -not(($result[0]|ConvertTo-Json -Depth 6).Contains($labContext.FailureMessage))) "$case reaches private diagnostics without leaking its raw exception into the completion"
            }
        }
    }

    & {
        $mediaJob=Join-Path $runtime ('Deployments\'+[guid]::NewGuid().ToString('D'))
        $null=[IO.Directory]::CreateDirectory((Join-Path $mediaJob 'vmbuild\azureFiles'))
        $null=[IO.Directory]::CreateDirectory((Join-Path $package 'deployment'))
        $sourceRows=@(for($index=0;$index -lt 10;$index++){
            $name="vmbuild/source-$index.ps1";$file=Join-Path $mediaJob $name.Replace('/','\')
            [IO.File]::WriteAllText($file,'# approved fixture source')
            @{Name=$name;Hash=(Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash;Length=(Get-Item -LiteralPath $file).Length}
        })
        $files=@(
            @{id='Server 2025';name='azureFiles/os/SERVER-2025.vhdx';section='OS'}
            @{id='Windows 11 25H2';name='azureFiles/os/win11-25h2.vhdx';section='OS'}
            @{id='SQL Server 2022';name='azureFiles/iso/SQL-2022/enu_sql_server_2022_enterprise_edition_x64_dvd_aa36de9e.iso';section='ISO'}
            @{id='2609';name='azureFiles/CM/ConfigMgr_2609.iso';section='CMVersions'}
        )
        $catalog=@{OS=@();ISO=@();CMVersions=@()}
        foreach($file in $files){
            $path=Join-Path $mediaJob ('vmbuild\'+$file.name.Replace('/','\'))
            $null=[IO.Directory]::CreateDirectory((Split-Path -Parent $path))
            [IO.File]::WriteAllText($path,"approved media fixture $($file.id)")
            $entry=@{id=$file.id;filename=$file.name.Substring('azureFiles/'.Length).Replace('/','\');md5=(Get-FileHash -LiteralPath $path -Algorithm MD5).Hash}
            if($file.section -ceq 'CMVersions'){$entry.baselineVersion='2609';$entry.versions=@('2609')}
            $catalog[$file.section]+=$entry
        }
        $catalogPath=Join-Path $mediaJob 'vmbuild\azureFiles\_fileList_develop.json'
        Write-MemLabsControlJson -Path $catalogPath -Value $catalog
        $inputs=@(foreach($name in @($files.name)+@('azureFiles/_fileList_develop.json')){
            $path=Join-Path $mediaJob ('vmbuild\'+$name.Replace('/','\'))
            @{Name=$name;Hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash;Length=(Get-Item -LiteralPath $path).Length}
        })
        $manifest=@{files=$sourceRows;inputs=$inputs}
        $manifestPath=Join-Path $package 'deployment\source-manifest.json'
        Write-MemLabsControlJson -Path $manifestPath -Value $manifest
        Assert-MemLabsControlPreparedLabFiles -PackagePath $package -JobRoot $mediaJob
        Assert-Lab $true 'Pre-teardown verification checks actual source/media SHA-256 and exact-release catalog hashes against tiny isolated files'
        $sourcePath=Join-Path $mediaJob 'vmbuild\source-0.ps1'
        [IO.File]::AppendAllText($sourcePath,'# changed')
        Assert-LabThrows {Assert-MemLabsControlPreparedLabFiles -PackagePath $package -JobRoot $mediaJob} 'executable source changed' 'A changed prepared executable source cannot reach teardown'
        [IO.File]::WriteAllText($sourcePath,'# approved fixture source')
        $cmPath=Join-Path $mediaJob 'vmbuild\azureFiles\CM\ConfigMgr_2609.iso'
        [IO.File]::AppendAllText($cmPath,'wrong media')
        Assert-LabThrows {Assert-MemLabsControlPreparedLabFiles -PackagePath $package -JobRoot $mediaJob} 'media changed' 'A changed prepared setup image cannot reach teardown'
        [IO.File]::WriteAllText($cmPath,'approved media fixture 2609')
        $catalog.CMVersions[0].md5='0'*32
        Write-MemLabsControlJson -Path $catalogPath -Value $catalog
        $catalogInput=@($inputs|Where-Object Name -CEQ 'azureFiles/_fileList_develop.json')[0]
        $catalogInput.Hash=(Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash
        $catalogInput.Length=(Get-Item -LiteralPath $catalogPath).Length
        Write-MemLabsControlJson -Path $manifestPath -Value $manifest
        Assert-LabThrows {Assert-MemLabsControlPreparedLabFiles -PackagePath $package -JobRoot $mediaJob} 'exact-release catalog' 'Even SHA-approved media must match the catalogued 2609 release, not a renamed installer'
    }
    Write-Output "PASS: Test-CopilotControlLab ($assertions assertions; isolated VM/storage fixtures; no live lab changes)"
}
finally {Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction Stop}
