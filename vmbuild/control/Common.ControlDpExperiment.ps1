function Write-MemLabsControlDpRecord {
    param([Parameter(Mandatory)][string]$Path,[Parameter(Mandatory)]$Value)

    Assert-MemLabsControlNoReparsePoint -Path $Path
    Assert-MemLabsControlProtectedPath -Path (Split-Path -Parent $Path) -Boundary (Split-Path -Parent $Path)
    $bytes=[Text.UTF8Encoding]::new($false).GetBytes(($Value|ConvertTo-Json -Depth 20 -Compress))
    $temporary=$Path+'.pending-'+[guid]::NewGuid().ToString('N')+'.tmp'
    $failure=$null
    try {
        $stream=[IO.File]::Open($temporary,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try { $stream.Write($bytes,0,$bytes.Length);$stream.Flush($true) }
        finally { $stream.Dispose() }
        [IO.File]::Move($temporary,$Path)
    }
    catch {$failure=$_;throw}
    finally {
        try {if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }}
        catch {if($failure){$failure.Exception.Data['PendingRecordCleanupError']=$_.Exception.GetType().FullName}else{throw}}
    }
}

function Get-MemLabsControlDpSystemProbeHelper {
    param([Parameter(Mandatory)][string]$PackagePath,[ValidateSet('SystemProbe','DnsRecord')][string]$Kind='SystemProbe')

    $receipt=Read-MemLabsControlPrivateJson -Path (Join-Path $PackagePath 'package.json') -Boundary $PackagePath
    $source=Join-Path $PackagePath 'deployment'
    $manifest=Read-MemLabsControlPrivateJson -Path (Join-Path $source 'source-manifest.json') -Boundary $PackagePath -MaximumBytes 2MB
    if($manifest.hash -cne $receipt.deploymentHash -or
        (Get-MemLabsControlDeploymentFingerprint -Files @($manifest.files) -Inputs @($manifest.inputs)) -cne $receipt.deploymentHash){
        throw 'The SYSTEM probe helper is not bound to the approved deployment release.'
    }
    $entries=@($manifest.files|Where-Object Name -CEQ 'vmbuild/common/Common.Validation.Functional.ps1')
    if($entries.Count -ne 1){throw 'The approved native SYSTEM probe source is missing or ambiguous.'}
    $path=Join-Path $source $entries[0].Name.Replace('/','\')
    Assert-MemLabsControlProtectedPath -Path $path -Boundary $PackagePath
    if((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $entries[0].Hash){
        throw 'The approved native SYSTEM probe helper changed.'
    }
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'The approved native SYSTEM probe source did not parse.'}
    if($Kind -ceq 'DnsRecord'){
        $assignments=@($ast.FindAll({param($n)
            $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$reconcileDnsARecord'
        },$true))
        if($assignments.Count -ne 1){throw 'The approved native DNS reconciliation helper is missing or ambiguous.'}
        $blocks=@($assignments[0].Right.FindAll({param($n)$n -is [Management.Automation.Language.ScriptBlockExpressionAst]},$true))
        if($blocks.Count -lt 1){throw 'The approved native DNS reconciliation helper has no script body.'}
        $text=$blocks[0].ScriptBlock.Extent.Text
        return $text.Substring(1,$text.Length-2)
    }
    $nodes=@($ast.FindAll({param($n)
        $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Invoke-Phase11LocalSystemProbe'
    },$true))
    if($nodes.Count -ne 1){throw 'The approved native SYSTEM probe helper is missing or ambiguous.'}
    return $nodes[0].Extent.Text
}

function Get-MemLabsControlDpPressureBytes {
    param([Parameter(Mandatory)][long]$FreeBytes,[long]$ExistingAllocatedBytes=0,[switch]$Placement)

    if ($ExistingAllocatedBytes -ne 0) { throw 'Existing filler must be recovered before another allocation.' }
    $target=if($Placement){768MB}else{192MB}
    $bytes=[long]([math]::Floor(($FreeBytes-$target)/4096)*4096)
    if ($bytes -lt 1MB -or $bytes -gt 2GB) { throw 'The measured F: headroom cannot meet the fixed pressure target within the aggregate 2GiB cap.' }
    return $bytes
}

function Get-MemLabsControlDpReference {
    param([Parameter(Mandatory)][string]$ClientSid,[Parameter(Mandatory)][guid]$ReferenceOperationId,
        [Parameter(Mandatory)][string]$Step)

    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $referenceRoot=Join-Path $paths.RuntimeRoot ("Deployments\$($ReferenceOperationId.ToString('D'))")
    $experiment=$null
    if ($Step -ceq 'Prepare') {
        $verificationId=$ReferenceOperationId
    }
    else {
        $experiment=Read-MemLabsControlPrivateJson -Path (Join-Path $referenceRoot 'dp-experiment.json') -Boundary $paths.RuntimeRoot
        if ($experiment.schemaVersion -ne 1 -or $experiment.experimentId -cne $ReferenceOperationId.ToString('D') -or
            $experiment.recoveryStrategy -cne 'NoRestore' -or $experiment.fillerCapBytesPerFixture -ne 2GB -or
            $experiment.payloadBytes -ne 512MB -or @($experiment.vms).Count -ne 5 -or @($experiment.fixtures).Count -ne 3) {
            throw 'The private reference is not a bounded no-restore DP experiment.'
        }
        $verificationId=[guid]$experiment.verificationOperationId
    }
    if ($verificationId -eq [guid]::Empty) { throw 'A private fixture verification operation is required.' }
    $proofPath=Join-Path $paths.RuntimeRoot ("Deployments\$($verificationId.ToString('D'))\dp-fixtures.json")
    $proof=Read-MemLabsControlPrivateJson -Path $proofPath -Boundary $paths.RuntimeRoot
    if ($proof.schemaVersion -ne 1 -or $proof.verificationOperationId -cne $verificationId.ToString('D') -or
        $proof.profile -cne 'DpStaging2509Http' -or @($proof.fixtures).Count -ne 3) {
        throw 'The reference does not identify a privately verified DP fixture lab.'
    }
    $sourceId=[guid]$proof.operationId
    $retained=Get-MemLabsControlRetainedDpLabPlan -ClientSid $ClientSid -SourceOperationId $sourceId
    if ($proof.planId -cne $retained.Plan.PlanId -or $proof.configurationHash -cne $retained.Plan.ConfigurationHash -or
        $proof.domain -ine $retained.Plan.Configuration.vmOptions.domainName) { throw 'The fixture proof no longer binds the original private configuration.' }
    $proofHash=(Get-FileHash -LiteralPath $proofPath -Algorithm SHA256 -ErrorAction Stop).Hash
    if ($Step -ceq 'Prepare') {
        if ([datetime]::UtcNow-(Get-Item -LiteralPath $proofPath -ErrorAction Stop).LastWriteTimeUtc -gt [timespan]::FromMinutes(30)) {
            throw 'Fixture verification is stale. Run memlabs_verify_lab again before Prepare; do not redeploy.'
        }
    }
    elseif ($experiment.verificationHash -cne $proofHash -or $experiment.sourceOperationId -cne $sourceId.ToString('D')) {
        throw 'The immutable experiment/verification binding changed.'
    }
    return [pscustomobject]@{
        Paths=$paths;Retained=$retained;Proof=$proof;ProofHash=$proofHash;VerificationId=$verificationId
        SourceId=$sourceId;Experiment=$experiment;ExperimentRoot=$referenceRoot
    }
}

function Get-MemLabsControlRetainedDpOperation {
    param([Parameter(Mandatory)][string]$ClientSid,[Parameter(Mandatory)][guid]$OperationId)

    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $root=Join-Path $paths.RuntimeRoot ("Deployments\$($OperationId.ToString('D'))")
    $path=Join-Path $root 'dp-result.json'
    $failure=Join-Path $root 'dp-failure.json'
    if (Test-Path -LiteralPath $failure -ErrorAction Stop) { $path=$failure }
    elseif (-not(Test-Path -LiteralPath $path -ErrorAction Stop)) { return $null }
    $saved=Read-MemLabsControlPrivateJson -Path $path -Boundary $paths.RuntimeRoot -MaximumBytes 196608
    if ($saved.schemaVersion -ne 1 -or $saved.operationId -cne $OperationId.ToString('D') -or
        $saved.result.success -isnot [bool] -or $saved.result.operationId -cne $OperationId.ToString('D')) {
        throw 'The retained DP operation result is invalid.'
    }
    if ($saved.result.success) {
        $commit=Join-Path $root 'dp-finalized.json'
        if (-not(Test-Path -LiteralPath $commit -ErrorAction Stop)) {
            return [pscustomobject]@{
                operationId=$OperationId.ToString('D');state='Failed'
                result=@{success=$false;operationId=$OperationId.ToString('D');code='TerminalOutcomeUnverified';reproductionProved=$false}
            }
        }
        $finalized=Read-MemLabsControlPrivateJson -Path $commit -Boundary $paths.RuntimeRoot
        if ($finalized.operationId -cne $OperationId.ToString('D') -or
            $finalized.resultHash -cne (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash) {
            throw 'The outer worker did not finalize these exact outcome bytes.'
        }
    }
    return [pscustomobject]@{
        operationId=$OperationId.ToString('D');state=$(if($saved.result.success){'Succeeded'}else{'Failed'});result=$saved.result
    }
}

function Add-MemLabsControlDpRecoveryMetadata {
    param([Parameter(Mandatory)]$Outcome,[Parameter(Mandatory)][object[]]$Sources)

    foreach($name in @('experimentId','step','stage','mutationStarted','postconditionMeasured','postconditionPassed','journalOperationId','journalPath')){
        if($Outcome.PSObject.Properties[$name]){continue}
        foreach($source in $Sources){
            if($null -eq $source){continue}
            if($source -is [Collections.IDictionary]){
                if(-not$source.Contains($name)){continue}
                $value=$source[$name]
            }
            else{
                $property=$source.PSObject.Properties[$name]
                if(-not$property){continue}
                $value=$property.Value
            }
            $Outcome|Add-Member -NotePropertyName $name -NotePropertyValue $value
            break
        }
    }
}

function Save-MemLabsControlDpTerminalOutcome {
    param([Parameter(Mandatory)][string]$ClientSid,[Parameter(Mandatory)][guid]$OperationId,[Parameter(Mandatory)]$Completion)

    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $root=Join-Path $paths.RuntimeRoot ("Deployments\$($OperationId.ToString('D'))")
    $terminal=$Completion;$candidate=$null
    try {
        New-MemLabsControlPrivateDirectory -Path $root
        if ($Completion.success) {
            $candidate=Read-MemLabsControlPrivateJson -Path (Join-Path $root 'dp-candidate.json') -Boundary $paths.RuntimeRoot -MaximumBytes 196608
            if ($candidate.schemaVersion -ne 1 -or (Test-Path -LiteralPath (Join-Path $root 'dp-candidate-failure.json') -ErrorAction Stop) -or
                $Completion.operationId -cne $OperationId.ToString('D') -or $candidate.operationId -cne $OperationId.ToString('D') -or
                $candidate.result.experimentId -cne $Completion.experimentId -or $candidate.result.step -cne $Completion.step -or $candidate.result.success -ne $true -or
                $candidate.result.postconditionMeasured -ne $true -or $candidate.result.postconditionPassed -ne $true) {
                throw 'The outer completion has no matching independently measured private candidate.'
            }
            $path=Join-Path $root 'dp-result.json'
            $record=@{schemaVersion=1;operationId=$OperationId.ToString('D');result=$Completion}
            if([Text.Encoding]::UTF8.GetByteCount(($record|ConvertTo-Json -Depth 20 -Compress)) -gt 196608){
                throw 'The DP outcome exceeds its 192KiB record budget; the 256KiB control transport limit remains unchanged.'
            }
            Write-MemLabsControlDpRecord -Path $path -Value $record
            Write-MemLabsControlDpRecord -Path (Join-Path $root 'dp-finalized.json') -Value @{
                schemaVersion=1;operationId=$OperationId.ToString('D');resultHash=(Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
            }
        }
        else {
            $terminal=[pscustomobject]@{
                success=$false;operationId=$OperationId.ToString('D');code='DpCompletionRejected'
                error='The outer worker rejected this experiment completion. Inspect its protected diagnostics; do not replay the accepted operation.'
                reproductionProved=$false
            }
            Add-MemLabsControlDpRecoveryMetadata -Outcome $terminal -Sources @($Completion)
            $candidatePath=Join-Path $root 'dp-candidate.json'
            if(Test-Path -LiteralPath $candidatePath -ErrorAction Stop){
                $candidate=Read-MemLabsControlPrivateJson -Path $candidatePath -Boundary $paths.RuntimeRoot -MaximumBytes 196608
                if($candidate.operationId -cne $OperationId.ToString('D')){throw 'The rejected completion candidate has a different operation identity.'}
                Add-MemLabsControlDpRecoveryMetadata -Outcome $terminal -Sources @($candidate.result)
            }
            if($Completion.PSObject.Properties['error']){
                $logs=Join-Path $root 'vmbuild\logs'
                New-MemLabsControlPrivateDirectory -Path $logs
                $line=@{t=[datetime]::UtcNow.ToString('o');lvl='ERROR';comp='ControlDpCompletion';msg=[string]$Completion.error}|ConvertTo-Json -Compress
                [IO.File]::AppendAllText((Join-Path $logs 'VMBuild.control.jsonl'),$line+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
            }
            Write-MemLabsControlDpRecord -Path (Join-Path $root 'dp-failure.json') -Value @{
                schemaVersion=1;operationId=$OperationId.ToString('D');result=$terminal
            }
        }
    }
    catch {
        $finalizationFailure=$_
        $terminal=[pscustomobject]@{
            success=$false;operationId=$OperationId.ToString('D');code='ResultRetentionFailed'
            error='The outer worker could not durably finalize the experiment outcome. Do not replay; inspect its exact operation and cleanup ledger.'
            reproductionProved=$false;retentionErrorType=$_.Exception.GetType().FullName
        }
        Add-MemLabsControlDpRecoveryMetadata -Outcome $terminal -Sources @($Completion)
        if($candidate){Add-MemLabsControlDpRecoveryMetadata -Outcome $terminal -Sources @($candidate.result)}
        try {
            $logs=Join-Path $root 'vmbuild\logs'
            New-MemLabsControlPrivateDirectory -Path $logs
            $line=@{
                t=[datetime]::UtcNow.ToString('o');lvl='ERROR';comp='ControlDpFinalization';msg=$finalizationFailure.Exception.Message
                errorType=$finalizationFailure.Exception.GetType().FullName
            }|ConvertTo-Json -Compress
            [IO.File]::AppendAllText((Join-Path $logs 'VMBuild.control.jsonl'),$line+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
        }
        catch {$terminal|Add-Member -NotePropertyName diagnosticRetentionErrorType -NotePropertyValue $_.Exception.GetType().FullName}
        try {
            if (-not(Test-Path -LiteralPath (Join-Path $root 'dp-failure.json') -ErrorAction Stop)) {
                Write-MemLabsControlDpRecord -Path (Join-Path $root 'dp-failure.json') -Value @{
                    schemaVersion=1;operationId=$OperationId.ToString('D');result=$terminal
                }
            }
        }
        catch { $terminal.retentionErrorType=$_.Exception.GetType().FullName }
    }
    return $terminal
}

function Invoke-MemLabsControlDpGuestAction {
    param($Work)

    $ErrorActionPreference='Stop'
    $submissionState='NotSubmitted'
    try {
    foreach ($field in @('ExperimentId','ArtifactId','Token','RootToken')) {
        $id=[guid]::Empty
        if (-not [guid]::TryParseExact([string]$Work.$field,'D',[ref]$id) -or $id -eq [guid]::Empty) {
            throw 'A fixed guest operation has an invalid private artifact identity.'
        }
    }
    if ($Work.SiteCode -cnotmatch '^[A-Z][A-Z0-9]{2}$' -or $Work.TargetKind -cnotin @('Site','Fixture')) {
        throw 'Invalid closed DP guest target.'
    }
    function Assert-DpGuestPath {
        param([string]$Path)
        $cursor=[IO.Path]::GetFullPath($Path)
        while ($cursor) {
            if (Test-Path -LiteralPath $cursor -ErrorAction Stop) {
                if ((Get-Item -LiteralPath $cursor -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw 'A DP experiment path or parent is a reparse point.'
                }
            }
            $parent=[IO.Path]::GetDirectoryName($cursor)
            if ($parent -eq $cursor) { break }
            $cursor=$parent
        }
    }
    function Get-DpGuestVolume {
        param([string]$Letter)
        $volumes=@(Get-Volume -DriveLetter $Letter -ErrorAction Stop)
        $partitions=@(Get-Partition -DriveLetter $Letter -ErrorAction Stop)
        if ($volumes.Count -ne 1 -or $partitions.Count -ne 1) { throw 'The guest volume/partition identity is ambiguous.' }
        $disk=Get-Disk -Number $partitions[0].DiskNumber -ErrorAction Stop
        $os=(Get-Partition -DriveLetter C -ErrorAction Stop).DiskNumber
        $volume=$volumes[0]
        if ($volume.FileSystem -cne 'NTFS' -or -not $volume.UniqueId -or -not $disk.UniqueId) { throw 'An experiment volume has no exact NTFS disk/volume identity.' }
        if ($Letter -cne 'C') {
            $size=if($Letter -ceq 'F'){2GB}elseif($Letter -ceq 'G'){8GB}else{throw 'Only the dedicated F/G fixture disks are allowed.'}
            if ($disk.Size -ne $size -or $disk.Number -eq $os -or $disk.IsBoot -or $disk.IsSystem -or
                [string]$disk.BusType -cnotin @('SCSI','SAS')) { throw 'The fixture volume is not the exact dedicated non-OS bounded disk.' }
        }
        [pscustomobject]@{
            letter=$Letter;volumeUniqueId=[string]$volume.UniqueId;diskUniqueId=[string]$disk.UniqueId
            diskNumber=$disk.Number;diskSizeBytes=$disk.Size;volumeSizeBytes=$volume.Size;freeBytes=[long]$volume.SizeRemaining
            fileSystem=[string]$volume.FileSystem;osDiskNumber=$os;busType=[string]$disk.BusType
        }
    }
    function Assert-DpGuestVolumes {
        if ($Work.TargetKind -ceq 'Fixture') {
            $actual=@(Get-DpGuestVolume F;Get-DpGuestVolume G)
            if (@($Work.ExpectedVolumes).Count -ne 2 -or $actual[0].volumeUniqueId -ceq $actual[1].volumeUniqueId -or
                $actual[0].diskUniqueId -ceq $actual[1].diskUniqueId -or $actual[0].diskNumber -eq $actual[1].diskNumber) {
                throw 'Fixture F/G ownership is missing or not distinct.'
            }
            foreach ($volume in $actual) {
                $expected=@($Work.ExpectedVolumes|Where-Object letter -CEQ $volume.letter)
                if ($expected.Count -ne 1 -or $expected[0].volumeUniqueId -cne $volume.volumeUniqueId -or
                    $expected[0].diskUniqueId -cne $volume.diskUniqueId -or $expected[0].diskSizeBytes -ne $volume.diskSizeBytes -or
                    $expected[0].diskNumber -ne $volume.diskNumber -or $expected[0].volumeSizeBytes -ne $volume.volumeSizeBytes) {
                    throw 'The exact guest volume, disk, capacity or mount binding changed.'
                }
            }
            return $actual
        }
        $source=Get-DpGuestVolume C
        if ($Work.ExpectedSourceVolume -and ($source.volumeUniqueId -cne $Work.ExpectedSourceVolume.volumeUniqueId -or
                $source.diskUniqueId -cne $Work.ExpectedSourceVolume.diskUniqueId -or $source.diskNumber -ne $Work.ExpectedSourceVolume.diskNumber)) {
            throw 'The primary synthetic-source volume binding changed.'
        }
        return @($source)
    }
    function Initialize-DpGuestNative {
        if (-not ('MemLabs.DpExperiment.Native' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace MemLabs.DpExperiment {
    [StructLayout(LayoutKind.Sequential)]
    public struct FileInformation {
        public uint Attributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
        public uint VolumeSerial, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
    }
    public static class Native {
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        public static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError=true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetFileInformationByHandle(SafeFileHandle handle, out FileInformation information);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        public static extern uint GetCompressedFileSizeW(string path, out uint high);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool CreateDirectoryW(string path, IntPtr security);
    }
}
'@
        }
    }
    function New-DpGuestDirectory {
        param([string]$Path)
        Assert-DpGuestPath $Path
        Initialize-DpGuestNative
        if(-not[MemLabs.DpExperiment.Native]::CreateDirectoryW($Path,[IntPtr]::Zero)){
            throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error())
        }
    }
    function Get-DpGuestFileProof {
        param([string]$Path,[switch]$Hash)
        Assert-DpGuestPath $Path
        Initialize-DpGuestNative
        $handle=[MemLabs.DpExperiment.Native]::CreateFileW($Path,0,7,[IntPtr]::Zero,3,0x02000000,[IntPtr]::Zero)
        try {
            if ($handle.IsInvalid) { throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error()) }
            $info=New-Object MemLabs.DpExperiment.FileInformation
            if (-not [MemLabs.DpExperiment.Native]::GetFileInformationByHandle($handle,[ref]$info)) {
                throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error())
            }
        }
        finally { $handle.Dispose() }
        $directory=($info.Attributes -band 0x10)-ne0
        [long]$allocated=0
        if (-not $directory) {
            [uint32]$high=0
            $low=[MemLabs.DpExperiment.Native]::GetCompressedFileSizeW($Path,[ref]$high)
            if ($low -eq [uint32]::MaxValue) { throw [ComponentModel.Win32Exception]::new([Runtime.InteropServices.Marshal]::GetLastWin32Error()) }
            $allocated=([long]$high*4294967296)+$low
        }
        [pscustomobject]@{
            path=$Path;fileId=('{0:X8}:{1:X8}{2:X8}' -f $info.VolumeSerial,$info.IndexHigh,$info.IndexLow)
            length=([long]$info.SizeHigh*4294967296)+$info.SizeLow;allocatedBytes=$allocated;links=$info.Links
            attributes=$info.Attributes;directory=$directory
            hash=$(if($Hash -and -not $directory){(Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash}else{''})
        }
    }
    function Get-DpGuestHeader {
        [Text.Encoding]::ASCII.GetBytes("MemLabsDpStaging|$($Work.ExperimentId)|$($Work.ArtifactId)|$($Work.Token)`r`n")
    }
    function Assert-DpGuestFileOwner {
        param([string]$Path,[long]$MaximumBytes)
        $proof=Get-DpGuestFileProof $Path
        if ($proof.directory -or $proof.links -ne 1 -or ($proof.attributes -band (0x200-bor0x400-bor0x800-bor0x4000)) -ne 0 -or
            $proof.length -gt $MaximumBytes -or $proof.allocatedBytes -gt $MaximumBytes -or
            ($Work.ExpectedFileId -and $proof.fileId -cne $Work.ExpectedFileId)) { throw 'Synthetic file ownership, physical allocation or attributes changed.' }
        $header=Get-DpGuestHeader
        $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try {
            $bytes=[byte[]]::new($header.Length)
            $read=$stream.Read($bytes,0,$bytes.Length)
            if ($read -ne $header.Length -or [Convert]::ToBase64String($bytes) -cne [Convert]::ToBase64String($header)) {
                throw 'A private artifact intent does not match the actual file ownership token.'
            }
        }
        finally { $stream.Dispose() }
        return $proof
    }
    function Assert-DpGuestNoDedup {
        param([string]$Letter)
        $features=@(Get-WindowsFeature -Name FS-Data-Deduplication -ErrorAction Stop)
        if ($features.Count -ne 1 -or $null -eq $features[0].Installed) { throw 'Deduplication capability could not be independently observed.' }
        if ($features[0].Installed) {
            $rows=@(Get-DedupVolume -Volume ($Letter+':') -ErrorAction Stop)
            if (@($rows|Where-Object Enabled).Count) { throw 'Deduplication is enabled on a synthetic-content volume.' }
        }
    }
    $volumes=if($Work.Action -ceq 'FailureSnapshot'){@()}else{@(Assert-DpGuestVolumes)}
    $rootDrive=if($Work.TargetKind -ceq 'Site'){'C:'}else{'F:'}
    $root=Join-Path ($rootDrive+'\') ('MemLabs-DpStaging-'+$Work.ExperimentId)
    if ($Work.TargetKind -ceq 'Site') { $root=Join-Path 'C:\ProgramData' ('MemLabs-DpStaging-'+$Work.ExperimentId) }
    $ownerPath=Join-Path $root 'owner.txt'
    function Assert-DpGuestRoot {
        Assert-DpGuestPath $root
        $proof=Get-DpGuestFileProof $root
        if (-not $proof.directory -or ($Work.RootFileId -and $proof.fileId -cne $Work.RootFileId) -or
            [IO.File]::ReadAllText($ownerPath) -cne $Work.RootToken) { throw 'The run-owned root identity or private ownership token changed.' }
        return $proof
    }
    function Write-DpGuestPayload {
        param([string]$Path,[long]$Bytes)
        Assert-DpGuestPath $Path
        if (Test-Path -LiteralPath $Path -ErrorAction Stop) { throw 'A synthetic artifact path already exists; it will not be overwritten.' }
        $stream=[IO.File]::Open($Path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $random=[Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            $header=Get-DpGuestHeader
            $stream.Write($header,0,$header.Length)
            $buffer=[byte[]]::new(1MB)
            [long]$remaining=$Bytes-$header.Length
            while ($remaining -gt 0) {
                $random.GetBytes($buffer)
                $count=[int][math]::Min($remaining,$buffer.Length)
                $stream.Write($buffer,0,$count)
                $remaining-=$count
            }
            $stream.Flush($true)
        }
        finally { $random.Dispose();$stream.Dispose() }
        $proof=Assert-DpGuestFileOwner -Path $Path -MaximumBytes ([math]::Max(4096,$Bytes))
        if ($proof.length -ne $Bytes -or ($Bytes -ge 1MB -and $proof.allocatedBytes -lt $Bytes)) { throw 'Logical file length is not proof of the required real allocated bytes.' }
        return (Get-DpGuestFileProof -Path $Path -Hash)
    }
    function Get-DpGuestSite {
        $ns="root\SMS\site_$($Work.SiteCode)"
        $rows=@(Get-CimInstance -Namespace $ns -ClassName SMS_Site -Filter "SiteCode='$($Work.SiteCode)'" -ErrorAction Stop)
        if ($rows.Count -ne 1) { throw 'The site is not uniquely visible to the verified domain principal.' }
        $site=$rows[0]
        foreach ($field in @('Version','BuildNumber','Type','Status','Mode')) {
            if ($null -eq $site.$field -or $site.$field -is [array]) { throw 'A site verification field is missing or nonscalar.' }
        }
        $version=[version]$site.Version
        if ($version.Major -ne 5 -or $version.Minor -ne 0 -or $version.Build -ne 9141 -or
            $site.BuildNumber -ne 9141 -or $site.Type -ne 2 -or $site.Status -ne 1 -or $site.Mode -ne 0) {
            throw 'The tested site is not the original Active/Normal 9141-family HTTP primary.'
        }
        $roles=@(Get-CimInstance -Namespace $ns -ClassName SMS_SCI_SysResUse -Filter "SiteCode='$($Work.SiteCode)' AND (RoleName='SMS Distribution Point' OR RoleName='SMS Management Point')" -ErrorAction Stop)
        $local=@($roles|Where-Object { ([string]$_.NetworkOSPath).Trim('\').Split('.')[0] -ieq $env:COMPUTERNAME })
        if (@($local|Where-Object RoleName -CEQ 'SMS Management Point').Count -ne 1 -or
            @($local|Where-Object RoleName -CEQ 'SMS Distribution Point').Count -ne 1) { throw 'The primary normal MP/local DP is no longer intact.' }
        foreach ($role in $roles) {
            $fqdn=([string]$role.NetworkOSPath).Trim('\')
            if ($role -notin $local -and ($role.RoleName -cne 'SMS Distribution Point' -or
                $fqdn -inotmatch ('^(?:'+[regex]::Escape($Work.Prefix)+'(?:DPF|DPAUTO|DPG))\.'+[regex]::Escape($Work.Domain)+'$'))) {
                throw 'An unexpected site role invalidates the fixed lab comparison.'
            }
            $loaded=Get-CimInstance -InputObject $role -ErrorAction Stop
            $ssl=@($loaded.Props|Where-Object PropertyName -CEQ 'SslState')
            if ($ssl.Count -ne 1 -or $null -eq $ssl[0].Value -or [int]$ssl[0].Value -ne 0) { throw 'The tested primary/fixture roles no longer use HTTP.' }
        }
        $install=(Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\SMS\Setup' -ErrorAction Stop).'Installation Directory'
        if (-not $install) { throw 'The installed site path is unavailable.' }
        return [pscustomobject]@{siteCode=$Work.SiteCode;version=[string]$site.Version;build=[int]$site.BuildNumber;install=$install}
    }
    function Initialize-DpGuestModule {
        $site=Get-DpGuestSite
        $module=Join-Path $site.install 'AdminConsole\bin\ConfigurationManager.psd1'
        if (-not (Test-Path -LiteralPath $module -PathType Leaf -ErrorAction Stop)) { throw 'The installed ConfigurationManager module was not found at the measured site path.' }
        Import-Module -Name $module -ErrorAction Stop
        $drives=@(Get-PSDrive -PSProvider CMSite -ErrorAction Stop|Where-Object Name -CEQ $Work.SiteCode)
        if ($drives.Count -gt 1) { throw 'Ambiguous installed site drive.' }
        if ($drives.Count -eq 0) { $null=New-PSDrive -Name $Work.SiteCode -PSProvider CMSite -Root ($env:COMPUTERNAME+'.'+$Work.Domain) -ErrorAction Stop }
        Set-Location -LiteralPath ($Work.SiteCode+':\')
    }
    function Get-DpGuestRole {
        $ns="root\SMS\site_$($Work.SiteCode)"
        $roles=@(Get-CimInstance -Namespace $ns -ClassName SMS_SCI_SysResUse -Filter "SiteCode='$($Work.SiteCode)' AND RoleName='SMS Distribution Point'" -ErrorAction Stop|
                Where-Object { ([string]$_.NetworkOSPath).Trim('\') -ieq $Work.FixtureFqdn })
        if ($roles.Count -gt 1) { throw 'The exact fixture DP role is ambiguous.' }
        if ($roles.Count -eq 0) { return [pscustomobject]@{present=$false} }
        $role=Get-CimInstance -InputObject $roles[0] -ErrorAction Stop
        $strings=@{};$missing=[Collections.Generic.List[string]]::new()
        foreach ($name in @('DPDrive','DPShareDrive','AvailableContentLibDrivesList','AvailablePkgShareDrivesList','Version')) {
            $property=@($role.Props|Where-Object PropertyName -CEQ $name)
            if ($property.Count -ne 1 -or $null -eq $property[0].Value1) {$strings[$name]=$null;$missing.Add($name)}
            else{$strings[$name]=[string]$property[0].Value1}
        }
        $numbers=@{}
        foreach ($name in @('MinFreeSpace','IsPullDP','PreStagingAllowed','IsPXE','SslState')) {
            $property=@($role.Props|Where-Object PropertyName -CEQ $name)
            if ($property.Count -ne 1 -or $null -eq $property[0].Value) {$numbers[$name]=$null;$missing.Add($name)}
            else{$numbers[$name]=[long]$property[0].Value}
        }
        if (-not $role.NALPath) {$missing.Add('NALPath')}
        $iis=@($role.Props|Where-Object PropertyName -CEQ 'InstallInternetServer')
        [pscustomobject]@{
            present=$true;ready=($missing.Count -eq 0);missingProperty=$(if($missing.Count){$missing[0]}else{''})
            missingProperties=@($missing.ToArray());networkOSPath=[string]$role.NetworkOSPath;nalPath=[string]$role.NALPath
            strings=$strings;numbers=$numbers
            installInternetServer=$(if($iis.Count -eq 1){$iis[0].Value}else{$null})
        }
    }
    function Get-DpGuestFirewallState {
        $names=@('WMI-RPCSS-In-TCP','WMI-WINMGMT-In-TCP','FPS-SMB-In-TCP',
            'MemLabs-DpStaging-RemoteTcp','MemLabs-DpStaging-EndpointUdp')
        $rules=@(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop|Where-Object Name -In $names)
        [pscustomobject]@{
            profiles=@(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop|
                Select-Object Name,Enabled,DefaultInboundAction,DefaultOutboundAction,AllowLocalFirewallRules)
            networkProfiles=@(Get-NetConnectionProfile -ErrorAction Stop|Select-Object InterfaceAlias,NetworkCategory,IPv4Connectivity,IPv6Connectivity)
            addresses=@(Get-NetIPAddress -AddressState Preferred -ErrorAction Stop|
                Where-Object {$_.IPAddress -notin @('127.0.0.1','::1')}|
                Select-Object InterfaceAlias,AddressFamily,IPAddress,PrefixLength)
            rules=@(foreach($rule in $rules){
                [pscustomobject]@{
                    name=$rule.Name;enabled=[string]$rule.Enabled;profile=[string]$rule.Profile
                    action=[string]$rule.Action;direction=[string]$rule.Direction;group=$rule.Group
                    ports=@($rule|Get-NetFirewallPortFilter -ErrorAction Stop|Select-Object Protocol,LocalPort,RemotePort)
                    localAddresses=@($rule|Get-NetFirewallAddressFilter -ErrorAction Stop|Select-Object -ExpandProperty LocalAddress)
                    remoteAddresses=@($rule|Get-NetFirewallAddressFilter -ErrorAction Stop|Select-Object -ExpandProperty RemoteAddress)
                    applications=@($rule|Get-NetFirewallApplicationFilter -ErrorAction Stop|Select-Object Program)
                    services=@($rule|Get-NetFirewallServiceFilter -ErrorAction Stop|Select-Object Service)
                }
            })
            missingRules=@($names|Where-Object {$_ -notin @($rules.Name)})
        }
    }
    function Get-DpGuestNativePackage {
        param([string]$PackageId)

        if($PackageId -cnotmatch ('^'+$Work.SiteCode+'[A-F0-9]{5}$')){throw 'The native package SQL identity is malformed.'}
        $sql=[Data.SqlClient.SqlConnection]::new("Server=localhost;Database=CM_$($Work.SiteCode);Integrated Security=SSPI;Encrypt=False;Connection Timeout=10;Application Name=MemLabsDpNativePackageObservation;ApplicationIntent=ReadOnly")
        try {
            $sql.Open();$command=$sql.CreateCommand()
            try {
                $command.CommandTimeout=20
                $command.CommandText='SELECT PackageID,Name,PackageType,SourceVersion,ActionInProgress FROM dbo.v_Package WHERE PackageID=@id'
                $null=$command.Parameters.AddWithValue('@id',$PackageId)
                $reader=$command.ExecuteReader()
                try {
                    if(-not$reader.Read()){throw ('The native package is absent from the independent public SQL view: '+$PackageId)}
                    foreach($index in 0..4){if($reader.IsDBNull($index)){throw 'The native package SQL identity/version/status is unmeasured.'}}
                    $value=[pscustomobject]@{packageId=$reader.GetString(0);name=$reader.GetString(1);packageType=[int]$reader.GetValue(2)
                        sourceVersion=[long]$reader.GetValue(3);actionInProgress=[int]$reader.GetValue(4)}
                    if($value.packageId -cne $PackageId -or $value.sourceVersion -le 0 -or $reader.Read()){
                        throw 'The native package SQL identity/version is ambiguous or invalid.'
                    }
                    return $value
                }finally{$reader.Dispose()}
            }finally{$command.Dispose()}
        }finally{$sql.Dispose()}
    }
    function Get-DpGuestPackage {
        $ns="root\SMS\site_$($Work.SiteCode)"
        $filter=if($Work.PackageId){"PackageID='$($Work.PackageId)'"}else{"Name='$($Work.PackageName)'"}
        $rows=@(Get-CimInstance -Namespace $ns -ClassName SMS_Package -Filter $filter -ErrorAction Stop)
        if ($rows.Count -gt 1) { throw 'The private synthetic package identity is ambiguous.' }
        if ($rows.Count -eq 0) { return $null }
        $row=Get-CimInstance -InputObject $rows[0] -ErrorAction Stop
        $source=Join-Path $root ('source-'+$Work.ArtifactId)
        $unc='\\'+$env:COMPUTERNAME+'.'+$Work.Domain+'\c$\'+$source.Substring(3)
        if ($row.Name -cne $Work.PackageName -or $row.Description -cne ('MemLabsDpStaging|'+$Work.Token) -or
            $row.PkgSourcePath -ine $unc -or [string]$row.PackageID -cnotmatch ('^'+$Work.SiteCode+'[A-F0-9]{5}$')) {
            throw 'A package no longer matches its immutable private name/source/token ownership intent.'
        }
        [pscustomobject]@{
            packageId=[string]$row.PackageID;sourceVersion=$row.SourceVersion;storedPkgVersion=$row.StoredPkgVersion
            name=[string]$row.Name;source=$unc
        }
    }
    function Get-DpGuestStatusSchema {
        $ns="root\SMS\site_$($Work.SiteCode)"
        $classes=@{}
        foreach($name in @('SMS_DistributionDPStatus','SMS_DistributionPoint','SMS_PackageStatusDistPointsSummarizer','SMS_Package')){
            $classes[$name]=Get-CimClass -Namespace $ns -ClassName $name -ErrorAction Stop
        }
        $requirements=@{
            SMS_DistributionDPStatus=@{PackageID='String';SiteCode='String';MessageState='UInt32';MessageID='UInt32'}
            SMS_DistributionPoint=@{PackageID='String';ServerNALPath='String';SiteCode='String';Status='UInt32'}
            SMS_PackageStatusDistPointsSummarizer=@{PackageID='String';ServerNALPath='String';SiteCode='String';State='UInt32';SourceVersion='UInt32'}
            SMS_Package=@{PackageID='String';SourceVersion='UInt32';StoredPkgVersion='UInt32'}
        }
        foreach($name in $requirements.Keys){
            foreach($property in $requirements[$name].Keys){
                $field=@($classes[$name].CimClassProperties|Where-Object Name -CEQ $property)
                if($field.Count -ne 1 -or [string]$field[0].CimType -cne $requirements[$name][$property]){
                    throw 'The installed provider metadata does not expose a supported typed distribution-status contract.'
                }
            }
        }
        $names=@($classes.SMS_DistributionDPStatus.CimClassProperties.Name)
        $nalProfile=@('Name','NalPath','LastUpdateDate'|Where-Object {$_ -cin $names}).Count -eq 3
        $hostProfile=@('DPName','MessageTime'|Where-Object {$_ -cin $names}).Count -eq 2
        if($nalProfile -eq $hostProfile){throw 'The actual DP-status metadata does not unambiguously select a supported identity/time profile.'}
        $fields=if($nalProfile){@{Name='String';NalPath='String';LastUpdateDate='DateTime'}}else{@{DPName='String';MessageTime='DateTime'}}
        foreach($name in $fields.Keys){
            $field=@($classes.SMS_DistributionDPStatus.CimClassProperties|Where-Object Name -CEQ $name)
            if($field.Count -ne 1 -or [string]$field[0].CimType -cne $fields[$name]){throw 'The selected DP-status profile has unexpected property types.'}
        }
        [pscustomobject]@{
            profile=$(if($nalProfile){'NameNalPathLastUpdateDate'}else{'DPNameMessageTime'})
            nameField=$(if($nalProfile){'Name'}else{'DPName'});timeField=$(if($nalProfile){'LastUpdateDate'}else{'MessageTime'})
            targetVersionFields=@($classes.SMS_DistributionPoint.CimClassProperties.Name|Where-Object {$_ -cin @('SourceVersion','StoredPkgVersion')})
        }
    }
    switch -CaseSensitive ($Work.Action) {
        'ObserveNetworkIdentity' {
            $profiles=@(Get-NetConnectionProfile -ErrorAction Stop|Where-Object NetworkCategory -EQ 'DomainAuthenticated')
            if($profiles.Count -ne 1){throw 'A single authenticated-domain adapter is required to bind current lab DNS.'}
            $prefix=$Work.ExpectedNetwork.Substring(0,$Work.ExpectedNetwork.Length-1)
            $addresses=@(Get-NetIPAddress -InterfaceIndex $profiles[0].InterfaceIndex -AddressFamily IPv4 -AddressState Preferred -ErrorAction Stop|
                Where-Object {([string]$_.IPAddress).StartsWith($prefix,[StringComparison]::Ordinal)})
            if($addresses.Count -ne 1 -or $addresses[0].PrefixLength -ne 24){throw 'Current lab IPv4 identity is missing, ambiguous or outside the original /24.'}
            [pscustomobject]@{computer=$env:COMPUTERNAME;fqdn=($env:COMPUTERNAME+'.'+$Work.Domain);ipv4=$addresses[0].IPAddress}
        }
        'RefreshDnsCache' {
            Clear-DnsClientCache -ErrorAction Stop
            [pscustomobject]@{cleared=$true;computer=$env:COMPUTERNAME}
        }
        'FailureSnapshot' {
            $measurements=@();$errors=@()
            foreach ($letter in $(if($Work.TargetKind -ceq 'Site'){@('C')}else{@('C','F','G')})) {
                try {
                    $volume=Get-Volume -DriveLetter $letter -ErrorAction Stop
                    $partition=Get-Partition -DriveLetter $letter -ErrorAction Stop
                    $disk=Get-Disk -Number $partition.DiskNumber -ErrorAction Stop
                    $measurements+=[pscustomobject]@{
                        letter=$letter;volumeUniqueId=$volume.UniqueId;diskUniqueId=$disk.UniqueId
                        diskNumber=$disk.Number;diskSizeBytes=$disk.Size;freeBytes=$volume.SizeRemaining
                        isBoot=$disk.IsBoot;isSystem=$disk.IsSystem;fileSystem=$volume.FileSystem
                    }
                }
                catch { $errors+=[pscustomobject]@{probe=('Volume'+$letter);errorType=$_.Exception.GetType().FullName} }
            }
            $shares=@();$package=$null;$artifact=$null
            try { $shares=@(Get-SmbShare -ErrorAction Stop|Where-Object Name -CEQ 'SMS_DP$'|Select-Object Name,Path) }
            catch { $errors+=[pscustomobject]@{probe='StagingShare';errorType=$_.Exception.GetType().FullName} }
            if ($Work.TargetKind -ceq 'Site' -and $Work.PackageName) {
                try {
                    $owned=Get-DpGuestPackage
                    $summary=@();$assignment=@()
                    if($owned){
                        $ns="root\SMS\site_$($Work.SiteCode)"
                        $summary=@(Get-CimInstance -Namespace $ns -ClassName SMS_PackageStatusDistPointsSummarizer -Filter "PackageID='$($owned.packageId)'" -ErrorAction Stop|
                            Where-Object ServerNALPath -IEQ $Work.NalPath|Select-Object PackageID,ServerNALPath,SiteCode,State,SourceVersion)
                        $assignment=@(Get-CimInstance -Namespace $ns -ClassName SMS_DistributionPoint -Filter "PackageID='$($owned.packageId)'" -ErrorAction Stop|
                            Where-Object ServerNALPath -IEQ $Work.NalPath|Select-Object PackageID,ServerNALPath,SiteCode,Status)
                    }
                    $package=[pscustomobject]@{ownedIdentity=$owned;summary=$summary;assignment=$assignment}
                }
                catch { $errors+=[pscustomobject]@{probe='OwnedPackage';errorType=$_.Exception.GetType().FullName} }
            }
            $path=if($Work.TargetKind -ceq 'Site'){Join-Path (Join-Path $root ('source-'+$Work.ArtifactId)) 'payload.bin'}else{Join-Path $root ($Work.ArtifactId+'.bin')}
            try {
                Assert-DpGuestPath $path
                if (Test-Path -LiteralPath $path -ErrorAction Stop) { $artifact=Get-DpGuestFileProof $path }
            }
            catch { $errors+=[pscustomobject]@{probe='Artifact';errorType=$_.Exception.GetType().FullName} }
            [pscustomobject]@{
                observedUtc=[datetime]::UtcNow.ToString('o');ownershipAuthority=$false;volumes=$measurements
                shares=$shares;package=$package;artifact=$artifact;probeErrors=$errors
            }
        }
        'CreateRoot' {
            Assert-DpGuestPath $root
            if (Test-Path -LiteralPath $root -ErrorAction Stop) { throw 'The experiment root already exists; no ownership was inferred from its name.' }
            New-DpGuestDirectory $root
            $acl=[Security.AccessControl.DirectorySecurity]::new()
            $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
            $acl.SetAccessRuleProtection($true,$false)
            foreach ($sid in @('S-1-5-18','S-1-5-32-544')) {
                $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($sid),
                        [Security.AccessControl.FileSystemRights]::FullControl,[Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
                        [Security.AccessControl.PropagationFlags]::None,[Security.AccessControl.AccessControlType]::Allow))
            }
            Set-Acl -LiteralPath $root -AclObject $acl -ErrorAction Stop
            $stream=[IO.File]::Open($ownerPath,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            try { $bytes=[Text.Encoding]::ASCII.GetBytes($Work.RootToken);$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true) }
            finally { $stream.Dispose() }
            [pscustomobject]@{root=(Assert-DpGuestRoot);ownerFile=(Get-DpGuestFileProof $ownerPath);volumes=$volumes}
        }
        'ObserveFixture' {
            if ($Work.TargetKind -cne 'Fixture') { throw 'Fixture observation requires a fixture target.' }
            $shares=@(Get-SmbShare -ErrorAction Stop|Where-Object { $_.Name -ceq 'SMS_DP$' -or $_.Name -like 'SCCMContentLib*$' -or $_.Name -like 'SMSPKG?$' }|
                    Select-Object Name,Path)
            $staging=@($shares|Where-Object Name -CEQ 'SMS_DP$')
            if ($staging.Count -gt 1) { throw 'The actual staging share mapping is ambiguous.' }
            $registry=@{}
            $key='HKLM:\SOFTWARE\Microsoft\SMS\DP'
            if (Test-Path -LiteralPath $key -ErrorAction Stop) {
                foreach ($name in @('ContentLibraryPath','ContentLibUsableDrives','UsablePackageShareDrives')) {
                    $item=Get-Item -LiteralPath $key -ErrorAction Stop
                    if ($name -in @($item.GetValueNames())) { $registry[$name]=$item.GetValue($name) }
                }
            }
            $logs=@();$binaries=@()
            if ($staging.Count -eq 1) {
                Assert-DpGuestPath $staging[0].Path
                $files=@(Get-ChildItem -LiteralPath $staging[0].Path -Recurse -Force -ErrorAction Stop|Select-Object -First 4097)
                if ($files.Count -gt 4096 -or @($files|Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) {
                    throw 'The bounded staging log/binary discovery was not safe.'
                }
                $logs=@($files|Where-Object Name -IEQ 'smsdpprov.log'|Select-Object -ExpandProperty FullName)
                $binaries=@($files|Where-Object Name -IEQ 'smsdp.dll'|ForEach-Object {
                        [pscustomobject]@{path=$_.FullName;fileVersion=$_.VersionInfo.FileVersion;productVersion=$_.VersionInfo.ProductVersion}
                    })
            }
            $markers=@(foreach($letter in @('C','F','G')){
                    $path=$letter+':\NO_SMS_ON_DRIVE.SMS'
                    Assert-DpGuestPath $path
                    [pscustomobject]@{letter=$letter;present=(Test-Path -LiteralPath $path -ErrorAction Stop)}
                })
            $setup=$null
            if($Work.InspectSetup){
                $expectedFeatures=@('Web-Server','Web-Windows-Auth','Web-WMI','Web-ISAPI-Ext','Web-Metabase','BITS','RDC')
                $features=@(Get-WindowsFeature -Name $expectedFeatures -ErrorAction Stop|ForEach-Object {
                    [pscustomobject]@{name=$_.Name;installed=$_.Installed;installState=[string]$_.InstallState}
                })
                $services=@(Get-Service -ErrorAction Stop|Where-Object Name -In @('W3SVC','Winmgmt','LanmanServer','RemoteRegistry')|
                    ForEach-Object {[pscustomobject]@{name=$_.Name;status=[string]$_.Status}})
                try {
                    $class=Get-CimClass -Namespace 'root\SCCMDP' -ClassName SMS_DistributionPoint -ErrorAction Stop
                    $schema=@(Get-CimInstance -Namespace 'root\SCCMDP' -ClassName SMS_SchemaVersion -Filter "Component='SMSDP'" -ErrorAction Stop|
                        Select-Object Component,Version)
                    $provider=[pscustomobject]@{queryStatus='Read';className=$class.CimClassName;schema=$schema;errorType=$null;hresult=$null}
                }
                catch {
                    $provider=[pscustomobject]@{
                        queryStatus='QueryFailed';className=$null;schema=@();errorType=$_.Exception.GetType().FullName;hresult=$_.Exception.HResult
                    }
                }
                $setup=[pscustomobject]@{
                    features=$features;missingFeatureObservations=@($expectedFeatures|Where-Object {$_ -notin @($features.name)})
                    services=$services;missingServices=@('W3SVC','Winmgmt','LanmanServer','RemoteRegistry'|Where-Object {$_ -notin @($services.name)})
                    provider=$provider;firewall=(Get-DpGuestFirewallState)
                }
            }
            [pscustomobject]@{
                observedUtc=[datetime]::UtcNow.ToString('o');volumes=$volumes;osVolume=(Get-DpGuestVolume C)
                shares=$shares;registry=$registry;markers=$markers;logs=$logs;binaries=$binaries;setup=$setup
            }
        }
        'InspectSetupLogs' {
            if($Work.TargetKind -cne 'Site' -or -not$Work.FixtureVmName){throw 'Setup-log inspection requires the private primary and fixed fixture identity.'}
            $site=Get-DpGuestSite
            $logs=@(foreach($name in @('sitecomp.log','distmgr.log')){
                $path=Join-Path $site.install ('Logs\'+$name)
                Assert-DpGuestPath $path
                if(-not(Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop)){
                    [pscustomobject]@{path=$path;status='NotCreated';bytesRead=0;tailTruncated=$false;matchingLineCount=0;lines=@()}
                    continue
                }
                $stream=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite-bor[IO.FileShare]::Delete))
                try {
                    $prefix=[byte[]]::new(3);$count=$stream.Read($prefix,0,3)
                    $unicode=$count -ge 2 -and $prefix[0] -eq 255 -and $prefix[1] -eq 254
                    $encoding=if($unicode){[Text.UnicodeEncoding]::new($false,$false,$true)}else{[Text.UTF8Encoding]::new($false,$true)}
                    $start=[long][math]::Max(0,$stream.Length-65536)
                    if($unicode -and ($start%2)){$start++}
                    $length=[int]($stream.Length-$start);$null=$stream.Seek($start,[IO.SeekOrigin]::Begin)
                    $bytes=[byte[]]::new($length);$read=0
                    while($read -lt $length){$received=$stream.Read($bytes,$read,$length-$read);if($received -eq 0){break};$read+=$received}
                    $text=$encoding.GetString($bytes,0,$read)
                    if($start -gt 0){$end=$text.IndexOf("`n");$text=if($end -ge 0){$text.Substring($end+1)}else{''}}
                    $matchesFixture=@($text -split '\r?\n'|Where-Object {$_ -match [regex]::Escape($Work.FixtureVmName)})
                    [pscustomobject]@{
                        path=$path;status='Read';bytesRead=$read;tailTruncated=($start -gt 0);matchingLineCount=$matchesFixture.Count
                        lines=@($matchesFixture|Select-Object -Last 12)
                    }
                }
                finally{$stream.Dispose()}
            })
            [pscustomobject]@{observedUtc=[datetime]::UtcNow.ToString('o');timeZone=[TimeZoneInfo]::Local.Id;logs=$logs}
        }
        'GetPrimarySetupIdentity' {
            if($Work.TargetKind -cne 'Site' -or $Work.ExpectedNetwork -cnotmatch '^10\.\d{1,3}\.\d{1,3}\.0$'){
                throw 'Setup identity requires the exact private primary and original lab subnet.'
            }
            $null=Get-DpGuestSite
            Import-Module ActiveDirectory -ErrorAction Stop
            $computer=Get-ADComputer -Identity $env:COMPUTERNAME -Server $Work.Domain -Properties Enabled,DNSHostName -ErrorAction Stop
            if(-not$computer.Enabled -or $computer.SamAccountName -ine ($env:COMPUTERNAME+'$') -or
                $computer.DNSHostName -ine ($env:COMPUTERNAME+'.'+$Work.Domain) -or -not$computer.SID){
                throw 'The exact site-server computer principal is unverified.'
            }
            $tokens=@(Get-ADComputer -LDAPFilter '(objectClass=computer)' -SearchBase $computer.DistinguishedName -SearchScope Base `
                -Server $Work.Domain -Properties tokenGroups -ErrorAction Stop)
            if($tokens.Count -ne 1 -or [string]$tokens[0].SID -cne [string]$computer.SID){
                throw 'The base-scope computer token evidence does not match the exact primary principal.'
            }
            $groupSids=@(foreach($token in $tokens[0].tokenGroups){
                if($token -is [Security.Principal.SecurityIdentifier]){$token.Value}
                elseif($token -is [byte[]]){[Security.Principal.SecurityIdentifier]::new($token,0).Value}
                else{throw 'AD returned an unsupported token-group SID representation; no fixture grant was authorized.'}
            })
            if($groupSids.Count -eq 0){throw 'Site-server computer token-group observation is unverified.'}
            $prefix=$Work.ExpectedNetwork.Substring(0,$Work.ExpectedNetwork.Length-1)
            $addresses=@(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop|Where-Object {
                $_.IPAddress.StartsWith($prefix,[StringComparison]::Ordinal) -and $_.AddressState -eq 'Preferred'
            }|Select-Object -ExpandProperty IPAddress -Unique)
            if($addresses.Count -ne 1){throw 'The site-server source address is not unique on the private lab subnet.'}
            $systems=@(Get-CimInstance -Namespace ("root\SMS\site_"+$Work.SiteCode) -ClassName SMS_SCI_SysResUse `
                -Filter "SiteCode='$($Work.SiteCode)' AND RoleName='SMS Site System'" -ErrorAction Stop|
                Where-Object {([string]$_.NetworkOSPath).Trim('\') -ieq $Work.FixtureFqdn})
            if($systems.Count -gt 1){throw 'The exact fixture site-system identity is ambiguous.'}
            $accountMode='NewSiteSystemDefaultMachine'
            if($systems.Count){
                $loaded=Get-CimInstance -InputObject $systems[0] -ErrorAction Stop
                $machine=@($loaded.Props|Where-Object PropertyName -CEQ 'UseMachineAccount')
                if($machine.Count -ne 1 -or $null -eq $machine[0].Value -or $machine[0].Value -ne 1){
                    throw 'The existing fixture does not have a verified site-server computer installation account; no account was changed.'
                }
                $accountMode='SiteServerComputer'
            }
            [pscustomobject]@{
                computer=$env:COMPUTERNAME;fqdn=($env:COMPUTERNAME+'.'+$Work.Domain)
                account=($Work.Netbios+'\'+$env:COMPUTERNAME+'$');sid=[string]$computer.SID
                tokenSids=@([string]$computer.SID)+$groupSids;addresses=$addresses;installationAccountMode=$accountMode
            }
        }
        'EnsureSetupPrerequisites' {
            if($Work.TargetKind -cne 'Fixture' -or -not$Work.PrimarySetupIdentity -or
                $Work.PrimarySetupIdentity.computer -cne ($Work.Prefix+'PS1SITE') -or
                $Work.PrimarySetupIdentity.account -cne ($Work.Netbios+'\'+$Work.Prefix+'PS1SITE$') -or
                $Work.PrimarySetupIdentity.installationAccountMode -cnotin @('SiteServerComputer','NewSiteSystemDefaultMachine')){
                throw 'Fixture prerequisites require the exact verified primary computer identity.'
            }
            $sid=[Security.Principal.SecurityIdentifier]::new([string]$Work.PrimarySetupIdentity.sid)
            if(-not$sid.IsAccountSid() -or @($Work.PrimarySetupIdentity.addresses).Count -ne 1){
                throw 'The verified primary principal/source address is malformed.'
            }
            if($sid.Value -notin @($Work.PrimarySetupIdentity.tokenSids)){throw 'The primary token evidence does not contain its exact computer SID.'}
            $prefix=$Work.ExpectedNetwork.Substring(0,$Work.ExpectedNetwork.Length-1)
            if(-not([string]$Work.PrimarySetupIdentity.addresses[0]).StartsWith($prefix,[StringComparison]::Ordinal)){
                throw 'The primary source address escaped the private lab subnet.'
            }
            $profiles=@(Get-NetConnectionProfile -ErrorAction Stop)
            if(@($profiles|Where-Object NetworkCategory -EQ 'DomainAuthenticated').Count -ne 1){
                throw 'The fixture is not on its authenticated domain network; no firewall changes were made.'
            }
            $required=@('Web-Server','Web-WebServer','Web-Common-Http','Web-Static-Content','Web-Default-Doc',
                'Web-Dir-Browsing','Web-Http-Errors','Web-Http-Redirect','Web-Mgmt-Tools','Web-Mgmt-Compat','Web-Metabase',
                'Web-Windows-Auth','Web-WMI','Web-ISAPI-Ext','Web-Scripting-Tools','RDC','Web-Mgmt-Service','Web-Net-Ext','Web-Net-Ext45')
            $features=@(Get-WindowsFeature -Name $required -ErrorAction Stop)
            if($features.Count -ne $required.Count){throw 'A required supported DP Windows feature is not observable.'}
            $missing=@($features|Where-Object {-not$_.Installed}|Select-Object -ExpandProperty Name)
            if($missing.Count){
                $installed=Install-WindowsFeature -Name $missing -ErrorAction Stop
                if(-not$installed.Success -or [string]$installed.RestartNeeded -ne 'No'){
                    throw 'DP feature installation failed or requires a separately controlled restart; no restart was attempted.'
                }
            }
            $changedRules=@()
            foreach($name in @('WMI-RPCSS-In-TCP','WMI-WINMGMT-In-TCP','FPS-SMB-In-TCP')){
                $rules=@(Get-NetFirewallRule -Name $name -PolicyStore PersistentStore -ErrorAction Stop)
                if($rules.Count -ne 1 -or [string]$rules[0].Direction -ne 'Inbound' -or [string]$rules[0].Action -ne 'Allow'){
                    throw 'The expected built-in WMI/SMB firewall rule identity is unverified.'
                }
                if([string]$rules[0].Enabled -ne 'True'){
                    Set-NetFirewallRule -Name $name -PolicyStore PersistentStore -Enabled True -Profile Domain `
                        -RemoteAddress @($Work.PrimarySetupIdentity.addresses) -ErrorAction Stop
                    $changedRules+=$name
                }
                $active=@(Get-NetFirewallRule -Name $name -PolicyStore ActiveStore -ErrorAction Stop)
                if($active.Count -ne 1 -or [string]$active[0].Enabled -ne 'True' -or
                    [string]$active[0].Profile -notmatch '\b(?:Any|Domain)\b'){
                    throw 'A required WMI/SMB firewall rule is not enabled for the authenticated domain profile.'
                }
                if($name -in $changedRules){
                    $addresses=@($active[0]|Get-NetFirewallAddressFilter -ErrorAction Stop|Select-Object -ExpandProperty RemoteAddress)
                    $source=[string]$Work.PrimarySetupIdentity.addresses[0]
                    if($addresses.Count -ne 1 -or $addresses[0] -cnotin @($source,($source+'/32'))){
                        throw 'A newly enabled WMI/SMB rule did not retain the exact primary-only source restriction.'
                    }
                }
            }
            $ruleGroup='MemLabs DP Staging Setup'
            $ruleDescription='Fixed remote management prerequisites for a privately verified MemLabs DP fixture.'
            $definitions=@(
                @{Name='MemLabs-DpStaging-RemoteTcp';Protocol='TCP';Ports=@('80','135','445','1024-65535')}
                @{Name='MemLabs-DpStaging-EndpointUdp';Protocol='UDP';Ports=@('135')}
            )
            foreach($definition in $definitions){
                $existing=@(Get-NetFirewallRule -PolicyStore PersistentStore -ErrorAction Stop|Where-Object Name -CEQ $definition.Name)
                if($existing.Count -gt 1 -or ($existing.Count -eq 1 -and
                    ($existing[0].Group -cne $ruleGroup -or $existing[0].Description -cne $ruleDescription))){
                    throw 'A conflicting firewall rule cannot be adopted as a DP setup prerequisite.'
                }
                $parameters=@{
                    Name=$definition.Name;PolicyStore='PersistentStore';Enabled='True';Direction='Inbound';Action='Allow'
                    Profile='Any';Protocol=$definition.Protocol;LocalPort=$definition.Ports;RemoteAddress='LocalSubnet'
                    Program='Any';Service='Any';LocalAddress='Any';RemotePort='Any';ErrorAction='Stop'
                }
                if($existing.Count -eq 0){
                    $parameters.DisplayName=$definition.Name;$parameters.Group=$ruleGroup;$parameters.Description=$ruleDescription
                    $null=New-NetFirewallRule @parameters
                }elseif([string]$existing[0].Enabled -ne 'True' -or [string]$existing[0].Profile -ne 'Any' -or
                    [string]$existing[0].Direction -ne 'Inbound' -or [string]$existing[0].Action -ne 'Allow'){
                    $null=Set-NetFirewallRule @parameters
                }
                $active=@(Get-NetFirewallRule -Name $definition.Name -PolicyStore ActiveStore -ErrorAction Stop)
                if($active.Count -ne 1 -or [string]$active[0].Enabled -ne 'True' -or
                    [string]$active[0].Profile -ne 'Any' -or [string]$active[0].Direction -ne 'Inbound' -or
                    [string]$active[0].Action -ne 'Allow'){
                    throw 'The native-equivalent DP remote-management rule is not effective.'
                }
                $ports=@($active[0]|Get-NetFirewallPortFilter -ErrorAction Stop)
                $remotePorts=@($ports|Select-Object -ExpandProperty RemotePort)
                $filters=@($active[0]|Get-NetFirewallAddressFilter -ErrorAction Stop)
                $addresses=@($filters|Select-Object -ExpandProperty RemoteAddress)
                $localAddresses=@($filters|Select-Object -ExpandProperty LocalAddress)
                $applications=@($active[0]|Get-NetFirewallApplicationFilter -ErrorAction Stop)
                $services=@($active[0]|Get-NetFirewallServiceFilter -ErrorAction Stop)
                $protocol=if($definition.Protocol -ceq 'TCP'){'6'}else{'17'}
                if($ports.Count -ne 1 -or [string]$ports[0].Protocol -cnotin @($protocol,$definition.Protocol) -or
                    (@($ports[0].LocalPort|Sort-Object)-join ',') -cne (@($definition.Ports|Sort-Object)-join ',') -or
                    $remotePorts.Count -ne 1 -or $remotePorts[0] -cne 'Any' -or
                    $addresses.Count -ne 1 -or $addresses[0] -cne 'LocalSubnet' -or
                    $localAddresses.Count -ne 1 -or $localAddresses[0] -cne 'Any' -or
                    $applications.Count -ne 1 -or $applications[0].Program -cne 'Any' -or
                    $services.Count -ne 1 -or $services[0].Service -cne 'Any'){
                    throw 'The effective DP firewall traffic-selecting filters differ from the fixed prerequisite.'
                }
            }
            $registry=Get-Service -Name RemoteRegistry -ErrorAction Stop
            if([string]$registry.StartType -ne 'Automatic'){Set-Service -Name RemoteRegistry -StartupType Automatic -ErrorAction Stop}
            if([string]$registry.Status -ne 'Running'){Start-Service -Name RemoteRegistry -ErrorAction Stop}
            $members=@(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop)
            $effective=@($members|Where-Object {$_.SID.Value -in @($Work.PrimarySetupIdentity.tokenSids)}).Count -gt 0
            $added=$false
            if(-not$effective){
                Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $sid.Value -ErrorAction Stop
                $added=$true
            }
            $after=@(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop)
            if(@($after|Where-Object {$_.SID.Value -in @($Work.PrimarySetupIdentity.tokenSids)}).Count -eq 0 -or
                @((Get-WindowsFeature -Name $required -ErrorAction Stop)|Where-Object {-not$_.Installed}).Count -or
                [string](Get-Service -Name RemoteRegistry -ErrorAction Stop).Status -ne 'Running' -or
                [string](Get-Service -Name RemoteRegistry -ErrorAction Stop).StartType -ne 'Automatic'){
                throw 'DP Windows, registry-service or exact site-computer administrator prerequisites did not reach their postcondition.'
            }
            [pscustomobject]@{
                observedUtc=[datetime]::UtcNow.ToString('o');featuresInstalled=$missing
                firewallRulesEnabled=$changedRules;firewallSourceAddresses=@($Work.PrimarySetupIdentity.addresses)
                remoteRegistry='Running';siteComputerAdministratorVerified=$true;siteComputerAdded=$added
                firewall=(Get-DpGuestFirewallState)
            }
        }
        'VerifySetupConnectivity' {
            if($Work.TargetKind -cne 'Site' -or $Work.FixtureVmName -cnotin
                @(($Work.Prefix+'DPF'),($Work.Prefix+'DPAUTO'),($Work.Prefix+'DPG')) -or
                $Work.FixtureFqdn -cne ($Work.FixtureVmName+'.'+$Work.Domain) -or -not$Work.SystemProbeHelperText){
                throw 'The installation-path probe requires the private primary, exact fixture and approved native SYSTEM helper.'
            }
            $null=Get-DpGuestSite
            . ([scriptblock]::Create($Work.SystemProbeHelperText))
            $networkProbe={
                param($Fqdn,$ExpectedComputer,$Domain,$PrimaryComputer,$Netbios)
                $ErrorActionPreference='Stop'
                if($env:COMPUTERNAME -cne $PrimaryComputer){throw 'The SYSTEM network probe is not running on the verified primary.'}
                function Test-FixedDpTcp {
                    param([string]$Computer,[int]$Port)
                    $client=[Net.Sockets.TcpClient]::new();$pending=$null
                    try{
                        $pending=$client.BeginConnect($Computer,$Port,$null,$null)
                        if(-not$pending.AsyncWaitHandle.WaitOne(3000)){throw [TimeoutException]::new('Bounded TCP connection timed out.')}
                        $client.EndConnect($pending)
                        [pscustomobject]@{port=$Port;succeeded=$true;sourceAddress=$client.Client.LocalEndPoint.Address.ToString()
                            remoteAddress=$client.Client.RemoteEndPoint.Address.ToString();errorType=$null;hresult=$null}
                    }catch{
                        [pscustomobject]@{port=$Port;succeeded=$false;sourceAddress=$null;remoteAddress=$null
                            errorType=$_.Exception.GetType().FullName;hresult=('0x{0:X8}' -f $_.Exception.HResult)}
                    }finally{if($pending){$pending.AsyncWaitHandle.Close()};$client.Dispose()}
                }
                $errors=@();$resolved=@()
                try{$resolved=@(Resolve-DnsName -Name $Fqdn -DnsOnly -QuickTimeout -ErrorAction Stop|
                    Where-Object Type -In @('A','AAAA')|Select-Object -First 8 -ExpandProperty IPAddress)}
                catch{$errors+=@{probe='DNS';errorType=$_.Exception.GetType().FullName;hresult=('0x{0:X8}' -f $_.Exception.HResult)}}
                $tcp=@(Test-FixedDpTcp -Computer $Fqdn -Port 135;Test-FixedDpTcp -Computer $Fqdn -Port 445)
                $session=$null;$target=$null;$wmi=$false
                if($resolved.Count -and @($tcp|Where-Object {-not$_.succeeded}).Count -eq 0){
                    try{
                        $options=New-CimSessionOption -Protocol Dcom -ErrorAction Stop
                        $session=New-CimSession -ComputerName $Fqdn -SessionOption $options -OperationTimeoutSec 10 -ErrorAction Stop
                        $computer=Get-CimInstance -CimSession $session -ClassName Win32_ComputerSystem -OperationTimeoutSec 10 -ErrorAction Stop
                        $target=[pscustomobject]@{name=$computer.Name;domain=$computer.Domain;partOfDomain=$computer.PartOfDomain}
                        $wmi=$computer.Name -ieq $ExpectedComputer -and $computer.PartOfDomain -and $computer.Domain -ieq $Domain
                        if(-not$wmi){throw 'The remote DCOM/WMI observation reached a different computer or domain.'}
                    }catch{$errors+=@{probe='DCOM/WMI';errorType=$_.Exception.GetType().FullName;hresult=('0x{0:X8}' -f $_.Exception.HResult)}}
                    finally{if($session){Remove-CimSession -CimSession $session -ErrorAction Stop}}
                }
                [pscustomobject]@{
                    observedUtc=[datetime]::UtcNow.ToString('o');primary=$PrimaryComputer;fixture=$Fqdn
                    networkAccount=($Netbios+'\'+$PrimaryComputer+'$');resolvedAddresses=$resolved;tcp=$tcp
                    dcomWmiVerified=[bool]$wmi;target=$target;probeErrors=$errors
                    success=[bool]($resolved.Count -and $wmi -and $errors.Count -eq 0 -and @($tcp|Where-Object {-not$_.succeeded}).Count -eq 0)
                }
            }
            Invoke-Phase11LocalSystemProbe -ScriptBlock $networkProbe -ArgumentList @(
                $Work.FixtureFqdn,$Work.FixtureVmName,$Work.Domain,($Work.Prefix+'PS1SITE'),$Work.Netbios
            ) -TimeoutSeconds 75
        }
        'RefreshOwnedRole' {
            if($Work.TargetKind -cne 'Site'){throw 'Owned-role refresh requires the private primary.'}
            $role=Get-DpGuestRole
            if(-not$role.present){throw 'An owned-role refresh cannot create or adopt an absent role.'}
            Initialize-DpGuestModule
            $command=Get-Command Set-CMDistributionPoint -Module ConfigurationManager -ErrorAction Stop
            if(-not$command.Parameters.ContainsKey('Description')){throw 'The installed supported role-refresh contract is unavailable.'}
            $description='MemLabsDpStaging-refresh|'+$Work.ExperimentId+'|'+[guid]::NewGuid().ToString('N')
            $null=Set-CMDistributionPoint -SiteSystemServerName $Work.FixtureFqdn -SiteCode $Work.SiteCode -Description $description -Confirm:$false -ErrorAction Stop
            [pscustomobject]@{submitted=$true;drivePreferencesChanged=$false}
        }
        { $_ -cin @('CreateMarker','RemoveMarker') } {
            $placement=$Work.Contains('PlacementScenario') -and $Work.PlacementScenario -is [bool] -and $Work.PlacementScenario
            $allowed=if($placement){$Work.MarkerLetter -ceq 'F' -and $Work.Case -cin @('A','B')}else{
                $Work.MarkerLetter -cin @('C','G') -and -not($Work.MarkerLetter -ceq 'G' -and $Work.Case -ceq 'G')
            }
            if ($Work.TargetKind -cne 'Fixture' -or -not $allowed) { throw 'The exclusion marker is outside this fixed experiment scenario.' }
            $path=$Work.MarkerLetter+':\NO_SMS_ON_DRIVE.SMS'
            Assert-DpGuestPath $path
            if ($Work.Action -ceq 'CreateMarker') {
                $bytes=Get-DpGuestHeader
                $proof=Write-DpGuestPayload -Path $path -Bytes $bytes.Length
                [pscustomobject]@{file=$proof;removed=$false}
            }
            else {
                if (Test-Path -LiteralPath $path -ErrorAction Stop) {
                    $null=Assert-DpGuestFileOwner -Path $path -MaximumBytes 4096
                    [IO.File]::Delete($path)
                }
                [pscustomobject]@{removed=(-not(Test-Path -LiteralPath $path -ErrorAction Stop))}
            }
        }
        'PreflightSite' {
            if ($Work.TargetKind -cne 'Site') { throw 'Site preflight requires the exact primary.' }
            $site=Get-DpGuestSite
            $sql=[Data.SqlClient.SqlConnection]::new("Server=localhost;Database=CM_$($Work.SiteCode);Integrated Security=SSPI;Encrypt=False;Connection Timeout=10;Application Name=MemLabsDpExperimentObservation;ApplicationIntent=ReadOnly")
            try {
                $sql.Open();$command=$sql.CreateCommand()
                try {
                    $command.CommandTimeout=20
                    $command.CommandText='SELECT SiteCode,Version,BuildNumber,SiteType,Status,Mode FROM dbo.vSites WHERE SiteCode=@site'
                    $null=$command.Parameters.AddWithValue('@site',$Work.SiteCode)
                    $reader=$command.ExecuteReader()
                    try {
                        if (-not $reader.Read() -or $reader.GetString(0) -cne $Work.SiteCode -or
                            $reader.GetString(1) -cne $site.version -or [int]$reader.GetValue(2) -ne 9141 -or
                            [int]$reader.GetValue(3) -ne 2 -or [int]$reader.GetValue(4) -ne 1 -or [int]$reader.GetValue(5) -ne 0 -or $reader.Read()) {
                            throw 'Independent SQL site identity disagrees with the verified provider observation.'
                        }
                    }
                    finally { $reader.Dispose() }
                }
                finally { $command.Dispose() }
            }
            finally { $sql.Dispose() }
            Initialize-DpGuestModule
            $contracts=@{
                'New-CMSiteSystemServer'=@('SiteSystemServerName','SiteCode')
                'Get-CMSiteSystemServer'=@('SiteSystemServerName','SiteCode')
                'Set-CMDistributionPoint'=@('SiteSystemServerName','SiteCode','Description','Confirm')
                'Add-CMDistributionPoint'=@('SiteSystemServerName','SiteCode','CertificateExpirationTimeUtc','ClientConnectionType','MinimumFreeSpaceMB',
                    'PrimaryContentLibraryLocation','SecondaryContentLibraryLocation','PrimaryPackageShareLocation','SecondaryPackageShareLocation',
                    'Force')
                'New-CMPackage'=@('Name','Path','Description')
                'Start-CMContentDistribution'=@('PackageId','DistributionPointName')
                'Remove-CMPackage'=@('Id','Force')
            }
            foreach ($name in $contracts.Keys) {
                $cmd=Get-Command -Name $name -Module ConfigurationManager -ErrorAction Stop
                foreach ($parameter in $contracts[$name]) {
                    if (-not $cmd.Parameters.ContainsKey($parameter)) { throw "The installed supported cmdlet contract is missing $name/$parameter." }
                }
                $provided=@($contracts[$name])+@('ErrorAction')
                $sets=@($cmd.ParameterSets|Where-Object {
                    $parameters=$_.Parameters
                    @($provided|Where-Object {$_ -notin @($parameters.Name)}).Count -eq 0 -and
                    @($parameters|Where-Object {$_.IsMandatory -and $_.Name -notin $provided}).Count -eq 0
                })
                if($sets.Count -eq 0){throw "The installed supported cmdlet has no compatible parameter set for the fixed $name invocation."}
            }
            $dp=Get-Command Add-CMDistributionPoint -Module ConfigurationManager -ErrorAction Stop
            $baseNames=@('SiteSystemServerName','SiteCode','CertificateExpirationTimeUtc','ClientConnectionType','MinimumFreeSpaceMB','Force','ErrorAction')
            foreach($extra in @(@(),@('PrimaryContentLibraryLocation','PrimaryPackageShareLocation'))){
                $names=@($baseNames)+@($extra)
                $sets=@($dp.ParameterSets|Where-Object {
                    $parameters=$_.Parameters
                    @($names|Where-Object {$_ -notin @($parameters.Name)}).Count -eq 0 -and
                    @($parameters|Where-Object {$_.IsMandatory -and $_.Name -notin $names}).Count -eq 0
                })
                if($sets.Count -eq 0){throw 'The installed cmdlet has no compatible supported non-pull HTTP parameter set for the fixed role arguments.'}
            }
            foreach ($name in @('PrimaryContentLibraryLocation','SecondaryContentLibraryLocation','PrimaryPackageShareLocation','SecondaryPackageShareLocation')) {
                $type=$dp.Parameters[$name].ParameterType
                $underlying=[Nullable]::GetUnderlyingType($type)
                if($underlying){$type=$underlying}
                if (-not $type.IsEnum -or 'F' -cnotin [enum]::GetNames($type) -or 'G' -cnotin [enum]::GetNames($type)) {
                    throw 'Installed DP drive-location parameters do not expose the researched F/G enum contract.'
                }
            }
            Assert-DpGuestNoDedup C
            $logs=@(foreach($name in @('PkgXferMgr.log','distmgr.log')){
                    $path=Join-Path $site.install ('Logs\'+$name)
                    Assert-DpGuestPath $path
                    $null=Get-Item -LiteralPath $path -ErrorAction Stop
                    $path
                })
            $binaries=@(foreach($name in @('pkgxfermgr.dll','distmgr.dll')){
                    $file=Get-Item -LiteralPath (Join-Path $site.install ('bin\x64\'+$name)) -ErrorAction Stop
                    [pscustomobject]@{name=$name;fileVersion=$file.VersionInfo.FileVersion;productVersion=$file.VersionInfo.ProductVersion}
                })
            [pscustomobject]@{
                site=$site;sourceVolume=$volumes[0];logs=$logs;binaries=$binaries;sqlIdentityVerified=$true
                moduleContractVerified=$true;distributionSchema=(Get-DpGuestStatusSchema)
            }
        }
        { $_ -cin @('ObserveRole','InstallRole') } {
            if ($Work.TargetKind -cne 'Site') { throw 'DP role operations require the exact site server.' }
            $null=Get-DpGuestSite
            if ($Work.Action -ceq 'InstallRole') {
                if ((Get-DpGuestRole).present) { throw 'A remote DP role already exists; creation will not be replayed.' }
                Initialize-DpGuestModule
                $systems=@(Get-CMSiteSystemServer -SiteSystemServerName $Work.FixtureFqdn -SiteCode $Work.SiteCode -ErrorAction Stop)
                if ($systems.Count -gt 1) { throw 'Ambiguous site system identity.' }
                if ($systems.Count -eq 0) {
                    $null=New-CMSiteSystemServer -SiteSystemServerName $Work.FixtureFqdn -SiteCode $Work.SiteCode -ErrorAction Stop
                }
                $arguments=@{
                    SiteSystemServerName=$Work.FixtureFqdn;SiteCode=$Work.SiteCode;CertificateExpirationTimeUtc=[datetime]::UtcNow.AddYears(1)
                    ClientConnectionType='Intranet';MinimumFreeSpaceMB=1024;Force=$true;ErrorAction='Stop'
                }
                $driveArguments=@{}
                if ($Work.Case -cin @('A','G')) {
                    $letter=if($Work.Case -ceq 'A'){'F'}else{'G'}
                    $driveArguments.PrimaryContentLibraryLocation=$letter
                    $driveArguments.PrimaryPackageShareLocation=$letter
                }
                elseif ($Work.Case -cne 'B') { throw 'Invalid fixed comparison case.' }
                $null=Add-CMDistributionPoint @arguments @driveArguments
                [pscustomobject]@{submitted=$true;driveArgumentsOmitted=($Work.Case -ceq 'B')}
            }
            else { Get-DpGuestRole }
        }
        { $_ -cin @('CreateSource','CreateFiller') } {
            $null=Assert-DpGuestRoot
            if ($Work.Action -ceq 'CreateSource') {
                if ($Work.TargetKind -cne 'Site' -or $volumes[0].freeBytes -lt (4GB+512MB)) { throw 'The primary source volume lacks measured safe headroom.' }
                Assert-DpGuestNoDedup C
                $directory=Join-Path $root ('source-'+$Work.ArtifactId)
                Assert-DpGuestPath $directory
                if (Test-Path -LiteralPath $directory -ErrorAction Stop) { throw 'The new synthetic package-source directory already exists.' }
                New-DpGuestDirectory $directory
                $proof=Write-DpGuestPayload -Path (Join-Path $directory 'payload.bin') -Bytes 512MB
            }
            else {
                if ($Work.TargetKind -cne 'Fixture') { throw 'Filler is restricted to the exact fixture F: disk.' }
                Assert-DpGuestNoDedup F
                $existing=@(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop|Where-Object Name -CNE 'owner.txt')
                if ($existing.Count) { throw 'Existing or unknown artifacts prevent another filler allocation.' }
                $fresh=Get-DpGuestVolume F
                $placement=$Work.Contains('PlacementScenario') -and $Work.PlacementScenario -is [bool] -and $Work.PlacementScenario
                if($placement -and $Work.Case -cnotin @('A','B')){throw 'Placement pressure is restricted to the two retained F-staging fixtures.'}
                $target=if($placement){768MB}else{192MB}
                $bytes=[long]([math]::Floor(($fresh.freeBytes-$target)/4096)*4096)
                if ($bytes -lt 1MB -or $bytes -gt 2GB) { throw 'The fixed F: pressure target exceeds the aggregate 2GiB cap.' }
                $proof=Write-DpGuestPayload -Path (Join-Path $root ($Work.ArtifactId+'.bin')) -Bytes $bytes
                $after=Get-DpGuestVolume F
                $minimum=if($placement){640MB}else{128MB}
                $maximum=if($placement){896MB}else{256MB}
                if ($after.freeBytes -lt $minimum -or $after.freeBytes -gt $maximum) { throw 'Measured real F: pressure did not meet the fixed scenario headroom window.' }
            }
            [pscustomobject]@{file=$proof;volumes=@(Assert-DpGuestVolumes)}
        }
        { $_ -cin @('RemoveSource','RemoveFiller','RemoveRoot') } {
            Assert-DpGuestPath $root
            if (-not(Test-Path -LiteralPath $root -ErrorAction Stop)) { return [pscustomobject]@{removed=$true;volumes=$volumes} }
            if ($Work.Action -ceq 'RemoveRoot') {
                $rootProof=Get-DpGuestFileProof $root
                if (-not $Work.RootFileId -or $rootProof.fileId -cne $Work.RootFileId -or -not $rootProof.directory) {
                    throw 'Root retirement requires its immutable private NTFS directory identity.'
                }
                if (Test-Path -LiteralPath $ownerPath -ErrorAction Stop) { $null=Assert-DpGuestRoot }
                elseif ($Work.RootRetirementAuthorized -ne $true) { throw 'A missing ownership marker is not authority to adopt a root.' }
                $children=@(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop)
                if (@($children|Where-Object Name -CNE 'owner.txt').Count) { throw 'Unknown or outstanding artifacts prevent root cleanup.' }
                Assert-DpGuestPath $ownerPath
                [IO.File]::Delete($ownerPath)
                [IO.Directory]::Delete($root,$false)
                [pscustomobject]@{removed=(-not(Test-Path -LiteralPath $root -ErrorAction Stop))}
            }
            else {
                $source=$Work.Action -ceq 'RemoveSource'
                if ($source -ne ($Work.TargetKind -ceq 'Site')) { throw 'Synthetic artifact cleanup target mismatch.' }
                $directory=if($source){Join-Path $root ('source-'+$Work.ArtifactId)}else{$root}
                $path=if($source){Join-Path $directory 'payload.bin'}else{Join-Path $root ($Work.ArtifactId+'.bin')}
                Assert-DpGuestPath $directory
                if (Test-Path -LiteralPath $path -ErrorAction Stop) {
                    $null=Assert-DpGuestRoot
                    $maximum=if($source){512MB}else{2GB}
                    $null=Assert-DpGuestFileOwner -Path $path -MaximumBytes $maximum
                    if ($Work.ExpectedHash -and (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $Work.ExpectedHash) {
                        throw 'An allocated synthetic artifact changed after its private receipt.'
                    }
                    [IO.File]::Delete($path)
                }
                elseif(-not(Test-Path -LiteralPath $ownerPath -ErrorAction Stop)){
                    $rootProof=Get-DpGuestFileProof $root
                    if(-not$Work.RootRetirementAuthorized -or -not$Work.RootFileId -or $rootProof.fileId -cne $Work.RootFileId -or
                        -not$rootProof.directory -or ($source -and (Test-Path -LiteralPath $directory -ErrorAction Stop))){
                        throw 'Absent-artifact recovery requires the exact private retiring root identity and no unexpected source directory.'
                    }
                    return [pscustomobject]@{removed=$true;volumes=$volumes}
                }
                else{$null=Assert-DpGuestRoot}
                if ($source -and (Test-Path -LiteralPath $directory -ErrorAction Stop)) { [IO.Directory]::Delete($directory,$false) }
                [pscustomobject]@{removed=(-not(Test-Path -LiteralPath $path -ErrorAction Stop));volumes=@(Assert-DpGuestVolumes)}
            }
        }
        { $_ -cin @('CreatePackage','Distribute','ObservePackage','RemovePackage') } {
            if ($Work.TargetKind -cne 'Site') { throw 'Package operations require the exact site server.' }
            $null=Get-DpGuestSite
            $ns="root\SMS\site_$($Work.SiteCode)"
            if ($Work.PackageId -and $Work.PackageId -cnotmatch ('^'+$Work.SiteCode+'[A-F0-9]{5}$')) { throw 'Invalid private package ID.' }
            if ($Work.PackageName -cnotmatch '^MemLabs-DP-[a-f0-9]{32}$') { throw 'Invalid private package name.' }
            $package=Get-DpGuestPackage
            if ($Work.Action -ceq 'CreatePackage') {
                if ($package) { throw 'A synthetic package already exists; uncertain creation will not be replayed.' }
                $null=Assert-DpGuestRoot
                Initialize-DpGuestModule
                $source=Join-Path $root ('source-'+$Work.ArtifactId)
                $file=Assert-DpGuestFileOwner -Path (Join-Path $source 'payload.bin') -MaximumBytes 512MB
                if ($file.length -ne 512MB -or $file.allocatedBytes -lt 512MB -or
                    (Get-FileHash -LiteralPath (Join-Path $source 'payload.bin') -Algorithm SHA256 -ErrorAction Stop).Hash -cne $Work.ExpectedHash) {
                    throw 'A package source is not the measured fresh real 512MiB payload.'
                }
                $unc='\\'+$env:COMPUTERNAME+'.'+$Work.Domain+'\c$\'+$source.Substring(3)
                $null=New-CMPackage -Name $Work.PackageName -Path $unc -Description ('MemLabsDpStaging|'+$Work.Token) -ErrorAction Stop
                $created=Get-DpGuestPackage
                if (-not $created) { throw 'Supported package creation was accepted but no exact package was observed.' }
                return $created
            }
            if ($Work.Action -ceq 'Distribute') {
                if (-not $package) { throw 'The exact private package is absent before distribution.' }
                Initialize-DpGuestModule
                $null=Start-CMContentDistribution -PackageId $package.packageId -DistributionPointName $Work.FixtureFqdn -ErrorAction Stop
                return [pscustomobject]@{submitted=$true;package=$package}
            }
            if ($Work.Action -ceq 'RemovePackage' -and $package) {
                Initialize-DpGuestModule
                $submissionState='Uncertain'
                $null=Remove-CMPackage -Id $package.packageId -Force -ErrorAction Stop
                return [pscustomobject]@{submitted=$true;submissionState='Accepted';packageId=$package.packageId}
            }
            $statusId=if($Work.PackageId){$Work.PackageId}elseif($package){$package.packageId}else{''}
            if (-not $statusId) { return [pscustomobject]@{package=$null;summary=@();detail=@();contents=@();targets=@()} }
            $summary=@(Get-CimInstance -Namespace $ns -ClassName SMS_PackageStatusDistPointsSummarizer -Filter "PackageID='$statusId'" -ErrorAction Stop|
                    Where-Object { $_.ServerNALPath -ieq $Work.NalPath -and $_.SiteCode -ieq $Work.SiteCode }|
                    Select-Object PackageID,ServerNALPath,SiteCode,State,SourceVersion,LastCopied,SummaryDate)
            $schema=Get-DpGuestStatusSchema
            $detail=@(Get-CimInstance -Namespace $ns -ClassName SMS_DistributionDPStatus -Filter "PackageID='$statusId'" -ErrorAction Stop|
                    Where-Object {
                        $name=([string]$_.$($schema.nameField)).Trim('\')
                        $hostMatches=$name -ieq $Work.FixtureFqdn -or $name -ieq $Work.FixtureVmName
                        $nalMatches=$schema.profile -ceq 'DPNameMessageTime' -or $_.NalPath -ieq $Work.NalPath
                        $_.PackageID -ieq $statusId -and $_.SiteCode -ieq $Work.SiteCode -and $hostMatches -and $nalMatches
                    }|ForEach-Object {
                        [pscustomobject]@{
                            packageId=$_.PackageID;siteCode=$_.SiteCode;dpName=[string]$_.$($schema.nameField);nalPath=$Work.NalPath
                            messageState=$_.MessageState;messageId=$_.MessageID;messageTime=$_.$($schema.timeField);schemaProfile=$schema.profile
                        }
                    })
            if ($summary.Count -gt 1 -or $detail.Count -gt 1) { throw 'Exact package/NAL status rows are ambiguous.' }
            $contents=@(Get-CimInstance -Namespace $ns -ClassName SMS_PackageToContent -Filter "PackageID='$statusId'" -ErrorAction Stop|
                    Select-Object PackageID,ContentID,ContentUniqueID)
            $targets=@(Get-CimInstance -Namespace $ns -ClassName SMS_DistributionPoint -Filter "PackageID='$statusId'" -ErrorAction Stop|
                    Where-Object { $_.ServerNALPath -ieq $Work.NalPath -and $_.SiteCode -ieq $Work.SiteCode }|ForEach-Object {
                        $row=[ordered]@{PackageID=$_.PackageID;ServerNALPath=$_.ServerNALPath;SiteCode=$_.SiteCode;Status=$_.Status}
                        foreach($name in $schema.targetVersionFields){$row[$name]=$_.$name}
                        [pscustomobject]$row
                    })
            [pscustomobject]@{package=$package;summary=$summary;detail=$detail;contents=$contents;targets=$targets}
        }
        'ObserveArtifact' {
            $path=if($Work.OriginalAction -ceq 'CreateFiller'){Join-Path $root ($Work.ArtifactId+'.bin')}else{Join-Path (Join-Path $root ('source-'+$Work.ArtifactId)) 'payload.bin'}
            Assert-DpGuestPath $path
            $present=Test-Path -LiteralPath $path -ErrorAction Stop
            if ($present) { $null=Assert-DpGuestRoot;$null=Assert-DpGuestFileOwner -Path $path -MaximumBytes 2GB }
            [pscustomobject]@{present=$present}
        }
        'ObserveRoot' {
            Assert-DpGuestPath $root
            if (-not(Test-Path -LiteralPath $root -ErrorAction Stop)) { return [pscustomobject]@{present=$false;root=$null} }
            $proof=if($Work.RootRetirementAuthorized -and $Work.RootFileId){
                $value=Get-DpGuestFileProof $root
                if ($value.fileId -cne $Work.RootFileId -or -not $value.directory) { throw 'The retiring root file identity changed.' }
                $value
            }else{Assert-DpGuestRoot}
            [pscustomobject]@{present=$true;root=$proof}
        }
        'ObserveFixturePackages' {
            if ($Work.TargetKind -cne 'Site' -or -not $Work.NalPath) { throw 'Exact fixture package inventory requires the verified site/NAL.' }
            $null=Get-DpGuestSite
            $ns="root\SMS\site_$($Work.SiteCode)"
            $rows=@(foreach($target in @(Get-CimInstance -Namespace $ns -ClassName SMS_DistributionPoint -ErrorAction Stop|
                    Where-Object { $_.ServerNALPath -ieq $Work.NalPath -and $_.SiteCode -ieq $Work.SiteCode })){
                    $id=[string]$target.PackageID
                    if($id -cnotmatch ('^'+$Work.SiteCode+'[A-F0-9]{5}$')){throw 'The exact fixture package assignment is malformed.'}
                    $packages=@(Get-CimInstance -Namespace $ns -Query "SELECT * FROM SMS_PackageBaseclass WHERE PackageID='$id'" -ErrorAction Stop)
                    $authoritative=Get-DpGuestNativePackage -PackageId $id
                    $summaries=@(Get-CimInstance -Namespace $ns -ClassName SMS_PackageStatusDistPointsSummarizer -Filter "PackageID='$id'" -ErrorAction Stop|
                        Where-Object { $_.ServerNALPath -ieq $Work.NalPath -and $_.SiteCode -ieq $Work.SiteCode })
                    if($packages.Count -gt 1 -or $summaries.Count -gt 1){
                        throw ("Native fixture inventory is unverified: package={0}; baseObjects={1}; exactSummaryRows={2}." -f $id,$packages.Count,$summaries.Count)
                    }
                    $package=if($packages.Count -eq 1){Get-CimInstance -InputObject $packages[0] -ErrorAction Stop}else{$null}
                    if($package -and ($null -eq $package.SourceVersion -or $package.SourceVersion -ne $authoritative.sourceVersion)){
                        throw 'Native provider package visibility disagrees with the independent current SQL version.'
                    }
                    $installed=$summaries.Count -eq 1 -and $null -ne $summaries[0].State -and $summaries[0].State -eq 0 -and
                        $summaries[0].SourceVersion -eq $authoritative.sourceVersion -and $authoritative.actionInProgress -eq 0
                    [pscustomobject]@{
                        packageId=$id;name=$authoritative.name;sourceVersion=$authoritative.sourceVersion
                        storedPkgVersion=$(if($package){$package.StoredPkgVersion}else{$null});installed=$installed
                        summaryState=$(if($summaries.Count){$summaries[0].State}else{$null})
                        packageType=$authoritative.packageType;metadataSource='SqlPublicViewAndPerDpSummary';providerObjectVisible=($packages.Count -eq 1)
                    }
            })
            [pscustomobject]@{rows=$rows}
        }
        'ObserveContent' {
            if ($Work.TargetKind -cne 'Fixture' -or $Work.ExpectedHash -cnotmatch '^[A-F0-9]{64}$') { throw 'Fresh content proof requires an exact fixture and private SHA256.' }
            Assert-DpGuestNoDedup F
            Assert-DpGuestNoDedup G
            $files=@(foreach($letter in @('F','G')){
                    $path=$letter+':\SCCMContentLib\FileLib\'+$Work.ExpectedHash.Substring(0,4)+'\'+$Work.ExpectedHash
                    Assert-DpGuestPath $path
                    if (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop) {
                        $proof=Get-DpGuestFileProof -Path $path -Hash
                        if ($proof.length -ne 512MB -or $proof.allocatedBytes -lt 512MB -or
                            ($proof.attributes -band (0x200-bor0x400-bor0x800)) -ne 0 -or $proof.hash -cne $Work.ExpectedHash) {
                            throw 'Installed FileLib content does not prove the fresh real payload bytes.'
                        }
                        $proof
                    }
                })
            if ($files.Count -gt 1) { throw 'The new payload is already duplicated across FileLib volumes; freshness is unverified.' }
            [pscustomobject]@{present=($files.Count -eq 1);files=$files}
        }

        { $_ -cin @('LogSnapshot','ReadLogs') } {
            $processIdentity=''
            if($Work.TargetKind -ceq 'Site'){
                $services=@(Get-CimInstance Win32_Service -Filter "Name='SMS_EXECUTIVE'" -ErrorAction Stop)
                if($services.Count -ne 1 -or $services[0].State -cne 'Running' -or $services[0].ProcessId -le 0){throw 'The primary log-producing service lifetime is unverified.'}
                $process=Get-Process -Id $services[0].ProcessId -ErrorAction Stop
                $processIdentity=[string]$process.Id+'|'+$process.StartTime.ToUniversalTime().ToString('o')
                if($Work.ExpectedProducer -and $Work.ExpectedProducer -cne $processIdentity){throw 'The primary log-producing process restarted during transfer evidence capture.'}
            }
            $records=@(foreach($cursor in @($Work.Logs)){
                    $proof=Get-DpGuestFileProof -Path $cursor.path
                    if ($proof.directory) { throw 'A component log path is not a file.' }
                    if ($Work.Action -ceq 'LogSnapshot') {
                        [pscustomobject]@{path=$cursor.path;fileId=$proof.fileId;offset=$proof.length;lines=@()}
                        continue
                    }
                    if ($proof.fileId -cne $cursor.fileId -or $proof.length -lt $cursor.offset -or $proof.length-$cursor.offset -gt 256KB) {
                        throw 'A component log rotated, truncated or exceeded the bounded capture window; first-failure evidence is inconclusive.'
                    }
                    $stream=[IO.File]::Open($cursor.path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite-bor[IO.FileShare]::Delete))
                    try {
                        $bom=[byte[]]::new(3);$count=$stream.Read($bom,0,3)
                        $encoding=if($count -ge 2 -and $bom[0] -eq 255 -and $bom[1] -eq 254){[Text.UnicodeEncoding]::new($false,$false,$true)}else{[Text.UTF8Encoding]::new($false,$true)}
                        $null=$stream.Seek([long]$cursor.offset,[IO.SeekOrigin]::Begin)
                        $reader=[IO.StreamReader]::new($stream,$encoding,$false,4096,$true)
                        try { $text=$reader.ReadToEnd() } finally { $reader.Dispose() }
                    }
                    finally { $stream.Dispose() }
                    $end=$text.LastIndexOf("`n")
                    $complete=if($end -ge 0){$text.Substring(0,$end+1)}else{''}
                    [pscustomobject]@{
                        path=$cursor.path;fileId=$proof.fileId;startOffset=[long]$cursor.offset;offset=([long]$cursor.offset+$encoding.GetByteCount($complete))
                        lines=@($complete -split '\r?\n'|Where-Object { $_ })
                    }
                })
            [pscustomobject]@{
                observedUtc=[datetime]::UtcNow.ToString('o');timeZone=[TimeZoneInfo]::Local.Id;producerComputer=$env:COMPUTERNAME
                producerKind=$Work.TargetKind;processIdentity=$processIdentity;logs=$records
            }
        }
        default { throw 'Unsupported closed DP guest action.' }
    }
    }
    catch {
        [pscustomobject]@{
            dpGuestFailure=$true;submissionState=$submissionState;action=$Work.Action
            message=$_.Exception.Message;errorType=$_.Exception.GetType().FullName
        }
    }
}

function Get-MemLabsControlDpBindings {
    param([Parameter(Mandatory)]$Reference,[Parameter(Mandatory)][string]$ClientSid)

    $plan=$Reference.Retained.Plan
    $config=$plan.Configuration
    $verifiedVms=@($Reference.Proof.vms)
    if($verifiedVms.Count -ne 5 -or @($verifiedVms.vmId|Sort-Object -Unique).Count -ne 5 -or
        @($verifiedVms.name|Sort-Object -Unique).Count -ne 5){
        throw 'Fresh protected verification must bind all five exact lab VM GUIDs before experiment execution.'
    }
    $vms=@(foreach($definition in $config.virtualMachines){
            $name=$config.vmOptions.prefix+$definition.vmName
            $proof=@($verifiedVms|Where-Object name -CEQ $name)
            $verifiedId=[guid]::Empty
            if($proof.Count -ne 1 -or $proof[0].vmId -isnot [string] -or
                -not[guid]::TryParseExact($proof[0].vmId,'D',[ref]$verifiedId) -or $verifiedId -eq [guid]::Empty){
                throw 'The protected verification does not identify this exact configured lab machine.'
            }
            if($definition.vmName -cin @('DPF','DPAUTO','DPG')){
                $receipt=Read-MemLabsControlPrivateJson -Path (Join-Path $Reference.Retained.SourceRoot ("Ownership\$name.json")) -Boundary $Reference.Paths.RuntimeRoot
                if ($receipt.SchemaVersion -ne 1 -or $receipt.OperationId -cne $Reference.SourceId.ToString('D') -or
                    $receipt.ConfigurationHash -cne $plan.ConfigurationHash -or $receipt.Name -cne $name -or
                    $receipt.VmId -cne $verifiedId.ToString('D') -or $receipt.Domain -ine $config.vmOptions.domainName -or
                    $receipt.InitialTargetAbsent -ne $true -or $receipt.ApprovalMode -cne 'CreatedUnderLease') {
                    throw 'An exact private fixture creation receipt is missing or changed.'
                }
            }
            $vm=Get-VM -Id $verifiedId -ErrorAction Stop
            if ($vm.Id -ne $verifiedId -or $vm.Name -cne $name -or [string]$vm.State -cne 'Running') { throw 'An exact privately verified lab VM is no longer Running.' }
            [pscustomobject]@{name=$name;vmId=$vm.Id.ToString('D');baseName=$definition.vmName}
        })
    if ($vms.Count -ne 5 -or @($vms.vmId|Sort-Object -Unique).Count -ne 5) { throw 'Five distinct privately verified lab identities are required.' }
    $hostSettings=Read-MemLabsControlPrivateJson -Path (Join-Path $Reference.Paths.RuntimeRoot 'host.json') -Boundary $Reference.Paths.RuntimeRoot
    $inventory=Get-MemLabsControlLabInventory -RetireVmIds @($vms.vmId) -RepositoryRoot $hostSettings.repositoryRoot
    if ($inventory.OldDomain -ine $config.vmOptions.domainName -or $inventory.BasePath -ine $plan.Inventory.BasePath -or
        -not(Test-MemLabsControlPreservedLabVms -Baseline @($plan.Inventory.Preserve) -ObservedUtc ([datetimeoffset]$plan.ObservedUtc))) {
        throw 'The private lab storage/domain or preserved DHCP continuity changed.'
    }
    foreach ($fixture in $Reference.Proof.fixtures) {
        $bound=@($vms|Where-Object vmId -CEQ $fixture.vmId)
        if ($bound.Count -ne 1 -or $bound[0].name -cne $fixture.name -or $bound[0].baseName -cnotin @('DPF','DPAUTO','DPG')) {
            throw 'The fixture proof does not match the exact retained creation identity.'
        }
        $disks=@(Get-MemLabsControlDpHostDiskBindings -VM (Get-VM -Id ([guid]$fixture.vmId) -ErrorAction Stop) `
                -BasePath $plan.Inventory.BasePath -Domain $config.vmOptions.domainName)
        if (($disks|ConvertTo-Json -Depth 12 -Compress) -cne ($fixture.hostDisks|ConvertTo-Json -Depth 12 -Compress)) {
            throw 'A fixture attachment or complete private parent graph changed after verification.'
        }
    }
    return [pscustomobject]@{vms=$vms;inventory=$inventory;inventoryHash=(Get-MemLabsControlLabInventoryHash -Inventory $inventory);clientSid=$ClientSid}
}

function Assert-MemLabsControlDpHostHeadroom {
    param([Parameter(Mandatory)]$Bindings,[switch]$Cleanup)

    $memory=Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    if ($null -eq $memory.FreePhysicalMemory) { throw 'Current host memory headroom was not measured.' }
    $storage=@(foreach($directory in @($Bindings.inventory.Retire.Directory|Sort-Object -Unique)){
            $volumes=@(Get-Volume -FilePath $directory -ErrorAction Stop)
            if ($volumes.Count -ne 1 -or $null -eq $volumes[0].SizeRemaining) { throw 'Current host backing-volume headroom was not measured.' }
            [pscustomobject]@{volumeId=[string]$volumes[0].UniqueId;freeBytes=[long]$volumes[0].SizeRemaining}
        })
    if (-not $Cleanup -and ([long]$memory.FreePhysicalMemory*1KB -lt 2GB -or @($storage|Where-Object freeBytes -LT 16GB).Count)) {
        throw 'The host lacks the fixed 2GiB available-memory / 16GiB backing-volume safety headroom.'
    }
    return [pscustomobject]@{observedUtc=[datetime]::UtcNow.ToString('o');freeMemoryBytes=([long]$memory.FreePhysicalMemory*1KB);storage=$storage}
}

function Get-MemLabsControlDpLedger {
    param([Parameter(Mandatory)]$Context)

    $directory=Join-Path $Context.ExperimentRoot 'Actions'
    $files=@(Get-ChildItem -LiteralPath $directory -File -Filter '*.intent.json' -ErrorAction Stop|Sort-Object Name|Select-Object -First 513)
    if ($files.Count -gt 512) { throw 'The immutable experiment ledger exceeded its fixed action bound.' }
    foreach ($file in $files) {
        if ($file.Name -cnotmatch '^[a-f0-9]{32}\.intent\.json$') { throw 'An unknown immutable ledger entry was found.' }
        $intent=Read-MemLabsControlPrivateJson -Path $file.FullName -Boundary $Context.Reference.Paths.RuntimeRoot
        if ($intent.schemaVersion -ne 1 -or $intent.experimentId -cne $Context.Manifest.experimentId -or
            $intent.vmId -cnotin @($Context.Manifest.vms.vmId)) { throw 'An immutable artifact intent has an invalid experiment/VM binding.' }
        $resultPath=$file.FullName.Replace('.intent.json','.result.json')
        $result=if(Test-Path -LiteralPath $resultPath -ErrorAction Stop){
            Read-MemLabsControlPrivateJson -Path $resultPath -Boundary $Context.Reference.Paths.RuntimeRoot
        }else{$null}
        $failurePath=$file.FullName.Replace('.intent.json','.failure.json')
        $failure=if(Test-Path -LiteralPath $failurePath -ErrorAction Stop){
            Read-MemLabsControlPrivateJson -Path $failurePath -Boundary $Context.Reference.Paths.RuntimeRoot
        }else{$null}
        [pscustomobject]@{intent=$intent;result=$result;failure=$failure}
    }
}

function New-MemLabsControlDpWork {
    param([Parameter(Mandatory)]$Context,[Parameter(Mandatory)][string]$Target,[Parameter(Mandatory)][string]$Action)

    $caseNames=@{A='DPF';B='DPAUTO';G='DPG'}
    $site=$Target -ceq 'Site'
    $baseName=if($site){'PS1SITE'}else{$caseNames[$Target]}
    $vm=@($Context.Manifest.vms|Where-Object baseName -CEQ $baseName)
    if ($vm.Count -ne 1) { throw 'Invalid closed experiment target.' }
    $fixture=if($site){$null}else{@($Context.Manifest.fixtures|Where-Object vmId -CEQ $vm[0].vmId)[0]}
    $rootId=''
    if ($Context.Roots.ContainsKey($vm[0].vmId)) { $rootId=$Context.Roots[$vm[0].vmId] }
    return @{
        Action=$Action;ExperimentId=$Context.Manifest.experimentId
        ArtifactId=$(if($Action -ceq 'CreateFiller'){[guid]::NewGuid().ToString('D')}else{$Context.RequestId.ToString('D')})
        Token=[guid]::NewGuid().ToString('D');RootToken=$Context.Manifest.rootToken;RootFileId=$rootId
        TargetKind=$(if($site){'Site'}else{'Fixture'});VmId=$vm[0].vmId;VmName=$vm[0].name
        Domain=$Context.Manifest.domain;Prefix=$Context.Manifest.prefix;SiteCode=$Context.Manifest.siteCode
        Case=$Target;FixtureFqdn='';FixtureVmName='';ExpectedVolumes=$(if($fixture){@($fixture.guest.volumes)}else{@()})
        Netbios=$Context.Manifest.netbios;ExpectedNetwork=$Context.Reference.Retained.Plan.Inventory.Network;PrimarySetupIdentity=$null
        ExpectedSourceVolume=$Context.Manifest.sourceVolume;ExpectedFileId='';ExpectedHash=''
        MarkerLetter='';PackageId='';PackageName='';NalPath='';Logs=@();OriginalAction='';RootRetirementAuthorized=$false;ExpectedProducer='';InspectSetup=$false
        PlacementScenario=($Context.Manifest.Contains('markerPlacement') -and $Context.Manifest.markerPlacement -eq $true)
    }
}

function Invoke-MemLabsControlDpCall {
    param([Parameter(Mandatory)]$Context,[Parameter(Mandatory)][Collections.IDictionary]$Work,[switch]$Write)

    $writes=@('CreateRoot','CreateMarker','RemoveMarker','InstallRole','CreateSource','CreateFiller','RemoveSource',
        'RemoveFiller','RemoveRoot','CreatePackage','Distribute','RemovePackage','EnsureSetupPrerequisites','RefreshOwnedRole','VerifySetupConnectivity','RefreshDnsCache')
    if($Context.Manifest.Contains('markerPlacement') -and $Context.Manifest.markerPlacement -eq $true -and
        $Work.Action -cin @('InstallRole','EnsureSetupPrerequisites','RefreshOwnedRole','VerifySetupConnectivity','RefreshDnsCache')){
        throw 'A marker-placement measurement cannot provision, refresh or reconfigure existing roles.'
    }
    if (($Work.Action -cin $writes) -ne [bool]$Write) { throw 'The fixed guest action mutation classification is inconsistent.' }
    $intentPath=''
    if ($Write) {
        $fresh=Get-MemLabsControlDpReference -ClientSid $Context.ClientSid -ReferenceOperationId $Context.ExperimentId -Step Cleanup
        $bindings=Get-MemLabsControlDpBindings -Reference $fresh -ClientSid $Context.ClientSid
        if ($bindings.inventoryHash -cne $Context.Manifest.inventoryHash) { throw 'The complete host storage/checkpoint/attachment graph changed before a write.' }
        $cleanup=$Work.Action -clike 'Remove*'
        $Context.Headroom=Assert-MemLabsControlDpHostHeadroom -Bindings $bindings -Cleanup:$cleanup
        $intentPath=Join-Path $Context.ExperimentRoot ('Actions\'+[guid]::NewGuid().ToString('N')+'.intent.json')
        Write-MemLabsControlDpRecord -Path $intentPath -Value @{
            schemaVersion=1;experimentId=$Context.Manifest.experimentId;operationId=$Context.RequestId.ToString('D')
            vmId=$Work.VmId;step=$Context.Step;stage=$Context.Stage;createdUtc=[datetime]::UtcNow.ToString('o');work=$Work
        }
        $Context.MutationStarted=$true
        $Context.LastWork=@{}+$Work
        if ($Work.TargetKind -ceq 'Fixture') { $Context.LastFixtureWork=@{}+$Work }
    }
    try {
        $timeoutSeconds=if($Work.Action -ceq 'EnsureSetupPrerequisites'){1200}else{120}
        $result=Invoke-MemLabsControlVerifiedDomainCommand -VmId $Work.VmId -VmName $Work.VmName `
            -Domain $Context.Manifest.domain -DomainNetBiosName $Context.Manifest.netbios -Credential $Context.Credential `
            -ScriptBlock ${function:Invoke-MemLabsControlDpGuestAction} -ArgumentList @($Work) -TimeoutSeconds $timeoutSeconds
    }
    catch {
        $original=$_
        if ($Write) {
            $failure=@{
                schemaVersion=1;submissionState=$(if($_.Exception.Data['FailureReason'] -ceq 'GuestIdentityUnverified'){'NotSubmitted'}else{'Uncertain'})
                errorType=$_.Exception.GetType().FullName
            }
            try { Write-MemLabsControlDpRecord -Path $intentPath.Replace('.intent.json','.failure.json') -Value $failure }
            catch { $original.Exception.Data['LedgerRetentionError']=$_.Exception.GetType().FullName }
        }
        throw $original
    }
    if ($Write) {
        Write-MemLabsControlDpRecord -Path $intentPath.Replace('.intent.json','.result.json') -Value @{
            schemaVersion=1;observedUtc=[datetime]::UtcNow.ToString('o');value=$result
        }
    }
    if ($result.PSObject.Properties['dpGuestFailure'] -and $result.dpGuestFailure) {
        $errorRecord=[InvalidOperationException]::new([string]$result.message)
        $errorRecord.Data['GuestErrorType']=$result.errorType
        $errorRecord.Data['SubmissionState']=$result.submissionState
        throw $errorRecord
    }
    if ($Write -and $Work.Action -ceq 'CreateRoot') { $Context.Roots[$Work.VmId]=$result.root.fileId }
    return $result
}

function Get-MemLabsControlDpCaseObservation {
    param([Parameter(Mandatory)]$Context,[Parameter(Mandatory)][string]$Case,[switch]$IncludeSetup)

    $siteWork=New-MemLabsControlDpWork -Context $Context -Target Site -Action ObserveRole
    $fixtureWork=New-MemLabsControlDpWork -Context $Context -Target $Case -Action ObserveFixture
    $siteWork.Case=$Case
    $siteWork.FixtureFqdn=$fixtureWork.VmName+'.'+$Context.Manifest.domain
    $siteWork.FixtureVmName=$fixtureWork.VmName
    $fixtureWork.InspectSetup=[bool]$IncludeSetup
    $role=Invoke-MemLabsControlDpCall -Context $Context -Work $siteWork
    $guest=Invoke-MemLabsControlDpCall -Context $Context -Work $fixtureWork
    return [pscustomobject]@{role=$role;guest=$guest;vmId=$fixtureWork.VmId;case=$Case}
}

function Invoke-MemLabsControlDpInspection {
    param([Parameter(Mandatory)]$Context)

    Set-MemLabsControlDpStage -Context $Context -Stage 'Read-only inspection of exact retained DP readiness and setup evidence'
    foreach($case in @('A','B','G')){
        $observation=Get-MemLabsControlDpCaseObservation -Context $Context -Case $case -IncludeSetup
        $work=New-MemLabsControlDpWork -Context $Context -Target Site -Action InspectSetupLogs
        $fixture=New-MemLabsControlDpWork -Context $Context -Target $case -Action ObserveFixture
        $work.Case=$case;$work.FixtureFqdn=$fixture.VmName+'.'+$Context.Manifest.domain;$work.FixtureVmName=$fixture.VmName
        $captured=Invoke-MemLabsControlDpCall -Context $Context -Work $work
        $logs=@(foreach($log in $captured.logs){
            [pscustomobject]@{
                path=$log.path;status=$log.status;bytesRead=$log.bytesRead
                tailTruncated=$log.tailTruncated;matchingLineCount=$log.matchingLineCount
                lines=@($log.lines|ForEach-Object {ConvertTo-MemLabsControlDpSafeText -Context $Context -Text $_ -MaximumLength 1024})
            }
        })
        $observation|Add-Member -NotePropertyName setupLogs -NotePropertyValue $logs
        if($observation.role.present -and $observation.role.nalPath){
            $inventory=New-MemLabsControlDpWork -Context $Context -Target Site -Action ObserveFixturePackages
            $inventory.NalPath=$observation.role.nalPath
            $native=Invoke-MemLabsControlDpCall -Context $Context -Work $inventory
            $rows=@(foreach($row in $native.rows){
                [pscustomobject]@{
                    packageId=$row.packageId;name=(ConvertTo-MemLabsControlDpSafeText -Context $Context -Text $row.name -MaximumLength 256)
                    sourceVersion=$row.sourceVersion;storedPkgVersion=$row.storedPkgVersion;installed=$row.installed;summaryState=$row.summaryState
                    metadataSource=$row.metadataSource;providerObjectVisible=$row.providerObjectVisible;packageType=$row.packageType
                }
            })
            $observation|Add-Member -NotePropertyName nativePackages -NotePropertyValue $rows
        }
        $Context.Cases[$case]=$observation
    }
}

function Assert-MemLabsControlDpRoleSettings {
    param([Parameter(Mandatory)]$Observation)
    $role=$Observation.role
    $expected=if($Observation.case -ceq 'A'){'F:'}elseif($Observation.case -ceq 'G'){'G:'}else{''}
    foreach($name in @('DPDrive','DPShareDrive')){
        if($null -eq $role.strings[$name]){throw 'An exact configured drive preference is unverified.'}
    }
    foreach($name in @('MinFreeSpace','IsPullDP','PreStagingAllowed','IsPXE','SslState')){
        if($null -eq $role.numbers[$name]){throw 'An exact configured HTTP/feature/reserve setting is unverified.'}
    }
    if (-not$role.present -or $role.strings.DPDrive -cne $expected -or $role.strings.DPShareDrive -cne $expected -or
        $role.numbers.MinFreeSpace -ne 1024 -or $role.numbers.IsPullDP -ne 0 -or $role.numbers.PreStagingAllowed -ne 0 -or
        $role.numbers.IsPXE -ne 0 -or $role.numbers.SslState -ne 0) { throw 'The actual explicit/Automatic preference, 1024MiB reserve or HTTP/non-PXE settings differ from the fixed comparison.' }
}

function Test-MemLabsControlDpCaseReady {
    param([Parameter(Mandatory)]$Observation,[switch]$RequireG,[switch]$AllowGDiscovery)

    $role=$Observation.role
    if (-not $role.present -or -not $role.ready) { return $false }
    Assert-MemLabsControlDpRoleSettings -Observation $Observation
    $version=[version]$role.strings.Version
    if ($version.Major -ne 5 -or $version.Minor -ne 0 -or $version.Build -ne 9141) { throw 'A DP role version no longer matches the tested build family.' }
    $shares=@($Observation.guest.shares|Where-Object Name -CEQ 'SMS_DP$')
    if ($shares.Count -ne 1) { return $false }
    $letter=if($Observation.case -ceq 'G'){'G'}else{'F'}
    if ($shares[0].Path -inotmatch ('^'+$letter+':\\')) { throw 'The actual SMS_DP$ initial backing volume is not the intended comparison mapping.' }
    if (@($Observation.guest.logs).Count -gt 1 -or @($Observation.guest.binaries).Count -lt 1) { return $false }
    if ($RequireG) {
        if (-not $AllowGDiscovery) {
            foreach ($name in @('AvailableContentLibDrivesList','AvailablePkgShareDrivesList')) {
                if ($role.strings[$name] -cnotmatch '^[A-Z]+$' -or $role.strings[$name] -cnotmatch 'G') { return $false }
            }
            foreach ($name in @('ContentLibUsableDrives','UsablePackageShareDrives')) {
                $value=@($Observation.guest.registry[$name])-join ';'
                if ($value -inotmatch '(?:^|[^A-Z0-9])G:\\') { return $false }
            }
        }
        if (@($Observation.guest.markers|Where-Object { $_.letter -ceq 'G' -and $_.present }).Count -or
            @($Observation.guest.volumes|Where-Object { $_.letter -ceq 'G' -and $_.freeBytes -ge 2GB }).Count -ne 1) { return $false }
    }
    return $true
}

function Wait-MemLabsControlDpCase {
    param([Parameter(Mandatory)]$Context,[Parameter(Mandatory)][string]$Case,[switch]$RequireG,[int]$Seconds=900)

    $deadline=[datetime]::UtcNow.AddSeconds($Seconds)
    do {
        $observation=Get-MemLabsControlDpCaseObservation -Context $Context -Case $Case
        $Context.Cases[$Case]=$observation
        if (Test-MemLabsControlDpCaseReady -Observation $observation -RequireG:$RequireG) { return $observation }
        if ([datetime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Seconds 5
    } while ($true)
    if ($RequireG) { throw 'Healthy G: was not proven in both supported provider and registry candidate lists. Stop and establish the release-supported discovery path; never edit generated lists.' }
    $missing=if($observation.role.PSObject.Properties['missingProperties']){@($observation.role.missingProperties)-join ','}else{''}
    throw ("Case {0} installation readiness failed: rolePresent={1}; missingProperties={2}; stagingShares={3}; providerLogs={4}; providerBinaries={5}." -f
        $Case,$observation.role.present,$missing,@($observation.guest.shares|Where-Object Name -CEQ 'SMS_DP$').Count,
        @($observation.guest.logs).Count,@($observation.guest.binaries).Count)
}

function Remove-MemLabsControlDpOwnedPackages {
    param([Parameter(Mandatory)]$Context,[switch]$RequestOnly)

    $packages=@(Get-MemLabsControlDpLedger -Context $Context|Where-Object { $_.intent.work.Action -ceq 'CreatePackage' })
    foreach ($entry in $packages) {
        $work=@{}+$entry.intent.work
        $work.Action='RemovePackage'
        if ($entry.result -and $entry.result.value.Contains('packageId')) { $work.PackageId=$entry.result.value.packageId }
        $removals=@(Get-MemLabsControlDpLedger -Context $Context|Where-Object {
                $_.intent.work.Action -ceq 'RemovePackage' -and $_.intent.work.ArtifactId -ceq $work.ArtifactId
            })
        $unsubmitted=$removals.Count -gt 0
        foreach ($removal in $removals) {
            $known=$null
            if ($removal.result -and $removal.result.value.Contains('submissionState')) { $known=$removal.result.value.submissionState }
            elseif ($removal.failure) { $known=$removal.failure.submissionState }
            if ($known -cne 'NotSubmitted') { $unsubmitted=$false }
        }
        if ($removals.Count -eq 0 -or $unsubmitted) {
            $result=Invoke-MemLabsControlDpCall -Context $Context -Work $work -Write
            if ($result.PSObject.Properties['packageId'] -and $result.packageId) { $work.PackageId=$result.packageId }
        }
        elseif (-not $work.PackageId) {
            foreach ($removal in $removals) {
                if ($removal.result -and $removal.result.value.Contains('packageId')) { $work.PackageId=$removal.result.value.packageId }
            }
        }
        if ($RequestOnly) { continue }
        $work.Action='ObservePackage'
        $deadline=[datetime]::UtcNow.AddMinutes(5)
        do {
            $observed=Invoke-MemLabsControlDpCall -Context $Context -Work $work
            if (-not $observed.package -and @($observed.summary).Count -eq 0 -and @($observed.detail).Count -eq 0 -and
                @($observed.targets).Count -eq 0) { break }
            if ([datetime]::UtcNow -ge $deadline) { throw 'Supported removal of a ledger-owned package did not reach the exact package/NAL absence postcondition.' }
            Start-Sleep -Seconds 5
        } while ($true)
    }
}

function Remove-MemLabsControlDpArtifacts {
    param([Parameter(Mandatory)]$Context,[string[]]$Actions=@('CreateFiller','CreateSource'))

    $entries=@(Get-MemLabsControlDpLedger -Context $Context|Where-Object { $_.intent.work.Action -cin $Actions })
    $failures=[Collections.Generic.List[Exception]]::new()
    foreach ($entry in $entries) {
        try {
        $work=@{}+$entry.intent.work
        $work.Action=switch -CaseSensitive ($work.Action) {
            CreateFiller {'RemoveFiller'};CreateSource {'RemoveSource'};CreateMarker {'RemoveMarker'};CreateRoot {'RemoveRoot'}
        }
        if ($entry.result -and $entry.result.value.Contains('file')) {
            $work.ExpectedFileId=$entry.result.value.file.fileId
            $work.ExpectedHash=$entry.result.value.file.hash
        }
        if($work.Action -cin @('RemoveSource','RemoveFiller')){
            $retirements=@(Get-MemLabsControlDpLedger -Context $Context|Where-Object {
                $_.intent.work.Action -ceq 'RemoveRoot' -and $_.intent.vmId -ceq $entry.intent.vmId -and $_.intent.work.RootFileId
            })
            if($retirements.Count){
                $identities=@($retirements.intent.work.RootFileId|Sort-Object -Unique)
                if($identities.Count -ne 1 -or ($work.RootFileId -and $work.RootFileId -cne $identities[0])){throw 'Artifact/root retirement identities disagree.'}
                $work.RootFileId=$identities[0];$work.RootRetirementAuthorized=$true
            }
        }
        if ($work.Action -ceq 'RemoveRoot') {
            if ($entry.result -and $entry.result.value.Contains('root')) { $work.RootFileId=$entry.result.value.root.fileId }
            $retirements=@(Get-MemLabsControlDpLedger -Context $Context|Where-Object {
                $_.intent.work.Action -ceq 'RemoveRoot' -and $_.intent.vmId -ceq $entry.intent.vmId -and $_.intent.work.RootFileId
            })
            if ($retirements.Count) {
                $identities=@($retirements.intent.work.RootFileId|Sort-Object -Unique)
                if ($identities.Count -ne 1 -or ($work.RootFileId -and $work.RootFileId -cne $identities[0])) { throw 'Private root retirement identities disagree.' }
                $work.RootFileId=$identities[0];$work.RootRetirementAuthorized=$true
            }
            $observe=@{}+$work;$observe.Action='ObserveRoot'
            $root=Invoke-MemLabsControlDpCall -Context $Context -Work $observe
            if (-not $root.present) { continue }
            $work.RootFileId=$root.root.fileId;$work.RootRetirementAuthorized=$true
        }
        $result=Invoke-MemLabsControlDpCall -Context $Context -Work $work -Write
        if (-not $result.removed) { throw 'Ledger-owned artifact cleanup did not independently verify exact absence.' }
        }
        catch {$failures.Add($_.Exception)}
    }
    if($failures.Count){throw [AggregateException]::new('One or more exact owned artifacts could not be recovered; independent entries were still attempted.',$failures)}
}

function ConvertFrom-MemLabsControlDpLogLine {
    param([Parameter(Mandatory)][string]$Line,[Parameter(Mandatory)][string]$TimeZone)

    $fields=@{};$format='';$severity=0
    if($Line -match '^<!\[LOG\[(?<message>.*?)\]LOG\]!>'){
        $fields.message=$Matches.message;$format='CMTrace'
        foreach($name in @('time','date','component','thread','type')){
            if($Line -notmatch ('\b'+$name+'="([^"]+)"')){return @{parsed=$false;reason=('Missing'+$name)}}
            $fields[$name]=$Matches[1]
        }
        if($fields.time -notmatch '^(?<clock>\d{2}:\d{2}:\d{2}\.\d{3})(?<bias>[+-]\d{1,4})$'){return @{parsed=$false;reason='MissingWindowsBias'}}
        $fields.clock=$Matches.clock;$fields.bias=$Matches.bias;$severity=[int]$fields.type
    }
    elseif($Line -match '^(?<message>.*?)\s+\$\$<(?<component>[^<>]+)><(?<date>\d{2}-\d{2}-\d{4}) (?<clock>\d{2}:\d{2}:\d{2}\.\d{3})(?<bias>[+-]\d{1,4})><thread=(?<thread>\d+) \(0x(?<hex>[0-9A-Fa-f]+)\)>$'){
        foreach($name in @('message','component','date','clock','bias','thread','hex')){$fields[$name]=$Matches[$name]}
        if([Convert]::ToUInt32($fields.hex,16) -ne [uint32]$fields.thread){return @{parsed=$false;reason='ContradictoryThread'}}
        $format='Server'
    }
    elseif($Line -match '^\[(?<thread>[0-9A-Fa-f]+)\]\[[A-Za-z]{3} (?<date>\d{2}/\d{2}/\d{4}) (?<clock>\d{2}:\d{2}:\d{2})\]:(?<message>.*)$'){
        foreach($name in @('message','date','clock')){$fields[$name]=$Matches[$name]}
        $fields.thread=[Convert]::ToUInt32($Matches.thread,16).ToString();$fields.component='SMSDPPROV';$format='DPProvider'
    }
    else{return @{parsed=$false;reason='UnsupportedEnvelope'}}
    [uint32]$thread=0
    if(-not[uint32]::TryParse([string]$fields.thread,[ref]$thread) -or $thread -eq 0){return @{parsed=$false;reason='MissingThreadIdentity'}}
    $pattern=if($format -ceq 'DPProvider'){'MM/dd/yyyy HH:mm:ss'}else{'MM-dd-yyyy HH:mm:ss.fff'}
    [datetime]$local=[datetime]::MinValue
    if(-not[datetime]::TryParseExact(($fields.date+' '+$fields.clock),$pattern,[Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::None,[ref]$local)){return @{parsed=$false;reason='InvalidTimestamp'}}
    if($format -ceq 'DPProvider'){
        $zone=[TimeZoneInfo]::FindSystemTimeZoneById($TimeZone)
        if($zone.IsAmbiguousTime($local) -or $zone.IsInvalidTime($local)){return @{parsed=$false;reason='AmbiguousLocalTimestamp'}}
        $utc=[TimeZoneInfo]::ConvertTimeToUtc($local,$zone)
    }
    else{
        [int]$bias=0
        if(-not[int]::TryParse([string]$fields.bias,[ref]$bias) -or [math]::Abs($bias) -gt 840){return @{parsed=$false;reason='InvalidWindowsBias'}}
        $utc=[datetime]::SpecifyKind($local.AddMinutes($bias),[DateTimeKind]::Utc)
    }
    return @{
        parsed=$true;format=$format;message=$fields.message.TrimStart('~');component=$fields.component
        thread=$thread.ToString();utc=$utc;severity=$severity;raw=$Line
    }
}

function Get-MemLabsControlDpTransferDecision {
    param([Parameter(Mandatory)]$State,[Parameter(Mandatory)]$Status,[Parameter(Mandatory)][string]$PackageId,
        [Parameter(Mandatory)][string]$Fqdn,[Parameter(Mandatory)][string]$Hash,[object[]]$LogRecords=@(),[switch]$RequireLogs,[switch]$MeasurePlacement)

    if(-not$State.Contains('Events')){$State.Events=[Collections.Generic.List[object]]::new();$State.Unmeasured=$false;$State.ParsedSenderRecords=0}
    if($MeasurePlacement -and -not $State.Contains('PlacementBoundaries')){$State.PlacementBoundaries=@{}}
    foreach($record in $LogRecords){
        foreach($log in $record.logs){
            $index=0
            foreach($line in $log.lines){
                $parsed=ConvertFrom-MemLabsControlDpLogLine -Line $line -TimeZone $record.timeZone
                $relevant=$line.IndexOf($PackageId,[StringComparison]::OrdinalIgnoreCase) -ge 0 -or $line.IndexOf($Hash,[StringComparison]::OrdinalIgnoreCase) -ge 0
                if(-not$parsed.parsed){if($relevant){$State.Unmeasured=$true};continue}
                if($record.producerKind -cne 'Site' -or [IO.Path]::GetFileName($log.path) -ine 'PkgXferMgr.log' -or
                    $parsed.component -inotmatch '^(?:SMS_PACKAGE_TRANSFER_MANAGER|PkgXferMgr)$'){continue}
                if(-not$record.producerComputer -or -not$record.processIdentity -or -not$log.fileId){$State.Unmeasured=$true;continue}
                $State.ParsedSenderRecords++
                $State.Events.Add([pscustomobject]@{
                    parsed=$parsed;path=$log.path;line=$line;producerComputer=$record.producerComputer;producerKind=$record.producerKind
                    processIdentity=$record.processIdentity;observedUtc=$record.observedUtc;timeZone=$record.timeZone
                    order=([long]$log.startOffset*1024+$index);fileId=$log.fileId
                    cursor=@{path=$log.path;fileId=$log.fileId;offset=$log.startOffset}
                })
                $index++
            }
        }
    }
    $State.FirstFailure=$null;$State.Threads=@{}
    foreach($logEvent in @($State.Events|Sort-Object {$_.parsed.utc},order)){
        $parsed=$logEvent.parsed;$message=$parsed.message
        $key=$logEvent.producerComputer+'|'+$logEvent.processIdentity+'|'+$parsed.component+'|'+$parsed.thread
        if($message -match '(?i)^Sending thread starting for Job:\s*(?<job>\d+).*?\bpackage:\s*(?<package>[A-Z][A-Z0-9]{2}[A-F0-9]{5}).*?\bVersion:\s*(?<version>\d+).*?\bserver:\s*(?<server>[^ ,;]+)'){
            $State.Threads[$key]=@{
                matched=($Matches.package -ieq $PackageId -and $Matches.server.Trim('\') -ieq $Fqdn)
                version=[long]$Matches.version;job=$Matches.job;content=$false;file=$false;import=$false
            }
            if($MeasurePlacement -and $State.Threads[$key].matched){$State.Identifiers[('JobID='+$Matches.job)]=$true}
            continue
        }
        if(-not$State.Threads.ContainsKey($key) -or -not$State.Threads[$key].matched){continue}
        $context=$State.Threads[$key]
        if($message -match '(?i)^Sending (?:legacy )?content\b'){$context.content=$true}
        if($message -match "(?i)^Sending file '"){$context.file=$true}
        if($message -match '(?i)\b(?:AddFile|AddFileMetaData|FileLib)\b'){$context.import=$true}
        if($MeasurePlacement -and $context.content -and $context.file -and
            $message -match '^Adding (?<file>.+) file in (?<content>.+)\.$' -and
            $Matches.file -ceq 'payload.bin' -and $Matches.content -ieq ($PackageId+'.'+$context.version)){
            $context.import=$true;$context.importFile=$Matches.file;$context.importContent=$Matches.content
            $State.PlacementBoundaries[$key+'|'+$context.job+'|'+$context.version]=@{
                jobId=$context.job;version=$context.version;relativeFile=$Matches.file;contentId=$Matches.content
                producerComputer=$logEvent.producerComputer;processIdentity=$logEvent.processIdentity;thread=$parsed.thread
                timestampUtc=$parsed.utc.ToString('o');originalComponentLogLine=$logEvent.line
                meaning='The sender reached AddFile after its staging protocol completed; final destination is measured separately.'
            }
        }
        if($message -match '(?i)^Sending thread (?:complete|completed|exiting|ending)'){$context.matched=$false;continue}
        $failure=$parsed.severity -eq 3 -or $message -match '(?i)\b(?:cannot (?:write|create|open)|failed|failure)\b'
        if(-not$failure){continue}
        $target=$false;$import112=$false;$errorCode=$null
        if($message -match '^Cannot write to \\\\(?<server>[^\\]+)\\SMS_DP\$\\(?<hash>[A-Fa-f0-9]{64})-(?<temp>[^\\,\s]+), Win32 error = (?<error>\d+)\s*$'){
            $code=[int]$Matches.error
            $temporary=$Matches.temp
            $legacy='^'+[regex]::Escape($PackageId)+'\.'+$context.version+'\.temp$'
            $contentBased='^[A-Za-z0-9{}_.-]+\.'+[regex]::Escape($PackageId)+'\.temp$'
            $target=$code -eq 112 -and $Matches.server -ieq $Fqdn -and $Matches.hash -ieq $Hash -and
                ($temporary -imatch $legacy -or $temporary -imatch $contentBased) -and $context.content -and $context.file -and -not$context.import -and
                $Status.package -and $context.version -gt 0 -and $context.version -eq $Status.package.sourceVersion
            $errorCode=$code
        }
        if($MeasurePlacement -and $context.Contains('importFile') -and $Status.package -and
            $context.version -eq $Status.package.sourceVersion -and
            $message -match '^Failed to add the file (?<file>.+) in content (?<content>.+)\. Error (?<error>0x[0-9A-Fa-f]+)\s*$' -and
            $Matches.file -ceq $context.importFile -and $Matches.content -ieq $context.importContent -and
            $Matches.error -ieq '0x80070070'){
            $import112=$true;$errorCode=112
        }
        $State.Identifiers[('JobID='+$context.job)]=$true
        $State.FirstFailure=[pscustomobject]@{
            path=$logEvent.path;line=$logEvent.line;observedUtc=$logEvent.observedUtc;timeZone=$logEvent.timeZone;thread=$parsed.thread
            producerKind=$logEvent.producerKind;producerComputer=$logEvent.producerComputer;processIdentity=$logEvent.processIdentity
            timestampUtc=$parsed.utc.ToString('o');cursor=$logEvent.cursor;errorCode=$errorCode;jobId=$context.job;attemptVersion=$context.version
            targetStagingDiskFull=$target;targetContentImportDiskFull=$import112
            scope='Earliest observed failure within the new primary sender attempt, not a global causal ordering across machines; an import HRESULT alone does not identify an F FileLib copy'
        }
        break
    }
    if($State.Unmeasured){return 'UnmeasuredLogs'}
    if($State.FirstFailure){
        if($State.FirstFailure.targetStagingDiskFull){return 'StagingDiskFull112'}
        if($MeasurePlacement -and $State.FirstFailure.targetContentImportDiskFull){return 'ContentImportDiskFull112'}
        return 'UnexpectedFirstFailure'
    }
    if($RequireLogs -and $State.ParsedSenderRecords -eq 0){return 'Pending'}
    if($null -eq $Status.package -or $null -eq $Status.package.sourceVersion -or $Status.package.sourceVersion -le 0 -or
        $null -eq $Status.package.storedPkgVersion -or $Status.package.storedPkgVersion -ne $Status.package.sourceVersion -or
        @($Status.summary).Count -ne 1 -or @($Status.detail).Count -ne 1 -or @($Status.targets).Count -ne 1 -or
        @($Status.contents).Count -eq 0){return 'Pending'}
    $summary=$Status.summary[0];$detail=$Status.detail[0];$target=$Status.targets[0];$version=$Status.package.sourceVersion
    if($null -eq $summary -or $null -eq $detail -or $null -eq $target -or $null -eq $summary.State -or $summary.State -ne 0 -or
        $summary.SourceVersion -ne $version -or $null -eq $detail.messageState -or $detail.messageState -ne 1 -or
        $summary.PackageID -ine $PackageId -or $detail.packageId -ine $PackageId -or $target.PackageID -ine $PackageId -or
        $null -eq $target.Status -or -not$target.ServerNALPath -or $summary.ServerNALPath -ine $target.ServerNALPath -or
        $detail.nalPath -ine $target.ServerNALPath){return 'Pending'}
    foreach($name in @('SourceVersion','StoredPkgVersion')){
        $present=if($target -is [Collections.IDictionary]){$target.Contains($name)}else{$null -ne $target.PSObject.Properties[$name]}
        if($present -and ($null -eq $target.$name -or $target.$name -ne $version)){return 'Pending'}
    }
    return 'Installed'
}

function Set-MemLabsControlDpStage {
    param([Parameter(Mandatory)]$Context,[Parameter(Mandatory)][string]$Stage)

    $Context.Stage=$Stage
    $domain=if($Context.Manifest){$Context.Manifest.domain}else{$Context.Reference.Retained.Plan.Configuration.vmOptions.domainName}
    Write-MemLabsControlJson -Path (Join-Path $Context.JobRoot 'progress.json') -Value @{
        stage=$Stage;step=$Context.Step;experimentId=$Context.ExperimentId.ToString('D');phase=11
        domain=$domain;sourceOperationId=$Context.Reference.Retained.Plan.PlanId
        updatedUtc=[datetime]::UtcNow.ToString('o')
    }
}

function Assert-MemLabsControlDpSetupConnectivity {
    param([Parameter(Mandatory)]$Context,[Parameter(Mandatory)][string]$Case)

    Set-MemLabsControlDpStage -Context $Context -Stage ("Verifying primary SYSTEM-to-fixture DCOM/WMI and SMB connectivity: "+$Case)
    $fixture=New-MemLabsControlDpWork -Context $Context -Target $Case -Action ObserveFixture
    $network=New-MemLabsControlDpWork -Context $Context -Target Site -Action VerifySetupConnectivity
    $network.FixtureVmName=$fixture.VmName;$network.FixtureFqdn=$fixture.VmName+'.'+$Context.Manifest.domain
    $network.SystemProbeHelperText=$Context.SystemProbeHelperText
    $proof=Invoke-MemLabsControlDpCall -Context $Context -Work $network -Write
    if(-not$Context.SetupConnectivity.ContainsKey($Case)){$Context.SetupConnectivity[$Case]=@()}
    $Context.SetupConnectivity[$Case]=@($Context.SetupConnectivity[$Case])+@($proof)
    if($proof.success -isnot [bool] -or -not$proof.success){
        throw ('Primary SYSTEM RPC/WMI failed: errors='+($proof.probeErrors|ConvertTo-Json -Depth 4 -Compress)+
            '; target='+($proof.target|ConvertTo-Json -Depth 3 -Compress)+'; fixture='+$proof.fixture+
            '; endpoints='+($proof.tcp|ConvertTo-Json -Depth 3 -Compress))
    }
}

function Repair-MemLabsControlDpDns {
    param([Parameter(Mandatory)]$Context)

    Set-MemLabsControlDpStage -Context $Context -Stage 'Reconciling exact retained-machine DNS against current identity-bound guest addresses'
    $records=@(foreach($target in @('Site','A','B','G')){
        $work=New-MemLabsControlDpWork -Context $Context -Target $target -Action ObserveNetworkIdentity
        $identity=Invoke-MemLabsControlDpCall -Context $Context -Work $work
        if($identity.computer -ine $work.VmName -or $identity.fqdn -ine ($work.VmName+'.'+$Context.Manifest.domain)){
            throw 'The observed DNS address does not belong to the exact privately bound guest.'
        }
        $identity
    })
    $bindings=Get-MemLabsControlDpBindings -Reference $Context.Reference -ClientSid $Context.ClientSid
    if($bindings.inventoryHash -cne $Context.Manifest.inventoryHash){throw 'The private lab graph changed before DNS reconciliation.'}
    $dc=@($Context.Manifest.vms|Where-Object baseName -CEQ 'DC1')
    if($dc.Count -ne 1){throw 'The private original domain-controller identity is ambiguous.'}
    $work=@{Action='ReconcileDns';TargetKind='DomainController';VmId=$dc[0].vmId;VmName=$dc[0].name;records=$records}
    $intentPath=Join-Path $Context.ExperimentRoot ('Actions\'+[guid]::NewGuid().ToString('N')+'.intent.json')
    Write-MemLabsControlDpRecord -Path $intentPath -Value @{
        schemaVersion=1;experimentId=$Context.Manifest.experimentId;operationId=$Context.RequestId.ToString('D')
        vmId=$work.VmId;step=$Context.Step;stage=$Context.Stage;createdUtc=[datetime]::UtcNow.ToString('o');work=$work
    }
    $Context.MutationStarted=$true
    $dnsInput=@{Domain=$Context.Manifest.domain;Prefix=$Context.Manifest.prefix;Network=$Context.Reference.Retained.Plan.Inventory.Network
        Records=$records;NativeHelper=$Context.DnsReconcilerText}
    $dnsScript={
        param($InputData)
        $ErrorActionPreference='Stop'
        $allowed=@(($InputData.Prefix+'PS1SITE'),($InputData.Prefix+'DPF'),($InputData.Prefix+'DPAUTO'),($InputData.Prefix+'DPG'))
        if($env:COMPUTERNAME -ine ($InputData.Prefix+'DC1') -or @($InputData.Records).Count -ne 4 -or
            @($InputData.Records.computer|Sort-Object -Unique).Count -ne 4 -or
            @($InputData.Records.ipv4|Sort-Object -Unique).Count -ne 4 -or -not$InputData.NativeHelper){
            throw 'DNS reconciliation requires the exact private DC and four distinct observed lab identities.'
        }
        $prefix=$InputData.Network.Substring(0,$InputData.Network.Length-1)
        foreach($record in $InputData.Records){
            $ip=[Net.IPAddress]::Parse([string]$record.ipv4)
            if($record.computer -cnotin $allowed -or $record.fqdn -ine ($record.computer+'.'+$InputData.Domain) -or
                $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or -not$ip.ToString().StartsWith($prefix,[StringComparison]::Ordinal)){
                throw 'An observed DNS record escaped the exact private lab host/subnet allowlist.'
            }
        }
        $zone=Get-DnsServerZone -Name $InputData.Domain -ErrorAction Stop
        if($zone.ZoneName -ine $InputData.Domain -or [string]$zone.ZoneType -ne 'Primary' -or -not$zone.IsDsIntegrated){
            throw 'The intended private AD-integrated DNS zone was not verified.'
        }
        $reconcile=[scriptblock]::Create($InputData.NativeHelper)
        $outcomes=@(foreach($record in $InputData.Records){
            $result=& $reconcile -Zone $InputData.Domain -Name $record.computer -ExpectedIp $record.ipv4 -DnsServer localhost -MaxAttempts 1
            [pscustomobject]@{computer=$record.computer;ipv4=$record.ipv4;result=$result}
        })
        [pscustomobject]@{verified=[bool](@($outcomes|Where-Object {$_.result.Passed -isnot [bool] -or -not$_.result.Passed}).Count -eq 0)
            controller=$env:COMPUTERNAME;records=$outcomes}
    }
    try {
        $result=Invoke-MemLabsControlVerifiedDomainCommand -VmId ([guid]$dc[0].vmId) -VmName $dc[0].name `
            -Domain $Context.Manifest.domain -DomainNetBiosName $Context.Manifest.netbios -Credential $Context.Credential `
            -ScriptBlock $dnsScript -ArgumentList @($dnsInput)
        Write-MemLabsControlDpRecord -Path $intentPath.Replace('.intent.json','.result.json') -Value @{
            schemaVersion=1;observedUtc=[datetime]::UtcNow.ToString('o');value=$result
        }
    }catch{
        $failure=$_
        try{Write-MemLabsControlDpRecord -Path $intentPath.Replace('.intent.json','.failure.json') -Value @{
            schemaVersion=1;submissionState='Uncertain';errorType=$failure.Exception.GetType().FullName
        }}catch{$failure.Exception.Data['DnsLedgerError']=$_.Exception.GetType().FullName}
        throw $failure
    }
    $Context.DnsReconciliation=$result
    if($result.verified -isnot [bool] -or -not$result.verified){throw ('Exact lab DNS reconciliation failed: '+($result|ConvertTo-Json -Depth 6 -Compress))}
    foreach($target in @('Site','A','B','G')){
        $cleared=Invoke-MemLabsControlDpCall -Context $Context -Work (New-MemLabsControlDpWork -Context $Context -Target $target -Action RefreshDnsCache) -Write
        if(-not$cleared.cleared){throw 'The exact lab guest DNS cache was not refreshed after authoritative reconciliation.'}
    }
}

function Invoke-MemLabsControlDpPreparation {
    param([Parameter(Mandatory)]$Context)

    $reuse=$Context.Step -ceq 'PrepareOwned'
    $ownedCases=@{}
    Set-MemLabsControlDpStage -Context $Context -Stage 'Rechecking private clean fixtures and installed supported API contracts'
    if($reuse){
        $parent=@{}+$Context
        $parent.Manifest=$Context.Reference.Experiment;$parent.ExperimentRoot=$Context.Reference.ExperimentRoot
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        while($true){
            if($seen.Count -ge 8 -or -not$seen.Add([string]$parent.Manifest.experimentId)){
                throw 'The private setup-generation ancestry is cyclic or exceeds its fixed bound.'
            }
            if(Test-Path -LiteralPath (Join-Path $parent.ExperimentRoot 'Prepare.completed.json') -ErrorAction Stop){
                throw 'Owned preparation recovery is restricted to incomplete setup generations, not another pressure campaign.'
            }
            $ledger=@(Get-MemLabsControlDpLedger -Context $parent)
            if(@($ledger|Where-Object {$_.intent.work.Action -cin @('CreateSource','CreatePackage','CreateFiller')}).Count){
                throw 'An experiment that began a transfer or filler run cannot be adopted as a clean setup generation.'
            }
            $cleaned=$false
            foreach($file in @(Get-ChildItem -LiteralPath $parent.ExperimentRoot -Filter 'Cleanup-*.completed.json' -File -ErrorAction Stop)){
                $record=Read-MemLabsControlPrivateJson -Path $file.FullName -Boundary $Context.Reference.Paths.RuntimeRoot
                $outcome=Get-MemLabsControlRetainedDpOperation -ClientSid $Context.ClientSid -OperationId ([guid]$record.operationId)
                if($outcome -and $outcome.result.success -and $outcome.result.postconditionPassed){$cleaned=$true}
            }
            if(-not$cleaned){throw 'Every prior setup generation requires independently successful tracked cleanup before owned-role recovery.'}
            foreach($entry in $ledger){
                if($entry.intent.work.Action -ceq 'InstallRole'){
                    if(-not$entry.result -or -not$entry.result.value.Contains('submitted') -or -not$entry.result.value.submitted){
                        throw 'An uncertain role creation cannot be replayed or adopted.'
                    }
                    $case=[string]$entry.intent.work.Case
                    if($case -cnotin @('A','B','G') -or $ownedCases.ContainsKey($case)){throw 'Private setup-chain role ownership is ambiguous.'}
                    $expected=New-MemLabsControlDpWork -Context $Context -Target $case -Action ObserveFixture
                    if($entry.intent.work.FixtureFqdn -ine ($expected.VmName+'.'+$Context.Manifest.domain)){
                        throw 'Prior role ownership does not match the exact configured fixture.'
                    }
                    $ownedCases[$case]=$true
                }
            }
            if(-not$parent.Manifest.Contains('parentExperimentId') -or -not$parent.Manifest.parentExperimentId){break}
            $ancestorId=[guid]::Empty
            if(-not[guid]::TryParseExact([string]$parent.Manifest.parentExperimentId,'D',[ref]$ancestorId) -or $ancestorId -eq [guid]::Empty){
                throw 'The private setup ancestor reference is malformed.'
            }
            $ancestor=Get-MemLabsControlDpReference -ClientSid $Context.ClientSid -ReferenceOperationId $ancestorId -Step Cleanup
            foreach($field in @('domain','configurationHash','inventoryHash','sourceOperationId')){
                if(-not$ancestor.Experiment[$field] -or $ancestor.Experiment[$field] -cne $Context.Reference.Experiment[$field]){
                    throw 'A setup ancestor does not bind the same original lab configuration and storage graph.'
                }
            }
            $parent.Manifest=$ancestor.Experiment;$parent.ExperimentRoot=$ancestor.ExperimentRoot
        }
    }
    else{
        $verified=Get-MemLabsControlDpFixtureVerification -Plan $Context.Reference.Retained.Plan `
            -RuntimeRoot $Context.Reference.Paths.RuntimeRoot -OperationId $Context.Reference.SourceId -VerificationCredential $Context.Credential
        if (-not $verified.fullPhase11Verified -or -not $verified.guestDomainIdentityVerified) { throw 'The fresh clean-fixture precondition was not independently verified.' }
    }
    $preflight=Invoke-MemLabsControlDpCall -Context $Context -Work (New-MemLabsControlDpWork -Context $Context -Target Site -Action PreflightSite)
    if (-not $preflight.moduleContractVerified -or -not $preflight.sqlIdentityVerified) { throw 'The installed module and independent site identity were not verified.' }
    $Context.Manifest.sourceVolume=$preflight.sourceVolume
    $Context.Manifest.sitePreflight=$preflight
    $initial=@{};$identities=@{}
    foreach ($case in @('A','B','G')) {
        $observation=Get-MemLabsControlDpCaseObservation -Context $Context -Case $case
        $initial[$case]=$observation.guest
        $staging=@($observation.guest.shares|Where-Object Name -CEQ 'SMS_DP$')
        if($reuse -and $ownedCases.ContainsKey($case)){
            if(-not$observation.role.present){throw 'An accepted owned role is absent; its creation will not be replayed.'}
            Assert-MemLabsControlDpRoleSettings -Observation $observation
            $letter=if($case -ceq 'G'){'G'}else{'F'}
            if($staging.Count -gt 1 -or ($staging.Count -eq 1 -and $staging[0].Path -inotmatch ('^'+$letter+':\\'))){
                throw 'An existing owned role has unexpected staging placement; no share was moved.'
            }
        }
        elseif($observation.role.present -or $staging.Count){throw 'A role or staging share without exact private parent ownership cannot be adopted.'}
        if (@($initial[$case].markers|Where-Object { $_.present -and $_.letter -cin @('F','G') }).Count) {
            throw 'Preexisting remote staging or F/G exclusion markers invalidate controlled initial placement; nothing was overwritten.'
        }
        $work=New-MemLabsControlDpWork -Context $Context -Target Site -Action GetPrimarySetupIdentity
        $fixture=New-MemLabsControlDpWork -Context $Context -Target $case -Action ObserveFixture
        $work.FixtureFqdn=$fixture.VmName+'.'+$Context.Manifest.domain;$work.FixtureVmName=$fixture.VmName
        $identities[$case]=Invoke-MemLabsControlDpCall -Context $Context -Work $work
    }
    $Context.Manifest.initialFixtures=$initial
    Write-MemLabsControlDpRecord -Path (Join-Path $Context.ExperimentRoot 'dp-experiment.json') -Value $Context.Manifest
    $Context.ManifestRetained=$true
    foreach ($target in @('Site','A','B','G')) {
        Set-MemLabsControlDpStage -Context $Context -Stage ("Creating exact private-ledger synthetic root: "+$target)
        $null=Invoke-MemLabsControlDpCall -Context $Context -Work (New-MemLabsControlDpWork -Context $Context -Target $target -Action CreateRoot) -Write
    }
    Repair-MemLabsControlDpDns -Context $Context
    foreach ($case in @('A','B','G')) {
        Set-MemLabsControlDpStage -Context $Context -Stage ("Controlling initial placement and installing supported DP role: "+$case)
        foreach ($letter in @('C','G')) {
            if ($letter -ceq 'G' -and $case -ceq 'G') { continue }
            if (@($initial[$case].markers|Where-Object { $_.letter -ceq $letter -and $_.present }).Count) { continue }
            $work=New-MemLabsControlDpWork -Context $Context -Target $case -Action CreateMarker
            $work.MarkerLetter=$letter
            $null=Invoke-MemLabsControlDpCall -Context $Context -Work $work -Write
        }
        $work=New-MemLabsControlDpWork -Context $Context -Target $case -Action EnsureSetupPrerequisites
        $work.PrimarySetupIdentity=$identities[$case]
        $null=Invoke-MemLabsControlDpCall -Context $Context -Work $work -Write
        $fixture=New-MemLabsControlDpWork -Context $Context -Target $case -Action ObserveFixture
        Assert-MemLabsControlDpSetupConnectivity -Context $Context -Case $case
        Set-MemLabsControlDpStage -Context $Context -Stage ("Installing or refreshing the verified owned DP role: "+$case)
        $action=if($ownedCases.ContainsKey($case)){'RefreshOwnedRole'}else{'InstallRole'}
        $work=New-MemLabsControlDpWork -Context $Context -Target Site -Action $action
        $work.Case=$case;$work.FixtureFqdn=$fixture.VmName+'.'+$Context.Manifest.domain
        $work.FixtureVmName=$fixture.VmName
        $null=Invoke-MemLabsControlDpCall -Context $Context -Work $work -Write
        $null=Wait-MemLabsControlDpCase -Context $Context -Case $case -Seconds 1800
    }
    Set-MemLabsControlDpStage -Context $Context -Stage 'Removing only owned G exclusions and requesting supported candidate discovery for baseline verification'
    foreach ($entry in @(Get-MemLabsControlDpLedger -Context $Context|Where-Object {
                $_.intent.work.Action -ceq 'CreateMarker' -and $_.intent.work.MarkerLetter -ceq 'G'
            })) {
        $work=@{}+$entry.intent.work;$work.Action='RemoveMarker'
        if ($entry.result) { $work.ExpectedFileId=$entry.result.value.file.fileId }
        $removed=Invoke-MemLabsControlDpCall -Context $Context -Work $work -Write
        if (-not $removed.removed) { throw 'A run-owned initial G: exclusion was not removed.' }
    }
    foreach ($case in @('A','B','G')) {
        $fixture=New-MemLabsControlDpWork -Context $Context -Target $case -Action ObserveFixture
        Assert-MemLabsControlDpSetupConnectivity -Context $Context -Case $case
        $refresh=New-MemLabsControlDpWork -Context $Context -Target Site -Action RefreshOwnedRole
        $refresh.FixtureFqdn=$fixture.VmName+'.'+$Context.Manifest.domain;$refresh.FixtureVmName=$fixture.VmName
        $null=Invoke-MemLabsControlDpCall -Context $Context -Work $refresh -Write
        $Context.Cases[$case]=Wait-MemLabsControlDpCase -Context $Context -Case $case -Seconds 60
    }
    $products=@{}
    foreach($case in @('A','B','G')){
        $work=New-MemLabsControlDpWork -Context $Context -Target Site -Action ObserveFixturePackages
        $work.NalPath=$Context.Cases[$case].role.nalPath
        $deadline=[datetime]::UtcNow.AddMinutes(5);$stable=0;$previous=''
        do {
            $observed=Invoke-MemLabsControlDpCall -Context $Context -Work $work
            $signature=@($observed.rows|Sort-Object packageId)|ConvertTo-Json -Depth 6 -Compress
            if(@($observed.rows|Where-Object {-not$_.installed}).Count -eq 0){
                if($signature -ceq $previous){$stable++}else{$stable=1}
                if($stable -ge 3){$products[$case]=@($observed.rows);break}
            }else{$stable=0}
            $previous=$signature
            if([datetime]::UtcNow -ge $deadline){throw 'Native baseline DP content did not settle to a stable installed state; no pressure was authorized.'}
            Start-Sleep -Seconds 10
        }while($true)
    }
    Write-MemLabsControlDpRecord -Path (Join-Path $Context.ExperimentRoot 'baseline-products.json') -Value @{
        schemaVersion=1;experimentId=$Context.Manifest.experimentId;cases=$products;observedUtc=[datetime]::UtcNow.ToString('o')
    }
}

function ConvertTo-MemLabsControlDpSafeText {
    param([Parameter(Mandatory)]$Context,[AllowEmptyString()][string]$Text,[int]$MaximumLength=2000)

    $line=$Text
    if ($line -match '(?i)certificate|pfx|password|passwd|credential|token|bearer|authorization|[?&](?:sig|key)=') {
        $line='[Sensitive component-log text withheld; correlated typed fields and private evidence retained]'
    }
    else {
        foreach ($secret in $Context.RedactionValues) {
            if ($secret) { $line=$line.Replace([string]$secret,'[REDACTED]') }
        }
        if ($line.Length -gt $MaximumLength) {
            $length=$MaximumLength
            if([char]::IsHighSurrogate($line[$length-1])){$length--}
            $line=$line.Substring(0,$length)+' [truncated]'
        }
    }
    return $line
}

function ConvertTo-MemLabsControlDpSafeFailure {
    param([Parameter(Mandatory)]$Context,$Failure)

    if (-not $Failure) { return $null }
    $line=ConvertTo-MemLabsControlDpSafeText -Context $Context -Text ([string]$Failure.line)
    return [pscustomobject]@{
        path=$Failure.path;originalComponentLogLine=$line;observedUtc=$Failure.observedUtc;timeZone=$Failure.timeZone
        thread=$Failure.thread;targetStagingDiskFull=$Failure.targetStagingDiskFull
        targetContentImportDiskFull=$Failure.targetContentImportDiskFull;errorCode=$Failure.errorCode
        timestampUtc=$Failure.timestampUtc;producerComputer=$Failure.producerComputer;processIdentity=$Failure.processIdentity
        jobId=$Failure.jobId;attemptVersion=$Failure.attemptVersion;scope=$Failure.scope
    }
}

function Invoke-MemLabsControlDpMarkerPlacement {
    param([Parameter(Mandatory)]$Context)

    $parent=$Context.Reference
    if(-not $parent.Experiment -or -not(Test-Path -LiteralPath (Join-Path $parent.ExperimentRoot 'Prepare.completed.json') -ErrorAction Stop)){
        throw 'Marker placement requires a privately prepared existing-DP campaign.'
    }
    $cleaned=$false
    foreach($file in @(Get-ChildItem -LiteralPath $parent.ExperimentRoot -Filter 'Cleanup-*.completed.json' -File -ErrorAction Stop)){
        $record=Read-MemLabsControlPrivateJson -Path $file.FullName -Boundary $parent.Paths.RuntimeRoot
        $outcome=Get-MemLabsControlRetainedDpOperation -ClientSid $Context.ClientSid -OperationId ([guid]$record.operationId)
        if($outcome -and $record.schemaVersion -eq 1 -and $record.step -ceq 'Cleanup' -and
            $outcome.result.experimentId -ceq $parent.Experiment.experimentId -and $outcome.result.step -ceq 'Cleanup' -and
            $outcome.result.success -eq $true -and $outcome.result.postconditionMeasured -eq $true -and
            $outcome.result.postconditionPassed -eq $true -and $outcome.result.cleanupRecoveryVerified -eq $true){$cleaned=$true}
    }
    if(-not $cleaned){throw 'The original campaign must have independently verified complete cleanup and recovery before the marker comparison.'}
    $preflight=Invoke-MemLabsControlDpCall -Context $Context -Work (New-MemLabsControlDpWork -Context $Context -Target Site -Action PreflightSite)
    if(-not $preflight.moduleContractVerified -or -not $preflight.sqlIdentityVerified){throw 'The existing site/API identity is unverified.'}
    $Context.Manifest.sourceVolume=$preflight.sourceVolume
    $Context.Manifest.sitePreflight=$preflight
    foreach($case in @('A','B','G')){
        $observation=Get-MemLabsControlDpCaseObservation -Context $Context -Case $case
        if(-not(Test-MemLabsControlDpCaseReady -Observation $observation -RequireG) -or
            @($observation.guest.markers|Where-Object {$_.letter -ceq 'F' -and $_.present}).Count){
            throw 'The retained DP/G eligibility or initially absent F marker could not be verified; no marker was adopted.'
        }
    }
    $baseline=Read-MemLabsControlPrivateJson -Path (Join-Path $parent.ExperimentRoot 'baseline-products.json') -Boundary $parent.Paths.RuntimeRoot
    if($baseline.schemaVersion -ne 1 -or $baseline.experimentId -cne $parent.Experiment.experimentId){throw 'The private native-product reference is invalid.'}
    Write-MemLabsControlDpRecord -Path (Join-Path $parent.ExperimentRoot 'MarkerPlacement.started.json') -Value @{
        schemaVersion=1;operationId=$Context.RequestId.ToString('D');experimentId=$Context.Manifest.experimentId
    }
    Write-MemLabsControlDpRecord -Path (Join-Path $Context.ExperimentRoot 'dp-experiment.json') -Value $Context.Manifest
    $Context.ManifestRetained=$true
    Write-MemLabsControlDpRecord -Path (Join-Path $Context.ExperimentRoot 'baseline-products.json') -Value @{
        schemaVersion=1;experimentId=$Context.Manifest.experimentId;cases=$baseline.cases
    }
    $failure=$null
    try {
        foreach($target in @('Site','A','B','G')){
            $null=Invoke-MemLabsControlDpCall -Context $Context -Work (New-MemLabsControlDpWork -Context $Context -Target $target -Action CreateRoot) -Write
        }
        foreach($case in @('A','B')){
            Invoke-MemLabsControlDpTrial -Context $Context -Case $case -Kind PlacementControl
            $work=New-MemLabsControlDpWork -Context $Context -Target $case -Action CreateMarker
            $work.MarkerLetter='F'
            $null=Invoke-MemLabsControlDpCall -Context $Context -Work $work -Write
            Invoke-MemLabsControlDpTrial -Context $Context -Case $case -Kind PlacementMarker
            Remove-MemLabsControlDpArtifacts -Context $Context -Actions @('CreateMarker')
            Invoke-MemLabsControlDpTrial -Context $Context -Case $case -Kind Recovery
        }
    }
    catch {$failure=$_;$Context.PrimaryFailure=$_}
    try {Invoke-MemLabsControlDpCleanup -Context $Context}
    catch {
        $cleanupFailure=$_
        foreach($action in @('CreateFiller','CreateMarker')){
            try {Remove-MemLabsControlDpArtifacts -Context $Context -Actions @($action)}
            catch {$cleanupFailure.Exception.Data[$action+'RecoveryFailure']=$_.Exception.Message}
        }
        if($failure){
            $failure.Exception.Data['MarkerCleanupFailure']=$cleanupFailure.Exception.Message
            foreach($key in $cleanupFailure.Exception.Data.Keys){$failure.Exception.Data[$key]=$cleanupFailure.Exception.Data[$key]}
            throw $failure
        }
        throw $cleanupFailure
    }
    if($failure){throw $failure}
}

function Get-MemLabsControlDpMarkerPlacementReport {
    param([Parameter(Mandatory)][object[]]$Trials,[bool]$CleanupVerified,
        [Parameter(Mandatory)][Collections.IDictionary]$ExpectedVmIds)

    $complete=$CleanupVerified -and $Trials.Count -eq 6 -and @($Trials.payload.hash|Sort-Object -Unique).Count -eq 6
    $cases=@(foreach($case in @('A','B')){
        $rows=@($Trials|Where-Object case -CEQ $case)
        $valid=$complete -and $rows.Count -eq 3 -and $ExpectedVmIds.Contains($case) -and [bool]$ExpectedVmIds[$case]
        $byKind=@{};$pathsByKind=@{}
        foreach($kind in @('PlacementControl','PlacementMarker','Recovery')){
            $selected=@($rows|Where-Object kind -CEQ $kind)
            if($selected.Count -ne 1){$valid=$false;continue}
            $byKind[$kind]=$selected[0]
            $identityVerified=$true
            foreach($observation in @($selected[0].initialTransferState,$selected[0].atDecision)){
                if($selected[0].vmId -cne $ExpectedVmIds[$case] -or $observation.case -cne $case -or
                    $observation.vmId -cne $ExpectedVmIds[$case]){$identityVerified=$false}
            }
            if(-not $identityVerified){$valid=$false;continue}
            if(-not(Test-MemLabsControlDpTrialEvidence -Trial $selected[0])){$valid=$false;continue}
            $trial=$selected[0]
            $pathsByKind[$kind]=@()
            if($trial.outcome -ceq 'Installed'){
                foreach($file in @($trial.contentProof.files)){
                    $path=if($file -is [Collections.IDictionary]){$file['path']}elseif($file.PSObject.Properties['path']){$file.path}else{$null}
                    $expected='\A[FG]:\\SCCMContentLib\\FileLib\\'+[regex]::Escape($trial.payload.hash.Substring(0,4))+'\\'+[regex]::Escape($trial.payload.hash)+'\z'
                    if($path -isnot [string] -or $path -inotmatch $expected){$valid=$false}
                    else {$pathsByKind[$kind]+=$path}
                }
            }
            if($kind -ceq 'Recovery'){
                foreach($observation in @($trial.initialTransferState,$trial.atDecision)){
                    if(@($observation.guest.markers|Where-Object {$_.letter -ceq 'F' -and $_.present -eq $false}).Count -ne 1){$valid=$false}
                }
            }
        }
        if($valid -and $byKind.Recovery.outcome -cne 'Installed'){$valid=$false}
        [pscustomobject]@{
            case=$case;verified=$valid
            markerInstalledOnG=($valid -and $byKind.PlacementMarker.outcome -ceq 'Installed' -and
                @($pathsByKind.PlacementMarker|Where-Object {$_ -imatch '^G:\\'}).Count -eq 1)
            controlInstalledOnG=($valid -and $byKind.PlacementControl.outcome -ceq 'Installed' -and
                @($pathsByKind.PlacementControl|Where-Object {$_ -imatch '^G:\\'}).Count -eq 1)
            runs=@($rows|ForEach-Object {
                [pscustomobject]@{
                    kind=$_.kind;outcome=$_.outcome;packageId=$_.packageId;hash=$_.payload.hash
                    initialFBytes=@($_.initialTransferState.guest.volumes|Where-Object letter -CEQ 'F')[0].freeBytes
                    fileLibPaths=@($pathsByKind[$_.kind])
                    firstFailure=$_.firstFailure
                }
            })
        }
    })
    [pscustomobject]@{findings=@{
        measurementKind='Post-install F exclusion with staging-capable F pressure'
        targetInitialFBytes=768MB;incomingPayloadBytes=512MB;reserveMiB=1024
        artifactCleanupVerified=$CleanupVerified;cases=$cases
        comparisonVerified=($complete -and @($cases|Where-Object {-not $_.verified}).Count -eq 0)
        reproductionProved=$false
        interpretation='Incoming SMS_DP$ staging, final physical FileLib placement and their first errors are separate observations. The absent/present marker trials use different real payloads.'
    }}
}

function Invoke-MemLabsControlDpTrial {
    param([Parameter(Mandatory)]$Context,[Parameter(Mandatory)][string]$Case,
        [Parameter(Mandatory)][ValidateSet('Baseline','Pressure','PlacementControl','PlacementMarker','Recovery','CleanupVerification')][string]$Kind)

    Set-MemLabsControlDpStage -Context $Context -Stage ("Removing only previous tracked content before "+$Kind+$Case)
    Remove-MemLabsControlDpOwnedPackages -Context $Context
    Remove-MemLabsControlDpArtifacts -Context $Context
    $deadline=[datetime]::UtcNow.AddMinutes(5)
    do {
        $before=Wait-MemLabsControlDpCase -Context $Context -Case $Case -RequireG:($Kind -cne 'Baseline') -Seconds 60
        $letter=if($Case -ceq 'G'){'G'}else{'F'}
        $ample=@($before.guest.volumes|Where-Object letter -CEQ $letter)[0]
        if($ample.freeBytes -gt 512MB){break}
        if([datetime]::UtcNow -ge $deadline){throw 'Supported cleanup did not restore the measured ample-space baseline/recovery precondition; reserve, payload and disk sizes were not changed.'}
        Start-Sleep -Seconds 5
    }while($true)
    if($Kind -ceq 'Baseline' -and
        (@($before.guest.volumes|Where-Object {$_.letter -ceq 'G' -and $_.freeBytes -ge 2GB}).Count -ne 1 -or
        @($before.guest.markers|Where-Object {$_.letter -ceq 'G' -and $_.present}).Count)){
        throw 'A baseline requires the exact healthy, unexcluded G: volume; supported discovery must still be proven before pressure.'
    }
    $work=New-MemLabsControlDpWork -Context $Context -Target Site -Action ObserveFixturePackages
    $work.NalPath=$before.role.nalPath
    $baseline=Read-MemLabsControlPrivateJson -Path (Join-Path $Context.ExperimentRoot 'baseline-products.json') -Boundary $Context.Reference.Paths.RuntimeRoot
    if($baseline.schemaVersion -ne 1 -or $baseline.experimentId -cne $Context.Manifest.experimentId){
        throw 'The private native-product baseline is unverified.'
    }
    $native=(Invoke-MemLabsControlDpCall -Context $Context -Work $work).rows
    $expected=@($baseline.cases[$Case])
    if(@($native).Count -ne $expected.Count){throw 'The native fixture package set changed outside the experiment.'}
    foreach($row in $native){
        $matched=@($expected|Where-Object packageId -CEQ $row.packageId)
        if($matched.Count -ne 1 -or -not$row.installed -or $matched[0].sourceVersion -ne $row.sourceVersion){
            throw 'Outstanding or changed native fixture content prevents an isolated fresh transfer.'
        }
    }
    Set-MemLabsControlDpStage -Context $Context -Stage ("Creating new real unique 512MiB source for "+$Kind+$Case)
    $packageWork=New-MemLabsControlDpWork -Context $Context -Target Site -Action CreateSource
    $packageWork.ArtifactId=[guid]::NewGuid().ToString('D')
    $packageWork.Case=$Case
    $fixtureWork=New-MemLabsControlDpWork -Context $Context -Target $Case -Action ObserveFixture
    $packageWork.FixtureFqdn=$fixtureWork.VmName+'.'+$Context.Manifest.domain
    $packageWork.FixtureVmName=$fixtureWork.VmName
    $packageWork.PackageName='MemLabs-DP-'+([guid]$packageWork.ArtifactId).ToString('N')
    $packageWork.NalPath=$before.role.nalPath
    $source=Invoke-MemLabsControlDpCall -Context $Context -Work $packageWork -Write
    if ($source.file.length -ne 512MB -or $source.file.allocatedBytes -lt 512MB -or $source.file.hash -cnotmatch '^[A-F0-9]{64}$') {
        throw 'The new synthetic source was not a measured real 512MiB file.'
    }
    $previous=@(Get-MemLabsControlDpLedger -Context $Context|Where-Object {
            $_.intent.work.Action -ceq 'CreateSource' -and $_.intent.work.ArtifactId -cne $packageWork.ArtifactId -and $_.result
        })
    if (@($previous|Where-Object { $_.result.value.file.hash -ceq $source.file.hash }).Count) { throw 'The payload bytes/hash were reused; a new package ID is not a fresh transfer.' }
    $packageWork.ExpectedHash=$source.file.hash
    $contentWork=New-MemLabsControlDpWork -Context $Context -Target $Case -Action ObserveContent
    $contentWork.ExpectedHash=$source.file.hash
    if ((Invoke-MemLabsControlDpCall -Context $Context -Work $contentWork).present) { throw 'The incoming unique content already exists in the actual fixture FileLib.' }
    $packageWork.Action='CreatePackage'
    $package=Invoke-MemLabsControlDpCall -Context $Context -Work $packageWork -Write
    $packageWork.PackageId=$package.packageId
    $Context.LastPackageWork=$packageWork
    $Context.LastContentWork=$contentWork
    $filler=$null
    $placement=$Kind -cin @('PlacementControl','PlacementMarker')
    if($placement -and (-not $Context.Manifest.Contains('markerPlacement') -or $Context.Manifest.markerPlacement -ne $true -or $Case -cnotin @('A','B'))){
        throw 'Placement pressure requires the private fixed follow-up experiment.'
    }
    if ($Kind -ceq 'Pressure' -or $placement) {
        Set-MemLabsControlDpStage -Context $Context -Stage ("Allocating bounded real filler only on the exact "+$Case+" fixture F: volume")
        $fillWork=New-MemLabsControlDpWork -Context $Context -Target $Case -Action CreateFiller
        $null=Get-MemLabsControlDpPressureBytes -FreeBytes (@($before.guest.volumes|Where-Object letter -CEQ 'F')[0].freeBytes) -Placement:$placement
        $filler=Invoke-MemLabsControlDpCall -Context $Context -Work $fillWork -Write
    }
    $pressured=Wait-MemLabsControlDpCase -Context $Context -Case $Case -RequireG:($Kind -cne 'Baseline') -Seconds 30
    $staging=@($pressured.guest.shares|Where-Object Name -CEQ 'SMS_DP$')[0]
    $stagingFree=@($pressured.guest.volumes|Where-Object letter -CEQ $letter)[0].freeBytes
    if ($Kind -ceq 'Pressure' -and $Case -cne 'G' -and ($stagingFree -lt 128MB -or $stagingFree -gt 256MB -or 512MB -le $stagingFree)) {
        throw 'The incoming file is not larger than the approved measured initial F: staging headroom.'
    }
    if($placement -and ($stagingFree -lt 640MB -or $stagingFree -gt 896MB -or
        @($pressured.guest.markers|Where-Object {$_.letter -ceq 'F' -and $_.present -eq ($Kind -ceq 'PlacementMarker')}).Count -ne 1)){
        throw 'Placement pressure must fit the incoming file and independently match the intended F-marker state.'
    }
    $siteLogs=New-MemLabsControlDpWork -Context $Context -Target Site -Action LogSnapshot
    $siteLogs.Logs=@($Context.Manifest.sitePreflight.logs|ForEach-Object { @{path=$_} })
    $dpLogs=New-MemLabsControlDpWork -Context $Context -Target $Case -Action LogSnapshot
    $dpLogs.Logs=@($pressured.guest.logs|ForEach-Object { @{path=$_} })
    $siteCursor=Invoke-MemLabsControlDpCall -Context $Context -Work $siteLogs
    $dpCursor=Invoke-MemLabsControlDpCall -Context $Context -Work $dpLogs
    $initialSiteLogs=@($siteCursor.logs)
    $siteLogs.ExpectedProducer=$siteCursor.processIdentity
    $siteLogs.Action='ReadLogs';$dpLogs.Action='ReadLogs'
    $packageWork.Action='Distribute'
    Set-MemLabsControlDpStage -Context $Context -Stage ("Submitting and observing one bounded fresh "+$Kind+$Case+" distribution")
    $null=Invoke-MemLabsControlDpCall -Context $Context -Work $packageWork -Write
    $started=[datetime]::UtcNow
    $deadline=$started.AddMinutes(15)
    $decision='Pending';$content=$null
    $state=@{Threads=@{};Identifiers=@{};FirstFailure=$null}
    [long]$evidenceBytes=0;$capture=0
    do {
        $siteLogs.Logs=@($siteCursor.logs);$dpLogs.Logs=@($dpCursor.logs)
        $Context.LastLogWorks=@((@{}+$siteLogs),(@{}+$dpLogs))
        $siteCursor=Invoke-MemLabsControlDpCall -Context $Context -Work $siteLogs
        $dpCursor=Invoke-MemLabsControlDpCall -Context $Context -Work $dpLogs
        foreach ($record in @($siteCursor,$dpCursor)) {
            $text=$record|ConvertTo-Json -Depth 12 -Compress
            $evidenceBytes+=[Text.Encoding]::UTF8.GetByteCount($text)
            if ($evidenceBytes -gt 8MB) { throw 'Bounded evidence capture was exhausted; no first-failure conclusion was manufactured.' }
            Write-MemLabsControlDpRecord -Path (Join-Path $Context.ExperimentRoot ('Evidence\'+$packageWork.ArtifactId+'-'+($capture++).ToString('D4')+'.json')) -Value $record
        }
        $packageWork.Action='ObservePackage'
        $status=Invoke-MemLabsControlDpCall -Context $Context -Work $packageWork
        $during=Get-MemLabsControlDpCaseObservation -Context $Context -Case $Case
        if (-not(Test-MemLabsControlDpCaseReady -Observation $during -RequireG:($Kind -cne 'Baseline')) -or
            @($during.guest.shares|Where-Object Name -CEQ 'SMS_DP$')[0].Path -ine $staging.Path) {
            throw 'The staging mapping, tested settings or supported healthy-G eligibility changed during transfer.'
        }
        if($placement -and @($during.guest.markers|Where-Object {$_.letter -ceq 'F' -and $_.present -eq ($Kind -ceq 'PlacementMarker')}).Count -ne 1){
            throw 'The measured F-marker state changed during the placement transfer.'
        }
        $decision=Get-MemLabsControlDpTransferDecision -State $state -Status $status -PackageId $package.packageId `
            -Fqdn $packageWork.FixtureFqdn -Hash $source.file.hash -LogRecords @($siteCursor,$dpCursor) -RequireLogs -MeasurePlacement:$placement
        if ($decision -ceq 'Installed') {
            $content=Invoke-MemLabsControlDpCall -Context $Context -Work $contentWork
            if (-not $content.present) { $decision='Pending' }
        }
        if ($decision -cne 'Pending') { break }
        if ([datetime]::UtcNow -ge $deadline) { throw 'The bounded transfer has no independently proven terminal success or decisive correlated staging failure.' }
        Start-Sleep -Seconds 5
    } while ($true)
    if($Kind -ceq 'Baseline' -and $decision -ceq 'Installed'){
        $during=Wait-MemLabsControlDpCase -Context $Context -Case $Case -RequireG -Seconds 300
        if(@($during.guest.shares|Where-Object Name -CEQ 'SMS_DP$')[0].Path -ine $staging.Path){
            throw 'The baseline changed its staging share while supported candidate discovery was being verified.'
        }
    }
    $trial=[pscustomobject]@{
        case=$Case;kind=$Kind;startedUtc=$started.ToString('o');observedUtc=[datetime]::UtcNow.ToString('o')
        vmId=$fixtureWork.VmId;fixture=$packageWork.FixtureFqdn;packageId=$package.packageId;payload=$source.file
        filler=$filler;before=$before;initialTransferState=$pressured;atDecision=$during;providerAtDecision=$status
        outcome=$decision;contentProof=$content;firstFailure=(ConvertTo-MemLabsControlDpSafeFailure -Context $Context -Failure $state.FirstFailure)
        observedIdentifiers=@($state.Identifiers.Keys);freshnessVerified=$true;reproductionProved=$false
        placementBoundaries=$(if($placement){@($state.PlacementBoundaries.Values)}else{@()})
    }
    Write-MemLabsControlDpRecord -Path (Join-Path $Context.ExperimentRoot ('Evidence\'+$packageWork.ArtifactId+'-decision.json')) -Value $trial
    $Context.Transfers.Add($trial)
    $Context.LastPackageWork=$packageWork
    $Context.LastContentWork=$contentWork
    $Context.InitialSiteLogs=$initialSiteLogs
    $Context.LastRawFailure=$state.FirstFailure
    if ($decision -cin @('UnexpectedFirstFailure','UnmeasuredLogs') -or ($decision -ceq 'StagingDiskFull112' -and (($Kind -cne 'Pressure' -and -not $placement) -or $Case -ceq 'G'))) {
        throw 'The first correlated failure is not an allowed A/B pressure result. Stop; baseline/control/recovery was not established.'
    }
    if ($Kind -ceq 'Pressure' -or $placement) {
        if ($decision -cin @('StagingDiskFull112','ContentImportDiskFull112')) {
            Remove-MemLabsControlDpOwnedPackages -Context $Context -RequestOnly
        }
        Remove-MemLabsControlDpArtifacts -Context $Context -Actions @('CreateFiller')
        if ($decision -cin @('StagingDiskFull112','ContentImportDiskFull112')) { Remove-MemLabsControlDpOwnedPackages -Context $Context }
    }
}

function Get-MemLabsControlDpFailureEvidence {
    param([Parameter(Mandatory)]$Context)

    $evidence=[ordered]@{
        schemaVersion=1;experimentId=$Context.ExperimentId.ToString('D');operationId=$Context.RequestId.ToString('D')
        stage=$Context.Stage;step=$Context.Step;capturedUnderLease=$true;observedUtc=[datetime]::UtcNow.ToString('o')
        primaryErrorType=$(if($Context.PrimaryFailure){$Context.PrimaryFailure.Exception.GetType().FullName}else{''})
        primaryMessage=$(if($Context.PrimaryFailure){$Context.PrimaryFailure.Exception.Message}else{''})
        host=$null;site=$null;fixture=$null;logs=@();probeErrors=@()
    }
    try {
        $bindings=Get-MemLabsControlDpBindings -Reference $Context.Reference -ClientSid $Context.ClientSid
        $evidence.host=Assert-MemLabsControlDpHostHeadroom -Bindings $bindings -Cleanup
    }
    catch { $evidence.probeErrors+=@{probe='HostBindingsAndHeadroom';errorType=$_.Exception.GetType().FullName} }
    try {
        $work=if($Context.LastPackageWork){@{}+$Context.LastPackageWork}elseif($Context.LastWork -and $Context.LastWork.TargetKind -ceq 'Site'){
            @{}+$Context.LastWork
        }else{New-MemLabsControlDpWork -Context $Context -Target Site -Action FailureSnapshot}
        $work.Action='FailureSnapshot'
        $evidence.site=Invoke-MemLabsControlDpCall -Context $Context -Work $work
    }
    catch { $evidence.probeErrors+=@{probe='SiteFailureSnapshot';errorType=$_.Exception.GetType().FullName} }
    if ($Context.LastFixtureWork) {
        try {
            $work=@{}+$Context.LastFixtureWork;$work.Action='FailureSnapshot'
            $evidence.fixture=Invoke-MemLabsControlDpCall -Context $Context -Work $work
        }
        catch { $evidence.probeErrors+=@{probe='FixtureFailureSnapshot';errorType=$_.Exception.GetType().FullName} }
    }
    elseif ($Context.LastPackageWork) {
        try {
            $work=New-MemLabsControlDpWork -Context $Context -Target $Context.LastPackageWork.Case -Action FailureSnapshot
            $work.ArtifactId=$Context.LastPackageWork.ArtifactId
            $evidence.fixture=Invoke-MemLabsControlDpCall -Context $Context -Work $work
        }
        catch { $evidence.probeErrors+=@{probe='FixtureFailureSnapshot';errorType=$_.Exception.GetType().FullName} }
    }
    foreach ($cursor in $Context.LastLogWorks) {
        try { $evidence.logs+=Invoke-MemLabsControlDpCall -Context $Context -Work $cursor }
        catch { $evidence.probeErrors+=@{probe='RemainingComponentLogs';errorType=$_.Exception.GetType().FullName} }
    }
    $directory=Join-Path $Context.ExperimentRoot 'Evidence'
    New-MemLabsControlPrivateDirectory -Path $directory
    Write-MemLabsControlDpRecord -Path (Join-Path $directory ($Context.RequestId.ToString('D')+'-failure.json')) -Value $evidence
    $logs=Join-Path $Context.JobRoot 'vmbuild\logs'
    New-MemLabsControlPrivateDirectory -Path $logs
    $line=@{
        t=[datetime]::UtcNow.ToString('o');lvl='ERROR';comp='ControlDpExperiment';msg=$evidence.primaryMessage
        stage=$Context.Stage;step=$Context.Step;capturedUnderLease=$true;failedObservationCount=$evidence.probeErrors.Count
    }|ConvertTo-Json -Compress
    [IO.File]::AppendAllText((Join-Path $logs 'VMBuild.control.jsonl'),$line+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
    [pscustomobject]@{
        stage=$Context.Stage;step=$Context.Step;capturedUnderLease=$true;failedObservationCount=$evidence.probeErrors.Count
        mutationStarted=$Context.MutationStarted;postconditionMeasured=$Context.PostconditionMeasured
        postconditionPassed=$Context.PostconditionPassed;recovery='Inspect this exact operation and immutable ledger; never replay an uncertain accepted step.'
    }
}

function Test-MemLabsControlDpTrialEvidence {
    param([Parameter(Mandatory)]$Trial)

    if (-not $Trial.freshnessVerified -or $Trial.payload.length -ne 512MB -or $Trial.payload.allocatedBytes -lt 512MB -or
        $Trial.payload.hash -cnotmatch '^[A-F0-9]{64}$' -or
        -not(Test-MemLabsControlDpCaseReady -Observation $Trial.initialTransferState -RequireG -AllowGDiscovery:($Trial.kind -ceq 'Baseline')) -or
        -not(Test-MemLabsControlDpCaseReady -Observation $Trial.atDecision -RequireG)) { return $false }
    if ($Trial.outcome -ceq 'Installed') {
        $state=@{Threads=@{};Identifiers=@{};FirstFailure=$null}
        $decision=Get-MemLabsControlDpTransferDecision -State $state -Status $Trial.providerAtDecision `
            -PackageId $Trial.packageId -Fqdn $Trial.fixture -Hash $Trial.payload.hash
        if ($decision -cne 'Installed' -or -not $Trial.contentProof.present -or @($Trial.contentProof.files).Count -ne 1 -or
            $Trial.contentProof.files[0].hash -cne $Trial.payload.hash -or $Trial.contentProof.files[0].length -ne 512MB) { return $false }
    }
    elseif ($Trial.outcome -ceq 'ContentImportDiskFull112') {
        $failure=$Trial.firstFailure
        if($null -eq $failure){return $false}
        foreach($name in @('targetContentImportDiskFull','errorCode','attemptVersion','timestampUtc')){
            $present=if($failure -is [Collections.IDictionary]){$failure.Contains($name)}else{[bool]$failure.PSObject.Properties[$name]}
            if(-not$present){return $false}
        }
        if($Trial.kind -cnotin @('PlacementControl','PlacementMarker') -or $Trial.case -ceq 'G' -or
            $failure.targetContentImportDiskFull -isnot [bool] -or -not $failure.targetContentImportDiskFull -or $failure.errorCode -ne 112){return $false}
        foreach($name in @('jobId','processIdentity','producerComputer','thread')){
            $present=if($failure -is [Collections.IDictionary]){$failure.Contains($name)}else{[bool]$failure.PSObject.Properties[$name]}
            if(-not$present -or $failure.$name -isnot [string] -or [string]::IsNullOrWhiteSpace($failure.$name)){return $false}
        }
        foreach($version in @($failure.attemptVersion,$Trial.providerAtDecision.package.sourceVersion)){
            if(($version -isnot [int] -and $version -isnot [long] -and $version -isnot [uint32] -and $version -isnot [uint64]) -or $version -le 0){return $false}
        }
        foreach($boundary in @($Trial.placementBoundaries)){
            foreach($name in @('version','timestampUtc','jobId','processIdentity','producerComputer','thread','relativeFile','contentId')){
                $present=if($boundary -is [Collections.IDictionary]){$boundary.Contains($name)}else{[bool]$boundary.PSObject.Properties[$name]}
                if(-not$present){return $false}
                if($name -cnotin @('version','timestampUtc') -and
                    ($boundary.$name -isnot [string] -or [string]::IsNullOrWhiteSpace($boundary.$name))){return $false}
            }
            $version=$boundary.version
            if(($version -isnot [int] -and $version -isnot [long] -and $version -isnot [uint32] -and $version -isnot [uint64]) -or $version -le 0){return $false}
        }
        $boundaries=@($Trial.placementBoundaries|Where-Object {
            $_.jobId -ceq $failure.jobId -and $_.version -eq $failure.attemptVersion -and
            $_.processIdentity -ceq $failure.processIdentity -and $_.producerComputer -ceq $failure.producerComputer -and
            $_.thread -ceq $failure.thread -and $_.relativeFile -ceq 'payload.bin' -and
            $_.contentId -ieq ($Trial.packageId+'.'+$failure.attemptVersion)
        })
        if($boundaries.Count -ne 1 -or $failure.attemptVersion -ne $Trial.providerAtDecision.package.sourceVersion){return $false}
        $times=@(foreach($value in @($boundaries[0].timestampUtc,$failure.timestampUtc)){
            if($value -is [datetimeoffset]){$value.ToUniversalTime()}
            elseif($value -is [datetime]){
                $utc=if($value.Kind -eq [DateTimeKind]::Unspecified){[datetime]::SpecifyKind($value,[DateTimeKind]::Utc)}else{$value.ToUniversalTime()}
                [datetimeoffset]$utc
            }
            else{
                $utc=[datetimeoffset]::MinValue
                if($value -isnot [string] -or -not[datetimeoffset]::TryParse($value,[Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AssumeUniversal,[ref]$utc)){return $false}
                $utc.ToUniversalTime()
            }
        })
        if($times.Count -ne 2 -or $times[0] -gt $times[1]){return $false}
    }
    elseif ($Trial.outcome -cne 'StagingDiskFull112' -or $Trial.kind -cnotin @('Pressure','PlacementControl','PlacementMarker') -or $Trial.case -ceq 'G' -or
        -not $Trial.firstFailure.targetStagingDiskFull) { return $false }
    if($Trial.kind -cin @('PlacementControl','PlacementMarker')){
        $f=@($Trial.initialTransferState.guest.volumes|Where-Object letter -CEQ 'F')
        if($f.Count -ne 1 -or $f[0].freeBytes -lt 640MB -or $f[0].freeBytes -gt 896MB -or
            -not $Trial.filler -or $Trial.filler.file.allocatedBytes -lt $Trial.filler.file.length -or
            $Trial.filler.file.length -lt 1MB -or $Trial.filler.file.allocatedBytes -gt 2GB){return $false}
        foreach($observation in @($Trial.initialTransferState,$Trial.atDecision)){
            if(@($observation.guest.markers|Where-Object {$_.letter -ceq 'F' -and $_.present -eq ($Trial.kind -ceq 'PlacementMarker')}).Count -ne 1){return $false}
        }
    }
    if ($Trial.kind -ceq 'Pressure') {
        $f=@($Trial.initialTransferState.guest.volumes|Where-Object letter -CEQ 'F')
        if ($f.Count -ne 1 -or $f[0].freeBytes -lt 128MB -or $f[0].freeBytes -gt 256MB -or
            -not $Trial.filler -or $Trial.filler.file.length -lt 1MB -or $Trial.filler.file.allocatedBytes -lt $Trial.filler.file.length -or
            $Trial.filler.file.allocatedBytes -gt 2GB) { return $false }
    }
    return $true
}

function Get-MemLabsControlDpCaseReport {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Trials,[bool]$CleanupVerified)

    $results=@(foreach($case in @('A','B','G')){
        $selected=@($Trials|Where-Object case -CEQ $case)
        $valid=$CleanupVerified -and $selected.Count -eq 4
        $byKind=@{}
        foreach($kind in @('Baseline','Pressure','Recovery','CleanupVerification')){
            $rows=@($selected|Where-Object kind -CEQ $kind)
            if ($rows.Count -ne 1) { $valid=$false;continue }
            $byKind[$kind]=$rows[0]
            if (-not(Test-MemLabsControlDpTrialEvidence -Trial $rows[0])) { $valid=$false }
        }
        if (@($selected|ForEach-Object {$_.vmId}|Sort-Object -Unique).Count -ne 1 -or
            @($selected|ForEach-Object {$_.payload.hash}|Sort-Object -Unique).Count -ne 4) { $valid=$false }
        $verdict='Inconclusive'
        if ($valid -and $byKind.Baseline.outcome -ceq 'Installed' -and $byKind.Recovery.outcome -ceq 'Installed' -and
            $byKind.CleanupVerification.outcome -ceq 'Installed') {
            $verdict=if($byKind.Pressure.outcome -ceq 'StagingDiskFull112'){'Reproduced'}else{'NotReproduced'}
        }
        [pscustomobject]@{case=$case;verdict=$verdict;runs=$selected;initialPlacement=$(if($case -ceq 'G'){'G:'}else{'F:'})}
    })
    $uniqueHashes=@($Trials|ForEach-Object {$_.payload.hash}|Sort-Object -Unique).Count -eq $Trials.Count
    $healthy=$uniqueHashes -and @($results|Where-Object { $_.case -ceq 'G' -and $_.verdict -ceq 'NotReproduced' }).Count -eq 1
    if (-not $healthy) { foreach($result in $results){$result.verdict='Inconclusive'} }
    return [pscustomobject]@{
        cases=$results;cleanupRecoveryVerified=$CleanupVerified;healthyGControlVerified=$healthy
        reproductionProved=($healthy -and @($results|Where-Object { $_.case -cin @('A','B') -and $_.verdict -ceq 'Reproduced' }).Count -eq 2)
        interpretation='Existing F:/F:/G: staging placement is measured separately from runtime transfer behavior. Build-family alignment is not customer hotfix/binary equivalence.'
    }
}

function Get-MemLabsControlDpReport {
    param([Parameter(Mandatory)]$Context)

    $trials=@($Context.Transfers.ToArray())
    foreach($step in @('BaselineA','BaselineB','BaselineG','PressureA','RecoveryA','PressureB','RecoveryB','PressureG','RecoveryG')){
        if ($step -ceq $Context.Step) { continue }
        $path=Join-Path $Context.ExperimentRoot ($step+'.completed.json')
        if (-not(Test-Path -LiteralPath $path -ErrorAction Stop)) { continue }
        $completed=Read-MemLabsControlPrivateJson -Path $path -Boundary $Context.Reference.Paths.RuntimeRoot
        $operation=Get-MemLabsControlRetainedDpOperation -ClientSid $Context.ClientSid -OperationId ([guid]$completed.operationId)
        if ($operation -and $operation.result.success -and $operation.result.postconditionPassed) { $trials+=@($operation.result.transfers) }
    }
    $report=Get-MemLabsControlDpCaseReport -Trials $trials -CleanupVerified $Context.CleanupRecoveryVerified
    return [pscustomobject]@{
        experimentId=$Context.Manifest.experimentId;sourceOperationId=$Context.Manifest.sourceOperationId
        site=$Context.Manifest.sitePreflight;recoveryStrategy='NoRestore';findings=$report
    }
}

function Invoke-MemLabsControlDpCleanup {
    param([Parameter(Mandatory)]$Context)

    Set-MemLabsControlDpStage -Context $Context -Stage 'Recovering only private-ledger synthetic artifacts after complete or partial execution'
    $failures=[Collections.Generic.List[Exception]]::new()
    try {Remove-MemLabsControlDpOwnedPackages -Context $Context -RequestOnly}
    catch {$failures.Add($_.Exception)}
    foreach($action in @('CreateFiller','CreateMarker')){
        try {Remove-MemLabsControlDpArtifacts -Context $Context -Actions @($action)}
        catch {$failures.Add($_.Exception)}
    }
    try {Remove-MemLabsControlDpOwnedPackages -Context $Context}
    catch {$failures.Add($_.Exception)}
    if($failures.Count){throw [AggregateException]::new('Package or artifact recovery was incomplete; owned filler and markers were independently attempted and sources retained.',$failures)}
    Remove-MemLabsControlDpArtifacts -Context $Context -Actions @('CreateSource')
    $prepared=Test-Path -LiteralPath (Join-Path $Context.ExperimentRoot 'Prepare.completed.json') -ErrorAction Stop
    if ($prepared) {
        foreach ($case in @('A','B','G')) {
            $path=Join-Path $Context.ExperimentRoot ('CleanupVerification-'+$case+'.json')
            if (Test-Path -LiteralPath $path -ErrorAction Stop) {
                $saved=Read-MemLabsControlPrivateJson -Path $path -Boundary $Context.Reference.Paths.RuntimeRoot
                if ($saved.schemaVersion -ne 1 -or $saved.experimentId -cne $Context.Manifest.experimentId -or $saved.case -cne $case -or
                    $saved.trial.outcome -cne 'Installed' -or -not $saved.trial.freshnessVerified -or -not $saved.trial.contentProof.present) {
                    throw 'A retained cleanup-verification phase is not valid fresh installed-content evidence.'
                }
                $Context.Transfers.Add([pscustomobject]$saved.trial)
            }
            else {
                Invoke-MemLabsControlDpTrial -Context $Context -Case $case -Kind CleanupVerification
                Write-MemLabsControlDpRecord -Path $path -Value @{
                    schemaVersion=1;experimentId=$Context.Manifest.experimentId;case=$case
                    operationId=$Context.RequestId.ToString('D');trial=$Context.Transfers[$Context.Transfers.Count-1]
                }
            }
        }
        Remove-MemLabsControlDpOwnedPackages -Context $Context
        Remove-MemLabsControlDpArtifacts -Context $Context -Actions @('CreateSource')
    }
    Remove-MemLabsControlDpArtifacts -Context $Context -Actions @('CreateRoot')
    $Context.CleanupRecoveryVerified=$prepared -and $Context.Transfers.Count -eq 3
}

function Test-MemLabsControlDpPostcondition {
    param([Parameter(Mandatory)]$Context)

    $fresh=Get-MemLabsControlDpReference -ClientSid $Context.ClientSid -ReferenceOperationId $Context.ExperimentId -Step Cleanup
    $bindings=Get-MemLabsControlDpBindings -Reference $fresh -ClientSid $Context.ClientSid
    if ($bindings.inventoryHash -cne $Context.Manifest.inventoryHash) { return $false }
    $Context.Headroom=Assert-MemLabsControlDpHostHeadroom -Bindings $bindings -Cleanup:($Context.Step -cin @('Cleanup','Inspect'))
    if ($Context.Step -cin @('Prepare','PrepareOwned')) {
        foreach ($case in @('A','B','G')) {
            $Context.Cases[$case]=Get-MemLabsControlDpCaseObservation -Context $Context -Case $case
            if (-not(Test-MemLabsControlDpCaseReady -Observation $Context.Cases[$case])) { return $false }
        }
    }
    elseif ($Context.Step -ceq 'Inspect') {
        if($Context.MutationStarted -or $Context.Cases.Count -ne 3){return $false}
        foreach($case in @('A','B','G')){
            $expected=New-MemLabsControlDpWork -Context $Context -Target $case -Action ObserveFixture
            if($Context.Cases[$case].vmId -cne $expected.VmId){return $false}
        }
    }
    elseif ($Context.Step -cin @('Cleanup','MarkerPlacement')) {
        foreach ($entry in @(Get-MemLabsControlDpLedger -Context $Context|Where-Object {
                    $_.intent.work.Action -cin @('CreateSource','CreateFiller')
                })) {
            $work=@{}+$entry.intent.work;$work.OriginalAction=$work.Action;$work.Action='ObserveArtifact'
            if ((Invoke-MemLabsControlDpCall -Context $Context -Work $work).present) { return $false }
        }
        foreach ($entry in @(Get-MemLabsControlDpLedger -Context $Context|Where-Object { $_.intent.work.Action -ceq 'CreateRoot' })) {
            $work=@{}+$entry.intent.work;$work.Action='ObserveRoot'
            $retired=@(Get-MemLabsControlDpLedger -Context $Context|Where-Object {
                $_.intent.work.Action -ceq 'RemoveRoot' -and $_.intent.vmId -ceq $entry.intent.vmId
            })
            if ($retired.Count) { $work.RootFileId=$retired[0].intent.work.RootFileId;$work.RootRetirementAuthorized=$true }
            if ((Invoke-MemLabsControlDpCall -Context $Context -Work $work).present) { return $false }
        }
        foreach ($case in @('A','B','G')) {
            $observation=Get-MemLabsControlDpCaseObservation -Context $Context -Case $case
            $Context.Cases[$case]=$observation
            $placement=$Context.Manifest.Contains('markerPlacement') -and $Context.Manifest.markerPlacement -eq $true
            if (($Context.CleanupRecoveryVerified -or $placement) -and -not(Test-MemLabsControlDpCaseReady -Observation $observation -RequireG)) { return $false }
            if($placement -and @($observation.guest.markers|Where-Object {$_.letter -ceq 'F' -and $_.present}).Count){return $false}
        }
    }
    else {
        $last=$Context.Transfers[$Context.Transfers.Count-1]
        $observed=Get-MemLabsControlDpCaseObservation -Context $Context -Case $last.case
        if (-not(Test-MemLabsControlDpCaseReady -Observation $observed -RequireG)) { return $false }
        $work=@{}+$Context.LastPackageWork;$work.Action='ObservePackage'
        $status=Invoke-MemLabsControlDpCall -Context $Context -Work $work
        if ($last.outcome -ceq 'Installed') {
            $decision=Get-MemLabsControlDpTransferDecision -State @{Threads=@{};Identifiers=@{};FirstFailure=$null} `
                -Status $status -PackageId $last.packageId -Fqdn $last.fixture -Hash $last.payload.hash
            if ($decision -cne 'Installed' -or -not(Invoke-MemLabsControlDpCall -Context $Context -Work $Context.LastContentWork).present) { return $false }
        }
        else {
            if ($status.package -or @($status.summary).Count -or @($status.detail).Count -or @($status.targets).Count) { return $false }
            $logs=New-MemLabsControlDpWork -Context $Context -Target Site -Action ReadLogs
            $logs.Logs=@($Context.LastRawFailure.cursor)
            $logs.ExpectedProducer=$Context.LastRawFailure.processIdentity
            $readback=Invoke-MemLabsControlDpCall -Context $Context -Work $logs
            if (@($readback.logs|ForEach-Object { $_.lines }|Where-Object { $_ -ceq $Context.LastRawFailure.line }).Count -ne 1) { return $false }
        }
    }
    return $true
}

function Invoke-MemLabsControlDpExperiment {
    param([Parameter(Mandatory)][string]$ClientSid,[Parameter(Mandatory)][guid]$RequestId,
        [Parameter(Mandatory)][string]$PackagePath,[Parameter(Mandatory)][guid]$ReferenceOperationId,
        [Parameter(Mandatory)][string]$Step)

    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $jobRoot=Join-Path $paths.RuntimeRoot ("Deployments\$($RequestId.ToString('D'))")
    $secure=$null;$ownsRoot=$false;$observed=$null
    $context=@{
        ClientSid=$ClientSid;RequestId=$RequestId;Step=$Step;JobRoot=$jobRoot;Stage='Validating private experiment reference'
        Manifest=$null;ManifestRetained=$false;Reference=$null;ExperimentId=$ReferenceOperationId;ExperimentRoot=''
        Roots=@{};Cases=@{};Credential=$null;PrimaryFailure=$null;PostconditionMeasured=$false;PostconditionPassed=$false
        Transfers=[Collections.Generic.List[object]]::new();LastPackageWork=$null;LastContentWork=$null;InitialSiteLogs=@()
        LastRawFailure=$null;Headroom=$null;CleanupRecoveryVerified=$false;RedactionValues=@();MutationStarted=$false
        LastWork=$null;LastFixtureWork=$null;LastLogWorks=@();SystemProbeHelperText='';SetupConnectivity=@{};DnsReconcilerText='';DnsReconciliation=$null
    }
    try {
        if (Test-Path -LiteralPath $jobRoot -ErrorAction Stop) { throw 'This operation directory already exists; no accepted step will be replayed.' }
        New-MemLabsControlPrivateDirectory -Path $jobRoot
        $ownsRoot=$true
        $reference=Get-MemLabsControlDpReference -ClientSid $ClientSid -ReferenceOperationId $ReferenceOperationId -Step $Step
        $context.Reference=$reference
        $context.ExperimentId=if($Step -cin @('Prepare','PrepareOwned','MarkerPlacement')){$RequestId}else{$ReferenceOperationId}
        $context.ExperimentRoot=Join-Path $paths.RuntimeRoot ("Deployments\$($context.ExperimentId.ToString('D'))")
        Set-MemLabsControlDpStage -Context $context -Stage 'Validating private lab identities and current storage bindings'
        $bindings=Get-MemLabsControlDpBindings -Reference $reference -ClientSid $ClientSid
        $config=$reference.Retained.Plan.Configuration
        if ($Step -cin @('Prepare','PrepareOwned','MarkerPlacement')) {
            if($Step -cne 'MarkerPlacement'){
                $context.SystemProbeHelperText=Get-MemLabsControlDpSystemProbeHelper -PackagePath $PackagePath
                $context.DnsReconcilerText=Get-MemLabsControlDpSystemProbeHelper -PackagePath $PackagePath -Kind DnsRecord
            }
            if($Step -cin @('PrepareOwned','MarkerPlacement') -and (-not$reference.Experiment -or $bindings.inventoryHash -cne $reference.Experiment.inventoryHash)){
                throw 'Owned setup recovery requires the exact unchanged private parent experiment graph.'
            }
            $context.Manifest=@{
                schemaVersion=1;experimentId=$RequestId.ToString('D');verificationOperationId=$reference.VerificationId.ToString('D')
                verificationHash=$reference.ProofHash;sourceOperationId=$reference.SourceId.ToString('D')
                configurationHash=$reference.Retained.Plan.ConfigurationHash;createdUtc=[datetime]::UtcNow.ToString('o')
                domain=[string]$config.vmOptions.domainName;netbios=[string]$config.vmOptions.domainNetBiosName
                prefix=[string]$config.vmOptions.prefix;siteCode=[string]$config.virtualMachines[1].siteCode
                recoveryStrategy='NoRestore';payloadBytes=512MB;fillerCapBytesPerFixture=2GB;rootToken=[guid]::NewGuid().ToString('D')
                vms=$bindings.vms;fixtures=$reference.Proof.fixtures;inventoryHash=$bindings.inventoryHash
                sourceVolume=$null;sitePreflight=$null;initialFixtures=$null
                parentExperimentId=$(if($Step -cin @('PrepareOwned','MarkerPlacement')){$ReferenceOperationId.ToString('D')}else{$null})
                markerPlacement=($Step -ceq 'MarkerPlacement')
            }
            foreach ($name in @('Actions','Evidence')) { New-MemLabsControlPrivateDirectory -Path (Join-Path $context.ExperimentRoot $name) }
        }
        else {
            $context.Manifest=$reference.Experiment;$context.ManifestRetained=$true
            if ($bindings.inventoryHash -cne $context.Manifest.inventoryHash) { throw 'The complete private lab storage/attachment graph changed.' }
            foreach ($entry in @(Get-MemLabsControlDpLedger -Context $context|Where-Object { $_.intent.work.Action -ceq 'CreateRoot' -and $_.result })) {
                $context.Roots[$entry.intent.vmId]=$entry.result.value.root.fileId
            }
            $cleanups=@(Get-ChildItem -LiteralPath $context.ExperimentRoot -File -Filter 'Cleanup*.started.json' -ErrorAction Stop)
            if ($Step -cnotin @('Cleanup','Inspect') -and $cleanups.Count) { throw 'Cleanup has begun; this experiment is closed to further trials.' }
            if ($Step -cnotin @('Cleanup','Inspect')) {
                $sequence=@('Prepare','BaselineA','BaselineB','BaselineG','PressureA','RecoveryA','PressureB','RecoveryB','PressureG','RecoveryG')
                $index=[array]::IndexOf($sequence,$Step)
                if ($index -lt 1) { throw 'Invalid fixed experiment sequence.' }
                $previous=Read-MemLabsControlPrivateJson -Path (Join-Path $context.ExperimentRoot ($sequence[$index-1]+'.completed.json')) -Boundary $paths.RuntimeRoot
                $previousResult=Get-MemLabsControlRetainedDpOperation -ClientSid $ClientSid -OperationId ([guid]$previous.operationId)
                if (-not $previousResult -or -not $previousResult.result.success) { throw 'The prerequisite operation did not complete successfully; inspect its exact ID instead of replaying.' }
            }
        }
        $context.Headroom=Assert-MemLabsControlDpHostHeadroom -Bindings $bindings -Cleanup:($Step -cin @('Cleanup','Inspect'))
        $secret=(Read-MemLabsControlPrivateText -Path $reference.Retained.CredentialPath -Boundary $paths.RuntimeRoot -MaximumBytes 4096).Trim()
        if (-not $secret) { throw 'The original private domain credential is unavailable.' }
        $secure=[Security.SecureString]::new()
        foreach ($character in $secret.ToCharArray()) { $secure.AppendChar($character) }
        $secure.MakeReadOnly();$secret=''
        $context.Credential=[pscredential]::new("vmbuildadmin@$($context.Manifest.domain)",$secure)
        $redaction=Get-MemLabsControlDiagnosticSecrets -RuntimeRoot $paths.RuntimeRoot -JobRoot $reference.Retained.PreparedRoot
        if (-not $redaction.HistoricalMaterialAvailable) { throw 'Historical diagnostic redaction material is unavailable.' }
        $context.RedactionValues=@($redaction.Values)
        $reservation=if($Step -cin @('Cleanup','Inspect')){$Step+'-'+$RequestId.ToString('N')}elseif($Step -ceq 'PrepareOwned'){'Prepare'}else{$Step}
        $startPath=Join-Path $context.ExperimentRoot ($reservation+'.started.json')
        $targets=@($context.Manifest.vms.name)
        $coordinator=@{
            Mode=$(if($Step -ceq 'Inspect'){'Observe'}else{'Destructive'});AcknowledgeDestructive=($Step -cne 'Inspect')
            Intent=("Bounded no-restore DP staging step "+$Step+"; only exact fixture roles and private-ledger synthetic artifacts")
            ExpectedLoss=$(if($Step -ceq 'Inspect'){'None; fixed read-only inspection.'}else{'Only newly generated run-owned synthetic content, packages, filler and exclusion markers are removed. No VM, checkpoint, product tree or preexisting file is deleted.'})
            RecoveryPath='Keep exact lab identities. Inspect this operation and its private ledger; invoke the fixed Cleanup step. Fresh synthetic recovery transfers are required. No checkpoint restore or replacement.'
            Target=$targets;SessionId=('mcp-'+$RequestId.ToString('D'))
            Operation={
                try {
                    $current=Get-MemLabsControlDpBindings -Reference $context.Reference -ClientSid $ClientSid
                    if ($current.inventoryHash -cne $context.Manifest.inventoryHash) { throw 'The lab graph changed before the mutation lease was acquired.' }
                    Write-MemLabsControlDpRecord -Path $startPath -Value @{schemaVersion=1;operationId=$RequestId.ToString('D');step=$Step;startedUtc=[datetime]::UtcNow.ToString('o')}
                    if ($Step -cin @('Prepare','PrepareOwned')) { Invoke-MemLabsControlDpPreparation -Context $context }
                    elseif ($Step -ceq 'MarkerPlacement') { Invoke-MemLabsControlDpMarkerPlacement -Context $context }
                    elseif ($Step -ceq 'Cleanup') { Invoke-MemLabsControlDpCleanup -Context $context }
                    elseif ($Step -ceq 'Inspect') { Invoke-MemLabsControlDpInspection -Context $context }
                    else {
                        $kind=$Step.Substring(0,$Step.Length-1);$case=$Step.Substring($Step.Length-1)
                        Invoke-MemLabsControlDpTrial -Context $context -Case $case -Kind $kind
                    }
                }
                catch { $context.PrimaryFailure=$_;throw }
            }
            Postcondition={
                try {
                    $context.PostconditionMeasured=$true
                    $context.PostconditionPassed=[bool](Test-MemLabsControlDpPostcondition -Context $context)
                    return [bool]$context.PostconditionPassed
                }
                catch { $context.PrimaryFailure=$_;throw }
            }
            FailureDiagnostics={ Get-MemLabsControlDpFailureEvidence -Context $context }
        }
        Set-MemLabsControlDpStage -Context $context -Stage $(if($Step -ceq 'Inspect'){'Starting fixed read-only experiment observation'}else{'Waiting for the synchronous host-wide experiment lease'})
        $observed=& (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') @coordinator
        Write-MemLabsControlDpRecord -Path (Join-Path $context.ExperimentRoot ($reservation+'.completed.json')) -Value @{
            schemaVersion=1;operationId=$RequestId.ToString('D');step=$Step;completedUtc=[datetime]::UtcNow.ToString('o')
        }
        $report=if($Step -ceq 'Cleanup'){Get-MemLabsControlDpReport -Context $context}elseif($Step -ceq 'MarkerPlacement'){
            $expectedVmIds=@{}
            foreach($pair in @(@('A','DPF'),@('B','DPAUTO'))){
                $expectedVmIds[$pair[0]]=@($context.Manifest.vms|Where-Object baseName -CEQ $pair[1])[0].vmId
            }
            Get-MemLabsControlDpMarkerPlacementReport -Trials @($context.Transfers.ToArray()) -CleanupVerified $context.PostconditionPassed -ExpectedVmIds $expectedVmIds
        }else{$null}
        if ($report) { Write-MemLabsControlDpRecord -Path (Join-Path $context.ExperimentRoot ('Evidence\'+$RequestId.ToString('D')+'-report.json')) -Value $report }
        $answer=[pscustomobject]@{
            success=$true;operationId=$RequestId.ToString('D');experimentId=$context.ExperimentId.ToString('D');step=$Step
            recoveryStrategy='NoRestore';fillerCapBytesPerFixture=2GB;payloadBytes=512MB;postconditionMeasured=$true;postconditionPassed=$true
            transfers=@($context.Transfers.ToArray());cases=$context.Cases;hostHeadroom=$context.Headroom;setupConnectivity=$context.SetupConnectivity;dnsReconciliation=$context.DnsReconciliation
            preparationOnly=($Step -cin @('Prepare','PrepareOwned'))
            gEligibilityVerified=($context.Cases.Count -eq 3 -and @($context.Cases.Values|Where-Object {-not(Test-MemLabsControlDpCaseReady -Observation $_ -RequireG)}).Count -eq 0)
            cleanupRecoveryVerified=$context.CleanupRecoveryVerified;reproductionProved=($null -ne $report -and $report.findings.reproductionProved);report=$report
            inspectionOnly=($Step -ceq 'Inspect')
            journalOperationId=$observed.OperationId
        }
        Set-MemLabsControlDpStage -Context $context -Stage 'Completed with independently measured postcondition'
        Write-MemLabsControlDpRecord -Path (Join-Path $jobRoot 'dp-candidate.json') -Value @{
            schemaVersion=1;operationId=$RequestId.ToString('D');result=$answer
        }
        return $answer
    }
    catch {
        $reported=$_
        $primary=if($context.PrimaryFailure){$context.PrimaryFailure}else{$reported}
        $retentionError=''
        if ($ownsRoot) {
            try {
                $logs=Join-Path $jobRoot 'vmbuild\logs'
                New-MemLabsControlPrivateDirectory -Path $logs
                $line=@{
                    t=[datetime]::UtcNow.ToString('o');lvl='ERROR';comp='ControlDpExperiment';msg=$primary.Exception.Message
                    step=$Step;stage=$context.Stage;errorType=$primary.Exception.GetType().FullName
                    coordinationError=$reported.Exception.Message;mutationStarted=$context.MutationStarted
                }|ConvertTo-Json -Compress
                [IO.File]::AppendAllText((Join-Path $logs 'VMBuild.control.jsonl'),$line+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
            }
            catch { $retentionError=$_.Exception.GetType().FullName }
        }
        $answer=[pscustomobject]@{
            success=$false;operationId=$RequestId.ToString('D');experimentId=$context.ExperimentId.ToString('D');step=$Step
            code='DpExperimentStopped';error='The bounded experiment step was not verified. Read this operation diagnostics; do not replay an accepted mutation.'
            stage=$context.Stage;mutationStarted=$context.MutationStarted;postconditionMeasured=$context.PostconditionMeasured
            postconditionPassed=$context.PostconditionPassed;reproductionProved=$false;diagnosticRetentionError=$retentionError
            recovery='Use the original experimentId with step Cleanup for tracked artifacts. A failed Prepare before its immutable manifest made no guest changes.'
            journalOperationId=$reported.Exception.Data['OperationId'];journalPath=$reported.Exception.Data['JournalPath']
        }
        if ($ownsRoot -and -not(Test-Path -LiteralPath (Join-Path $jobRoot 'dp-candidate-failure.json') -ErrorAction Stop)) {
            try { Write-MemLabsControlDpRecord -Path (Join-Path $jobRoot 'dp-candidate-failure.json') -Value @{schemaVersion=1;operationId=$RequestId.ToString('D');result=$answer} }
            catch { $answer.code='ResultRetentionFailed';$answer.diagnosticRetentionError=$_.Exception.GetType().FullName }
        }
        return $answer
    }
    finally { if ($secure) { $secure.Dispose() } }
}
