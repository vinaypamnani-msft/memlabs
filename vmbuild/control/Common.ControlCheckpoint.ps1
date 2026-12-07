function Read-MemLabsControlCheckpointSet {
    param([Parameter(Mandatory)][string]$ClientSid,[Parameter(Mandatory)][guid]$CheckpointSetId)

    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $path=Join-Path $paths.RuntimeRoot ("CheckpointSets\$($CheckpointSetId.ToString('D')).json")
    $record=Read-MemLabsControlPrivateJson -Path $path -Boundary $paths.RuntimeRoot
    if ($record.schemaVersion -ne 1 -or $record.ownerSid -cne $ClientSid -or
        $record.checkpointSetId -cne $CheckpointSetId.ToString('D') -or
        $record.snapshotName -cne ('MemLabs-Control-'+$CheckpointSetId.ToString('N')) -or
        $record.state -cnotin @('Creating','Ready','Restoring','Removing','Failed','Removed') -or
        $record.vms -isnot [array] -or $record.vms.Count -lt 1 -or $record.vms.Count -gt 16) {
        throw 'Checkpoint set has an invalid private ownership receipt.'
    }
    $seen=[Collections.Generic.HashSet[guid]]::new()
    foreach ($entry in $record.vms) {
        $id=[guid]::Empty;$snapshot=[guid]::Empty
        if ($entry -isnot [Collections.IDictionary] -or $entry.vmId -isnot [string] -or
            -not [guid]::TryParseExact($entry.vmId,'D',[ref]$id) -or $id -eq [guid]::Empty -or
            -not $seen.Add($id) -or $entry.name -isnot [string] -or [string]::IsNullOrWhiteSpace($entry.name) -or
            $entry.path -isnot [string] -or [string]::IsNullOrWhiteSpace($entry.path) -or
            $entry.originalState -cnotin @('Running','Off') -or $entry.startOrder -notin @(0,1,2) -or
            -not $entry.Contains('snapshotRemoved') -or $entry.snapshotRemoved -isnot [bool]) {
            throw 'Checkpoint set contains an invalid VM identity or saved power state.'
        }
        if ($null -ne $entry.snapshotId -and ($entry.snapshotId -isnot [string] -or
            -not [guid]::TryParseExact($entry.snapshotId,'D',[ref]$snapshot) -or $snapshot -eq [guid]::Empty)) {
            throw 'Checkpoint set contains an invalid checkpoint identity.'
        }
    }
    return [pscustomobject]@{Record=$record;Path=$path;RuntimeRoot=$paths.RuntimeRoot}
}

function Get-MemLabsControlCheckpointVm {
    param([Parameter(Mandatory)][Collections.IDictionary]$Entry)

    $vm=Get-VM -Id ([guid]$Entry.vmId) -ErrorAction Stop
    if ($vm.Name -cne $Entry.name -or
        -not [string]::Equals([IO.Path]::GetFullPath($vm.Path).TrimEnd('\'),
                            [IO.Path]::GetFullPath($Entry.path).TrimEnd('\'),[StringComparison]::OrdinalIgnoreCase) -or
        "$($vm.State)" -notin @('Running','Off')) {
        throw 'An exact checkpoint-set VM changed name, storage identity or supported power state.'
    }
    return $vm
}

function Get-MemLabsControlOwnedCheckpoint {
    param([Parameter(Mandatory)]$VM,[Parameter(Mandatory)][Collections.IDictionary]$Entry,
          [Parameter(Mandatory)][string]$SnapshotName)

    $ownedSnapshots=@(Get-VMSnapshot -VM $VM -ErrorAction Stop | Where-Object { "$($_.Id)" -eq $Entry.snapshotId })
    if ($ownedSnapshots.Count -ne 1 -or $ownedSnapshots[0].Name -cne $SnapshotName -or "$($ownedSnapshots[0].VMId)" -ne $Entry.vmId) {
        throw 'An owned checkpoint is absent or its exact VM/name identity changed. Unowned checkpoints are not substitutes.'
    }
    return $ownedSnapshots[0]
}

function Invoke-MemLabsControlCheckpointSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$CheckpointRequest,
        [Parameter(Mandatory)][string]$ClientSid,
        [Parameter(Mandatory)][guid]$RequestId,
        [Parameter(Mandatory)][string]$PackagePath
    )

    Assert-MemLabsControlArguments -Method vm_checkpoint_set -Arguments $CheckpointRequest
    $action=$CheckpointRequest.action
    $setId=if ($action -ceq 'Create') {$RequestId} else {[guid]$CheckpointRequest.checkpointSetId}
    $context=@{Binding=$null;Failure=$null;Desired=@{};Postcondition=$false;Phase='Coordination';ReceiptError=$null;ReceiptStarted=$false}
    $readSet=${function:Read-MemLabsControlCheckpointSet}
    $getVm=${function:Get-MemLabsControlCheckpointVm}
    $getCheckpoint=${function:Get-MemLabsControlOwnedCheckpoint}
    $privateDirectory=${function:New-MemLabsControlPrivateDirectory}
    $writeJson=${function:Write-MemLabsControlJson}
    $resolvePaths=${function:Get-MemLabsControlPaths}
    $recordFailure={
        param([string]$Cause)
        $context.Failure=$Cause
        if ($context.Binding -and $context.ReceiptStarted) {
            $context.Binding.Record.state='Failed'
            try {& $writeJson -Path $context.Binding.Path -Value $context.Binding.Record}
            catch {$context.ReceiptError=$_.Exception.GetType().FullName}
        }
    }.GetNewClosure()
    $operation={
        try {
            $context.Phase='Preflight'
            if ($action -ceq 'Create') {
                $paths=& $resolvePaths -ClientSid $ClientSid
                $directory=Join-Path $paths.RuntimeRoot 'CheckpointSets'
                & $privateDirectory -Path $directory
                $path=Join-Path $directory ($setId.ToString('D')+'.json')
                if (Test-Path -LiteralPath $path) {throw 'Checkpoint-set identity already exists; no capture was replayed.'}
                $entries=@(foreach ($idText in $CheckpointRequest.vmIds) {
                    $vm=Get-VM -Id ([guid]$idText) -ErrorAction Stop
                    if ("$($vm.State)" -notin @('Running','Off')) {throw 'Offline checkpoint sets require every target Running or Off; saved/paused/transitional VMs are refused.'}
                    $order=2
                    if (-not [string]::IsNullOrWhiteSpace($vm.Notes)) {
                        $note=$vm.Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                        if ($note -isnot [Collections.IDictionary]) {throw 'VM notes do not contain a MemLabs object.'}
                        if ($note.role -eq 'DC') {$order=0}
                        elseif ($note.role -in @('CAS','Primary','Secondary','SQL','SqlServer','SQLAO') -or
                            ($note.Contains('sqlVersion') -and -not [string]::IsNullOrWhiteSpace([string]$note.sqlVersion))) {$order=1}
                    }
                    @{vmId=$vm.Id.ToString('D');name=$vm.Name;path=$vm.Path;originalState="$($vm.State)";startOrder=$order;snapshotId=$null;snapshotRemoved=$false}
                })
                $record=@{schemaVersion=1;ownerSid=$ClientSid;checkpointSetId=$setId.ToString('D')
                    snapshotName=('MemLabs-Control-'+$setId.ToString('N'));state='Creating';vms=$entries}
                $context.Binding=[pscustomobject]@{Record=$record;Path=$path;RuntimeRoot=$paths.RuntimeRoot}
                & $writeJson -Path $path -Value $record
                $context.ReceiptStarted=$true
            }
            else {
                $context.Binding=& $readSet -ClientSid $ClientSid -CheckpointSetId $setId
            }
            $binding=$context.Binding
            $record=$binding.Record
            if ($action -ceq 'Restore' -and ($record.state -cne 'Ready' -or
                @($record.vms | Where-Object { -not $_.snapshotId }).Count -gt 0)) {
                throw 'Only a fully captured Ready checkpoint set can be restored.'
            }
            if ($record.state -ceq 'Removed') {throw 'This checkpoint set was already removed; no destructive request was replayed.'}
            $recoveringRemoval=$action -ceq 'Remove' -and $record.state -cin @('Removing','Failed')
            foreach ($entry in $record.vms) {
                $vm=& $getVm -Entry $entry
                $context.Desired[$entry.vmId]=if ($action -ceq 'Remove') {"$($vm.State)"} else {$entry.originalState}
                if ($action -cne 'Create' -and $entry.snapshotId) {
                    $remaining=@(Get-VMSnapshot -VM $vm -ErrorAction Stop | Where-Object {"$($_.Id)" -eq $entry.snapshotId})
                    if ($action -ceq 'Remove' -and ($entry.snapshotRemoved -or ($recoveringRemoval -and $remaining.Count -eq 0))) {
                        if ($remaining.Count -ne 0) {throw 'A checkpoint marked removed reappeared; inspect the exact receipt before proceeding.'}
                        $entry.snapshotRemoved=$true
                    }
                    else {$null=& $getCheckpoint -VM $vm -Entry $entry -SnapshotName $record.snapshotName}
                }
            }
            if ($action -cne 'Create') {
                $record.state=if ($action -ceq 'Restore') {'Restoring'} else {'Removing'}
                & $writeJson -Path $binding.Path -Value $record
                $context.ReceiptStarted=$true
            }
            if ($action -ceq 'Remove') {
                if (@($record.vms | Where-Object snapshotId).Count -eq 0) {throw 'No privately owned checkpoints exist in this set.'}
                $context.Phase='RemoveOwnedCheckpoints'
                foreach ($entry in $record.vms | Where-Object {$_.snapshotId -and -not $_.snapshotRemoved}) {
                    $vm=& $getVm -Entry $entry
                    $snapshot=& $getCheckpoint -VM $vm -Entry $entry -SnapshotName $record.snapshotName
                    Remove-VMSnapshot -VMSnapshot $snapshot -Confirm:$false -ErrorAction Stop
                    if (@(Get-VMSnapshot -VM $vm -ErrorAction Stop | Where-Object {"$($_.Id)" -eq $entry.snapshotId}).Count -ne 0) {
                        throw 'Native checkpoint removal did not verify absence.'
                    }
                    $entry.snapshotRemoved=$true
                    & $writeJson -Path $binding.Path -Value $record
                }
            }
            else {
                $context.Phase='GracefulShutdown'
                foreach ($entry in $record.vms | Sort-Object startOrder -Descending) {
                    $vm=& $getVm -Entry $entry
                    if ("$($vm.State)" -eq 'Running') {
                        Stop-VM -VM $vm -Confirm:$false -ErrorAction Stop
                    }
                    if ("$((Get-VM -Id ([guid]$entry.vmId) -ErrorAction Stop).State)" -ne 'Off') {
                        throw 'Graceful guest shutdown did not reach Off; forced power-off is not permitted.'
                    }
                }
                $context.Phase=if ($action -ceq 'Create') {'OfflineCapture'} else {'OfflineRestore'}
                foreach ($entry in $record.vms | Sort-Object startOrder) {
                    $vm=& $getVm -Entry $entry
                    if ("$($vm.State)" -ne 'Off') {throw 'Every coordinated target must stay Off until all checkpoint work completes.'}
                    if ($action -ceq 'Create') {
                        $snapshots=@(Checkpoint-VM -VM $vm -SnapshotName $record.snapshotName -Passthru -ErrorAction Stop)
                        if ($snapshots.Count -ne 1 -or $snapshots[0].Name -cne $record.snapshotName -or
                            "$($snapshots[0].VMId)" -ne $entry.vmId) {
                            throw 'Offline capture did not return one exact checkpoint.'
                        }
                        $entry.snapshotId=$snapshots[0].Id.ToString('D')
                        & $writeJson -Path $binding.Path -Value $record
                    }
                    else {
                        $snapshot=& $getCheckpoint -VM $vm -Entry $entry -SnapshotName $record.snapshotName
                        Restore-VMSnapshot -VMSnapshot $snapshot -Confirm:$false -ErrorAction Stop
                    }
                }
                $context.Phase='VerifyOfflineCheckpointState'
                foreach ($entry in $record.vms) {
                    $vm=& $getVm -Entry $entry
                    if ("$($vm.State)" -ne 'Off') {throw 'The complete checkpoint set must remain Off until offline verification finishes.'}
                    $null=& $getCheckpoint -VM $vm -Entry $entry -SnapshotName $record.snapshotName
                    if ($action -ceq 'Restore' -and "$($vm.ParentSnapshotId)" -ne $entry.snapshotId) {
                        throw 'A restored checkpoint ID did not apply. No selected VM will be started.'
                    }
                }
                $context.Phase='RestorePowerStates'
                foreach ($entry in $record.vms | Sort-Object startOrder) {
                    $vm=& $getVm -Entry $entry
                    if ($entry.originalState -ceq 'Running' -and "$($vm.State)" -eq 'Off') {
                        Start-VM -VM $vm -ErrorAction Stop
                    }
                }
            }
            $context.Phase='Postcondition'
        }
        catch {& $recordFailure -Cause $_.Exception.Message;throw}
    }.GetNewClosure()
    $postcondition={
        try {
            $record=$context.Binding.Record
            foreach ($entry in $record.vms) {
                $vm=& $getVm -Entry $entry
                if ("$($vm.State)" -cne $context.Desired[$entry.vmId]) {throw 'Checkpoint-set power restoration did not verify.'}
                if ($action -ceq 'Remove') {
                    if ($entry.snapshotId -and @(Get-VMSnapshot -VM $vm -ErrorAction Stop |
                        Where-Object { "$($_.Id)" -eq $entry.snapshotId }).Count -ne 0) {throw 'Owned checkpoint removal did not verify.'}
                }
                else {
                    $null=& $getCheckpoint -VM $vm -Entry $entry -SnapshotName $record.snapshotName
                    if ($action -ceq 'Restore' -and "$($vm.ParentSnapshotId)" -ne $entry.snapshotId) {throw 'Applied checkpoint identity changed before final verification.'}
                }
            }
            $record.state=if ($action -ceq 'Remove') {'Removed'} else {'Ready'}
            $record.lastAction=$action
            & $writeJson -Path $context.Binding.Path -Value $record
            $context.Postcondition=$true
            return $true
        }
        catch {& $recordFailure -Cause $_.Exception.Message;throw}
    }.GetNewClosure()
    $diagnostics={
        [pscustomobject]@{checkpointSetId=$setId.ToString('D');phase=$context.Phase
            failure=$context.Failure
            vms=@(if ($context.Binding) {
                foreach ($entry in $context.Binding.Record.vms) {
                    $vm=Get-VM -Id ([guid]$entry.vmId) -ErrorAction Stop
                    [pscustomobject]@{vmId=$entry.vmId;state="$($vm.State)";ownedSnapshotId=$entry.snapshotId}
                }
            })}
    }.GetNewClosure()
    try {
        $arguments=@{Mode=$(if ($action -ceq 'Create') {'Mutate'} else {'Destructive'})
            Intent=("Copilot owned checkpoint set "+$action+' '+$setId.ToString('D'))
            TargetType='HostResource';Target=@('CheckpointSet:'+$setId.ToString('D'))
            SessionId=('mcp-'+$RequestId.ToString('D'));Operation=$operation;Postcondition=$postcondition;FailureDiagnostics=$diagnostics}
        if ($action -cne 'Create') {
            $arguments.AcknowledgeDestructive=$true
            $arguments.ExpectedLoss=$CheckpointRequest.expectedLoss
            $arguments.RecoveryPath=$CheckpointRequest.recoveryPath
        }
        $result=& (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') @arguments
        [pscustomobject]@{success=$true;operationId=$RequestId.ToString('D');checkpointSetId=$setId.ToString('D')
            action=$action;journalOperationId=$result.OperationId;journalPath=$result.JournalPath
            postconditionPassed=$result.PostconditionPassed
            vms=@($context.Binding.Record.vms | ForEach-Object {
                [pscustomobject]@{vmId=$_.vmId;name=$_.name;snapshotId=$_.snapshotId;state=$context.Desired[$_.vmId]}
            })}
    }
    catch {
        $failure=Get-MemLabsControlFailure -Exception $_.Exception -Phase Request
        [pscustomobject]@{success=$false;operationId=$RequestId.ToString('D');checkpointSetId=$setId.ToString('D')
            action=$action;phase=$context.Phase;error=$(if ($context.Failure) {$context.Failure} else {$failure.message})
            journalOperationId=$_.Exception.Data['OperationId'];journalPath=$_.Exception.Data['JournalPath']
            postconditionPassed=$false;receiptPersistenceError=$context.ReceiptError
            vms=@(if ($context.Binding) {
                foreach ($entry in $context.Binding.Record.vms) {
                    [pscustomobject]@{vmId=$entry.vmId;name=$entry.name;snapshotId=$entry.snapshotId;snapshotRemoved=$entry.snapshotRemoved}
                }
            })
            remediation='Do not force power-off, restore unowned checkpoints, delete a lease or replay blindly. Inspect the exact set and VM states; a failed set may retain checkpoints and leave guests Off for recovery. If receipt persistence failed, preserve the returned exact snapshot IDs for administrator recovery; do not adopt replacement checkpoints.'}
    }
}
