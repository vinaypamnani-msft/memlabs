#requires -Version 7.4
[CmdletBinding()]
param([string]$RootPath = (Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. (Join-Path $RootPath 'control\Common.Control.ps1')
. (Join-Path $RootPath 'control\Common.ControlDeployment.ps1')
$assertions = 0
function Assert-Lifecycle {
    param([bool]$Condition, [string]$Message)
    $script:assertions++
    if (-not $Condition) { throw "FAIL: $Message" }
    Write-Output "PASS: $Message"
}
function Assert-LifecycleThrows {
    param([scriptblock]$Operation, [string]$Pattern, [string]$Message)
    $caught = $null
    try { & $Operation | Out-Null }
    catch { $caught = $_ }
    Assert-Lifecycle ($null -ne $caught -and $caught.Exception.Message -match $Pattern) $Message
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-control-lifecycle-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($fixture)
$ownerSid = 'S-1-5-21-1-2-3-1001'
$runtimeRoot = Join-Path $fixture 'runtime'
$package = Join-Path $fixture 'package'
$origin = [guid]::NewGuid()
$vmId = [guid]::NewGuid()
$otherId = [guid]::NewGuid()
$jobRoot = Join-Path $runtimeRoot ('Deployments\' + $origin.ToString('D'))
$configPath = Join-Path $jobRoot ('vmbuild\config\mcp-' + $origin.ToString('N') + '.json')
$targetPath = Join-Path $fixture 'vms\fixture.test\FIX-MCPTEST1'
$otherPath = Join-Path $fixture 'vms\fixture.test\FIX-OLD'
$targetDisk = Join-Path $targetPath 'os.vhdx'
$targetDiff = Join-Path $targetPath 'os.avhdx'
$otherDisk = Join-Path $otherPath 'os.vhdx'
$watch = [Diagnostics.Stopwatch]::StartNew()
$scenario = @{}
$protectedReads = [Collections.Generic.List[string]]::new()
$originalJsonWriter = (Get-Command Write-MemLabsControlJson -ErrorAction Stop).ScriptBlock

function Write-MemLabsControlJson {
    param([string]$Path, $Value)
    if ($scenario.ContainsKey('ResultWriteFailure') -and $scenario.ResultWriteFailure -and [IO.Path]::GetFileName($Path) -ceq 'result.json') {
        throw [IO.IOException]::new('Synthetic final-result write failure')
    }
    & $originalJsonWriter -Path $Path -Value $Value
}

function Assert-MemLabsControlProtectedPath {
    param([string]$Path, [string]$Boundary)
    if (-not (Test-Path -LiteralPath $Path) -or
        -not [IO.Path]::GetFullPath($Path).StartsWith([IO.Path]::GetFullPath($Boundary).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Fixture private path is absent or escapes its authenticated boundary.'
    }
    Assert-MemLabsControlNoReparsePoint -Path $Path
    $protectedReads.Add($Path)
}
function New-MemLabsControlPrivateDirectory {
    param([string]$Path)
    if (-not $Path.StartsWith($fixture + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Fixture directory escaped temporary storage.' }
    $null = [IO.Directory]::CreateDirectory($Path)
}
function Get-MemLabsControlPaths {
    param([string]$ClientSid)
    if ($ClientSid -ne $ownerSid) { throw 'Wrong control owner; private jobs cannot cross accounts.' }
    [pscustomobject]@{ RuntimeRoot = $runtimeRoot }
}
function Get-VM {
    [CmdletBinding()]
    param([guid]$Id)
    $scenario.VmReads++
    $scenario.Other.Uptime = [timespan]::FromSeconds($scenario.OtherBase + $watch.Elapsed.TotalSeconds)
    if ($scenario.Rebooted) { $scenario.Other.Uptime = [timespan]::FromSeconds(6) }
    $all = @($scenario.Other)
    if ($scenario.Present) { $all += $scenario.VM }
    if ($PSBoundParameters.ContainsKey('Id')) {
        $found = @($all | Where-Object Id -EQ $Id)
        if ($found.Count -ne 1) { throw 'Fixture VM ID not found.' }
        return $found[0]
    }
    return $all
}
function Get-VMHardDiskDrive {
    [CmdletBinding()]
    param($VM, $VMSnapshot)
    if ($null -ne $VMSnapshot) {
        if ($VMSnapshot.Owner -eq $vmId) { return [pscustomobject]@{ Path = $targetDisk; Owner = $vmId } }
        return [pscustomobject]@{ Path = $otherDisk; Owner = $otherId }
    }
    if ($VM.Id -eq $vmId) {
        if ($scenario.Detached) { return }
        return [pscustomobject]@{ Path = $scenario.TargetDisk; Owner = $vmId }
    }
    return [pscustomobject]@{ Path = $scenario.OtherDisk; Owner = $otherId }
}
function Get-VMSnapshot {
    [CmdletBinding()]
    param($VM)
    if ($VM.Id -eq $vmId -or $scenario.SharedCheckpoint -or $scenario.SharedMediaSnapshot -or $scenario.ForeignSnapshotField) {
        $snapshot = [pscustomobject]@{ Owner = $VM.Id; ConfigurationLocation = $VM.Path }
        if ($VM.Id -eq $vmId -and $scenario.OwnSnapshotField) {
            $snapshot | Add-Member -NotePropertyName $scenario.OwnSnapshotField -NotePropertyValue $scenario.SnapshotLocation -Force
        }
        if ($VM.Id -eq $otherId -and $scenario.ForeignSnapshotField) {
            $snapshot | Add-Member -NotePropertyName $scenario.ForeignSnapshotField -NotePropertyValue $scenario.SnapshotLocation -Force
        }
        if ($scenario.UnknownSnapshotStorage) { $snapshot.PSObject.Properties.Remove('ConfigurationLocation') }
        $snapshot
    }
}
function Get-VMDvdDrive {
    [CmdletBinding()]
    param($VM, $VMSnapshot)
    $snapshot = $null -ne $VMSnapshot
    $owner = if ($snapshot) { $VMSnapshot.Owner } else { $VM.Id }
    if ($owner -eq $otherId -and $scenario.SharedMediaKind -eq 'dvd' -and $snapshot -eq $scenario.SharedMediaSnapshot) {
        return [pscustomobject]@{ Path=(Join-Path $targetPath 'shared.iso') }
    }
    if ($owner -eq $vmId -and $scenario.OwnExternalDvd) { [pscustomobject]@{ Path=(Join-Path $fixture 'external.iso') } }
}
function Get-VMFloppyDiskDrive {
    [CmdletBinding()]
    param($VM, $VMSnapshot)
    $snapshot = $null -ne $VMSnapshot
    $owner = if ($snapshot) { $VMSnapshot.Owner } else { $VM.Id }
    if ($owner -eq $otherId -and $scenario.SharedMediaKind -eq 'floppy' -and $snapshot -eq $scenario.SharedMediaSnapshot) {
        [pscustomobject]@{ Path=(Join-Path $targetPath 'shared.vfd') }
    }
}
function Get-VHD {
    [CmdletBinding()]
    param([string]$Path)
    if ($scenario.VhdFailure) { throw 'Fixture VHD inspection failed.' }
    $parent = ''
    if ($Path -eq $targetDiff) { $parent = $targetDisk }
    if ($Path -eq $otherDisk -and $scenario.SharedCheckpoint) { $parent = $targetDisk }
    if ($scenario.Cycle -and $Path -eq $targetDisk) { $parent = $targetDiff }
    [pscustomobject]@{ Path = $Path; ParentPath = $parent }
}
function Remove-VMHardDiskDrive {
    [CmdletBinding()]
    param($VMHardDiskDrive)
    if (-not $scenario.InLease -or $VMHardDiskDrive.Owner -ne $vmId) { throw 'Disk detach escaped the exact leased target.' }
    $scenario.Detached = $true; $scenario.Mutations++
}
function Remove-VM {
    [CmdletBinding()]
    param($VM, [switch]$Force)
    if (-not $scenario.InLease -or $VM.Id -ne $vmId -or $VM.State -ne 'Off') { throw 'VM deletion escaped the approved Off target/lease.' }
    $scenario.Mutations++
    if ($scenario.RemoveVmFailure) { throw 'Fixture unregister failure.' }
    $scenario.Present = $false
}
function Remove-Item {
    [CmdletBinding()]
    param([string]$LiteralPath, [switch]$Recurse, [switch]$Force)
    if (-not $LiteralPath.StartsWith($fixture + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'File cleanup escaped the isolated fixture.' }
    if ($LiteralPath -eq $targetPath) {
        if (-not $scenario.InLease -or $scenario.Present) { throw 'Storage deletion ran before leased VM absence.' }
        $scenario.Mutations++
        if ($scenario.RemoveFilesFailure) { throw 'Fixture file cleanup failure.' }
    }
    Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
}
function Stop-VM { throw 'Deletion must never power off a VM.' }
function Stop-Process { throw 'Deletion must never kill a process.' }

function Seal-LifecycleInputs {
    $inventory=Join-Path $jobRoot 'redaction-inputs.json'
    if(Test-Path -LiteralPath $inventory){Remove-Item -LiteralPath $inventory -Force}
    $paths=[pscustomobject]@{RuntimeRoot=$runtimeRoot}
    & $sealCommand
}

function Reset-LifecycleFixture {
    param([string]$Prefix = 'FIX-')

    $null = [IO.Directory]::CreateDirectory($targetPath)
    $null = [IO.Directory]::CreateDirectory($otherPath)
    [IO.File]::WriteAllText($targetDisk, 'target disk fixture')
    [IO.File]::WriteAllText($targetDiff, 'target checkpoint fixture')
    [IO.File]::WriteAllText($otherDisk, 'preserved disk fixture')
    [IO.File]::WriteAllText((Join-Path $targetPath 'shared.iso'), 'media fixture')
    [IO.File]::WriteAllText((Join-Path $targetPath 'shared.vfd'), 'floppy fixture')
    [IO.File]::WriteAllText((Join-Path $fixture 'external.iso'), 'external media fixture')
    $scenario.Clear()
    foreach ($entry in @{
            Present = $true; Detached = $false; InLease = $false; Mutations = 0; VmReads = 0; WrapperCalls = 0
            SharedCheckpoint = $false; VhdFailure = $false; Cycle = $false; RemoveVmFailure = $false
            RemoveFilesFailure = $false; LeaseHeld = $false; Race = ''; Rebooted = $false
            SharedMediaKind = ''; SharedMediaSnapshot = $false; OwnExternalDvd = $false; ResultWriteFailure = $false
            ForeignSnapshotField = ''; OwnSnapshotField = ''; SnapshotLocation = ''; UnknownSnapshotStorage = $false
            LateFailure = ''
            TargetDisk = $targetDiff; OtherDisk = $otherDisk; OtherBase = 1000
        }.GetEnumerator()) { $scenario[$entry.Key] = $entry.Value }
    $scenario.VM = [pscustomobject]@{
        Id = $vmId; Name = ($Prefix + 'MCPTEST1'); State = 'Off'; Path = $targetPath; Generation = 2
        CheckpointFileLocation = $targetPath; SmartPagingFilePath = $targetPath; Uptime = [timespan]::Zero
        Notes = (@{ role='DomainMember'; domain='fixture.test'; operatingSystem='Server 2025'; inProgress=$false } | ConvertTo-Json -Compress)
    }
    $scenario.Other = [pscustomobject]@{
        Id = $otherId; Name = 'FIX-OLD'; State = 'Running'; Path = $otherPath; Generation = 2
        CheckpointFileLocation = $otherPath; SmartPagingFilePath = $otherPath; Uptime = [timespan]::FromSeconds(1000)
    }
    $configuration = @{
        vmOptions = @{ domainName='fixture.test'; prefix=$Prefix; basePath=(Join-Path $fixture 'vms') }
        virtualMachines = @(@{ vmName='MCPTEST1'; role='DomainMember'; operatingSystem='Server 2025' })
    }
    Write-MemLabsControlJson -Path $configPath -Value $configuration
    Write-MemLabsControlJson -Path (Join-Path $jobRoot 'progress.json') -Value @{
        stage='Completed and verified'; phase=11; domain='fixture.test'; vmName=($Prefix + 'MCPTEST1')
    }
    Write-MemLabsControlJson -Path (Join-Path $jobRoot 'ownership.json') -Value @{
        SchemaVersion=1; OperationId=$origin.ToString('D'); VmId=$vmId.ToString('D'); Name=($Prefix + 'MCPTEST1'); Domain='fixture.test'
        ConfigurationHash=(Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash
        ApprovalMode='CreatedUnderLease'; InitialTargetAbsent=$true
    }
}

try {
    foreach ($directory in @((Split-Path -Parent $configPath),(Join-Path $jobRoot 'vmbuild\logs'),
            (Join-Path $jobRoot 'vmbuild\cache'),(Join-Path $package 'deployment\vmbuild\common'))) {
        $null = [IO.Directory]::CreateDirectory($directory)
    }
    $coordinatorFixture = @'
[CmdletBinding()]
param($Mode,$Intent,$TargetType,$Target,$SessionId,[switch]$AcknowledgeDestructive,$ExpectedLoss,$RecoveryPath,
    [scriptblock]$Operation,[scriptblock]$Postcondition,[scriptblock]$FailureDiagnostics)
$scenario.WrapperCalls++
if ($Mode -cne 'Destructive' -or $TargetType -cne 'HostResource' -or $Target.Count -ne 1 -or
    $Target[0] -cne "VM:$($vmId.ToString('D'))" -or -not $AcknowledgeDestructive -or -not $ExpectedLoss -or
    -not $RecoveryPath -or -not $SessionId.StartsWith('mcp-') -or -not $Intent) { throw 'Missing destructive coordination contract.' }
if ($scenario.LeaseHeld) { throw 'Fixture lease held by another operation.' }
$fixtureLease=[IO.File]::Open((Join-Path $fixture 'coordinator.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::Read)
$scenario.InLease = $true
try {
    if ($scenario.Race -eq 'identity') { $scenario.VM.Id = [guid]::NewGuid() }
    if ($scenario.Race -eq 'shared-parent') { $scenario.SharedCheckpoint = $true }
    if ($scenario.Race -eq 'shared-media') { $scenario.SharedMediaKind='dvd'; $scenario.SharedMediaSnapshot=$true }
    $null = & $Operation
    if ($scenario.LateFailure -eq 'BeforePostcondition') { throw 'Synthetic bookkeeping failure before postcondition' }
    if ($scenario.Race -eq 'reboot') {
        $scenario.Rebooted = $true
        $deleteContext.Clock = [pscustomobject]@{ Elapsed = [timespan]::FromSeconds(30) }
    }
    $checked = @(& $Postcondition)
    if ($checked.Count -ne 1 -or $checked[0] -isnot [bool] -or -not $checked[0]) { throw 'Fixture postcondition failed.' }
    if ($scenario.LateFailure) { throw "Synthetic bookkeeping failure at $($scenario.LateFailure)" }
    [pscustomobject]@{ OperationId='0123456789abcdef0123456789abcdef'; JournalPath='fixture-journal'; PostconditionPassed=$true }
}
catch {
    $_.Exception.Data['OperationId']='0123456789abcdef0123456789abcdef'
    $_.Exception.Data['JournalPath']='fixture-journal'
    $null = & $FailureDiagnostics
    throw
}
finally { $fixtureLease.Dispose(); $scenario.InLease = $false }
'@
    [IO.File]::WriteAllText((Join-Path $package 'Invoke-MemLabsLiveOperation.ps1'), $coordinatorFixture)
    foreach ($relative in @('Common.ps1','common\Common.Maintenance.ps1')) {
        $destination = Join-Path $package ('deployment\vmbuild\' + $relative)
        Copy-Item -LiteralPath (Join-Path $RootPath $relative) -Destination $destination -ErrorAction Stop
    }
    $sourceRepository=Join-Path $package 'deployment'
    $sourceVmBuild=Join-Path $sourceRepository 'vmbuild'
    foreach($relative in @('New-Lab.ps1','version.json','DSC\DSC.zip','genconfig.ps1','common\Common.Colors.ps1',
            'tools\Invoke-MemLabsLiveOperation.ps1','tools\Invoke-MemLabsMonitoredDeployment.ps1','tools\Invoke-MemLabsDeploymentChild.ps1')){
        $destination=Join-Path $sourceVmBuild $relative
        $null=[IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
        Copy-Item -LiteralPath (Join-Path $RootPath $relative) -Destination $destination -ErrorAction Stop
    }
    $git=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Git\cmd\git.exe'
    & $git -C $sourceRepository init --quiet
    if($LASTEXITCODE -ne 0){throw 'Cannot initialize the isolated diagnostic source repository.'}
    & $git -C $sourceRepository add -- vmbuild
    if($LASTEXITCODE -ne 0){throw 'Cannot stage the isolated diagnostic source inventory.'}
    $approvedSource=Get-MemLabsControlDeploymentSource -VmBuildRoot $sourceVmBuild
    Write-MemLabsControlJson -Path (Join-Path $package 'deployment\source-manifest.json') -Value @{
        files=@($approvedSource.Files|Select-Object Name,Hash,Length)
    }
    Assert-Lifecycle ('vmbuild/Common.ps1' -cin $approvedSource.Files.Name -and
        'vmbuild/common/Common.Maintenance.ps1' -cin $approvedSource.Files.Name -and $approvedSource.Inputs.Count -eq 0 -and
        (Get-MemLabsControlDiagnosticRedactors -PackagePath $package) -is [scriptblock]) 'Diagnostic redactors consume the real deployment producer namespace without hashing live media'
    $tokens=$null; $parseErrors=$null
    $runnerAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Invoke-ControlDeployment.ps1'),[ref]$tokens,[ref]$parseErrors)
    if($parseErrors.Count){throw 'The production deployment runner cannot be parsed.'}
    $workspaceSource=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Common.ControlDeployment.ps1'),[ref]$tokens,[ref]$parseErrors)
    if($parseErrors.Count){throw 'The shared deployment helpers cannot be parsed.'}
    $workspaceNodes=@($workspaceSource.FindAll({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'New-MemLabsControlDeploymentWorkspace'
    },$true))
    if($workspaceNodes.Count -ne 1){throw 'Expected one shared private workspace builder.'}
    $sealNodes=@($workspaceNodes[0].FindAll({param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Write-MemLabsControlRedactionInventory'
    },$true))
    $copyNodes=@($workspaceNodes[0].FindAll({param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Copy-Item' -and
        $node.Extent.Text.Contains("'config\' + `$file.Name")
    },$true))
    $startNodes=@($runnerAst.FindAll({param($node)
        $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Member.Value -ceq 'Start' -and $node.Expression.Extent.Text -ceq '[Diagnostics.Process]'
    },$true))
    $workspaceCalls=@($runnerAst.FindAll({param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'New-MemLabsControlDeploymentWorkspace'
    },$true))
    Assert-Lifecycle ($sealNodes.Count -eq 1 -and $copyNodes.Count -eq 1 -and $startNodes.Count -eq 1 -and $workspaceCalls.Count -eq 1 -and
        $copyNodes[0].Extent.EndOffset -lt $sealNodes[0].Extent.StartOffset -and
        $workspaceCalls[0].Extent.EndOffset -lt $startNodes[0].Extent.StartOffset) 'The shared production workspace seals all copied historical inputs before child provisioning starts'
    $sealCommand=[scriptblock]::Create($sealNodes[0].Extent.Text)
    Reset-LifecycleFixture
    $plan = Get-MemLabsControlDeletionPlan -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin
    Assert-Lifecycle ($plan.VM.Id -eq $vmId -and $plan.PreservedVms.Count -eq 1) 'A completed original MCP creation authorizes only its exact Off domain member'
    Assert-LifecycleThrows {
        Get-MemLabsControlOwnedDeploymentVmId -ClientSid $ownerSid -OperationId $origin -ExpectedName 'FIX-MCPTEST1' -Domain 'fixture.test'
    } 'Only a failed' 'Allowing completed creation receipts for deletion does not broaden resumption'

    foreach ($case in @('running','wrong-id','wrong-creation','changed-role','active-note','changed-config','external-disk',
            'shared-disk','shared-checkpoint-parent','shared-dvd','shared-checkpoint-dvd','shared-floppy','shared-checkpoint-floppy',
            'shared-directory','vhd-cycle','vhd-inspection','missing-receipt','different-owner')) {
        Reset-LifecycleFixture
        $arguments = @{ ClientSid=$ownerSid; VmId=$vmId; CreationOperationId=$origin }
        switch ($case) {
            'running' { $scenario.VM.State='Running' }
            'wrong-id' { $arguments.VmId=[guid]::NewGuid() }
            'wrong-creation' { $arguments.CreationOperationId=[guid]::NewGuid() }
            'changed-role' { $scenario.VM.Notes='{"role":"DC","domain":"fixture.test","operatingSystem":"Server 2025","inProgress":false}' }
            'active-note' { $scenario.VM.Notes='{"role":"DomainMember","domain":"fixture.test","operatingSystem":"Server 2025","inProgress":true}' }
            'changed-config' { [IO.File]::AppendAllText($configPath,' ') }
            'external-disk' { $scenario.TargetDisk=Join-Path $fixture 'external.vhdx' }
            'shared-disk' { $scenario.OtherDisk=$targetDisk }
            'shared-checkpoint-parent' { $scenario.SharedCheckpoint=$true }
            'shared-dvd' { $scenario.SharedMediaKind='dvd' }
            'shared-checkpoint-dvd' { $scenario.SharedMediaKind='dvd'; $scenario.SharedMediaSnapshot=$true }
            'shared-floppy' { $scenario.SharedMediaKind='floppy'; $scenario.Other.Generation=1 }
            'shared-checkpoint-floppy' { $scenario.SharedMediaKind='floppy'; $scenario.SharedMediaSnapshot=$true; $scenario.Other.Generation=1 }
            'shared-directory' { $scenario.Other.SmartPagingFilePath=$targetPath }
            'vhd-cycle' { $scenario.Cycle=$true }
            'vhd-inspection' { $scenario.VhdFailure=$true }
            'missing-receipt' { Remove-Item -LiteralPath (Join-Path $jobRoot 'ownership.json') -Force }
            'different-owner' { $arguments.ClientSid='S-1-5-18' }
        }
        Assert-LifecycleThrows { Get-MemLabsControlDeletionPlan @arguments } '.' "Deletion preflight rejects $case"
        Assert-Lifecycle ($scenario.Mutations -eq 0 -and (Test-Path -LiteralPath $targetDisk)) "$case cannot mutate a VM or its disks"
    }
    foreach ($field in @('Path','ConfigurationLocation','CheckpointFileLocation','SnapshotFileLocation','SmartPagingFilePath')) {
        foreach ($kind in @('foreign-equal','foreign-child','owned-external')) {
            Reset-LifecycleFixture
            if ($kind -eq 'owned-external') {
                $scenario.OwnSnapshotField = $field
                $scenario.SnapshotLocation = Join-Path $otherPath 'owned-snapshot'
            }
            else {
                $scenario.ForeignSnapshotField = $field
                $scenario.SnapshotLocation = if ($kind -eq 'foreign-equal') { $targetPath } else { Join-Path $targetPath 'foreign-snapshot' }
            }
            Assert-LifecycleThrows { Get-MemLabsControlDeletionPlan -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin } `
                'storage directory|configuration storage' "$kind checkpoint $field cannot widen deletion"
            Assert-Lifecycle ($scenario.Mutations -eq 0 -and $scenario.WrapperCalls -eq 0 -and (Test-Path -LiteralPath $targetDisk)) `
                "$kind checkpoint $field is rejected before any mutation or coordinator entry"
        }
    }
    Reset-LifecycleFixture
    $scenario.UnknownSnapshotStorage = $true
    Assert-LifecycleThrows { Get-MemLabsControlDeletionPlan -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin } `
        'could not be verified' 'Missing checkpoint storage evidence cannot authorize deletion'
    Assert-Lifecycle ($scenario.Mutations -eq 0) 'Unmeasured checkpoint storage makes no changes'
    $originalTargetPaths = @($targetPath, $targetDisk, $targetDiff)
    try {
        $targetPath = Join-Path $fixture 'vms\fixture.test\1-MCPTEST1'
        $targetDisk = Join-Path $targetPath 'os.vhdx'
        $targetDiff = Join-Path $targetPath 'os.avhdx'
        Reset-LifecycleFixture -Prefix '1-'
        $numericPlan = Get-MemLabsControlDeletionPlan -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin
        & {
            $controller = [pscustomobject]@{
                Id = [guid]::NewGuid(); Name = '1-DC1'; State = 'Running'; Uptime = [timespan]::FromSeconds(100)
                Path = (Join-Path $fixture 'vms\fixture.test\1-DC1')
                Notes = '{"role":"DC","domain":"fixture.test","prefix":"1-","network":"10.1.2.0","domainNetBiosName":"FIXTURE","adminName":"admin"}'
            }
            function Get-VM { [CmdletBinding()]param() $controller }
            function Get-VMSwitch { [CmdletBinding()]param($Name) [pscustomobject]@{ Name = $Name } }
            $creation = Get-MemLabsControlDomainMemberPlan -Domain 'fixture.test' -Name 'MCPTEST1'
            Assert-Lifecycle ($creation.Name -eq $numericPlan.Name -and $numericPlan.VM.Id -eq $vmId) `
                'A valid numeric domain prefix composes the same creation and sealed deletion identity'
        }
        Assert-Lifecycle ($scenario.Mutations -eq 0) 'Numeric-prefix authorization does not itself mutate a VM'
    }
    finally {
        $targetPath, $targetDisk, $targetDiff = $originalTargetPaths
        Reset-LifecycleFixture
    }
    Reset-LifecycleFixture
    $junction = Join-Path $targetPath 'foreign'
    $null = New-Item -ItemType Junction -Path $junction -Target $otherPath -ErrorAction Stop
    try {
        Assert-LifecycleThrows { Get-MemLabsControlDeletionPlan -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin } 'reparse' 'A nested junction cannot widen recursive deletion'
        Assert-Lifecycle (Test-Path -LiteralPath $otherDisk) 'Junction rejection preserves external storage'
    }
    finally { Remove-Item -LiteralPath $junction -Force }

    foreach ($case in @('success','lease-held','identity-race','shared-parent-race','shared-media-race','unregister-failure','files-failure','reboot')) {
        Reset-LifecycleFixture
        switch ($case) {
            'success' { $scenario.OwnExternalDvd=$true }
            'lease-held' { $scenario.LeaseHeld=$true }
            'identity-race' { $scenario.Race='identity' }
            'shared-parent-race' { $scenario.Race='shared-parent' }
            'shared-media-race' { $scenario.Race='shared-media' }
            'unregister-failure' { $scenario.RemoveVmFailure=$true }
            'files-failure' { $scenario.RemoveFilesFailure=$true }
            'reboot' { $scenario.Race='reboot'; $scenario.OtherBase=5-$watch.Elapsed.TotalSeconds }
        }
        $requestId = [guid]::NewGuid()
        $output = @(Invoke-MemLabsControlDeleteVm -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin -RequestId $requestId -PackagePath $package)
        Assert-Lifecycle ($output.Count -eq 1 -and $output[0].success -is [bool] -and $scenario.WrapperCalls -eq 1 -and -not $scenario.InLease) "$case preserves the single-result and complete destructive-lease contract"
        if ($case -eq 'success') {
            Assert-Lifecycle ($output[0].success -and $output[0].postconditionPassed -and $output[0].disksDeleted -and
                -not $scenario.Present -and -not (Test-Path -LiteralPath $targetPath) -and (Test-Path -LiteralPath $otherDisk) -and
                (Test-Path -LiteralPath (Join-Path $fixture 'external.iso'))) 'Successful deletion independently verifies VM/storage absence without touching another VM or external media'
        }
        else {
            Assert-Lifecycle (-not $output[0].success) "$case is never reported as a successful deletion"
            if ($case -in @('lease-held','identity-race','shared-parent-race','shared-media-race')) {
                Assert-Lifecycle ($scenario.Mutations -eq 0) "$case is rejected before the first mutation"
            }
            if ($case -eq 'unregister-failure') { Assert-Lifecycle (Test-Path -LiteralPath $targetDisk) 'Unregister failure cannot proceed to storage deletion' }
            if ($case -eq 'files-failure') { Assert-Lifecycle ($output[0].vmRemoved -and (Test-Path -LiteralPath $targetDisk)) 'Partial deletion identifies the removed VM and retains undeleted storage for recovery' }
        }
        $saved = Read-MemLabsControlPrivateJson -Path (Join-Path $runtimeRoot "Operations\$requestId\result.json") -Boundary $runtimeRoot
        Assert-Lifecycle ($saved.operationId -eq $requestId.ToString('D') -and $saved.result.success -eq $output[0].success) "$case retains a private, correlated deletion result"
        if ($case -eq 'success') { $successfulDeleteId=$requestId }
    }

    foreach ($partial in @($false,$true)) {
        Reset-LifecycleFixture
        $scenario.ResultWriteFailure=$true; $scenario.RemoveFilesFailure=$partial
        $requestId=[guid]::NewGuid()
        $records=@(Invoke-MemLabsControlDeleteVm -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin -RequestId $requestId -PackagePath $package)
        Assert-Lifecycle ($records.Count -eq 1 -and -not $records[0].success -and -not $records[0].resultRetained -and
            $records[0].code -eq 'ResultRetentionFailed' -and $records[0].retentionError -and $records[0].vmRemoved) "Result-write failure preserves one explicit failure envelope after partial=$partial deletion"
        Assert-Lifecycle ($records[0].mutationSucceeded -eq (-not $partial) -and
            $records[0].postconditionPassed -eq (-not $partial) -and
            $records[0].journalOperationId -eq '0123456789abcdef0123456789abcdef' -and
            $records[0].journalPath -eq 'fixture-journal') "Result-write failure retains the actual mutation outcome and journal correlation for partial=$partial"
        Assert-Lifecycle ((Test-Path -LiteralPath $targetPath) -eq $partial -and
            -not (Test-Path -LiteralPath (Join-Path $runtimeRoot "Operations\$requestId\result.json"))) "Retention failure neither rolls back deletion nor invents a saved result for partial=$partial"
        if ($partial) { Assert-Lifecycle ($records[0].mutationError -match 'file cleanup failure') 'The original partial-deletion error survives a second result-retention failure' }
        $unretainedDeleteId=$requestId
    }

    foreach($stage in @('BeforePostcondition','PostconditionChecked','OperationCompleted','LeaseReleased','ReleaseMetadata')){
        Reset-LifecycleFixture
        $scenario.LateFailure=$stage
        $requestId=[guid]::NewGuid()
        $late=@(Invoke-MemLabsControlDeleteVm -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin -RequestId $requestId -PackagePath $package)
        $measured=$stage -ne 'BeforePostcondition'
        Assert-Lifecycle ($late.Count -eq 1 -and -not $late[0].success -and $late[0].vmRemoved -and $late[0].disksDeleted -and
            $late[0].postconditionMeasured -eq $measured -and $late[0].postconditionPassed -eq $measured -and
            $late[0].mutationSucceeded -eq $measured -and -not $late[0].coordinationSucceeded) "$stage bookkeeping failure preserves measured physical outcomes without claiming overall success"
        $saved=Read-MemLabsControlPrivateJson -Path (Join-Path $runtimeRoot "Operations\$requestId\result.json") -Boundary $runtimeRoot
        Assert-Lifecycle ($saved.result.postconditionPassed -eq $measured -and $saved.result.mutationSucceeded -eq $measured -and
            $saved.result.journalOperationId -eq '0123456789abcdef0123456789abcdef') "$stage persists accurate physical facts and journal correlation"
        $released=[IO.File]::Open((Join-Path $fixture 'coordinator.lock'),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        try {Assert-Lifecycle (-not $scenario.InLease) "$stage releases its actual fixture lease handle before returning"} finally {$released.Dispose()}
    }
    Reset-LifecycleFixture
    $scenario.LateFailure='OperationCompleted';$scenario.ResultWriteFailure=$true
    $compound=@(Invoke-MemLabsControlDeleteVm -ClientSid $ownerSid -VmId $vmId -CreationOperationId $origin -RequestId ([guid]::NewGuid()) -PackagePath $package)
    Assert-Lifecycle ($compound.Count -eq 1 -and -not $compound[0].success -and $compound[0].code -eq 'ResultRetentionFailed' -and
        $compound[0].mutationSucceeded -and $compound[0].postconditionPassed -and -not $compound[0].coordinationSucceeded -and
        -not $compound[0].resultRetained -and $compound[0].coordinationError -and $compound[0].retentionError) 'Combined coordination and retention failures preserve verified deletion and both independent errors'

    Reset-LifecycleFixture
    $secret = 'SYNTHETIC_9f8''"<&\?/'
    [IO.File]::WriteAllText((Join-Path $jobRoot 'vmbuild\cache\vmbuildadmin.txt'),$secret)
    Write-MemLabsControlJson -Path (Join-Path $jobRoot 'vmbuild\config\_StorageConfig2026.1.json') -Value @{
        storageToken='sv=fixture&sig=STORAGE_SIGNATURE_LITERAL&sp=r'
    }
    Seal-LifecycleInputs
    Assert-LifecycleThrows {Write-MemLabsControlRedactionInventory -RuntimeRoot $runtimeRoot -JobRoot $jobRoot} 'already sealed' 'An incomplete historical job cannot silently regenerate its authoritative input inventory'
    $logPath = Join-Path $jobRoot 'vmbuild\logs\VMBuild.fixture.test.jsonl'
    $messages = @(
        @{ lvl='INFO'; msg='Ordinary provisioning progress' },
        @{ lvl='ERROR'; msg='Edge MSI failed with exit code 1618; another installation is in progress.' },
        @{ lvl='INFO'; msg='Edge MSI attempt completed; exit=1618.' },
        @{ lvl='WARN'; msg="Native assembly failed at Encrypt('$($secret.Replace("'","''"))', key)." },
        @{ lvl='ERROR'; msg='A download failed at https://example.invalid/a?sig=UNRELATED_SIGNED_URL_SECRET&sp=r' },
        @{ lvl='WARN'; msg='accountKey=UNRELATED_KEY_SECRET' },
        @{ lvl='ERROR'; msg='{"configuration":"PRIVATE_CONFIG_BLOB"}' },
        @{ lvl='WARN'; msg='The installer failed while processing STORAGE_SIGNATURE_LITERAL' }
    )
    $lines = for ($index=0; $index -lt $messages.Count; $index++) {
        @{ t=[datetimeoffset]::Parse('2026-11-25T18:17:16+05:30').AddSeconds($index).ToString('o'); lvl=$messages[$index].lvl
            comp='Start-VMFixesBatched'; msg=$messages[$index].msg } | ConvertTo-Json -Compress
    }
    [IO.File]::WriteAllText($logPath, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
    $state = [pscustomobject]@{ ClientSid=$ownerSid; PackagePath=$package; Active=$null; History=[ordered]@{} }
    $beforeVmReads=$scenario.VmReads
    $diagnostics = Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin -Limit 20
    $json = $diagnostics | ConvertTo-Json -Depth 8
    Assert-Lifecycle ($diagnostics.state -eq 'RetainedDiagnostics' -and $diagnostics.phase -eq 11 -and
        $diagnostics.events.Count -eq 7 -and $json -like '*1618*') 'Retained deployment diagnostics expose actionable errors without inventing a historical success'
    Assert-Lifecycle (@($diagnostics.events | Where-Object message -Like 'Edge MSI failed*')[0].timeUtc -eq '2026-11-25T12:47:17.0000000+00:00') 'Typed and offset JSON timestamps retain their actual instant'
    Assert-Lifecycle ($json -notmatch 'SYNTHETIC|STORAGE_SIGNATURE_LITERAL|UNRELATED_SIGNED_URL_SECRET|UNRELATED_KEY_SECRET|PRIVATE_CONFIG_BLOB' -and
        $diagnostics.sensitiveEventsOmitted -eq 2 -and -not $diagnostics.rawLogsReturned) 'Literal/escaped guest secrets, storage signatures, signed URLs and configuration blobs cannot escape diagnostics'
    Assert-Lifecycle ($scenario.VmReads -eq $beforeVmReads -and $scenario.Mutations -eq 0) 'Diagnostics never probes or mutates a live VM'
    $initializationLog=Join-Path $jobRoot 'vmbuild\logs\VMBuild.jsonl'
    $unapprovedLog=Join-Path $jobRoot 'vmbuild\logs\VMBuild-unapproved.jsonl'
    $initializationRow=@{t=[datetimeoffset]::UtcNow.ToString('o');lvl='ERROR';comp='Common';msg='WindowTitle initialization failed in the headless host'}|ConvertTo-Json -Compress
    $unapprovedRow=@{t=[datetimeoffset]::UtcNow.ToString('o');lvl='ERROR';comp='Other';msg='UNAPPROVED_LOG_FILENAME_CONTENT'}|ConvertTo-Json -Compress
    [IO.File]::WriteAllText($initializationLog,"$initializationRow`n")
    [IO.File]::WriteAllText($unapprovedLog,"$unapprovedRow`n")
    try {
        $initialization=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin -Limit 20
        Assert-Lifecycle (@($initialization.events|Where-Object message -Like 'WindowTitle initialization failed*').Count -eq 1 -and
            ($initialization|ConvertTo-Json -Depth 6) -notmatch 'UNAPPROVED_LOG_FILENAME_CONTENT' -and
            $initialization.bytesRead -le 128KB) 'Headless initialization failures from exact VMBuild.jsonl are visible through the same bounded/redacted MCP diagnostics without broadening filename access'
    }finally{
        Remove-Item -LiteralPath $initializationLog -Force
        Remove-Item -LiteralPath $unapprovedLog -Force
    }
    Remove-Item -LiteralPath (Join-Path $jobRoot 'redaction-inputs.json') -Force
    $legacy=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($legacy.redactionState -eq 'UnprovenInventory' -and $legacy.events.Count -eq 0 -and
        ($legacy|ConvertTo-Json -Depth 6) -notmatch 'SYNTHETIC|STORAGE_SIGNATURE_LITERAL') 'Legacy jobs without sealed inventories expose safe metadata rather than guessing which secret inputs originally existed'
    Seal-LifecycleInputs
    $state.Active=[pscustomobject]@{Id=$origin.ToString('D')}
    $limited=Invoke-MemLabsControlDispatch -State $state -Method diagnostics -Arguments @{operationId=$origin.ToString('D');limit=2}
    Assert-Lifecycle ($limited.state -eq 'Running' -and $limited.events.Count -eq 2 -and $limited.truncated) 'Read-only diagnostics remains available while busy and honors the requested event limit'
    $state.Active=$null
    $deleted=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $successfulDeleteId
    Assert-Lifecycle ($deleted.state -eq 'Succeeded' -and $deleted.events.Count -eq 0) 'A private deletion result remains diagnosable after in-memory history is lost'
    $unretained=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $unretainedDeleteId
    Assert-Lifecycle ($unretained.state -eq 'RetainedDiagnostics' -and $unretained.summary -match 'No final deletion result') 'A missing final result remains explicitly uncertain after worker restart'
    $publishingId=[guid]::NewGuid()
    $null=[IO.Directory]::CreateDirectory((Join-Path $runtimeRoot "Operations\$publishingId"))
    $state.Active=[pscustomobject]@{Id=$publishingId.ToString('D')}
    $publishing=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $publishingId
    Assert-Lifecycle ($publishing.state -eq 'Running' -and ($publishing.notices-join' ') -match 'has not been published') 'An active deletion remains diagnosable during atomic request-metadata publication'
    $state.Active=$null
    Assert-LifecycleThrows {Get-MemLabsControlOperationDiagnostics -State $state -OperationId $publishingId} 'No authenticated in-memory operation' 'An incomplete unknown directory cannot invent an authenticated diagnostic operation'
    Assert-LifecycleThrows {
        Get-MemLabsControlOperationDiagnostics -State $state -OperationId ([guid]::NewGuid())
    } 'No diagnostic operation' 'An unrelated operation ID cannot expose arbitrary private files'
    $state.ClientSid='S-1-5-18'
    Assert-LifecycleThrows { Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin } 'Wrong control owner' 'Diagnostic jobs cannot cross authenticated owners'
    $state.ClientSid=$ownerSid

    $normalLine=@{t=[datetimeoffset]::UtcNow.ToString('o');lvl='ERROR';comp='New-Lab';msg='Bounded safe failure'}|ConvertTo-Json -Compress
    $preamble=[Text.UTF8Encoding]::new($true).GetPreamble()
    [IO.File]::WriteAllBytes($logPath,($preamble+[Text.Encoding]::UTF8.GetBytes("$normalLine`n")))
    $bomLog=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($bomLog.events.Count -eq 1 -and $bomLog.events[0].message -ceq 'Bounded safe failure' -and
        $bomLog.bytesRead -le 64KB) 'A single standard UTF-8 BOM at file start is decoded like the actual Common initialization logger'
    [IO.File]::WriteAllBytes($logPath,([Text.Encoding]::UTF8.GetBytes("$normalLine`n")+$preamble+[Text.Encoding]::UTF8.GetBytes("$normalLine`n")))
    Assert-LifecycleThrows {Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin} 'malformed; raw text was withheld' 'An embedded BOM remains a malformed complete record rather than a permissive diagnostic fallback'
    [IO.File]::WriteAllBytes($logPath,($preamble+$preamble+[Text.Encoding]::UTF8.GetBytes("$normalLine`n")))
    Assert-LifecycleThrows {Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin} 'malformed; raw text was withheld' 'Duplicated leading BOMs are not silently stripped'
    [IO.File]::WriteAllText($logPath, ('x' * 70KB) + ' SECRET_AT_TRUNCATION_BOUNDARY' + "`n$normalLine`n" + '{"msg":"INCOMPLETE_SECRET', [Text.UTF8Encoding]::new($false))
    $bounded=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($bounded.bytesRead -eq 64KB -and $bounded.truncated -and $bounded.events.Count -eq 1 -and
        $bounded.events[0].message -eq 'Bounded safe failure' -and ($bounded|ConvertTo-Json -Depth 6) -notmatch 'SECRET') 'Byte bounds discard whole leading/trailing fragments before decoding or returning text'
    [IO.File]::WriteAllText($logPath, "MALFORMED_PRIVATE_CONTENT`n")
    Assert-LifecycleThrows { Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin } 'malformed; raw text was withheld' 'Malformed complete JSONL records fail explicitly without returning their private contents'
    [IO.File]::WriteAllText($logPath,"$normalLine`n")
    Remove-Item -LiteralPath (Join-Path $jobRoot 'vmbuild\cache\vmbuildadmin.txt') -Force
    $withheld=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($withheld.events.Count -eq 0 -and ($withheld.notices -join ' ') -match 'redaction material is unavailable') 'Missing historical credentials cause explicit withholding rather than unredacted fallback'
    [IO.File]::WriteAllText((Join-Path $jobRoot 'vmbuild\cache\vmbuildadmin.txt'),$secret)

    $partialPrefix='{"t":"2026-11-25T12:47:17Z","lvl":"ERROR","comp":"New-Lab","msg":"unfinished '
    $completeBytes=[Text.Encoding]::UTF8.GetBytes("$normalLine`n")
    $partialBytes=[Text.Encoding]::UTF8.GetBytes($partialPrefix) + [byte[]](0xE2,0x82)
    [IO.File]::WriteAllBytes($logPath,($completeBytes+$partialBytes))
    $partialTail=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($partialTail.events.Count -eq 1 -and $partialTail.truncated -and
        $partialTail.events[0].message -eq 'Bounded safe failure') 'An incomplete UTF-8 EOF is omitted before decoding while complete preceding records survive'
    $append=[IO.File]::Open($logPath,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::Read)
    try { $append.Write([byte[]](0xAC,0x22,0x7D,0x0A)) } finally { $append.Dispose() }
    $completedTail=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($completedTail.events.Count -eq 2 -and -not $completedTail.truncated -and
        @($completedTail.events | Where-Object message -Like 'unfinished *')[0].message.EndsWith([string][char]0x20AC)) 'Completing the same multibyte record makes it readable without losing prior evidence'
    [IO.File]::WriteAllBytes($logPath,[byte[]](0xE2,0x82))
    $solePartial=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($solePartial.events.Count -eq 0 -and $solePartial.truncated) 'A file containing only a partial UTF-8 record yields explicit truncation, not a decoder error'
    [IO.File]::WriteAllBytes($logPath,[byte[]](0xFF,0x0A))
    Assert-LifecycleThrows { Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin } 'invalid UTF-8; raw bytes were withheld' 'Invalid UTF-8 inside a complete record still fails closed'
    foreach ($length in @(479,480,481,900)) {
        $row=@{t=[datetimeoffset]::UtcNow.ToString('o');lvl='ERROR';comp='New-Lab';msg=('m'*$length)}|ConvertTo-Json -Compress
        [IO.File]::WriteAllText($logPath,"$row`n")
        $capped=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
        Assert-Lifecycle ($capped.events[0].message.Length -eq [math]::Min(480,$length) -and
            $capped.truncated -eq ($length -gt 480)) "The complete returned message, including any marker, honors 480 characters for input $length"
    }
    $surrogateMessage=('m'*467)+[char]0xD83D+[char]0xDE80+('m'*100)
    $row=@{t=[datetimeoffset]::UtcNow.ToString('o');lvl='ERROR';comp='New-Lab';msg=$surrogateMessage}|ConvertTo-Json -Compress
    [IO.File]::WriteAllText($logPath,"$row`n")
    $surrogate=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    $null=[Text.UTF8Encoding]::new($false,$true).GetBytes($surrogate.events[0].message)
    Assert-Lifecycle ($surrogate.events[0].message.Length -le 480 -and $surrogate.truncated) 'Message truncation never splits a surrogate pair or produces invalid response UTF-8'

    $storagePath=Join-Path $jobRoot 'vmbuild\config\_StorageConfig2026.1.json'
    $encodings=@('Aa%2FBb%2BCc%3D','Aa%2fBb%2bCc%3d','Aa%2fBb%2BCc%3d')
    $encodingCells=0
    foreach ($key in @('sig','token','key','access_token')) {
        foreach ($stored in $encodings) {
            Write-MemLabsControlJson -Path $storagePath -Value @{storageToken="sv=fixture&sig=SAFE_SIGNATURE&$key=$stored"}
            Seal-LifecycleInputs
            $forms=@('Aa/Bb+Cc=') + $encodings + @($encodings | ForEach-Object {"sv=fixture&sig=SAFE_SIGNATURE&$key=$_"})
            $rows=for($index=0;$index -lt $forms.Count;$index++){
                @{t=[datetimeoffset]::UtcNow.AddSeconds($index).ToString('o');lvl='ERROR';comp='New-Lab'
                    msg="An endpoint failed handling $($forms[$index])"}|ConvertTo-Json -Compress
            }
            [IO.File]::WriteAllText($logPath,(($rows-join"`n")+"`n"))
            $encoded=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin -Limit 20
            $leaks=@($encoded.events|Where-Object {$_.message -match 'Aa(?:/|%2[fF])Bb|SAFE_SIGNATURE'})
            Assert-Lifecycle ($encoded.events.Count -eq 7 -and $leaks.Count -eq 0 -and
                @($encoded.events|Where-Object message -NotLike '*[[]REDACTED[]]*').Count -eq 0) "Whole and fragment $key secrets remain redacted across stored percent-escape spelling $stored"
            $encodingCells += $forms.Count
        }
    }
    Assert-Lifecycle ($encodingCells -eq 84) 'The encoding matrix exercises decoded, whole-query and all percent-escape spellings without case-folding token letters'

    $unreservedSpellings=for($mask=0;$mask -lt 8;$mask++){
        '%41a'+$(if($mask-band1){'%2F'}else{'%2f'})+'Bb'+$(if($mask-band2){'%2B'}else{'%2b'})+'Cc'+$(if($mask-band4){'%3D'}else{'%3d'})
    }
    $unreservedCells=0
    foreach($key in @('sig','token','key','access_token')){
        foreach($stored in @($unreservedSpellings[0],'Aa/Bb+Cc=')){
            Write-MemLabsControlJson -Path $storagePath -Value @{storageToken="sv=fixture&sig=SAFE_SIGNATURE&$key=$stored"}
            Seal-LifecycleInputs
            $forms=@('Aa/Bb+Cc=')+@($unreservedSpellings)+@($unreservedSpellings|ForEach-Object{"sv=fixture&sig=SAFE_SIGNATURE&$key=$_"})
            $rows=for($index=0;$index -lt $forms.Count;$index++){
                @{t=[datetimeoffset]::UtcNow.AddSeconds($index).ToString('o');lvl='ERROR';comp='New-Lab'
                    msg="An endpoint failed handling $($forms[$index])"}|ConvertTo-Json -Compress
            }
            [IO.File]::WriteAllText($logPath,(($rows-join"`n")+"`n"))
            Write-MemLabsControlJson -Path (Join-Path $jobRoot 'progress.json') -Value @{
                stage="Failed handling $($unreservedSpellings[-1])";phase=10;domain='fixture.test';vmName='FIX-MCPTEST1'
            }
            $state.History[$origin.ToString('D')]=[pscustomobject]@{state='Failed';result=[pscustomobject]@{
                success=$false;error="Failed handling $($unreservedSpellings[3])";retentionError="Could not retain $($unreservedSpellings[5])"
            }}
            try{
                $encoded=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin -Limit 20
                Assert-Lifecycle ($encoded.events.Count -eq 17 -and
                    ($encoded|ConvertTo-Json -Depth 6) -notmatch '(?:%41a|Aa)(?:/|%2[fF])Bb|SAFE_SIGNATURE') "Escaped-unreserved $key spellings are redacted across events, summaries and retention notices when stored as $stored"
                $unreservedCells+=$forms.Count+2
            }finally{$state.History.Clear()}
        }
    }
    Assert-Lifecycle ($unreservedCells -eq 152) 'The terminal URI matrix covers raw and over-encoded stored values against every escape-hex spelling and private-text channel'

    $currentSecrets=Join-Path $runtimeRoot 'Secrets'
    $null=[IO.Directory]::CreateDirectory((Join-Path $currentSecrets 'config'))
    [IO.File]::WriteAllText((Join-Path $currentSecrets 'vmbuildadmin.txt'),'CURRENT_ONLY_GUEST')
    Write-MemLabsControlJson -Path (Join-Path $currentSecrets 'config\_StorageConfig2027.1.json') -Value @{storageToken='sv=fixture&sig=CURRENT_ONLY_STORAGE'}
    foreach($case in @('complete','case-insensitive-token','missing-password','empty-password','blank-password','missing-storage','empty-storage','blank-token','missing-signature')){
        [IO.File]::WriteAllText((Join-Path $jobRoot 'vmbuild\cache\vmbuildadmin.txt'),'LEGACY_ONLY_GUEST')
        Write-MemLabsControlJson -Path $storagePath -Value @{storageToken='sv=fixture&sig=LEGACY_ONLY_STORAGE'}
        if($case -eq 'case-insensitive-token'){Write-MemLabsControlJson -Path $storagePath -Value @{StorageToken='sv=fixture&sig=LEGACY_ONLY_STORAGE'}}
        Seal-LifecycleInputs
        switch($case){
            'missing-password' {Remove-Item -LiteralPath (Join-Path $jobRoot 'vmbuild\cache\vmbuildadmin.txt') -Force}
            'empty-password' {[IO.File]::WriteAllText((Join-Path $jobRoot 'vmbuild\cache\vmbuildadmin.txt'),'')}
            'blank-password' {[IO.File]::WriteAllText((Join-Path $jobRoot 'vmbuild\cache\vmbuildadmin.txt')," `t`r`n")}
            'missing-storage' {Remove-Item -LiteralPath $storagePath -Force}
            'empty-storage' {Write-MemLabsControlJson -Path $storagePath -Value @{}}
            'blank-token' {Write-MemLabsControlJson -Path $storagePath -Value @{storageToken=' '}}
            'missing-signature' {Write-MemLabsControlJson -Path $storagePath -Value @{storageToken='sv=fixture&sp=r'}}
        }
        $rows=foreach($oldSecret in @('LEGACY_ONLY_GUEST','LEGACY_ONLY_STORAGE')){
            @{t=[datetimeoffset]::UtcNow.ToString('o');lvl='ERROR';comp='New-Lab';msg="A native call failed at $oldSecret"}|ConvertTo-Json -Compress
        }
        [IO.File]::WriteAllText($logPath,(($rows-join"`n")+"`n"))
        Write-MemLabsControlJson -Path (Join-Path $jobRoot 'progress.json') -Value @{
            stage='Failed processing LEGACY_ONLY_GUEST and LEGACY_ONLY_STORAGE'
            phase=10; domain='fixture.test'; vmName='FIX-MCPTEST1'
        }
        $material=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
        Assert-Lifecycle (($material|ConvertTo-Json -Depth 6) -notmatch 'LEGACY_ONLY_' -and
            $material.events.Count -eq $(if($case -in @('complete','case-insensitive-token')){2}else{0})) "$case historical redaction material cannot fall back to rotated current secrets"
        if($case -notin @('complete','case-insensitive-token')){
            Assert-Lifecycle (($material.notices-join' ') -match 'unavailable or unusable') "$case historical-material withholding is explicit"
        }
        $state.History[$origin.ToString('D')]=[pscustomobject]@{
            state='Failed'
            result=[pscustomobject]@{
                success=$false; error='Failed processing LEGACY_ONLY_GUEST and LEGACY_ONLY_STORAGE'
                retentionError='Could not retain LEGACY_ONLY_GUEST and LEGACY_ONLY_STORAGE'
            }
        }
        try {
            $metadata=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
            Assert-Lifecycle (($metadata|ConvertTo-Json -Depth 6) -notmatch 'LEGACY_ONLY_' -and $metadata.state -eq 'Failed') "$case historical-material policy protects completion summaries and retention notices, not just log events"
        }
        finally { $state.History.Clear() }
        $deleteResultPath=Join-Path $runtimeRoot "Operations\$successfulDeleteId\result.json"
        $deleteMetadata=Read-MemLabsControlPrivateJson -Path $deleteResultPath -Boundary $runtimeRoot
        $deleteMetadata.result.success=$false; $deleteMetadata.result.code='ResultRetentionFailed'
        $deleteMetadata.result.resultRetained=$false
        $deleteMetadata.result.error='Failed processing LEGACY_ONLY_GUEST and LEGACY_ONLY_STORAGE'
        $deleteMetadata.result.retentionError='Could not retain LEGACY_ONLY_GUEST and LEGACY_ONLY_STORAGE'
        Write-MemLabsControlJson -Path $deleteResultPath -Value $deleteMetadata
        $deleteDiagnostic=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $successfulDeleteId
        Assert-Lifecycle (($deleteDiagnostic|ConvertTo-Json -Depth 6) -notmatch 'LEGACY_ONLY_' -and
            $deleteDiagnostic.outcome.vmRemoved -and $deleteDiagnostic.outcome.mutationSucceeded -and
            $deleteDiagnostic.outcome.postconditionPassed -and $deleteDiagnostic.outcome.code -eq 'ResultRetentionFailed') "$case deletion diagnostics use the original creation's historical material or withhold text while preserving typed physical outcomes"
    }
    [IO.File]::WriteAllText($storagePath,'')
    $emptyHistorical=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin
    Assert-Lifecycle ($emptyHistorical.redactionState -eq 'UnprovenInventory' -and
        ($emptyHistorical|ConvertTo-Json -Depth 6) -notmatch 'LEGACY_ONLY_') 'A zero-byte historical storage file invalidates its sealed proof without exposing any private text'
    Write-MemLabsControlJson -Path $storagePath -Value @{storageToken='sv=fixture&sig=LEGACY_ONLY_STORAGE'}
    $secondStorage=Join-Path $jobRoot 'vmbuild\config\_StorageConfig2025.1.json'
    $extraStorage=Join-Path $jobRoot 'vmbuild\config\_StorageConfig2024.1.json'
    Write-MemLabsControlJson -Path $storagePath -Value @{storageToken='sv=fixture&sig=FIRST_HISTORICAL_ONLY'}
    Write-MemLabsControlJson -Path $secondStorage -Value @{storageToken='sv=fixture&sig=SECOND_HISTORICAL_ONLY'}
    Seal-LifecycleInputs
    $firstBytes=[IO.File]::ReadAllBytes($storagePath)
    $secondBytes=[IO.File]::ReadAllBytes($secondStorage)
    $inventoryPath=Join-Path $jobRoot 'redaction-inputs.json'
    $inventoryBytes=[IO.File]::ReadAllBytes($inventoryPath)
    foreach($case in @('complete','remove-first','remove-second','remove-both','changed-first','added-config','renamed-config','missing-inventory','wrong-inventory-job','recovered')){
        [IO.File]::WriteAllBytes($storagePath,$firstBytes)
        [IO.File]::WriteAllBytes($secondStorage,$secondBytes)
        [IO.File]::WriteAllBytes($inventoryPath,$inventoryBytes)
        if(Test-Path -LiteralPath $extraStorage){Remove-Item -LiteralPath $extraStorage -Force}
        switch($case){
            'remove-first' {Remove-Item -LiteralPath $storagePath -Force}
            'remove-second' {Remove-Item -LiteralPath $secondStorage -Force}
            'remove-both' {Remove-Item -LiteralPath $storagePath -Force;Remove-Item -LiteralPath $secondStorage -Force}
            'changed-first' {[IO.File]::AppendAllText($storagePath,' ')}
            'added-config' {Write-MemLabsControlJson -Path $extraStorage -Value @{storageToken='sv=fixture&sig=UNAPPROVED_EXTRA'}}
            'renamed-config' {[IO.File]::Move($secondStorage,$extraStorage)}
            'missing-inventory' {Remove-Item -LiteralPath $inventoryPath -Force}
            'wrong-inventory-job' {
                $wrong=Read-MemLabsControlPrivateJson -Path $inventoryPath -Boundary $runtimeRoot
                $wrong.operationId=[guid]::NewGuid().ToString('D')
                Write-MemLabsControlJson -Path $inventoryPath -Value $wrong
            }
        }
        $privateMessage='Historical failure at FIRST_HISTORICAL_ONLY and SECOND_HISTORICAL_ONLY'
        Write-MemLabsControlJson -Path (Join-Path $jobRoot 'progress.json') -Value @{
            stage=$privateMessage;phase=10;domain='fixture.test';vmName='FIX-MCPTEST1'
        }
        $rows=foreach($oldSecret in @('FIRST_HISTORICAL_ONLY','SECOND_HISTORICAL_ONLY')){
            @{t=[datetimeoffset]::UtcNow.ToString('o');lvl='ERROR';comp='New-Lab';msg="Native failure at $oldSecret"}|ConvertTo-Json -Compress
        }
        [IO.File]::WriteAllText($logPath,(($rows-join"`n")+"`n"))
        $state.History[$origin.ToString('D')]=[pscustomobject]@{state='Failed';result=[pscustomobject]@{
            success=$false;error=$privateMessage;retentionError=$privateMessage
        }}
        try{$multi=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin}finally{$state.History.Clear()}
        $expected=$case -in @('complete','recovered')
        Assert-Lifecycle (($multi|ConvertTo-Json -Depth 6) -notmatch 'FIRST_HISTORICAL_ONLY|SECOND_HISTORICAL_ONLY' -and
            $multi.events.Count -eq $(if($expected){2}else{0}) -and
            $multi.redactionState -eq $(if($expected){'Verified'}else{'UnprovenInventory'})) "Multi-config $case cannot hide a missing or changed original input behind another valid configuration"
        $deleteMetadata=Read-MemLabsControlPrivateJson -Path $deleteResultPath -Boundary $runtimeRoot
        $deleteMetadata.result.error=$privateMessage;$deleteMetadata.result.retentionError=$privateMessage
        Write-MemLabsControlJson -Path $deleteResultPath -Value $deleteMetadata
        $multiDelete=Get-MemLabsControlOperationDiagnostics -State $state -OperationId $successfulDeleteId
        Assert-Lifecycle (($multiDelete|ConvertTo-Json -Depth 6) -notmatch 'FIRST_HISTORICAL_ONLY|SECOND_HISTORICAL_ONLY' -and
            $multiDelete.outcome.vmRemoved -and $multiDelete.outcome.postconditionPassed) "Multi-config $case deletion diagnostics retain physical flags but no historical plaintext"
        if(-not $expected){Assert-Lifecycle (($multi.notices-join' ') -match 'withheld') "Multi-config $case withholding is explicit"}
    }
    $redactor=Join-Path $package 'deployment\vmbuild\common\Common.Maintenance.ps1'
    [IO.File]::AppendAllText($redactor,"`n# changed after approval")
    Assert-LifecycleThrows { Get-MemLabsControlOperationDiagnostics -State $state -OperationId $origin } 'integrity verification' 'Shared redaction helpers must match the administrator-approved snapshot'
    Assert-Lifecycle ($protectedReads.Count -gt 0) 'Private metadata, secrets and redaction source are checked through the protected-path boundary'
    Write-Output "PASS: Test-CopilotControlLifecycle ($assertions assertions; isolated VM/file fixtures; no live lab operations)"
}
finally {
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction Stop
}
