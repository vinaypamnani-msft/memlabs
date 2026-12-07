#requires -Version 7.4
[CmdletBinding()]
param([string]$RootPath=(Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$control=Join-Path $RootPath 'control'
. (Join-Path $control 'Common.Control.ps1')
. (Join-Path $control 'Common.ControlCheckpoint.ps1')
$script:assertions=0
function Assert-Checkpoint {
    param([bool]$Condition,[string]$Message)
    if (-not $Condition) {throw "FAIL: $Message"}
    $script:assertions++
    Write-Output "PASS: $Message"
}
function Assert-CheckpointThrows {
    param([scriptblock]$Action,[string]$Message)
    $caught=$null
    try {& $Action | Out-Null} catch {$caught=$_}
    Assert-Checkpoint ($null -ne $caught) $Message
}
$a=[guid]::NewGuid().ToString('D');$b=[guid]::NewGuid().ToString('D')
$create=@{action='Create';vmIds=@($a,$b);confirm=$true}
Assert-MemLabsControlArguments -Method vm_checkpoint_set -Arguments $create
foreach ($action in @('Restore','Remove')) {
    Assert-MemLabsControlArguments -Method vm_checkpoint_set -Arguments @{action=$action;checkpointSetId=$a;confirm=$true;expectedLoss='Fixture only';recoveryPath='Recreate fixture'}
}
Assert-Checkpoint $true 'Create/Restore/Remove accept only their exact confirmed envelope shapes'
$sixteen=@(1..16 | ForEach-Object {[guid]::NewGuid().ToString('D')})
Assert-MemLabsControlArguments -Method vm_checkpoint_set -Arguments @{action='Create';vmIds=$sixteen;confirm=$true}
Assert-Checkpoint $true 'The maximum 16 exact VM identities is accepted'
Assert-CheckpointThrows {Assert-MemLabsControlArguments -Method vm_checkpoint_set -Arguments @{
    action='Create';vmIds=@($sixteen)+@([guid]::NewGuid().ToString('D'));confirm=$true
}} 'A 17th VM cannot expand the bounded checkpoint set'
foreach ($bad in @(
    @{action='create';vmIds=@($a);confirm=$true},
    @{action='Create';vmIds=@($a);confirm=$false},
    @{action='Create';vmIds=@($a);confirm='true'},
    @{action='Create';vmIds=@();confirm=$true},
    @{action='Create';vmIds=@($a,$a);confirm=$true},
    @{action='Create';vmIds=@('*');confirm=$true},
    @{action='Create';vmIds=@($a);checkpointSetId=$b;confirm=$true},
    @{action='Restore';checkpointSetId=$a;confirm=$true},
    @{action='Remove';checkpointSetId=$a;confirm=$true;expectedLoss='';recoveryPath='fixture'},
    @{action='Restore';checkpointSetId=$a;vmIds=@($b);confirm=$true;expectedLoss='fixture';recoveryPath='fixture'},
    @{action='Create';vmIds=@($a);confirm=$true;path='C:\VMs'},
    @{action='Restore';checkpointSetId='*';confirm=$true;expectedLoss='fixture';recoveryPath='fixture'}
)) {
    Assert-CheckpointThrows {Assert-MemLabsControlArguments -Method vm_checkpoint_set -Arguments $bad} 'Invalid, unowned, expanded and unconfirmed checkpoint requests are rejected'
}

$fixture=Join-Path ([IO.Path]::GetTempPath()) ('memlabs-checkpoints-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixture)
$global:CpProbe=@{Lease=$false;Calls=[Collections.Generic.List[string]]::new();Vms=@{};Snapshots=@{};FailCapture=$false;
    RestoreCount=0;FailRestoreAt=0;NoOpRestoreAt=0;RemoveCount=0;FailRemoveAt=0;Writes=0;FailWriteAt=0;FailAllWritesAfter=0}
$global:CpProbe.Vms[$a]=[pscustomobject]@{Id=[guid]$a;Name='FIX-CLIENT';Path='C:\fixture\client';State='Running';Notes='{"role":"DomainMember"}';ParentSnapshotId=[guid]::Empty}
$global:CpProbe.Vms[$b]=[pscustomobject]@{Id=[guid]$b;Name='FIX-DC';Path='C:\fixture\dc';State='Running';Notes='{"role":"DC"}';ParentSnapshotId=[guid]::Empty}
function global:Get-VM {
    [CmdletBinding()]param([guid]$Id)
    if (-not $CpProbe.Lease -or -not $CpProbe.Vms.ContainsKey($Id.ToString('D'))) {throw 'Exact VM access requires coordination.'}
    $CpProbe.Vms[$Id.ToString('D')]
}
function global:Stop-VM {
    [CmdletBinding(SupportsShouldProcess)]param($VM)
    if (-not $CpProbe.Lease) {throw 'Shutdown outside lease.'}
    $CpProbe.Calls.Add('Stop:'+$VM.Name);$VM.State='Off'
}
function global:Start-VM {
    [CmdletBinding()]param($VM)
    if (-not $CpProbe.Lease) {throw 'Start outside lease.'}
    $CpProbe.Calls.Add('Start:'+$VM.Name);$VM.State='Running'
}
function global:Checkpoint-VM {
    [CmdletBinding()]param($VM,[string]$SnapshotName,[switch]$Passthru)
    if (-not $CpProbe.Lease -or @($CpProbe.Vms.Values|Where-Object State -ne Off).Count) {throw 'Capture must be coordinated with every target Off.'}
    $CpProbe.Calls.Add('Capture:'+$VM.Name)
    if ($CpProbe.FailCapture) {throw 'Synthetic capture failure'}
    $snapshot=[pscustomobject]@{Id=[guid]::NewGuid();VMId=$VM.Id;Name=$SnapshotName}
    $CpProbe.Snapshots[$snapshot.Id.ToString('D')]=$snapshot
    $snapshot
}
function global:Get-VMSnapshot {
    [CmdletBinding()]param($VM)
    if (-not $CpProbe.Lease) {throw 'Checkpoint inspection outside lease.'}
    @($CpProbe.Snapshots.Values|Where-Object VMId -eq $VM.Id)
}
function global:Restore-VMSnapshot {
    [CmdletBinding(SupportsShouldProcess)]param($VMSnapshot)
    if (-not $CpProbe.Lease -or @($CpProbe.Vms.Values|Where-Object State -ne Off).Count) {throw 'Restore requires the entire set Off.'}
    $CpProbe.Calls.Add('Restore:'+$VMSnapshot.VMId)
    $CpProbe.RestoreCount++
    if ($CpProbe.RestoreCount -eq $CpProbe.FailRestoreAt) {throw 'Synthetic second restore failure'}
    if ($CpProbe.RestoreCount -eq $CpProbe.NoOpRestoreAt) {return}
    $CpProbe.Vms[$VMSnapshot.VMId.ToString('D')].ParentSnapshotId=$VMSnapshot.Id
}
function global:Remove-VMSnapshot {
    [CmdletBinding(SupportsShouldProcess)]param($VMSnapshot)
    if (-not $CpProbe.Lease) {throw 'Removal outside lease.'}
    $CpProbe.Calls.Add('Remove:'+$VMSnapshot.Id)
    $CpProbe.RemoveCount++
    if ($CpProbe.RemoveCount -eq $CpProbe.FailRemoveAt) {throw 'Synthetic second remove failure'}
    $null=$CpProbe.Snapshots.Remove($VMSnapshot.Id.ToString('D'))
}
try {
    function Get-MemLabsControlPaths {param($ClientSid) [pscustomobject]@{RuntimeRoot=$fixture}}
    function New-MemLabsControlPrivateDirectory {param($Path) $null=[IO.Directory]::CreateDirectory($Path)}
    function Read-MemLabsControlPrivateJson {
        param($Path,$Boundary)
        if (-not $Path.StartsWith($Boundary,[StringComparison]::OrdinalIgnoreCase)) {throw 'Fixture boundary escaped.'}
        Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -Depth 20
    }
    function Write-MemLabsControlJson {
        param($Path,$Value)
        $global:CpProbe.Writes++
        if ($CpProbe.Writes -eq $CpProbe.FailWriteAt -or
            ($CpProbe.FailAllWritesAfter -gt 0 -and $CpProbe.Writes -ge $CpProbe.FailAllWritesAfter)) {
            throw 'Synthetic receipt persistence failure'
        }
        [IO.File]::WriteAllText($Path,($Value|ConvertTo-Json -Depth 20 -Compress))
    }
    [IO.File]::WriteAllText((Join-Path $fixture 'Invoke-MemLabsLiveOperation.ps1'), @'
param($Mode,$Intent,$TargetType,$Target,$SessionId,$Operation,$Postcondition,$FailureDiagnostics,
      [switch]$AcknowledgeDestructive,$ExpectedLoss,$RecoveryPath)
$ErrorActionPreference='Stop';$global:CpProbe.Lease=$true
try {
    if ($Mode -eq 'Destructive' -and (-not $AcknowledgeDestructive -or -not $ExpectedLoss -or -not $RecoveryPath)) {throw 'Destructive context lost.'}
    & $Operation | Out-Null
    $result=@(& $Postcondition)
    if ($result.Count -ne 1 -or $result[0] -isnot [bool] -or -not $result[0]) {throw 'Postcondition did not independently verify the set.'}
    [pscustomobject]@{OperationId='fixture-journal';JournalPath='fixture.jsonl';PostconditionPassed=$true}
}
catch {$null=& $FailureDiagnostics;$_.Exception.Data['OperationId']='fixture-journal';throw}
finally {$global:CpProbe.Lease=$false}
'@)
    $set=[guid]::NewGuid()
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $create -ClientSid 'fixture-account' -RequestId $set -PackagePath $fixture
    Assert-Checkpoint ($result.success -and $result.postconditionPassed -and $result.vms.Count -eq 2) 'Production capture records both exact checkpoint identities and verifies power restoration'
    Assert-Checkpoint (($CpProbe.Calls -join ',') -like 'Stop:FIX-CLIENT,Stop:FIX-DC,Capture:FIX-DC,Capture:FIX-CLIENT,Start:FIX-DC,Start:FIX-CLIENT') 'Every guest shuts down before capture and the DC starts before its member'
    Assert-Checkpoint (-not $CpProbe.Lease -and $CpProbe.Snapshots.Count -eq 2) 'Lease ends only after owned checkpoint postconditions'
    $CpProbe.Lease=$true
    try {
        $receipt=Read-MemLabsControlCheckpointSet -ClientSid 'fixture-account' -CheckpointSetId $set
        Assert-Checkpoint ($receipt.Record.state -eq 'Ready' -and $receipt.Record.ownerSid -eq 'fixture-account') 'The exact per-account private receipt is Ready only after successful capture'
        Assert-CheckpointThrows {Read-MemLabsControlCheckpointSet -ClientSid 'other-account' -CheckpointSetId $set} 'Another account cannot adopt the checkpoint set'
    }
    finally {$CpProbe.Lease=$false}
    $restore=@{action='Restore';checkpointSetId=$set.ToString('D');confirm=$true;expectedLoss='Revert fixture writes';recoveryPath='Owned fixture baseline'}
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $restore -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Checkpoint ($result.success -and $result.postconditionPassed -and @($CpProbe.Vms.Values|Where-Object ParentSnapshotId -eq ([guid]::Empty)).Count -eq 0) 'Restore verifies each applied checkpoint ID and original power state'
    $readyPath=Join-Path $fixture ('CheckpointSets\'+$set.ToString('D')+'.json')
    $readyBytes=[IO.File]::ReadAllText($readyPath)
    foreach ($fault in @('Native','NoOp','Persistence')) {
        foreach ($vm in $CpProbe.Vms.Values) {$vm.ParentSnapshotId=[guid]::Empty;$vm.State='Running'}
        $CpProbe.Calls.Clear();$CpProbe.RestoreCount=0
        $CpProbe.FailRestoreAt=if ($fault -eq 'Native' -or $fault -eq 'Persistence') {2} else {0}
        $CpProbe.NoOpRestoreAt=if ($fault -eq 'NoOp') {2} else {0}
        if ($fault -eq 'Persistence') {$CpProbe.FailAllWritesAfter=$CpProbe.Writes+2}
        $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $restore -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
        $durable=Get-Content -LiteralPath $readyPath -Raw|ConvertFrom-Json -AsHashtable
        Assert-Checkpoint (-not $result.success -and @($CpProbe.Calls|Where-Object {$_ -like 'Start:*'}).Count -eq 0 -and
            @($CpProbe.Vms.Values|Where-Object State -ne Off).Count -eq 0) 'Native failure or unapplied checkpoint never boots a partially restored set'
        Assert-Checkpoint ($durable.state -ne 'Ready' -and $result.journalOperationId -eq 'fixture-journal') 'A partial restore, including failure-state write failure, leaves durable non-Ready authorization'
        if ($fault -eq 'Persistence') {
            Assert-Checkpoint ($result.error -like '*second restore failure*' -and $result.receiptPersistenceError) 'Failure-state persistence errors do not replace the original restore cause'
        }
        $CpProbe.FailAllWritesAfter=0;$CpProbe.FailRestoreAt=0;$CpProbe.NoOpRestoreAt=0
        [IO.File]::WriteAllText($readyPath,$readyBytes)
    }
    foreach ($vm in $CpProbe.Vms.Values) {$vm.State='Running'}
    $oldName=$CpProbe.Vms[$a].Name;$CpProbe.Vms[$a].Name='RENAMED'
    $count=$CpProbe.Calls.Count
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $restore -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Checkpoint (-not $result.success -and $CpProbe.Calls.Count -eq $count) 'A changed VM identity refuses before any shutdown or restore'
    $CpProbe.Vms[$a].Name=$oldName
    $remove=$restore.Clone();$remove.action='Remove'
    $CpProbe.RemoveCount=0;$CpProbe.FailRemoveAt=2
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $remove -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    $partial=Get-Content -LiteralPath $readyPath -Raw|ConvertFrom-Json -AsHashtable
    Assert-Checkpoint (-not $result.success -and $CpProbe.Snapshots.Count -eq 1 -and $partial.state -eq 'Failed' -and
        @($partial.vms|Where-Object snapshotRemoved).Count -eq 1) 'Partial removal records exactly which owned checkpoint was deleted'
    $CpProbe.FailRemoveAt=0
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $remove -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Checkpoint ($result.success -and $CpProbe.Snapshots.Count -eq 0 -and @($CpProbe.Vms.Values|Where-Object State -ne Running).Count -eq 0) 'Remove deletes only the owned set while preserving current VM power states'
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $restore -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Checkpoint (-not $result.success) 'A removed checkpoint set cannot be replayed as a restore'
    $CpProbe.FailCapture=$true
    $failedSet=[guid]::NewGuid()
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $create -ClientSid 'fixture-account' -RequestId $failedSet -PackagePath $fixture
    Assert-Checkpoint (-not $result.success -and $result.error -like '*Synthetic capture failure*' -and
        @($CpProbe.Vms.Values|Where-Object State -ne Off).Count -eq 0) 'A failed offline capture reports the cause and leaves explicit recoverable Off states, not false success'
    $restore.checkpointSetId=$failedSet.ToString('D')
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $restore -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Checkpoint (-not $result.success -and $result.error -like '*Ready*') 'An incomplete capture receipt cannot authorize restore'
    foreach ($vm in $CpProbe.Vms.Values) {$vm.State='Running'}
    $CpProbe.FailCapture=$false;$CpProbe.FailWriteAt=$CpProbe.Writes+2
    $writeFailureSet=[guid]::NewGuid()
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $create -ClientSid 'fixture-account' -RequestId $writeFailureSet -PackagePath $fixture
    $failedPath=Join-Path $fixture ('CheckpointSets\'+$writeFailureSet.ToString('D')+'.json')
    $failedReceipt=Get-Content -LiteralPath $failedPath -Raw|ConvertFrom-Json -AsHashtable
    Assert-Checkpoint (-not $result.success -and @($result.vms|Where-Object snapshotId).Count -eq 1 -and
        @($failedReceipt.vms|Where-Object snapshotId).Count -eq 1 -and $failedReceipt.state -eq 'Failed') 'A write failure after checkpoint creation retains the exact owned ID in both failure evidence and durable recovery state'
    $CpProbe.FailWriteAt=0
    foreach ($vm in $CpProbe.Vms.Values) {$vm.State='Off'}
    $c=[guid]::NewGuid().ToString('D');$d=[guid]::NewGuid().ToString('D');$e=[guid]::NewGuid().ToString('D')
    foreach ($entry in @(@{Id=$c;Name='SQL-SERVER';Note='{"role":"SqlServer"}'},@{Id=$d;Name='SQL-AO';Note='{"role":"SQLAO"}'},@{Id=$e;Name='SQL-MEMBER';Note='{"role":"DomainMember","sqlVersion":"SQL2022"}'})) {
        $CpProbe.Vms[$entry.Id]=[pscustomobject]@{Id=[guid]$entry.Id;Name=$entry.Name;Path=('C:\fixture\'+$entry.Name);State='Running';Notes=$entry.Note;ParentSnapshotId=[guid]::Empty}
    }
    $CpProbe.Vms[$a].State='Running';$CpProbe.Vms[$b].State='Running';$CpProbe.Calls.Clear()
    $sqlCreate=@{action='Create';vmIds=@($a,$c,$d,$e,$b);confirm=$true}
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $sqlCreate -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    $startup=@($CpProbe.Calls|Where-Object {$_ -like 'Start:*'})
    Assert-Checkpoint ($result.success -and $startup[0] -eq 'Start:FIX-DC' -and $startup[-1] -eq 'Start:FIX-CLIENT' -and
        @($startup|Where-Object {$_ -like 'Start:SQL-*'}).Count -eq 3) 'All persisted SQL role variants start after the DC and before ordinary members'
    $CpProbe.Vms[$a].State='Off';$CpProbe.Calls.Clear()
    $result=Invoke-MemLabsControlCheckpointSet -CheckpointRequest $sqlCreate -ClientSid 'fixture-account' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Checkpoint ($result.success -and $CpProbe.Vms[$a].State -eq 'Off' -and
        @($CpProbe.Calls|Where-Object {$_ -eq 'Start:FIX-CLIENT'}).Count -eq 0) 'An originally Off member remains Off after capture of a mixed-power set'
    Write-Output "PASS: $script:assertions checkpoint broker assertions; no live Hyper-V or worker changes."
}
finally {
    foreach ($name in @('Get-VM','Stop-VM','Start-VM','Checkpoint-VM','Get-VMSnapshot','Restore-VMSnapshot','Remove-VMSnapshot')) {
        Remove-Item -LiteralPath ('Function:\global:'+$name) -ErrorAction Stop
    }
    Remove-Variable CpProbe -Scope Global
    [IO.Directory]::Delete($fixture,$true)
}
