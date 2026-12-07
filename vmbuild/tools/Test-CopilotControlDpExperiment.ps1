#requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','ownerPath',Justification='Consumed by the executed production guest dispatch and root assertion extracted from their ASTs.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','volumes',Justification='Consumed by the executed production guest dispatch extracted from its AST.')]
[CmdletBinding()]
param([string]$RootPath=(Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $RootPath 'control\Common.Control.ps1')
. (Join-Path $RootPath 'control\Common.ControlDeployment.ps1')
. (Join-Path $RootPath 'control\Common.ControlDpExperiment.ps1')
$script:assertions=0
function Assert-DpExperiment {
    param([bool]$Condition,[string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:assertions++
    Write-Output "PASS: $Message"
}
function Assert-DpExperimentThrows {
    param([scriptblock]$Action,[string]$Message)
    $failure=$null
    try { & $Action|Out-Null } catch { $failure=$_ }
    Assert-DpExperiment ($null -ne $failure) $Message
}
$id=[guid]::NewGuid().ToString('D')
foreach ($step in @('Prepare','PrepareOwned','BaselineA','BaselineB','BaselineG','PressureA','RecoveryA','PressureB','RecoveryB','PressureG','RecoveryG','MarkerPlacement','Cleanup','Inspect')) {
    Assert-MemLabsControlArguments -Method dp_staging_experiment -Arguments @{referenceOperationId=$id;step=$step;confirm=$true}
    Assert-DpExperiment $true "The exact confirmed $step contract is accepted"
}
foreach ($bad in @(
    @{referenceOperationId=$id;step='PressureA';confirm=$false},
    @{referenceOperationId=$id;step='PressureA';confirm='true'},
    @{referenceOperationId='*';step='Prepare';confirm=$true},
    @{referenceOperationId=[guid]::Empty.ToString('D');step='Prepare';confirm=$true},
    @{referenceOperationId=$id;step='pressureA';confirm=$true},
    @{referenceOperationId=$id;step='Restore';confirm=$true},
    @{referenceOperationId=$id;step='PressureA';confirm=$true;bytes=3GB},
    @{referenceOperationId=$id;step='PressureA';confirm=$true;path='C:\'},
    @{referenceOperationId=$id;step='PressureA';confirm=$true;script='arbitrary'},
    @{referenceOperationId=$id;step='PressureA';confirm=$true;credential='arbitrary'}
)) {
    Assert-DpExperimentThrows { Assert-MemLabsControlArguments -Method dp_staging_experiment -Arguments $bad } 'Unconfirmed, malformed, expanded or arbitrary experiment input is rejected'
}
Assert-DpExperiment ((Get-MemLabsControlDpPressureBytes -FreeBytes 2GB) -eq (2GB-192MB)) 'Pressure derives real bytes from the measured fixed headroom target'
Assert-DpExperiment ((Get-MemLabsControlDpPressureBytes -FreeBytes 2GB -Placement) -eq (2GB-768MB)) 'Placement pressure fits one full incoming file without allowing a second copy, retaining the two-GiB real-filler cap'
foreach ($free in @(192MB,(193MB-1),3GB)) {
    Assert-DpExperimentThrows { Get-MemLabsControlDpPressureBytes -FreeBytes $free } 'Insufficient or over-cap pressure cannot be authorized'
}
Assert-DpExperimentThrows { Get-MemLabsControlDpPressureBytes -FreeBytes 2GB -ExistingAllocatedBytes 1 } 'The bound is aggregate rather than another allowance per file'
& {
    $vmId=[guid]::NewGuid().ToString('D')
    $context=@{
        RequestId=[guid]::NewGuid();Roots=@{}
        Manifest=@{experimentId=$id;rootToken=$id;vms=@(@{baseName='DPF';vmId=$vmId;name='DP-DPF'})
            fixtures=@(@{vmId=$vmId;guest=@{volumes=@()}});domain='dpstaging.lab';prefix='DP-';siteCode='P01';netbios='DPSTAGING';sourceVolume=$null}
        Reference=@{Retained=@{Plan=@{Inventory=@{Network='10.220.206.0'}}}}
    }
    $first=New-MemLabsControlDpWork -Context $context -Target A -Action CreateFiller
    $second=New-MemLabsControlDpWork -Context $context -Target A -Action CreateFiller
    Assert-DpExperiment ($first.ArtifactId -cne $second.ArtifactId -and $first.Token -cne $second.Token) `
        'Same-request control/marker fillers receive distinct paths and private tokens so historical cleanup cannot collide'
}

& {
    $calls=[Collections.Generic.List[object]]::new()
    function Get-MemLabsControlDpReference {param($ClientSid,$ReferenceOperationId,$Step) @{}}
    function Get-MemLabsControlDpBindings {param($Reference,$ClientSid) @{inventoryHash='fixture'}}
    function Assert-MemLabsControlDpHostHeadroom {param($Bindings,[switch]$Cleanup) @{measured=$true}}
    function Write-MemLabsControlDpRecord {param($Path,$Value)}
    function Invoke-MemLabsControlVerifiedDomainCommand {
        param($VmId,$VmName,$Domain,$DomainNetBiosName,[pscredential]$Credential,$ScriptBlock,$ArgumentList,$TimeoutSeconds)
        $calls.Add([pscustomobject]@{action=$ArgumentList[0].Action;timeout=$TimeoutSeconds})
        [pscustomobject]@{measured=$true}
    }
    $context=@{
        ClientSid='fixture';ExperimentId=[guid]::NewGuid();RequestId=[guid]::NewGuid()
        ExperimentRoot='C:\fixture';Manifest=@{experimentId=$id;inventoryHash='fixture';domain='fixture.test';netbios='FIXTURE'}
        Credential=$null;Step='Prepare';Stage='Fixed prerequisites';MutationStarted=$false
    }
    foreach($action in @('ObserveRole','EnsureSetupPrerequisites','RefreshOwnedRole')){
        $work=@{Action=$action;VmId=$id;VmName='FIXTURE';TargetKind='Fixture'}
        $null=Invoke-MemLabsControlDpCall -Context $context -Work $work -Write:($action -cne 'ObserveRole')
    }
    Assert-DpExperiment ($calls.Count -eq 3 -and $calls[1].timeout -eq 1200 -and
        $calls[0].timeout -eq 120 -and $calls[2].timeout -eq 120) `
        'Only the fixed Windows prerequisite action receives the longer servicing budget; observations and supported role changes stay bounded to 120 seconds'
}

$packageId='P0100001';$fqdn='DP-DPF.dpstaging.lab';$hash='A'*64
function New-DpDecisionState { @{Threads=@{};Identifiers=@{};FirstFailure=$null} }
function New-DpInstalledStatus {
    [pscustomobject]@{
        package=[pscustomobject]@{packageId=$packageId;sourceVersion=1;storedPkgVersion=1}
        summary=@([pscustomobject]@{PackageID=$packageId;ServerNALPath='verified-nal';State=0;SourceVersion=1})
        detail=@([pscustomobject]@{packageId=$packageId;nalPath='verified-nal';messageState=1})
        targets=@([pscustomobject]@{PackageID=$packageId;ServerNALPath='verified-nal';Status=0})
        contents=@([pscustomobject]@{ContentID=1})
    }
}
function New-DpLogLine {
    param([string]$Message,[string]$Thread='42',[int]$Type=1,[int]$Second=0,[switch]$Classic)
    $clock='17:00:'+('{0:D2}' -f $Second)+'.000'
    if($Classic){return $Message+'  $$<SMS_PACKAGE_TRANSFER_MANAGER><12-01-2026 '+$clock+'+000><thread='+$Thread+' (0x'+('{0:X}' -f [int]$Thread)+')>'}
    '<![LOG['+$Message+']LOG]!><time="'+$clock+'+000" date="12-01-2026" component="SMS_PACKAGE_TRANSFER_MANAGER" context="" type="'+$Type+'" thread="'+$Thread+'" file="">'
}
function Get-DpTestDecision {
    param($State,$Status,[string[]]$Lines=@(),[switch]$MeasurePlacement)
    Get-MemLabsControlDpTransferDecision -State $State -Status $Status -PackageId $packageId -Fqdn $fqdn -Hash $hash `
        -LogRecords @([pscustomobject]@{
            observedUtc='2026-12-01T22:00:00Z';timeZone='UTC';producerComputer='DP-PS1SITE';producerKind='Site';processIdentity='123|2026-12-01T00:00:00Z'
            logs=@([pscustomobject]@{path='PkgXferMgr.log';fileId='immutable-log-id';startOffset=0;lines=$Lines})
        }) -MeasurePlacement:$MeasurePlacement
}
$status=New-DpInstalledStatus
Assert-DpExperiment ((Get-DpTestDecision (New-DpDecisionState) $status) -ceq 'Installed') 'Installed requires agreement of exact per-DP summary, detail, source version and content rows'
foreach ($fault in @('zero-summary','zero-detail','zero-content','retry','null-state','stale-version','no-package',
    'zero-targets','duplicate-targets','null-target','stale-target-source','stale-target-stored','null-target-version','stale-source-cache','foreign-nal')) {
    $candidate=New-DpInstalledStatus
    switch ($fault) {
        zero-summary {$candidate.summary=@()}
        zero-detail {$candidate.detail=@()}
        zero-content {$candidate.contents=@()}
        retry {$candidate.summary[0].State=4}
        null-state {$candidate.summary[0].State=$null}
        stale-version {$candidate.summary[0].SourceVersion=0}
        no-package {$candidate.package=$null}
        zero-targets {$candidate.targets=@()}
        duplicate-targets {$candidate.targets=@($candidate.targets[0],$candidate.targets[0])}
        null-target {$candidate.targets=@($null)}
        stale-target-source {$candidate.targets[0]|Add-Member SourceVersion 0}
        stale-target-stored {$candidate.targets[0]|Add-Member StoredPkgVersion 0}
        null-target-version {$candidate.targets[0]|Add-Member SourceVersion $null}
        stale-source-cache {$candidate.package.storedPkgVersion=0}
        foreign-nal {$candidate.targets[0].ServerNALPath='foreign-nal'}
    }
    Assert-DpExperiment ((Get-DpTestDecision (New-DpDecisionState) $candidate) -ceq 'Pending') "$fault cannot masquerade as a verified transfer"
}
$pending=New-DpInstalledStatus;$pending.summary=@()
$contextLine=New-DpLogLine "Sending thread starting for Job: 7, package: $packageId, Version: 1, server: $fqdn" -Second 0
$contentLine=New-DpLogLine "Sending legacy content $packageId.1" -Second 1
$pathLine=New-DpLogLine "Sending file 'C:\owned-source\payload.bin'" -Second 2
$writeMessage='Cannot write to \\'+$fqdn+'\SMS_DP$\'+$hash+'-'+$packageId+'.1.temp, Win32 error = 112'
$failureLine=New-DpLogLine $writeMessage -Type 3 -Second 4
$decision=Get-DpTestDecision (New-DpDecisionState) $pending @($contextLine,$contentLine,$pathLine,$failureLine)
Assert-DpExperiment ($decision -ceq 'StagingDiskFull112') 'Only correlated fresh-hash SMS_DP$ disk-full evidence identifies the target failure'
$decision=Get-DpTestDecision (New-DpDecisionState) $pending @($failureLine,$pathLine,(New-DpLogLine 'Metadata failed with error 5' -Type 3 -Second 3),$contextLine,$contentLine)
Assert-DpExperiment ($decision -ceq 'UnexpectedFirstFailure') 'A later error 112 does not conceal the first different failure'
$decision=Get-DpTestDecision (New-DpDecisionState) $pending @($contextLine,$contentLine,$pathLine,(New-DpLogLine "FileLib AddFile $hash" -Second 3),$failureLine)
Assert-DpExperiment ($decision -ceq 'UnexpectedFirstFailure') 'A FileLib/metadata-stage failure is not called an incoming staging-write reproduction'
$importLine=New-DpLogLine "Adding payload.bin file in $packageId.1." -Second 3
$importFailure=New-DpLogLine "Failed to add the file payload.bin in content $packageId.1. Error 0x80070070" -Type 3 -Second 4
foreach($placementMode in @($false,$true)){
    $importState=New-DpDecisionState
    $decision=Get-DpTestDecision $importState $pending @($contextLine,$contentLine,$pathLine,$importLine,$importFailure) -MeasurePlacement:$placementMode
    $expected=if($placementMode){'ContentImportDiskFull112'}else{'UnexpectedFirstFailure'}
    Assert-DpExperiment ($decision -ceq $expected -and -not $importState.FirstFailure.targetStagingDiskFull) `
        'The placement-only import boundary preserves HRESULT112 without calling it an incoming write or a proved F FileLib copy'
    if($placementMode){
        Assert-DpExperiment ($importState.PlacementBoundaries.Count -eq 1 -and $importState.Identifiers.ContainsKey('JobID=7')) `
            'The observed AddFile boundary retains exact sender lifetime/thread/job evidence independently from final placement'
    }
}
$decision=Get-DpTestDecision (New-DpDecisionState) $pending @($contextLine,$contentLine,$pathLine,$importFailure) -MeasurePlacement
Assert-DpExperiment ($decision -ceq 'UnexpectedFirstFailure') 'An import HRESULT without the exact same-attempt AddFile boundary cannot prove the post-staging phase'
$decision=Get-DpTestDecision (New-DpDecisionState) $pending @(
    $contextLine,$contentLine,(New-DpLogLine "Sending file 'C:\owned-source\payload.bin'" -Thread 99 -Second 2),(New-DpLogLine $writeMessage -Thread 99 -Type 3 -Second 4))
Assert-DpExperiment ($decision -ceq 'Pending') 'Independent threads cannot manufacture package/hash/staging correlation'
$decision=Get-DpTestDecision (New-DpDecisionState) $pending @(
    $contextLine,$contentLine,$pathLine,(New-DpLogLine 'Sending thread starting for Job: 8, package: P0100002, Version: 1, server: DP-DPG.dpstaging.lab' -Second 3),$failureLine)
Assert-DpExperiment ($decision -ceq 'Pending') 'A reused transfer thread does not attribute another package failure to the old fresh payload'
$decision=Get-DpTestDecision (New-DpDecisionState) $pending @($contextLine,(New-DpLogLine 'Sent status for package with status 4'))
Assert-DpExperiment ($decision -ceq 'Pending') 'Internal retry status 4 is neither installed nor provider removal-pending evidence'
foreach($classic in @($false,$true)){
    $lines=@(
        New-DpLogLine "Sending thread starting for Job: 7, package: $packageId, Version: 1, server: $fqdn" -Second 0 -Classic:$classic
        New-DpLogLine "Sending legacy content $packageId.1" -Second 1 -Classic:$classic
        New-DpLogLine "Sending file 'C:\owned-source\payload.bin'" -Second 2 -Classic:$classic
        New-DpLogLine $writeMessage -Second 4 -Classic:$classic
    )
    Assert-DpExperiment ((Get-DpTestDecision (New-DpDecisionState) $pending @($lines[3],$lines[1],$lines[0],$lines[2])) -ceq 'StagingDiskFull112') 'Supported server/CMTrace envelopes produce the same timestamp-ordered exact write-error decision'
}
foreach($message in @('ContentID=112','Sent status with status 4','Error code 1120','Unrelated value 0x70')){
    Assert-DpExperiment ((Get-DpTestDecision (New-DpDecisionState) $pending @($contextLine,$contentLine,$pathLine,(New-DpLogLine $message -Second 4))) -ceq 'Pending') 'Identifiers and generic numeric tokens do not manufacture a staging error'
}
$missing=$failureLine -replace ' thread="42"',''
Assert-DpExperiment ((Get-DpTestDecision (New-DpDecisionState) $pending @($contextLine,$contentLine,$pathLine,$missing)) -ceq 'UnmeasuredLogs') 'Missing relevant thread identity is unmeasured rather than a shared empty correlation bucket'
$dp=ConvertFrom-MemLabsControlDpLogLine -Line ('[4D2][Tue 12/01/2026 18:20:02]:Failed to add '+$hash+' to content library. Error code: 0X80070070') -TimeZone UTC
Assert-DpExperiment ($dp.parsed -and $dp.component -ceq 'SMSDPPROV' -and $dp.thread -ceq '1234') 'The standalone DP-provider envelope is parsed independently without treating import errors as sender writes'

$fixture=Join-Path ([IO.Path]::GetTempPath()) ('memlabs-dp-experiment-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixture)
try {
    & {
        $entries=@(foreach($action in @('CreateFiller','CreateMarker')){
            foreach($target in @('A','B')){
                @{intent=@{vmId=$target;work=@{Action=$action;ArtifactId=[guid]::NewGuid().ToString('D');Target=$target;RootFileId=''}}
                    result=$null;failure=$null}
            }
        })
        $probe=@{attempts=@()}
        function Get-MemLabsControlDpLedger {param($Context)$entries}
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            $probe.attempts+=($Work.Target+'-'+$Work.Action)
            if($Work.Target -ceq 'A'){throw 'Historical fixture unreachable.'}
            @{removed=$true}
        }
        Assert-DpExperimentThrows {Remove-MemLabsControlDpArtifacts -Context @{} -Actions @('CreateFiller','CreateMarker')} `
            'An unreachable historical artifact is retained as explicit aggregate failure'
        Assert-DpExperiment ('B-RemoveFiller' -in $probe.attempts -and 'B-RemoveMarker' -in $probe.attempts) `
            'An unreachable A entry cannot block reachable B filler or marker cleanup'
    }
    & {
        function Set-MemLabsControlDpStage {param($Context,$Stage)}
        function Remove-MemLabsControlDpOwnedPackages {
            param($Context,[switch]$RequestOnly)
            if(($mode -ceq 'RequestOnly' -and $RequestOnly) -or ($mode -ceq 'Observation' -and -not$RequestOnly)){throw 'Package service unavailable.'}
        }
        function Remove-MemLabsControlDpArtifacts {param($Context,$Actions)$probe.actions+=@($Actions)}
        foreach($mode in @('RequestOnly','Observation','Healthy')){
            $probe=@{actions=@()};$caught=$null
            try{Invoke-MemLabsControlDpCleanup -Context @{ExperimentRoot=$fixture}}catch{$caught=$_}
            if($mode -ceq 'Healthy'){
                Assert-DpExperiment ($null -eq $caught -and 'CreateSource' -in $probe.actions) 'Healthy shared cleanup still removes verified owned sources'
            }
            else{
                Assert-DpExperiment ($null -ne $caught -and 'CreateFiller' -in $probe.actions -and
                    'CreateMarker' -in $probe.actions -and 'CreateSource' -notin $probe.actions) `
                    "Explicit Cleanup $mode failure still attempts filler and markers while retaining package sources"
            }
        }
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        $parentRoot=Join-Path $fixture 'foreign-marker-parent';$null=[IO.Directory]::CreateDirectory($parentRoot)
        [IO.File]::WriteAllText((Join-Path $parentRoot 'Prepare.completed.json'),'{}')
        Write-MemLabsControlDpRecord -Path (Join-Path $parentRoot 'Cleanup-fixture.completed.json') -Value @{
            schemaVersion=1;step='Cleanup';operationId=[guid]::NewGuid().ToString('D')
        }
        $probe=@{calls=0}
        function Get-MemLabsControlRetainedDpOperation {
            param($ClientSid,$OperationId)
            @{result=@{success=$true;step='Cleanup';experimentId=[guid]::NewGuid().ToString('D')
                postconditionMeasured=$true;postconditionPassed=$true;cleanupRecoveryVerified=$true}}
        }
        function New-MemLabsControlDpWork {param($Context,$Target,$Action)@{Action=$Action}}
        function Invoke-MemLabsControlDpCall {param($Context,$Work,[switch]$Write)$probe.calls++;throw 'No guest call is permitted.'}
        $context=@{ClientSid='fixture';Reference=@{Experiment=@{experimentId=$id};ExperimentRoot=$parentRoot;Paths=@{RuntimeRoot=$fixture}}}
        Assert-DpExperimentThrows {Invoke-MemLabsControlDpMarkerPlacement -Context $context} `
            'A foreign experiment cleanup cannot authorize the marker follow-up'
        Assert-DpExperiment ($probe.calls -eq 0) 'Foreign-parent rejection precedes every guest call or write'
        foreach($cleanupFault in @('PackageSubmission','PackageObservation','FillerRecovery')){
            $parentRoot=Join-Path $fixture ('marker-cleanup-'+$cleanupFault)
            $childRoot=Join-Path $fixture ('marker-child-'+$cleanupFault)
            $null=[IO.Directory]::CreateDirectory($parentRoot);$null=[IO.Directory]::CreateDirectory($childRoot)
            [IO.File]::WriteAllText((Join-Path $parentRoot 'Prepare.completed.json'),'{}')
            Write-MemLabsControlDpRecord -Path (Join-Path $parentRoot 'Cleanup-fixture.completed.json') -Value @{
                schemaVersion=1;step='Cleanup';operationId=[guid]::NewGuid().ToString('D')
            }
            Write-MemLabsControlDpRecord -Path (Join-Path $parentRoot 'baseline-products.json') -Value @{schemaVersion=1;experimentId=$id;cases=@{}}
            $probe=@{recovered=@();leaseHeld=$true}
            function Get-MemLabsControlRetainedDpOperation {
                param($ClientSid,$OperationId)
                @{result=@{success=$true;step='Cleanup';experimentId=$id
                    postconditionMeasured=$true;postconditionPassed=$true;cleanupRecoveryVerified=$true}}
            }
            function Invoke-MemLabsControlDpCall {
                param($Context,$Work,[switch]$Write)
                if($Work.Action -ceq 'PreflightSite'){@{moduleContractVerified=$true;sqlIdentityVerified=$true;sourceVolume=@{}}}
            }
            function Get-MemLabsControlDpCaseObservation {param($Context,$Case)@{guest=@{markers=@(@{letter='F';present=$false})}}}
            function Test-MemLabsControlDpCaseReady {param($Observation,[switch]$RequireG)$true}
            function Invoke-MemLabsControlDpTrial {param($Context,$Case,$Kind)throw 'FixtureTrialFailure'}
            function Invoke-MemLabsControlDpCleanup {param($Context)throw $cleanupFault}
            function Remove-MemLabsControlDpArtifacts {
                param($Context,$Actions)
                if(-not$probe.leaseHeld){throw 'Recovery escaped its lease.'}
                $probe.recovered+=@($Actions)
                if($cleanupFault -ceq 'FillerRecovery' -and 'CreateFiller' -in $Actions){throw 'Independent filler removal failed.'}
            }
            $context=@{ClientSid='fixture';RequestId=[guid]::NewGuid();Manifest=@{experimentId=[guid]::NewGuid().ToString('D')}
                Reference=@{Experiment=@{experimentId=$id};ExperimentRoot=$parentRoot;Paths=@{RuntimeRoot=$fixture}}
                ExperimentRoot=$childRoot;PrimaryFailure=$null;ManifestRetained=$false}
            $caught=$null;try{Invoke-MemLabsControlDpMarkerPlacement -Context $context}catch{$caught=$_}
            Assert-DpExperiment ($caught.Exception.Message -ceq 'FixtureTrialFailure' -and
                'CreateFiller' -in $probe.recovered -and 'CreateMarker' -in $probe.recovered -and
                $caught.Exception.Data.Contains('MarkerCleanupFailure')) `
                "$cleanupFault cannot block independent owned filler/marker recovery or replace the original failure"
            $probe.leaseHeld=$false
        }
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)Assert-MemLabsControlNoReparsePoint -Path $Path}
        $package=Join-Path $fixture 'large-approved-release'
        $source=Join-Path $package 'deployment'
        $path=Join-Path $source 'vmbuild\common\Common.Validation.Functional.ps1'
        $null=[IO.Directory]::CreateDirectory((Split-Path -Parent $path))
        [IO.File]::WriteAllText($path,'function Invoke-Phase11LocalSystemProbe { param([scriptblock]$ScriptBlock) "Approved fixture helper" }; $reconcileDnsARecord = { param($Zone,$Name,$ExpectedIp,$DnsServer,$MaxAttempts) "Approved DNS helper" }')
        $rows=@(@{Name='vmbuild/common/Common.Validation.Functional.ps1';Hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash;Length=(Get-Item -LiteralPath $path).Length})
        $rows+=@(1..654|ForEach-Object {@{Name=('vmbuild/common/approved-release-component-{0:D4}.ps1' -f $_);Hash=('A'*64);Length=1}})
        $fingerprint=Get-MemLabsControlDeploymentFingerprint -Files $rows -Inputs @()
        Write-MemLabsControlJson -Path (Join-Path $package 'package.json') -Value @{deploymentHash=$fingerprint}
        $manifestPath=Join-Path $source 'source-manifest.json'
        Write-MemLabsControlJson -Path $manifestPath -Value @{hash=$fingerprint;files=$rows;inputs=@()}
        $helper=Get-MemLabsControlDpSystemProbeHelper -PackagePath $package
        Assert-DpExperiment ((Get-Item -LiteralPath $manifestPath).Length -gt 65536 -and
            $helper -match '^function Invoke-Phase11LocalSystemProbe') `
            'The real bounded reader accepts a valid native-helper release manifest larger than 64 KiB'
        $dnsHelper=Get-MemLabsControlDpSystemProbeHelper -PackagePath $package -Kind DnsRecord
        Assert-DpExperiment ($dnsHelper -match 'Approved DNS helper' -and $dnsHelper -match 'ExpectedIp') `
            'DNS reconciliation reuses only the exact hash-bound native script body'
        [IO.File]::AppendAllText($path,"`n# changed")
        Assert-DpExperimentThrows {Get-MemLabsControlDpSystemProbeHelper -PackagePath $package} `
            'The larger manifest allowance never permits changed approved SYSTEM helper bytes'
    }
    & {
        $definition=(Get-Command Repair-MemLabsControlDpDns -CommandType Function).ScriptBlock.Ast
        $assignment=@($definition.FindAll({param($n)
            $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$dnsScript'
        },$true))
        if($assignment.Count -ne 1){throw 'The fixed DNS worker is missing or ambiguous.'}
        $block=@($assignment[0].Right.FindAll({param($n)$n -is [Management.Automation.Language.ScriptBlockExpressionAst]},$true))[0].ScriptBlock.Extent.Text
        $worker=[scriptblock]::Create($block.Substring(1,$block.Length-2))
        $dnsState=@{Calls=0;Mode=''}
        function Get-DnsServerZone {
            [CmdletBinding()]param($Name)
            [pscustomobject]@{ZoneName=$Name;ZoneType='Primary';IsDsIntegrated=$true}
        }
        $nativeHelper=@'
param($Zone,$Name,$ExpectedIp,$DnsServer,$MaxAttempts)
if($DnsServer -cne 'localhost' -or $MaxAttempts -ne 1){throw 'DNS reconciliation escaped its bound local DC/single attempt.'}
$dnsState.Calls++
[pscustomobject]@{Passed=($dnsState.Mode -cne 'native-failure');Changed=$true;Before=@('10.220.206.20');After=@($ExpectedIp)}
'@
        $savedComputer=$env:COMPUTERNAME
        try {
            foreach($mode in @('success','foreign-record','foreign-subnet','duplicate-address','foreign-controller','native-failure')){
                $dnsState.Mode=$mode;$dnsState.Calls=0;$env:COMPUTERNAME='DP-DC1'
                $names=@('DP-PS1SITE','DP-DPF','DP-DPAUTO','DP-DPG')
                $records=@(for($i=0;$i -lt 4;$i++){@{computer=$names[$i];fqdn=($names[$i]+'.dpstaging.lab');ipv4=('10.220.206.'+(199-$i))}})
                switch($mode){
                    foreign-record {$records[0].computer='FOREIGN';$records[0].fqdn='FOREIGN.dpstaging.lab'}
                    foreign-subnet {$records[0].ipv4='192.168.1.20'}
                    duplicate-address {$records[1].ipv4=$records[0].ipv4}
                    foreign-controller {$env:COMPUTERNAME='FOREIGN'}
                }
                $inputData=@{Domain='dpstaging.lab';Prefix='DP-';Network='10.220.206.0';Records=$records;NativeHelper=$nativeHelper}
                if($mode -in @('success','native-failure')){
                    $result=& $worker $inputData
                    Assert-DpExperiment ($result.verified -eq ($mode -ceq 'success') -and $dnsState.Calls -eq 4 -and $result.records.Count -eq 4) `
                        "$mode preserves explicit per-record DNS outcomes instead of declaring rule or query success"
                }else{
                    Assert-DpExperimentThrows {& $worker $inputData} "$mode cannot authorize an unrelated DNS mutation"
                    Assert-DpExperiment ($dnsState.Calls -eq 0) 'All DNS identity/subnet checks precede the first native reconciliation'
                }
            }
        }finally{$env:COMPUTERNAME=$savedComputer}
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        $trialRoot=Join-Path $fixture 'native-content-baseline';$null=[IO.Directory]::CreateDirectory($trialRoot)
        $context=@{Step='BaselineA';Stage='';ExperimentRoot=$trialRoot;JobRoot=$trialRoot;Manifest=@{experimentId=$id;domain='dpstaging.lab'};Reference=@{Paths=@{RuntimeRoot=$fixture}}}
        Write-MemLabsControlDpRecord -Path (Join-Path $trialRoot 'baseline-products.json') -Value @{schemaVersion=1;experimentId=$id;cases=@{A=@()}}
        $capacity=@{SourceReached=$false;RequireG=@()}
        function Set-MemLabsControlDpStage {param($Context,$Stage)$Context.Stage=$Stage}
        function Remove-MemLabsControlDpOwnedPackages {param($Context)}
        function Remove-MemLabsControlDpArtifacts {param($Context)}
        function New-MemLabsControlDpWork {param($Context,$Target,$Action)@{Action=$Action;NalPath='';VmName='DP-DPF';VmId=$id}}
        function Wait-MemLabsControlDpCase {
            param($Context,$Case,[switch]$RequireG,$Seconds)
            $capacity.RequireG+=@([bool]$RequireG)
            if($RequireG){throw 'Actual healthy G proof is required.'}
            [pscustomobject]@{role=@{nalPath='verified-nal'};guest=@{volumes=@(@{letter='F';freeBytes=1280MB},@{letter='G';freeBytes=8GB});markers=@(@{letter='G';present=$false})}}
        }
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            if($Work.Action -ceq 'ObserveFixturePackages'){return [pscustomobject]@{rows=@()}}
            if($Work.Action -ceq 'CreateSource'){$capacity.SourceReached=$true;throw 'Expected real allocation boundary.'}
            throw 'Unexpected action before the allocation boundary.'
        }
        $caught=$null
        try{Invoke-MemLabsControlDpTrial -Context $context -Case A -Kind Baseline}catch{$caught=$_}
        Assert-DpExperiment ($caught -and $caught.Exception.Message -ceq 'Expected real allocation boundary.' -and
            $capacity.SourceReached -and $capacity.RequireG.Count -eq 1 -and -not$capacity.RequireG[0]) `
            'A real full-size baseline can establish supported discovery with 1280 MiB staging free without altering reserve or native content'
        $capacity.SourceReached=$false;$capacity.RequireG=@();$caught=$null
        try{Invoke-MemLabsControlDpTrial -Context $context -Case A -Kind Pressure}catch{$caught=$_}
        Assert-DpExperiment ($caught -and $caught.Exception.Message -ceq 'Actual healthy G proof is required.' -and
            -not$capacity.SourceReached -and $capacity.RequireG[0]) `
            'Pressure still cannot allocate or submit before actual healthy-G proof'
    }
    & {
        $post=@{RequiredG=$false}
        function Get-MemLabsControlDpReference {param($ClientSid,$ReferenceOperationId,$Step)@{}}
        function Get-MemLabsControlDpBindings {param($Reference,$ClientSid)@{inventoryHash='fixture'}}
        function Assert-MemLabsControlDpHostHeadroom {param($Bindings,[switch]$Cleanup)@{measured=$true}}
        function Get-MemLabsControlDpLedger {param($Context)@()}
        function Get-MemLabsControlDpCaseObservation {
            param($Context,$Case)
            [pscustomobject]@{case=$Case;guest=@{volumes=@(@{letter='F';freeBytes=1280MB})}}
        }
        function Test-MemLabsControlDpCaseReady {
            param($Observation,[switch]$RequireG)
            $post.RequiredG=[bool]$RequireG
            return (-not$RequireG)
        }
        $context=@{ClientSid='fixture';ExperimentId=[guid]::NewGuid();Manifest=@{inventoryHash='fixture'};Step='Cleanup'
            CleanupRecoveryVerified=$false;Cases=@{};Headroom=$null;Transfers=@([pscustomobject]@{case='A'})}
        Assert-DpExperiment ((Test-MemLabsControlDpPostcondition -Context $context) -and $context.Cases.Count -eq 3 -and
            -not$context.CleanupRecoveryVerified) 'Artifact-only cleanup preserves native content and reports real headroom without claiming a fresh recovery'
        $context.Step='BaselineA'
        Assert-DpExperiment (-not(Test-MemLabsControlDpPostcondition -Context $context) -and $post.RequiredG) `
            'An installed baseline still cannot publish success until supported G eligibility is independently proved'
    }
    & {
        function Assert-MemLabsControlProtectedPath { param([string]$Path,[string]$Boundary) }
        $path=Join-Path $fixture 'immutable.json'
        Write-MemLabsControlDpRecord -Path $path -Value @{owner='first'}
        $before=[IO.File]::ReadAllText($path)
        Assert-DpExperimentThrows { Write-MemLabsControlDpRecord -Path $path -Value @{owner='second'} } 'An accepted step/artifact intent is never overwritten or replayed'
        Assert-DpExperiment ([IO.File]::ReadAllText($path) -ceq $before) 'Collision rejection preserves original immutable ownership bytes'
    }
    & {
        $probe=@{Writes=0;Reads=0}
        $entry=[pscustomobject]@{
            intent=@{work=@{Action='CreatePackage';ArtifactId=$id;PackageId='';PackageName='MemLabs-DP-owned'}}
            result=@{value=@{packageId=$packageId}}
        }
        $removal=[pscustomobject]@{intent=@{work=@{Action='RemovePackage';ArtifactId=$id}};result=$null;failure=$null}
        function Get-MemLabsControlDpLedger { param($Context) @($entry,$removal) }
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            if ($Write) { $probe.Writes++;throw 'An uncertain accepted removal must not be replayed.' }
            $probe.Reads++
            [pscustomobject]@{package=$null;summary=@();detail=@();contents=@();targets=@()}
        }
        Remove-MemLabsControlDpOwnedPackages -Context @{}
        Assert-DpExperiment ($probe.Writes -eq 0 -and $probe.Reads -eq 1) 'Cleanup inspects an uncertain accepted package-removal intent instead of replaying it'
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        function New-MemLabsControlPrivateDirectory {param([string]$Path)$null=[IO.Directory]::CreateDirectory($Path)}
        function Get-MemLabsControlPaths {param([string]$ClientSid)[pscustomobject]@{RuntimeRoot=(Join-Path $fixture 'terminal')}}
        $recordWriter=${function:Write-MemLabsControlDpRecord}
        $fault=@{Name='';Fired=$false}
        function Write-MemLabsControlDpRecord {
            param([string]$Path,$Value)
            & $recordWriter -Path $Path -Value $Value
            if($fault.Name -and [IO.Path]::GetFileName($Path) -ceq $fault.Name -and -not$fault.Fired){
                $fault.Fired=$true;throw 'Synthetic post-publication retention failure'
            }
        }
        foreach($at in @('','dp-result.json','dp-finalized.json')){
            $operation=[guid]::NewGuid();$root=Join-Path (Get-MemLabsControlPaths).RuntimeRoot ('Deployments\'+$operation.ToString('D'))
            New-MemLabsControlPrivateDirectory $root
            $completion=[pscustomobject]@{
                success=$true;operationId=$operation.ToString('D');experimentId=$id;step='BaselineA'
                postconditionMeasured=$true;postconditionPassed=$true;journalOperationId=[guid]::NewGuid().ToString('D')
            }
            & $recordWriter -Path (Join-Path $root 'dp-candidate.json') -Value @{schemaVersion=1;operationId=$operation.ToString('D');result=$completion}
            $fault.Name=$at;$fault.Fired=$false
            $saved=Save-MemLabsControlDpTerminalOutcome -ClientSid owner -OperationId $operation -Completion $completion
            $retained=Get-MemLabsControlRetainedDpOperation -ClientSid owner -OperationId $operation
            Assert-DpExperiment ($saved.success -eq $retained.result.success -and $saved.success -eq (-not[bool]$at)) 'Post-write or post-finalization failure cannot retain a success-shaped authoritative result'
            if($at){
                Assert-DpExperiment ($retained.result.experimentId -ceq $id -and $retained.result.step -ceq 'BaselineA' -and
                    $retained.result.postconditionMeasured -and $retained.result.postconditionPassed -and
                    $retained.result.journalOperationId -ceq $completion.journalOperationId -and
                    [IO.File]::ReadAllText((Join-Path $root 'vmbuild\logs\VMBuild.control.jsonl')).Contains('Synthetic post-publication retention failure')) `
                    'Every finalization-failure branch preserves exact recovery identity, measured physical flags, journal and private original cause'
            }
        }
        $operation=[guid]::NewGuid();$root=Join-Path (Get-MemLabsControlPaths).RuntimeRoot ('Deployments\'+$operation.ToString('D'))
        New-MemLabsControlPrivateDirectory $root
        $fault.Name=''
        & $recordWriter -Path (Join-Path $root 'dp-result.json') -Value @{schemaVersion=1;operationId=$operation.ToString('D');result=@{success=$true;operationId=$operation.ToString('D')}}
        Assert-DpExperiment ((Get-MemLabsControlRetainedDpOperation -ClientSid owner -OperationId $operation).state -ceq 'Failed') 'A crash before outer finalization cannot authorize the next step'
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        $root=Join-Path $fixture 'cleanup-phases';$null=[IO.Directory]::CreateDirectory($root)
        $context=@{ExperimentRoot=$root;Manifest=@{experimentId=$id};Reference=@{Paths=@{RuntimeRoot=$fixture}};RequestId=[guid]::NewGuid();Transfers=[Collections.Generic.List[object]]::new()}
        Write-MemLabsControlDpRecord -Path (Join-Path $root 'Prepare.completed.json') -Value @{operationId=$id}
        foreach($case in @('A','B','G')){
            Write-MemLabsControlDpRecord -Path (Join-Path $root ('CleanupVerification-'+$case+'.json')) -Value @{
                schemaVersion=1;experimentId=$id;case=$case;trial=@{case=$case;outcome='Installed';freshnessVerified=$true;contentProof=@{present=$true}}
            }
        }
        function Set-MemLabsControlDpStage {param($Context,$Stage)}
        function Remove-MemLabsControlDpOwnedPackages {param($Context,[switch]$RequestOnly)}
        function Remove-MemLabsControlDpArtifacts {param($Context,$Actions)}
        function Invoke-MemLabsControlDpTrial {param($Context,$Case,$Kind)throw 'Already verified recovery must not recreate or reuse a retired root.'}
        Invoke-MemLabsControlDpCleanup -Context $context
        Assert-DpExperiment ($context.CleanupRecoveryVerified -and $context.Transfers.Count -eq 3) 'Cleanup resumes after root-retirement failures using all three immutable fresh-verification phases'
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        $tokens=$null;$parseErrors=$null
        $guestAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Common.ControlDpExperiment.ps1'),[ref]$tokens,[ref]$parseErrors)
        $guestFunction=$guestAst.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Invoke-MemLabsControlDpGuestAction'},$true)
        $dispatchNode=$guestFunction.Find({param($n)$n -is [Management.Automation.Language.SwitchStatementAst] -and $n.Condition.Extent.Text -ceq '$Work.Action'},$true)
        $dispatch=[scriptblock]::Create($dispatchNode.Extent.Text)
        foreach($name in @('Assert-DpGuestPath','Assert-DpGuestRoot')){
            $node=$guestFunction.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $name},$true)
            . ([scriptblock]::Create($node.Extent.Text))
        }
        $matrix=@{Records=@();Roots=@{};RootIds=@{}}
        function Get-MemLabsControlDpLedger {param($Context)$matrix.Records}
        function Set-MemLabsControlDpStage {param($Context,$Stage)}
        function Invoke-MemLabsControlDpTrial {param($Context,$Case,$Kind)throw 'Retirement recovery must not replay verified transfers.'}
        function Assert-DpGuestVolumes {@(@{letter='F';freeBytes=2GB},@{letter='G';freeBytes=8GB})}
        function Get-DpGuestFileProof {
            param($Path)
            if(-not$matrix.RootIds.ContainsKey($Path)){throw 'Unknown fixture path was not a private retiring root.'}
            [pscustomobject]@{fileId=$matrix.RootIds[$Path];directory=$true}
        }
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            $root=$matrix.Roots[$Work.VmId];$ownerPath=Join-Path $root 'owner.txt'
            $volumes=@(Assert-DpGuestVolumes)
            & $dispatch
        }
        foreach($mask in 0..15){
            $base=Join-Path $fixture ('whole-cleanup-'+$mask);$null=[IO.Directory]::CreateDirectory($base)
            $context=@{ExperimentRoot=$base;Manifest=@{experimentId=$id};Reference=@{Paths=@{RuntimeRoot=$fixture}};RequestId=[guid]::NewGuid();Transfers=[Collections.Generic.List[object]]::new()}
            Write-MemLabsControlDpRecord -Path (Join-Path $base 'Prepare.completed.json') -Value @{operationId=$id}
            foreach($case in @('A','B','G')){
                Write-MemLabsControlDpRecord -Path (Join-Path $base ('CleanupVerification-'+$case+'.json')) -Value @{
                    schemaVersion=1;experimentId=$id;case=$case;trial=@{case=$case;outcome='Installed';freshnessVerified=$true;contentProof=@{present=$true}}
                }
            }
            $matrix.Records=@();$matrix.Roots=@{};$matrix.RootIds=@{};$index=0
            foreach($target in @('Site','A','B','G')){
                $vmId=[guid]::NewGuid().ToString('D');$root=Join-Path $base $target;$rootId=[guid]::NewGuid().ToString('D')
                $matrix.Roots[$vmId]=$root;$matrix.RootIds[$root]=$rootId
                if($mask -band (1 -shl $index)){$null=[IO.Directory]::CreateDirectory($root)}
                $work=@{
                    VmId=$vmId;Action='CreateRoot';ArtifactId=$id;RootToken=$id;RootFileId=$rootId
                    RootRetirementAuthorized=$false;TargetKind=$(if($target -ceq 'Site'){'Site'}else{'Fixture'})
                    ExpectedHash='';ExpectedFileId=''
                }
                $matrix.Records+=[pscustomobject]@{intent=@{vmId=$vmId;work=(@{}+$work)};result=@{value=@{root=@{fileId=$rootId}}};failure=$null}
                $work.Action=if($target -ceq 'Site'){'CreateSource'}else{'CreateFiller'}
                $matrix.Records+=[pscustomobject]@{intent=@{vmId=$vmId;work=(@{}+$work)};result=$null;failure=$null}
                $work.Action='RemoveRoot';$work.RootRetirementAuthorized=$true
                $matrix.Records+=[pscustomobject]@{intent=@{vmId=$vmId;work=(@{}+$work)};result=$null;failure=$null}
                $index++
            }
            Invoke-MemLabsControlDpCleanup -Context $context
            Assert-DpExperiment ($context.CleanupRecoveryVerified -and @($matrix.Roots.Values|Where-Object {Test-Path -LiteralPath $_}).Count -eq 0) `
                'Complete cleanup replays absent historical artifacts safely across every combination of four absent/ownerless retiring roots'
        }
    }
    & {
        $probe=@{Action='';Token='';FileId=''}
        $entry=[pscustomobject]@{
            intent=@{work=@{Action='CreateFiller';ArtifactId=$id;Token='private-token';ExpectedFileId='';ExpectedHash=''}}
            result=$null
        }
        function Get-MemLabsControlDpLedger { param($Context) $entry }
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            $probe.Action=$Work.Action;$probe.Token=$Work.Token;$probe.FileId=$Work.ExpectedFileId
            [pscustomobject]@{removed=$true}
        }
        Remove-MemLabsControlDpArtifacts -Context @{} -Actions @('CreateFiller')
        Assert-DpExperiment ($probe.Action -ceq 'RemoveFiller' -and $probe.Token -ceq 'private-token' -and -not $probe.FileId) 'Partial allocation remains recoverable only through its original private ownership token and fixed binding'
    }
    & {
        $probe=@{Writes=0}
        $entry=[pscustomobject]@{intent=@{work=@{Action='CreatePackage';ArtifactId=$id;PackageId='';PackageName='owned'}};result=@{value=@{packageId=$packageId}};failure=$null}
        $removal=[pscustomobject]@{intent=@{work=@{Action='RemovePackage';ArtifactId=$id}};result=@{value=@{submissionState='NotSubmitted'}};failure=$null}
        function Get-MemLabsControlDpLedger {param($Context)@($entry,$removal)}
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            if($Write){$probe.Writes++;return [pscustomobject]@{submitted=$true;packageId=$packageId}}
            throw 'Request-only recovery should not wait in this fixture.'
        }
        Remove-MemLabsControlDpOwnedPackages -Context @{} -RequestOnly
        Assert-DpExperiment ($probe.Writes -eq 1) 'Positive persisted non-submission permits a fresh authorized cleanup submission, unlike uncertain accepted work'
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        $root=Join-Path $fixture 'atomic-ledger';$actions=Join-Path $root 'Actions';$null=[IO.Directory]::CreateDirectory($actions)
        $vmId=[guid]::NewGuid().ToString('D')
        $context=@{ExperimentRoot=$root;Manifest=@{experimentId=$id;vms=@(@{vmId=$vmId})};Reference=@{Paths=@{RuntimeRoot=$fixture}}}
        $path=Join-Path $actions ([guid]::NewGuid().ToString('N')+'.intent.json')
        Write-MemLabsControlDpRecord -Path $path -Value @{schemaVersion=1;experimentId=$id;vmId=$vmId;work=@{Action='CreateFiller'}}
        [IO.File]::WriteAllText(($path+'.pending-'+[guid]::NewGuid().ToString('N')+'.tmp'),'{')
        $records=@(Get-MemLabsControlDpLedger -Context $context)
        Assert-DpExperiment ($records.Count -eq 1 -and $records[0].intent.work.Action -ceq 'CreateFiller') 'An interrupted unpublished record cannot poison already authoritative cleanup intents'
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        function New-MemLabsControlPrivateDirectory {param([string]$Path)$null=[IO.Directory]::CreateDirectory($Path)}
        function Get-MemLabsControlPaths {param([string]$ClientSid)[pscustomobject]@{RuntimeRoot=(Join-Path $fixture 'outer-completion')}}
        $operation=[guid]::NewGuid();$root=Join-Path (Get-MemLabsControlPaths).RuntimeRoot ('Deployments\'+$operation.ToString('D'))
        New-MemLabsControlPrivateDirectory $root
        Write-MemLabsControlDpRecord -Path (Join-Path $root 'dp-candidate.json') -Value @{
            schemaVersion=1;operationId=$operation.ToString('D')
            result=@{success=$true;operationId=$operation.ToString('D');experimentId=$id;step='BaselineA';postconditionMeasured=$true;postconditionPassed=$true}
        }
        $shell=[PowerShell]::Create()
        $null=$shell.AddScript('param($Id) Write-Error "Synthetic completion-stream failure" -ErrorAction Continue; [pscustomobject]@{success=$true;operationId=$Id}').AddArgument($operation.ToString('D'))
        $async=$shell.BeginInvoke()
        if(-not$async.AsyncWaitHandle.WaitOne(10000)){throw 'The isolated completion fixture did not finish.'}
        $state=[pscustomobject]@{
            ClientSid='owner';Active=[pscustomobject]@{Id=$operation.ToString('D');Shell=$shell;Async=$async}
            History=[ordered]@{};Runtime=@{dpExperimentSupported=$true;activeOperation=@{action='dp_staging_experiment'};state='Busy'}
        }
        $completed=Complete-MemLabsControlOperation -State $state
        $retained=Get-MemLabsControlRetainedDpOperation -ClientSid owner -OperationId $operation
        Assert-DpExperiment ($completed.state -ceq 'Failed' -and $retained.state -ceq 'Failed' -and
            $retained.result.postconditionPassed -and $retained.result.experimentId -ceq $id) 'Outer stream rejection remains authoritative across restart while preserving measured physical flags and the exact recovery identity'
    }
    & {
        function New-DpReportTrial {
            param([string]$Case,[string]$Kind,[bool]$PressureFails=$true)
            $digest=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Case+'-'+$Kind)))
            $vmHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Case)))
            $letter=if($Case -ceq 'G'){'G'}else{'F'}
            $preference=if($Case -ceq 'B'){''}else{$letter+':'}
            $observation=[pscustomobject]@{
                case=$Case;vmId=[guid]::ParseExact($vmHash.Substring(0,32),'N').ToString('D');role=@{
                    present=$true;ready=$true;nalPath='verified-nal'
                    strings=@{DPDrive=$preference;DPShareDrive=$preference;Version='5.00.9141.1000';AvailableContentLibDrivesList='FG';AvailablePkgShareDrivesList='GF'}
                    numbers=@{MinFreeSpace=1024;IsPullDP=0;PreStagingAllowed=0;IsPXE=0;SslState=0}
                }
                guest=@{
                    shares=@(@{Name='SMS_DP$';Path=($letter+':\SMS_DP$')});logs=@('smsdpprov.log');binaries=@(@{fileVersion='5.00.9141.1002'})
                    registry=@{ContentLibUsableDrives=@('F:\','G:\');UsablePackageShareDrives=@('F:\','G:\')}
                    markers=@(@{letter='G';present=$false})
                    volumes=@(@{letter='F';freeBytes=$(if($Kind -ceq 'Pressure'){192MB}else{2GB})},@{letter='G';freeBytes=8GB})
                }
            }
            $initialObservation=$observation
            if ($Kind -ceq 'Baseline' -and $Case -cne 'G') {
                $initialObservation=$observation|ConvertTo-Json -Depth 12|ConvertFrom-Json -AsHashtable
                $initialObservation.role.strings.AvailableContentLibDrivesList='F'
                $initialObservation.role.strings.AvailablePkgShareDrivesList='F'
                $initialObservation.guest.registry.ContentLibUsableDrives=@('F:\')
                $initialObservation.guest.registry.UsablePackageShareDrives=@('F:\')
            }
            $fails=$PressureFails -and $Case -cne 'G' -and $Kind -ceq 'Pressure'
            [pscustomobject]@{
                case=$Case;kind=$Kind;vmId=[guid]::ParseExact($vmHash.Substring(0,32),'N').ToString('D')
                packageId=$packageId;fixture=$fqdn;freshnessVerified=$true
                payload=@{length=512MB;allocatedBytes=512MB;hash=$digest}
                filler=@{file=@{length=1GB;allocatedBytes=1GB}};initialTransferState=$initialObservation;atDecision=$observation
                outcome=$(if($fails){'StagingDiskFull112'}else{'Installed'})
                firstFailure=@{targetStagingDiskFull=$true;errorCode=112}
                contentProof=@{present=$true;files=@(@{hash=$digest;length=512MB})}
                providerAtDecision=(New-DpInstalledStatus)
            }
        }
        $trials=@(foreach($case in @('A','B','G')){foreach($kind in @('Baseline','Pressure','Recovery','CleanupVerification')){New-DpReportTrial $case $kind}})
        $report=Get-MemLabsControlDpCaseReport -Trials $trials -CleanupVerified $true
        Assert-DpExperiment ($report.reproductionProved -and @($report.cases|Where-Object verdict -CEQ 'Reproduced').Count -eq 2) 'The final report derives A/B reproduction only with distinct baselines, typed pressure failures, fresh recovery, cleanup and a healthy G control'
        $placementTrials=@(foreach($case in @('A','B')){
            foreach($kind in @('PlacementControl','PlacementMarker','Recovery')){
                $trial=New-DpReportTrial $case $kind
                $trial.contentProof.files[0].path='G:\SCCMContentLib\FileLib\'+$trial.payload.hash.Substring(0,4)+'\'+$trial.payload.hash
                $trial.initialTransferState.guest.markers+=@{letter='F';present=($kind -ceq 'PlacementMarker')}
                if($kind -cne 'Recovery'){$trial.initialTransferState.guest.volumes[0].freeBytes=768MB}
                $trial
            }
        })
        $markerVmIds=@{}
        foreach($case in @('A','B')){$markerVmIds[$case]=@($placementTrials|Where-Object case -CEQ $case)[0].vmId}
        $placementReport=Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds
        Assert-DpExperiment ($placementReport.findings.comparisonVerified -and
            @($placementReport.findings.cases|Where-Object markerInstalledOnG).Count -eq 2) `
            'The marker report requires six new control/marker/recovery payloads with independently measured G content and sufficient pressured F staging'
        $marked=@($placementTrials|Where-Object {$_.case -ceq 'A' -and $_.kind -ceq 'PlacementMarker'})[0]
        $marked.initialTransferState.guest.volumes[0].freeBytes=192MB
        Assert-DpExperiment (-not(Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds).findings.comparisonVerified) `
            'The old insufficient-staging pressure cannot be relabeled as the customer marker-placement measurement'
        $marked.initialTransferState.guest.volumes[0].freeBytes=768MB
        $marked.initialTransferState.guest.markers[1].present=$false
        Assert-DpExperiment (-not(Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds).findings.comparisonVerified) `
            'A missing observed F marker invalidates the marked comparison'
        $marked.initialTransferState.guest.markers[1].present=$true
        $marked.contentProof.files[0].path='F:\SCCMContentLib\FileLib\'+$marked.payload.hash.Substring(0,4)+'\'+$marked.payload.hash
        $placementReport=Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds
        Assert-DpExperiment ($placementReport.findings.comparisonVerified -and
            -not @($placementReport.findings.cases|Where-Object case -CEQ 'A')[0].markerInstalledOnG) `
            'A valid installed F outcome remains observable instead of being forced into an expected G result'
        Assert-DpExperiment (-not(Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $false -ExpectedVmIds $markerVmIds).findings.comparisonVerified) `
            'Marker conclusions require independently verified tracked cleanup'
        $recovery=@($placementTrials|Where-Object {$_.case -ceq 'A' -and $_.kind -ceq 'Recovery'})[0]
        $recovery.initialTransferState.guest.markers[1].present=$true
        Assert-DpExperiment (-not(Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds).findings.comparisonVerified) `
            'A recovery that retains the F marker cannot prove restored baseline state'
        $recovery.initialTransferState.guest.markers[1].present=$false
        foreach($invalidPath in @('','C:\not-a-FileLib\payload.bin')){
            $marked.contentProof.files[0].path=$invalidPath
            Assert-DpExperiment (-not(Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds).findings.comparisonVerified) `
                'Empty or non-FileLib physical paths cannot verify final marker placement'
        }
        $marked.contentProof.files[0].path='G:\SCCMContentLib\FileLib\'+$marked.payload.hash.Substring(0,4)+'\'+$marked.payload.hash
        $marked.vmId=[guid]::NewGuid().ToString('D')
        Assert-DpExperiment (-not(Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds).findings.comparisonVerified) `
            'Phase labels cannot combine measurements from different approved fixture identities'
        $marked.vmId=$markerVmIds.A
        $marked.initialTransferState.case='B'
        Assert-DpExperiment (-not(Get-MemLabsControlDpMarkerPlacementReport -Trials $placementTrials -CleanupVerified $true -ExpectedVmIds $markerVmIds).findings.comparisonVerified) `
            'Observation case labels must agree with the exact marker fixture'
        $marked.initialTransferState.case='A'
        $importTrial=$marked|ConvertTo-Json -Depth 20|ConvertFrom-Json -AsHashtable
        $importTrial.outcome='ContentImportDiskFull112'
        $importTrial.firstFailure=@{targetContentImportDiskFull=$true;errorCode=112;jobId='7';attemptVersion=1
            processIdentity='sender|start';producerComputer='DP-PS1SITE';thread='42';timestampUtc='2026-12-03T00:00:02Z'}
        $importTrial.placementBoundaries=@(@{jobId='7';version=1;relativeFile='payload.bin';contentId=($packageId+'.1')
            processIdentity='sender|start';producerComputer='DP-PS1SITE';thread='42';timestampUtc='2026-12-03T00:00:01Z'})
        Assert-DpExperiment (Test-MemLabsControlDpTrialEvidence -Trial $importTrial) 'Import112 evidence requires a matching earlier sender AddFile boundary'
        foreach($fault in @('missing','jobId','processIdentity','thread','version','contentId','timestampUtc')){
            $bad=$importTrial|ConvertTo-Json -Depth 20|ConvertFrom-Json -AsHashtable
            if($fault -ceq 'missing'){$bad.placementBoundaries=@()}
            elseif($fault -ceq 'version'){$bad.placementBoundaries[0][$fault]=2}
            elseif($fault -ceq 'timestampUtc'){$bad.placementBoundaries[0][$fault]='2026-12-03T00:00:03Z'}
            else{$bad.placementBoundaries[0][$fault]='foreign'}
            Assert-DpExperiment (-not(Test-MemLabsControlDpTrialEvidence -Trial $bad)) "Import112 rejects missing or mismatched $fault boundary provenance"
        }
        foreach($field in @('jobId','processIdentity','producerComputer','thread')){
            foreach($fault in @(@{value=$null},@{value=''},@{value=' '},@{value=@('7','other')})){
                $bad=$importTrial|ConvertTo-Json -Depth 20|ConvertFrom-Json -AsHashtable
                $bad.firstFailure[$field]=$fault.value;$bad.placementBoundaries[0][$field]=$fault.value
                Assert-DpExperiment (-not(Test-MemLabsControlDpTrialEvidence -Trial $bad)) `
                    "Jointly malformed $field identities cannot correlate an import failure"
            }
        }
        foreach($fault in @(@{value=0},@{value=-1},@{value=@(1,2)},@{value='1'})){
            $bad=$importTrial|ConvertTo-Json -Depth 20|ConvertFrom-Json -AsHashtable
            $bad.firstFailure.attemptVersion=$fault.value;$bad.placementBoundaries[0].version=$fault.value
            $bad.providerAtDecision.package.sourceVersion=$fault.value
            Assert-DpExperiment (-not(Test-MemLabsControlDpTrialEvidence -Trial $bad)) `
                'Import attempt/source versions must be positive scalar integers'
        }
        foreach ($kind in @('Baseline','Pressure','Recovery','CleanupVerification')) {
            $trial=New-DpReportTrial A $kind
            if ($kind -ceq 'Baseline') {
                $trial.atDecision.role.strings.AvailableContentLibDrivesList='F'
            }
            else {
                $trial.initialTransferState=$trial.initialTransferState|ConvertTo-Json -Depth 12|ConvertFrom-Json -AsHashtable
                $trial.initialTransferState.role.strings.AvailableContentLibDrivesList='F'
            }
            Assert-DpExperiment (-not(Test-MemLabsControlDpTrialEvidence -Trial $trial)) `
                "The $kind report still requires completed G discovery at its mandatory boundary"
        }
        foreach ($fault in @('Excluded','InsufficientSpace')) {
            $trial=New-DpReportTrial A Baseline
            if ($fault -ceq 'Excluded') { $trial.initialTransferState.guest.markers[0].present=$true }
            else { $trial.initialTransferState.guest.volumes[1].freeBytes=2GB-1 }
            Assert-DpExperiment (-not(Test-MemLabsControlDpTrialEvidence -Trial $trial)) `
                "Baseline candidate discovery cannot excuse an initially $fault G volume"
        }
        $working=@(foreach($case in @('A','B','G')){foreach($kind in @('Baseline','Pressure','Recovery','CleanupVerification')){New-DpReportTrial $case $kind $false}})
        $report=Get-MemLabsControlDpCaseReport -Trials $working -CleanupVerified $true
        Assert-DpExperiment (-not$report.reproductionProved -and @($report.cases|Where-Object verdict -CEQ 'NotReproduced').Count -eq 3) 'A genuinely successful complete pressure/control matrix is reported not reproduced, not dynamic-failover proof'
        $incomplete=@($trials|Where-Object {-not($_.case -ceq 'A' -and $_.kind -ceq 'Recovery')})
        $report=Get-MemLabsControlDpCaseReport -Trials $incomplete -CleanupVerified $true
        Assert-DpExperiment (-not$report.reproductionProved -and @($report.cases|Where-Object { $_.case -ceq 'A' -and $_.verdict -ceq 'Inconclusive' }).Count -eq 1) 'A missing fresh recovery cannot be converted into a reproduced result'
        $report=Get-MemLabsControlDpCaseReport -Trials @() -CleanupVerified $false
        Assert-DpExperiment (@($report.cases|Where-Object verdict -CEQ 'Inconclusive').Count -eq 3) 'An unexecuted or aborted experiment explicitly remains inconclusive for all three cases'
        & {
            function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
            function New-MemLabsControlPrivateDirectory {param([string]$Path)$null=[IO.Directory]::CreateDirectory($Path)}
            function Get-MemLabsControlPaths {param([string]$ClientSid)[pscustomobject]@{RuntimeRoot=(Join-Path $fixture 'large-report')}}
            foreach($trial in $trials){
                foreach($observation in @($trial.initialTransferState,$trial.atDecision)){
                    $observation.guest.volumes=@(foreach($letter in @('F','G')){
                        @{
                            letter=$letter;freeBytes=$(if($letter -ceq 'F' -and $trial.kind -ceq 'Pressure'){192MB}else{2GB})
                            volumeUniqueId=('\\?\Volume{'+[guid]::NewGuid().ToString('D')+'}\');diskUniqueId=[guid]::NewGuid().ToString('N')
                            diskNumber=$(if($letter -ceq 'F'){1}else{2});diskSizeBytes=$(if($letter -ceq 'F'){2GB}else{8GB})
                            volumeSizeBytes=$(if($letter -ceq 'F'){2GB-16MB}else{8GB-16MB});fileSystem='NTFS';osDiskNumber=0;busType='SAS'
                        }
                    })
                    $observation.guest.volumes[1].freeBytes=8GB
                    $observation.guest.osVolume=@{letter='C';volumeUniqueId=[guid]::NewGuid().ToString('D');diskUniqueId=[guid]::NewGuid().ToString('N');freeBytes=24GB;diskSizeBytes=127GB}
                    $observation.guest.binaries=@(foreach($architecture in @('x86','x64')){
                        @{path=('F:\SMS_DP$\sms\bin\'+$architecture+'\smsdp.dll');fileVersion='5.00.9141.1002';productVersion='5.00.9141.1002'}
                    })
                }
                $trial|Add-Member before $trial.initialTransferState
                $trial|Add-Member startedUtc '2026-12-01T22:00:00.0000000Z'
                $trial|Add-Member observedUtc '2026-12-01T22:01:00.0000000Z'
            }
            $operation=[guid]::NewGuid();$root=Join-Path (Get-MemLabsControlPaths).RuntimeRoot ('Deployments\'+$operation.ToString('D'))
            New-MemLabsControlPrivateDirectory $root
            $report=Get-MemLabsControlDpCaseReport -Trials $trials -CleanupVerified $true
            $completion=[pscustomobject]@{
                success=$true;operationId=$operation.ToString('D');experimentId=$id;step='Cleanup';postconditionMeasured=$true
                postconditionPassed=$true;journalOperationId=$id;report=$report
                transfers=@($trials|Where-Object kind -CEQ 'CleanupVerification')
            }
            $record=@{schemaVersion=1;operationId=$operation.ToString('D');result=$completion}
            $bytes=[Text.Encoding]::UTF8.GetByteCount(($record|ConvertTo-Json -Depth 20 -Compress))
            Assert-DpExperiment ($report.reproductionProved -and $bytes -gt 65536 -and $bytes -lt 196608) 'A full validated twelve-trial cleanup report exercises the real outcome budget beyond the old 64KiB reader limit'
            Write-MemLabsControlDpRecord -Path (Join-Path $root 'dp-candidate.json') -Value $record
            $terminal=Save-MemLabsControlDpTerminalOutcome -ClientSid owner -OperationId $operation -Completion $completion
            $retained=Get-MemLabsControlRetainedDpOperation -ClientSid owner -OperationId $operation
            $frame=@{version=1;id=$id;ok=$true;result=$retained}|ConvertTo-Json -Depth 20 -Compress
            Assert-DpExperiment ($terminal.success -and $retained.result.success -and @($retained.result.report.cases.runs).Count -eq 12 -and
                [Text.Encoding]::UTF8.GetByteCount($frame) -lt 262144) 'Complete cleanup survives outer finalization, restart retrieval and the unchanged 256KiB transport frame'
            $oversize=[guid]::NewGuid();$oversizeRoot=Join-Path (Get-MemLabsControlPaths).RuntimeRoot ('Deployments\'+$oversize.ToString('D'))
            New-MemLabsControlPrivateDirectory $oversizeRoot
            $completion.operationId=$oversize.ToString('D');$completion|Add-Member oversizedEvidence ('x'*196608)
            Write-MemLabsControlDpRecord -Path (Join-Path $oversizeRoot 'dp-candidate.json') -Value @{schemaVersion=1;operationId=$oversize.ToString('D');result=$completion}
            $terminal=Save-MemLabsControlDpTerminalOutcome -ClientSid owner -OperationId $oversize -Completion $completion
            Assert-DpExperiment (-not$terminal.success -and $terminal.postconditionPassed -and $terminal.experimentId -ceq $id -and
                (Get-MemLabsControlRetainedDpOperation -ClientSid owner -OperationId $oversize).state -ceq 'Failed') 'Oversized outcomes are explicitly rejected without losing measured recovery metadata or authorizing a successor'
        }
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        function New-MemLabsControlPrivateDirectory {param([string]$Path)$null=[IO.Directory]::CreateDirectory($Path)}
        $root=Join-Path $fixture 'leased-failure';$null=[IO.Directory]::CreateDirectory($root)
        $failure=$null;try{throw 'Original synthetic allocation failure'}catch{$failure=$_}
        $probe=@{InLease=$true;Calls=0}
        $context=@{
            ExperimentId=[guid]$id;RequestId=[guid]::NewGuid();ExperimentRoot=$root;JobRoot=$root
            Stage='Allocating';Step='PressureA';PrimaryFailure=$failure;Reference=@{};ClientSid='owner'
            LastPackageWork=@{Action='ObservePackage'};LastFixtureWork=@{Action='CreateFiller'};LastLogWorks=@()
            MutationStarted=$true;PostconditionMeasured=$false;PostconditionPassed=$false
        }
        function Get-MemLabsControlDpBindings {param($Reference,$ClientSid)@{}}
        function Assert-MemLabsControlDpHostHeadroom {param($Bindings,[switch]$Cleanup)if(-not$probe.InLease){throw 'Lease was released too early.'};@{freeMemoryBytes=4GB}}
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work)
            if(-not$probe.InLease){throw 'Failure observation escaped the lease.'}
            $probe.Calls++
            if($probe.Calls -eq 2){throw 'Secondary synthetic observation failure'}
            [pscustomobject]@{observedUtc=[datetime]::UtcNow.ToString('o');artifact=@{allocatedBytes=128MB}}
        }
        $captured=Get-MemLabsControlDpFailureEvidence -Context $context
        $probe.InLease=$false
        $saved=Read-MemLabsControlPrivateJson -Path (Join-Path $root ('Evidence\'+$context.RequestId.ToString('D')+'-failure.json')) -Boundary $fixture
        Assert-DpExperiment ($captured.capturedUnderLease -and $probe.Calls -eq 2 -and $saved.probeErrors.Count -eq 1 -and
            $saved.primaryMessage -ceq 'Original synthetic allocation failure') 'Bounded failure observations and their own failures are retained before lease release without replacing the original cause'
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        function New-MemLabsControlPrivateDirectory {param([string]$Path)$null=[IO.Directory]::CreateDirectory($Path)}
        function Get-MemLabsControlPaths {param([string]$ClientSid)[pscustomobject]@{RuntimeRoot=(Join-Path $fixture 'early-preflight')}}
        $planId=[guid]::NewGuid().ToString('D')
        function Get-MemLabsControlDpReference {
            param($ClientSid,$ReferenceOperationId,$Step)
            [pscustomobject]@{Retained=@{Plan=@{PlanId=$planId;Configuration=@{vmOptions=@{domainName='dpstaging.lab'}}}}}
        }
        function Get-MemLabsControlDpBindings {param($Reference,$ClientSid)throw 'Original early binding failure before any guest write.'}
        $operation=[guid]::NewGuid()
        $result=Invoke-MemLabsControlDpExperiment -ClientSid owner -RequestId $operation -PackagePath $fixture -ReferenceOperationId ([guid]$id) -Step Prepare
        $root=Join-Path (Get-MemLabsControlPaths).RuntimeRoot ('Deployments\'+$operation.ToString('D'))
        $progress=Read-MemLabsControlPrivateJson -Path (Join-Path $root 'progress.json') -Boundary $fixture
        $failure=Read-MemLabsControlPrivateJson -Path (Join-Path $root 'dp-candidate-failure.json') -Boundary $fixture
        Assert-DpExperiment (-not$result.success -and -not$result.mutationStarted -and $progress.sourceOperationId -ceq $planId -and
            $progress.domain -ceq 'dpstaging.lab' -and -not$failure.result.mutationStarted -and
            [IO.File]::ReadAllText((Join-Path $root 'vmbuild\logs\VMBuild.control.jsonl')).Contains('Original early binding failure')) `
            'An early private-binding failure retains its proven historical redaction source and original cause before any guest mutation'
    }
    & {
        $bindingProbe=@{Reference=$null;Machines=@{};Receipts=@{};Reads=@();Mode=''}
        $creation=[guid]::NewGuid();$configurationHash='A'*64
        function Read-MemLabsControlPrivateJson {
            param($Path,$Boundary)
            if([IO.Path]::GetFileName($Path) -ceq 'host.json'){return @{repositoryRoot='C:\memlabs'}}
            $name=[IO.Path]::GetFileNameWithoutExtension($Path)
            if(-not$bindingProbe.Receipts.ContainsKey($name)){throw 'Only fixture creation receipts exist in the retained creation.'}
            $bindingProbe.Reads+=,$name
            if($bindingProbe.Mode -ceq 'missing-fixture-receipt'){throw 'The original fixture receipt is absent.'}
            $copy=@{}+$bindingProbe.Receipts[$name]
            if($bindingProbe.Mode -ceq 'fixture-receipt-guid'){$copy.VmId=[guid]::NewGuid().ToString('D')}
            if($bindingProbe.Mode -ceq 'fixture-receipt-hash'){$copy.ConfigurationHash='B'*64}
            $copy
        }
        function Get-VM {
            [CmdletBinding()]param([guid]$Id)
            $key=$Id.ToString('D')
            if(-not$bindingProbe.Machines.ContainsKey($key)){throw 'The exact privately verified VM is absent.'}
            $vm=$bindingProbe.Machines[$key]
            if($bindingProbe.Mode -ceq 'dc-guid-change' -and $vm.Name -ceq 'DP-DC1'){
                return [pscustomobject]@{Id=[guid]::NewGuid();Name=$vm.Name;State='Running'}
            }
            $vm
        }
        function Get-MemLabsControlLabInventory {
            param($RetireVmIds,$RepositoryRoot)
            if(@($RetireVmIds).Count -ne 5 -or $RepositoryRoot -cne 'C:\memlabs'){throw 'The full configured lab was not inspected.'}
            [pscustomobject]@{OldDomain='dpstaging.lab';BasePath=$fixture}
        }
        function Test-MemLabsControlPreservedLabVms {param($Baseline,$ObservedUtc)$true}
        function Get-MemLabsControlLabInventoryHash {param($Inventory)'verified-whole-graph'}
        function Get-MemLabsControlDpHostDiskBindings {
            [CmdletBinding()]param($VM,$BasePath,$Domain)
            @($bindingProbe.Reference.Proof.fixtures|Where-Object vmId -CEQ $VM.Id.ToString('D'))[0].hostDisks
        }
        foreach($mode in @('normal','dc-guid-change','dc-name-change','duplicate-proof','missing-proof',
            'fixture-receipt-guid','fixture-receipt-hash','missing-fixture-receipt')){
            $bindingProbe.Mode=$mode;$bindingProbe.Reads=@();$bindingProbe.Machines=@{};$bindingProbe.Receipts=@{}
            $verified=@();$fixtures=@()
            $definitions=@(foreach($baseName in @('DC1','PS1SITE','DPF','DPAUTO','DPG')){
                $vmId=[guid]::NewGuid();$name='DP-'+$baseName
                $bindingProbe.Machines[$vmId.ToString('D')]=[pscustomobject]@{Id=$vmId;Name=$name;State='Running'}
                $verified+=@{vmId=$vmId.ToString('D');name=$name}
                if($baseName -cin @('DPF','DPAUTO','DPG')){
                    $bindingProbe.Receipts[$name]=@{
                        SchemaVersion=1;OperationId=$creation.ToString('D');ConfigurationHash=$configurationHash
                        Name=$name;VmId=$vmId.ToString('D');Domain='dpstaging.lab';InitialTargetAbsent=$true;ApprovalMode='CreatedUnderLease'
                    }
                    $fixtures+=@{vmId=$vmId.ToString('D');name=$name;hostDisks=@(@{letter='F';sizeBytes=2GB},@{letter='G';sizeBytes=8GB})}
                }
                @{vmName=$baseName}
            })
            if($mode -ceq 'dc-name-change'){$verified[0].name='DP-FOREIGN'}
            if($mode -ceq 'duplicate-proof'){$verified[0].vmId=$verified[1].vmId}
            if($mode -ceq 'missing-proof'){$verified=@()}
            $reference=[pscustomobject]@{
                SourceId=$creation;Paths=@{RuntimeRoot=$fixture};Proof=@{vms=$verified;fixtures=$fixtures}
                Retained=@{SourceRoot=$fixture;Plan=@{
                    ConfigurationHash=$configurationHash;ObservedUtc=[datetimeoffset]::UtcNow.ToString('o')
                    Inventory=@{BasePath=$fixture;Preserve=@()};Configuration=@{vmOptions=@{prefix='DP-';domainName='dpstaging.lab'};virtualMachines=$definitions}
                }}
            }
            $bindingProbe.Reference=$reference
            if($mode -ceq 'normal'){
                $result=Get-MemLabsControlDpBindings -Reference $reference -ClientSid owner
                Assert-DpExperiment ($result.vms.Count -eq 5 -and $bindingProbe.Reads.Count -eq 3 -and
                    @($bindingProbe.Reads|Where-Object {$_ -cin @('DP-DC1','DP-PS1SITE')}).Count -eq 0) `
                    'All five protected verified GUIDs remain pinned while only the three pressure fixtures require original creation receipts'
            }
            else{
                Assert-DpExperimentThrows {Get-MemLabsControlDpBindings -Reference $reference -ClientSid owner} `
                    "$mode cannot weaken exact VM, private verification, original fixture receipt or configuration bindings"
            }
        }
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        function New-MemLabsControlPrivateDirectory {param([string]$Path)$null=[IO.Directory]::CreateDirectory($Path)}
        $inspectRoot=Join-Path $fixture 'inspect-main';$null=[IO.Directory]::CreateDirectory($inspectRoot)
        function Get-MemLabsControlPaths {param([string]$ClientSid)[pscustomobject]@{RuntimeRoot=$inspectRoot}}
        $experiment=[guid]::NewGuid();$planId=[guid]::NewGuid().ToString('D');$primary=[guid]::NewGuid().ToString('D')
        $caseIds=@{A=[guid]::NewGuid().ToString('D');B=[guid]::NewGuid().ToString('D');G=[guid]::NewGuid().ToString('D')}
        $names=@{A='DP-DPF';B='DP-DPAUTO';G='DP-DPG';Site='DP-PS1SITE'}
        $experimentRoot=Join-Path $inspectRoot ('Deployments\'+$experiment.ToString('D'))
        $null=[IO.Directory]::CreateDirectory($experimentRoot)
        $credential=Join-Path $inspectRoot 'fixture-credential.txt';[IO.File]::WriteAllText($credential,'fixture-only-not-a-real-secret')
        $manifest=@{
            experimentId=$experiment.ToString('D');domain='dpstaging.lab';netbios='DPSTAGING';prefix='DP-';siteCode='P01';inventoryHash='unchanged-graph'
            vms=@(@{name='DP-PS1SITE';vmId=$primary});fixtures=@();rootToken=$id;sourceVolume=$null
        }
        Write-MemLabsControlDpRecord -Path (Join-Path $experimentRoot 'Cleanup-existing.started.json') -Value @{operationId=$id}
        $inspectProbe=@{Mode='';Writes=0;Calls=0;CleanupHeadroom=$false}
        function Get-MemLabsControlDpReference {
            param($ClientSid,$ReferenceOperationId,$Step)
            [pscustomobject]@{Experiment=$manifest;Retained=@{PreparedRoot=$fixture;CredentialPath=$credential;Plan=@{
                PlanId=$planId;Configuration=@{vmOptions=@{domainName='dpstaging.lab'}}
            }}}
        }
        function Get-MemLabsControlDpBindings {param($Reference,$ClientSid)[pscustomobject]@{inventoryHash='unchanged-graph'}}
        function Get-MemLabsControlDpLedger {param($Context)@()}
        function Assert-MemLabsControlDpHostHeadroom {
            param($Bindings,[switch]$Cleanup)
            $inspectProbe.CleanupHeadroom=[bool]$Cleanup
            [pscustomobject]@{observedUtc=[datetime]::UtcNow.ToString('o');freeMemoryBytes=1GB}
        }
        function Get-MemLabsControlDiagnosticSecrets {param($RuntimeRoot,$JobRoot)[pscustomobject]@{HistoricalMaterialAvailable=$true;Values=@('fixture-only-not-a-real-secret')}}
        function Get-MemLabsControlDpCaseObservation {
            param($Context,$Case,[switch]$IncludeSetup)
            if(-not$IncludeSetup){throw 'Fixed inspection omitted setup observation.'}
            [pscustomobject]@{vmId=$caseIds[$Case];case=$Case;role=@{present=$true;ready=$false;missingProperty='Version';nalPath=('verified-nal-'+$Case)};guest=@{setup=@{features=@()}}}
        }
        function New-MemLabsControlDpWork {
            param($Context,$Target,$Action)
            @{Action=$Action;VmId=$(if($Target -ceq 'Site'){$primary}else{$caseIds[$Target]});VmName=$names[$Target];Case=$Target;FixtureFqdn='';FixtureVmName=''}
        }
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            $inspectProbe.Calls++
            if($Write){$inspectProbe.Writes++;throw 'Read-only inspection attempted a guest mutation.'}
            if($Work.Action -ceq 'ObserveFixturePackages'){
                return [pscustomobject]@{rows=@([pscustomobject]@{packageId='P0100003';name='fixture-only-not-a-real-secret native';sourceVersion=1;storedPkgVersion=1;installed=$true;summaryState=0;metadataSource='SqlPublicViewAndPerDpSummary';providerObjectVisible=$true;packageType=258})}
            }
            if($Work.Action -cne 'InspectSetupLogs'){throw 'Inspection attempted an unexpected guest action.'}
            [pscustomobject]@{logs=@([pscustomobject]@{path='sitecomp.log';status='Read';bytesRead=100;tailTruncated=$false;matchingLineCount=2;lines=@('fixture-only-not-a-real-secret detail','password=NEVER-RETURN')})}
        }
        $coordinator=@'
param($Mode,[switch]$AcknowledgeDestructive,$Intent,$ExpectedLoss,$RecoveryPath,$Target,$SessionId,$Operation,$Postcondition,$FailureDiagnostics)
$inspectProbe.Mode=$Mode
& $Operation
$check=@(& $Postcondition @())
if($check.Count -ne 1 -or $check[0] -isnot [bool] -or -not$check[0]){throw 'Inspection postcondition failed.'}
[pscustomobject]@{OperationId='fixture-read-only-inspection'}
'@
        [IO.File]::WriteAllText((Join-Path $inspectRoot 'Invoke-MemLabsLiveOperation.ps1'),$coordinator)
        $operation=[guid]::NewGuid()
        $result=Invoke-MemLabsControlDpExperiment -ClientSid owner -RequestId $operation -PackagePath $inspectRoot `
            -ReferenceOperationId $experiment -Step Inspect
        $text=$result|ConvertTo-Json -Depth 15
        Assert-DpExperiment ($result.success -and $result.inspectionOnly -and $inspectProbe.Mode -ceq 'Observe' -and
            $result.cases.Count -eq 3 -and $inspectProbe.Writes -eq 0 -and $inspectProbe.Calls -eq 6 -and
            $result.cases.A.nativePackages.Count -eq 1 -and
            $inspectProbe.CleanupHeadroom -and -not(Test-Path -LiteralPath (Join-Path $experimentRoot 'Prepare.completed.json'))) `
            'The shipped inspector runs after cleanup in Observe mode without guest writes, allocation headroom requirements or mutation-prerequisite completion'
        Assert-DpExperiment ($text -notmatch 'NEVER-RETURN' -and $text -notmatch 'fixture-only-not-a-real-secret' -and
            $text -match 'REDACTED' -and $text -match 'Sensitive component-log text withheld') `
            'Bounded setup inspection applies the historical-secret and sensitive-line redactor before returning any log evidence'
    }
    & {
        function Assert-MemLabsControlProtectedPath {param([string]$Path,[string]$Boundary)}
        $parentRoot=Join-Path $fixture 'owned-parent';$null=[IO.Directory]::CreateDirectory($parentRoot)
        $ancestorRoot=Join-Path $fixture 'owned-ancestor';$null=[IO.Directory]::CreateDirectory($ancestorRoot)
        $ancestorId=[guid]::NewGuid()
        $cleanupId=[guid]::NewGuid()
        Write-MemLabsControlDpRecord -Path (Join-Path $parentRoot 'Cleanup-parent.completed.json') -Value @{operationId=$cleanupId.ToString('D')}
        Write-MemLabsControlDpRecord -Path (Join-Path $ancestorRoot 'Cleanup-ancestor.completed.json') -Value @{operationId=$cleanupId.ToString('D')}
        $ownedProbe=@{Mode='';Writes=@();Ledger=@();NetworkCalls=0;DnsReconciled=$false}
        function Repair-MemLabsControlDpDns {param($Context)$ownedProbe.DnsReconciled=$true}
        $parentManifest=@{experimentId=$id;parentExperimentId=$null;domain='dpstaging.lab';configurationHash='fixture';inventoryHash='fixture';sourceOperationId=$id}
        $ancestorManifest=@{experimentId=$ancestorId.ToString('D');parentExperimentId=$null;domain='dpstaging.lab';configurationHash='fixture';inventoryHash='fixture';sourceOperationId=$id}
        $parentLedger=@([pscustomobject]@{
            intent=@{work=@{Action='InstallRole';Case='A';FixtureFqdn='DP-DPF.dpstaging.lab'}}
            result=@{value=@{submitted=$true}}
        })
        function Get-MemLabsControlRetainedDpOperation {param($ClientSid,$OperationId)[pscustomobject]@{result=@{success=$true;postconditionPassed=$true}}}
        function Get-MemLabsControlDpReference {
            param($ClientSid,$ReferenceOperationId,$Step)
            if($ReferenceOperationId -eq $ancestorId){return @{Experiment=$ancestorManifest;ExperimentRoot=$ancestorRoot}}
            if($ReferenceOperationId -eq [guid]$id){return @{Experiment=$parentManifest;ExperimentRoot=$parentRoot}}
            throw 'Unexpected setup ancestor.'
        }
        function Get-MemLabsControlDpLedger {
            param($Context)
            if($Context.ExperimentRoot -ceq $parentRoot){
                if($ownedProbe.Mode -like 'chain-*'){
                    $roles=@(foreach($case in @('B','G')){
                        [pscustomobject]@{intent=@{work=@{Action='InstallRole';Case=$case;FixtureFqdn=$(if($case -ceq 'B'){'DP-DPAUTO.dpstaging.lab'}else{'DP-DPG.dpstaging.lab'})}};result=@{value=@{submitted=$true}}}
                    })
                    if($ownedProbe.Mode -ceq 'chain-uncertain'){$roles[0].result=$null}
                    if($ownedProbe.Mode -ceq 'chain-duplicate'){$roles+=@($parentLedger)}
                    return $roles
                }
                if($ownedProbe.Mode -ceq 'prior-pressure'){
                    return @($parentLedger)+@([pscustomobject]@{intent=@{work=@{Action='CreateFiller'}};result=$null})
                }
                return $parentLedger
            }
            if($Context.ExperimentRoot -ceq $ancestorRoot){
                if($ownedProbe.Mode -ceq 'chain-pressure'){return @($parentLedger)+@([pscustomobject]@{intent=@{work=@{Action='CreateFiller'}};result=$null})}
                return $parentLedger
            }
            $ownedProbe.Ledger
        }
        function New-MemLabsControlDpWork {
            param($Context,$Target,$Action)
            $names=@{Site='DP-PS1SITE';A='DP-DPF';B='DP-DPAUTO';G='DP-DPG'}
            @{Action=$Action;Case=$Target;VmName=$names[$Target];VmId=$id;FixtureFqdn='';FixtureVmName='';MarkerLetter='';PrimarySetupIdentity=$null}
        }
        function New-OwnedCaseObservation {
            param($Case,[bool]$Ready=$false)
            $letter=if($Case -ceq 'G'){'G'}else{'F'}
            $role=[pscustomobject]@{
                present=($Case -ceq 'A' -or $Ready -or $ownedProbe.Mode -ceq 'chain-normal' -or ($ownedProbe.Mode -ceq 'foreign-role' -and $Case -ceq 'B'));ready=$Ready;nalPath=('nal-'+$Case)
                strings=@{DPDrive=$(if($Case -ceq 'B'){''}else{$letter+':'});DPShareDrive=$(if($Case -ceq 'B'){''}else{$letter+':'})}
                numbers=@{MinFreeSpace=1024;IsPullDP=0;PreStagingAllowed=0;IsPXE=0;SslState=0}
            }
            [pscustomobject]@{case=$Case;role=$role;guest=@{shares=@();markers=@(@{letter='C';present=$false},@{letter='F';present=$false},@{letter='G';present=$false})}}
        }
        function Get-MemLabsControlDpCaseObservation {param($Context,$Case)New-OwnedCaseObservation $Case}
        function Wait-MemLabsControlDpCase {param($Context,$Case,[switch]$RequireG,$Seconds)New-OwnedCaseObservation $Case $true}
        function Start-Sleep {param($Seconds)}
        function Invoke-MemLabsControlDpCall {
            param($Context,$Work,[switch]$Write)
            if($Write){
                $ownedProbe.Writes+=@{Action=$Work.Action;Case=$Work.Case}
                $value=switch($Work.Action){
                    CreateRoot {@{root=@{fileId='owned-root'}}}
                    CreateMarker {@{file=@{fileId='owned-marker'}}}
                    RemoveMarker {@{removed=$true}}
                    VerifySetupConnectivity {
                        $ownedProbe.NetworkCalls++
                        $ok=$ownedProbe.Mode -cne 'network-failure' -and -not($ownedProbe.Mode -ceq 'late-network-failure' -and $ownedProbe.NetworkCalls -gt 3)
                        @{success=$ok;dcomWmiVerified=$ok;probeErrors=@();target=$null;fixture=$Work.FixtureFqdn;tcp=@()}
                    }
                    default {@{submitted=$true}}
                }
                $ownedProbe.Ledger+=[pscustomobject]@{intent=@{work=(@{}+$Work)};result=@{value=$value}}
                return [pscustomobject]$value
            }
            switch($Work.Action){
                PreflightSite {[pscustomobject]@{moduleContractVerified=$true;sqlIdentityVerified=$true;sourceVolume=@{freeBytes=8GB}}}
                GetPrimarySetupIdentity {[pscustomobject]@{computer='DP-PS1SITE'}}
                ObserveFixturePackages {[pscustomobject]@{rows=@(@{packageId='P0100003';sourceVersion=1;installed=$true})}}
                default {throw 'Unexpected read action during owned setup.'}
            }
        }
        foreach($mode in @('normal','network-failure','late-network-failure','foreign-role','prior-pressure',
            'chain-normal','chain-cycle','chain-pressure','chain-uncertain','chain-duplicate','chain-mismatch')){
            $ownedProbe.Mode=$mode;$ownedProbe.Writes=@();$ownedProbe.Ledger=@();$ownedProbe.NetworkCalls=0;$ownedProbe.DnsReconciled=$false
            $parentManifest.parentExperimentId=$(if($mode -like 'chain-*'){$ancestorId.ToString('D')}else{$null})
            $ancestorManifest.parentExperimentId=$(if($mode -ceq 'chain-cycle'){$id}else{$null})
            $ancestorManifest.inventoryHash=$(if($mode -ceq 'chain-mismatch'){'foreign'}else{'fixture'})
            $newRoot=Join-Path $fixture ('owned-new-'+$mode);$null=[IO.Directory]::CreateDirectory($newRoot)
            $context=@{
                Step='PrepareOwned';ClientSid='owner';RequestId=[guid]::NewGuid();ExperimentRoot=$newRoot;JobRoot=$newRoot;ExperimentId=[guid]::NewGuid()
                Manifest=@{experimentId=[guid]::NewGuid().ToString('D');domain='dpstaging.lab';sourceVolume=$null;sitePreflight=$null;initialFixtures=$null}
                Reference=@{Experiment=$parentManifest;ExperimentRoot=$parentRoot;Paths=@{RuntimeRoot=$fixture};Retained=@{Plan=@{PlanId=$id}}}
                Cases=@{};SystemProbeHelperText='Approved fixture SYSTEM helper';SetupConnectivity=@{}
            }
            if($mode -in @('normal','chain-normal')){
                Invoke-MemLabsControlDpPreparation -Context $context
                $adds=@($ownedProbe.Writes|Where-Object Action -CEQ 'InstallRole')
                $expectedAdds=if($mode -ceq 'chain-normal'){0}else{2}
                Assert-DpExperiment ($adds.Count -eq $expectedAdds -and @($adds|Where-Object Case -CEQ 'A').Count -eq 0 -and
                    @($ownedProbe.Writes|Where-Object Action -CEQ 'EnsureSetupPrerequisites').Count -eq 3 -and
                    @($ownedProbe.Writes|Where-Object Action -CEQ 'VerifySetupConnectivity').Count -eq 6 -and
                    $context.SetupConnectivity.Count -eq 3 -and $context.SetupConnectivity.A.Count -eq 2 -and $ownedProbe.DnsReconciled -and
                    (Test-Path -LiteralPath (Join-Path $newRoot 'baseline-products.json'))) `
                    "$mode setup recovery uses exact accepted creation ancestry without re-adding a role or altering native products"
            }
            elseif($mode -ceq 'network-failure'){
                Assert-DpExperimentThrows {Invoke-MemLabsControlDpPreparation -Context $context} 'A failed primary SYSTEM DCOM/WMI observation stops before every role creation or refresh'
                Assert-DpExperiment (@($ownedProbe.Writes|Where-Object {$_.Action -in @('InstallRole','RefreshOwnedRole')}).Count -eq 0 -and
                    -not(Test-Path -LiteralPath (Join-Path $newRoot 'baseline-products.json'))) `
                    'Rule configuration and a failed connectivity probe cannot manufacture a prepared DP baseline'
            }
            elseif($mode -ceq 'late-network-failure'){
                Assert-DpExperimentThrows {Invoke-MemLabsControlDpPreparation -Context $context} 'Loss of connectivity after initial installation blocks the final supported refresh'
                Assert-DpExperiment (@($ownedProbe.Writes|Where-Object Action -CEQ 'RefreshOwnedRole').Count -eq 1 -and
                    $ownedProbe.NetworkCalls -eq 4 -and -not(Test-Path -LiteralPath (Join-Path $newRoot 'baseline-products.json'))) `
                    'Old successful network proofs cannot authorize the later candidate-discovery refreshes'
            }
            else{
                Assert-DpExperimentThrows {Invoke-MemLabsControlDpPreparation -Context $context} "$mode cannot adopt an unrelated role or reset a previous filler campaign"
                Assert-DpExperiment ($ownedProbe.Writes.Count -eq 0) 'Invalid owned-recovery authority is rejected before every guest mutation'
            }
        }
    }
}
finally { Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction Stop }
Write-Output "DP experiment host assertions: $script:assertions"
