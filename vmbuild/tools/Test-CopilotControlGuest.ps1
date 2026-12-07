#requires -Version 5.1
[CmdletBinding()]
param([string]$RootPath, [switch]$GuestOnly)

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if (-not $RootPath) { $RootPath=Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path) }
$control=Join-Path $RootPath 'control'
$script:assertions=0
function Assert-Guest {
    param([bool]$Condition,[string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:assertions++
    Write-Output "PASS: $Message"
}
function Assert-GuestThrows {
    param([scriptblock]$Action,[string]$Pattern,[string]$Message)
    $failure=$null
    try { & $Action | Out-Null } catch { $failure=$_ }
    Assert-Guest ($null -ne $failure -and $failure.Exception.Message -match $Pattern) $Message
}
if ($GuestOnly) {
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $control 'Common.ControlGuest.ps1'),[ref]$tokens,[ref]$errors)
    if ($errors.Count) {throw 'The shipped guest command source did not parse.'}
    $command=$ast.Find({param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-Command'
    },$true)
    $blocks=@($command.CommandElements | Where-Object {$_ -is [Management.Automation.Language.ScriptBlockExpressionAst]})
    if ($blocks.Count -ne 1) {throw 'Expected one shipped PowerShell Direct guest script block.'}
    $guest=$blocks[0].ScriptBlock.GetScriptBlock()
    foreach ($case in @(
        @{Code="'value'";Json='"value"'},
        @{Code='$null';Json='null'},
        @{Code=',@()';Json='[]'},
        @{Code='$null | Out-Null';Json=''}
    )) {
        $result=@(& $guest $case.Code $false)
        Assert-Guest ($result.Count -eq 1 -and $result[0].text.Trim() -eq $case.Json -and
            -not $result[0].truncated) 'Actual guest-engine output retains its fixed JSON envelope and empty-value distinctions'
    }
    foreach ($value in @('$true','$false')) {
        $result=@(& $guest $value $true)
        Assert-Guest ($result.Count -eq 1 -and $result[0].verified -is [bool] -and
            $result[0].verified -eq ($value -eq '$true')) 'The actual guest engine preserves one Boolean postcondition'
    }
    foreach ($code in @('',"'true'",'$true; $true','Write-Error "fixture failure"','throw "fixture failure"','& $env:ComSpec /c exit 7')) {
        Assert-GuestThrows {& $guest $code $true} '.' 'Actual guest-engine failed or wrong-shaped verification is rejected'
    }
    Assert-GuestThrows {& $guest 'Write-Error "fixture failure"' $false} 'fixture failure' 'Actual guest-engine nonterminating errors cannot look successful'
    Assert-GuestThrows {& $guest '& $env:ComSpec /c exit 7' $false} 'nonzero' 'Actual guest-engine nonzero native exits cannot look successful'
    $result=@(& $guest "'x'*40000" $false)
    Assert-Guest ($result.Count -eq 1 -and $result[0].truncated -and $result[0].text.Length -eq 32768) 'Actual guest-engine overflow is explicitly bounded'
    Write-Output "PASS: $script:assertions guest-only assertions on PowerShell $($PSVersionTable.PSVersion); no host controller or VM was used."
    return
}
if ($PSVersionTable.PSVersion -lt [version]'7.4') {throw 'Host controller tests require PowerShell 7.4+; use GuestOnly for Windows PowerShell guest contracts.'}
. (Join-Path $control 'Common.Control.ps1')
. (Join-Path $control 'Common.ControlGuest.ps1')
$id=[guid]::NewGuid().ToString('D')
$request=@{vmId=$id;script="'guest value'";postcondition='$true';intent='Fixture guest work';mode='Mutate';confirm=$true}
Assert-MemLabsControlArguments -Method run_vm_command -Arguments $request
Assert-Guest $true 'An exact VM and explicit guest/postcondition request is accepted'
$destructive=$request.Clone()
$destructive.mode='Destructive';$destructive.expectedLoss='Fixture only';$destructive.recoveryPath='Recreate fixture';$destructive.timeoutSeconds=1200
Assert-MemLabsControlArguments -Method run_vm_command -Arguments $destructive
Assert-Guest $true 'Destructive work has explicit loss/recovery and bounded timeout'
foreach ($change in @(
    @{vmId='*'},@{vmId=[guid]::Empty.ToString('D')},@{mode='Observe'},@{mode='mutate'},
    @{confirm=$false},@{confirm='true'},@{script=''},@{postcondition=' '},@{intent=''},
    @{script=('x'*32769)},@{postcondition=('x'*8193)},@{intent=('x'*513)},
    @{timeoutSeconds=0},@{timeoutSeconds=1201},@{timeoutSeconds='10'},
    @{path='C:\host.ps1'},@{credential='not accepted'},@{mode='Destructive'},
    @{expectedLoss=$null},@{recoveryPath=('x'*2049)}
)) {
    $bad=$request.Clone()
    foreach ($key in $change.Keys) { $bad[$key]=$change[$key] }
    Assert-GuestThrows {Assert-MemLabsControlArguments -Method run_vm_command -Arguments $bad} '.' 'Invalid, unconfirmed, unbounded and host-oriented request fields are rejected'
}

$global:GuestProbe=@{Lease=$false;Calls=0;Stops=0;Removes=0;Wait=$true;State='Completed';ReceiveFailure=$false;PostconditionCalls=0;StopFailure=$false;RemoveFailure=$false;CleanupWaits=0;Secret='fixture-secret'}
function global:Invoke-Command {
    [CmdletBinding()]
    param($VMId,[pscredential]$Credential,[switch]$AsJob,$ArgumentList,$ScriptBlock)
    if (-not $GuestProbe.Lease -or "$VMId" -ne $GuestProbe.Id -or -not $AsJob) { throw 'Wrong VM or missing coordination.' }
    $GuestProbe.Calls++
    $GuestProbe.RemoteScript=$ScriptBlock
    $GuestProbe.RemoteArguments=$ArgumentList
    [pscustomobject]@{State=$GuestProbe.State;StopAttempted=$false}
}
function global:Wait-Job {
    [CmdletBinding()]param($Job,$Timeout)
    if (-not $GuestProbe.Lease) { throw 'Lease ended before wait.' }
    if ($GuestProbe.StopFailure -and $GuestProbe.RemoveFailure -and $Job.StopAttempted -and $Job.State -notin @('Completed','Failed','Stopped')) {
        $GuestProbe.CleanupWaits++
        $Job.State='Stopped'
        return $Job
    }
    if ($GuestProbe.Wait) { $Job }
}
function global:Receive-Job {
    [CmdletBinding()]param($Job)
    if ($GuestProbe.ReceiveFailure) { throw 'Synthetic remoting failure' }
    if ($GuestProbe.RemoteArguments[1]) { $GuestProbe.PostconditionCalls++ }
    $remoteArguments=@($GuestProbe.RemoteArguments)
    & $GuestProbe.RemoteScript @remoteArguments
}
function global:Stop-Job {
    [CmdletBinding()]param($Job)
    $GuestProbe.Stops++
    $Job.StopAttempted=$true
    if (-not $GuestProbe.Lease) {throw 'Stop outside lease.'}
    if ($GuestProbe.StopFailure) {throw 'Synthetic stop failure'}
    $Job.State='Stopped'
}
function global:Remove-Job {
    [CmdletBinding()]param($Job,[switch]$Force)
    $GuestProbe.Removes++
    if (-not $GuestProbe.Lease -or -not $Force) {throw 'Removal must be forced and coordinated.'}
    if ($GuestProbe.RemoveFailure) {throw 'Synthetic removal failure'}
    $Job.State='Stopped'
}
function global:Get-VM {
    [CmdletBinding()]param($Id)
    if ("$Id" -ne $GuestProbe.Id) { throw 'Wrong exact VM identity' }
    [pscustomobject]@{Id=$Id;Name='FIXTURE1';State='Running';Notes='{"domain":"fixture.lab"}'}
}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('memlabs-guest-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixture)
try {
    $global:GuestProbe.Id=$id
    $global:GuestProbe.Lease=$true
    $secure=[Security.SecureString]::new()
    foreach ($character in 'fixture-secret'.ToCharArray()) {$secure.AppendChar($character)}
    $secure.MakeReadOnly()
    $credential=[pscredential]::new('fixture',$secure)
    try {
        $result=Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText "'value'"
        Assert-Guest ((ConvertFrom-Json -InputObject $result.text) -eq 'value' -and -not $result.truncated) 'Actual guest wrapper executes the supplied text only at the remote boundary'
        foreach ($case in @(@{Code='$null';Json='null'},@{Code=',@()';Json='[]'},@{Code='$null | Out-Null';Json=''})) {
            $empty=Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText $case.Code
            Assert-Guest ($empty.text.Trim() -eq $case.Json -and -not $empty.truncated) 'Null, explicit empty-array and zero-record output are represented without formatter-dependent behavior'
        }
        $check=Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText '$true' -Verify
        Assert-Guest $check.verified 'One Boolean true is accepted from a separately executed guest check'
        foreach ($code in @('',"'true'",'$true; $true','Write-Error "failure"','throw "failure"')) {
            Assert-GuestThrows {Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText $code -Verify} '.' 'Empty, wrong-shaped and failed postconditions are explicit failures'
        }
        $check=Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText '$false' -Verify
        Assert-Guest (-not $check.verified) 'Boolean false remains false rather than becoming success'
        $long=Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText "'x'*40000"
        Assert-Guest ($long.truncated -and $long.text.Length -eq 32768) 'Output overflow is measured at the guest boundary'
        Assert-GuestThrows {Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText 'Write-Error "failure"'} 'failure' 'Nonterminating guest errors are promoted to failure'
        Assert-GuestThrows {Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText '& $env:ComSpec /c exit 7'} 'nonzero' 'A final nonzero native exit cannot appear successful'
        $GuestProbe.Wait=$false;$GuestProbe.State='Running'
        Assert-GuestThrows {Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText "'unused'" -TimeoutSeconds 1} 'exceeded' 'Timeout fails rather than returning success-shaped output'
        Assert-Guest ($GuestProbe.Stops -eq 1) 'Timeout stops its remoting job while coordination is still active'
        foreach ($fault in @('Stop','Remove','Both')) {
            $GuestProbe.StopFailure=$fault -in @('Stop','Both')
            $GuestProbe.RemoveFailure=$fault -in @('Remove','Both')
            $beforeStops=$GuestProbe.Stops;$beforeRemoves=$GuestProbe.Removes
            Assert-GuestThrows {Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText "'unused'" -TimeoutSeconds 1} 'exceeded' 'Cleanup faults preserve the original timeout failure'
            Assert-Guest ($GuestProbe.Stops -eq $beforeStops+1 -and $GuestProbe.Removes -eq $beforeRemoves+1) 'Both cleanup actions are attempted even when either throws'
        }
        Assert-Guest ($GuestProbe.CleanupWaits -eq 1 -and $GuestProbe.Lease) 'Unconfirmed cancellation waits for terminal state without releasing coordination'
        foreach ($pendingState in @('NotStarted','Blocked','Disconnected','Suspended','Stopping')) {
            $GuestProbe.State=$pendingState;$GuestProbe.StopFailure=$true;$GuestProbe.RemoveFailure=$true
            $beforeWaits=$GuestProbe.CleanupWaits
            Assert-GuestThrows {Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText "'unused'" -TimeoutSeconds 1} 'exceeded' 'Every pending job state retains the original cancellation failure'
            Assert-Guest ($GuestProbe.CleanupWaits -eq $beforeWaits+1 -and $GuestProbe.Lease) 'Every unsettled job state is confirmed terminal while coordination remains owned'
        }
        $GuestProbe.StopFailure=$false;$GuestProbe.RemoveFailure=$false
        $GuestProbe.Wait=$true;$GuestProbe.State='Completed'
        $GuestProbe.ReceiveFailure=$true
        Assert-GuestThrows {Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText "'unused'"} 'Synthetic remoting' 'Transport failure is not hidden'
        $GuestProbe.ReceiveFailure=$false
        $recovered=Invoke-MemLabsControlGuestScript -VmId $id -Credential $credential -ScriptText "'recovered'"
        Assert-Guest ((ConvertFrom-Json -InputObject $recovered.text) -eq 'recovered' -and $GuestProbe.Removes -eq $GuestProbe.Calls) 'Recovery works and cleanup was attempted for every completed/failed job'
    }
    finally {$secure.Dispose();$GuestProbe.Lease=$false}

    function Get-MemLabsControlPaths {param($ClientSid) [pscustomobject]@{RuntimeRoot=$fixture}}
    function Read-MemLabsControlPrivateText {param($Path,$Boundary,$MaximumBytes) $global:GuestProbe.Secret}
    [IO.File]::WriteAllText((Join-Path $fixture 'Invoke-MemLabsLiveOperation.ps1'), @'
param($Mode,$Intent,$TargetType,$Target,$SessionId,$Operation,$Postcondition,$FailureDiagnostics,
      [switch]$AcknowledgeDestructive,$ExpectedLoss,$RecoveryPath)
$ErrorActionPreference='Stop'
$global:GuestProbe.Lease=$true
try {
    if ($Mode -eq 'Destructive' -and (-not $AcknowledgeDestructive -or -not $ExpectedLoss -or -not $RecoveryPath)) {throw 'Destructive contract lost.'}
    & $Operation | Out-Null
    $result=@(& $Postcondition)
    if ($result.Count -ne 1 -or $result[0] -isnot [bool] -or -not $result[0]) {throw 'Postcondition failed.'}
    [pscustomobject]@{OperationId='fixture-journal';JournalPath='fixture.jsonl';PostconditionPassed=$true}
}
catch {
    $null=& $FailureDiagnostics
    $_.Exception.Data['OperationId']='fixture-journal'
    throw
}
finally {$global:GuestProbe.Lease=$false}
'@)
    $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $request -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Guest ($answer.success -and $answer.postconditionPassed -and $answer.output.Trim() -eq 'guest value') 'Production orchestration executes work and independent postcondition inside coordination'
    Assert-Guest (-not $GuestProbe.Lease) 'Coordination is released only after the operation is verified'
    $secretRequest=$request.Clone();$secretRequest.script="'fixture-secret'"
    $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Guest ($answer.success -and $answer.output -notlike '*fixture-secret*' -and $answer.output -like '*REDACTED*') 'Known sealed credentials are redacted before publication'
    foreach ($code in @(
        '[pscustomobject]@{Password="fixture-secret"}',
        '[pscustomobject]@{A=1;B=2;C=3;D=4;Password="fixture-secret"}',
        '[pscustomobject]@{Nested=@(@{Password="fixture-secret";Message="start fixture-secret end"})}',
        '[pscustomobject]@{"fixture-secret"="fixture-secret"}'
    )) {
        $secretRequest.script=$code
        $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
        Assert-Guest ($answer.success -and $answer.output -notlike '*fixture-secret*' -and $answer.output -like '*REDACTED*' -and -not $answer.outputTruncated) 'Structured output is redacted without formatting abbreviation or line wrapping'
    }
    foreach ($secret in @('fixture-SECRET-tail','q"u\o''t&e',("line`nnext"),'2026-12-03T17:00:00Z')) {
        $json=ConvertTo-Json -InputObject ([ordered]@{Password=$secret;Values=@($secret)}) -Compress
        $rendered=ConvertFrom-MemLabsControlGuestOutput -Text $json -Secret $secret
        $decoded=ConvertFrom-Json -InputObject $rendered -AsHashtable
        Assert-Guest ($decoded.Password -eq '[REDACTED]' -and $decoded.Values[0] -eq '[REDACTED]') 'Escaped, multiline and ISO-like credentials remain strings until structural redaction'
    }
    foreach ($code in @('throw "SQLERR-987 fixture-secret permission denied"','Write-Error "SQLERR-987 fixture-secret permission denied"','throw (("x"*3990)+" fixture-secret SQLERR-987 "+("y"*5000))')) {
        $secretRequest.script=$code
        $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
        Assert-Guest (-not $answer.success -and $answer.error -notlike '*fixture-secret*' -and $answer.error.Length -le 4012) 'Guest failures survive coordinator wrapping and are redacted before bounding'
        if ($code -notlike '*3990*') {Assert-Guest ($answer.error -like '*SQLERR-987*') 'The original guest SQL failure cause is retained'}
    }
    $secretRequest.script="'x'*40000"
    $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Guest ($answer.success -and $answer.outputTruncated -and $answer.output -eq '') 'Overflow output is explicitly withheld rather than leaking a partial credential'
    foreach ($repeat in @(100,3000)) {
        $secretRequest.script="'fixture-secret' * $repeat"
        $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
        Assert-Guest ($answer.success -and $answer.output.Length -le 32768 -and $answer.output -notlike '*fixture-secret*') 'The final rendered/redacted output respects its bound'
    }
    try {
        foreach ($length in @(1,4,8,9,10,16,40)) {
            $secret='s'*$length;$GuestProbe.Secret=$secret
            $repeat=[int][Math]::Floor(32000/$length)
            foreach ($kind in @('String','Object','Array','Key')) {
                $secretRequest.script=switch ($kind) {
                    'String' { "'$secret' * $repeat" }
                    'Object' { "[pscustomobject]@{Value=('$secret' * $repeat)}" }
                    'Array' { ",@(('$secret' * $repeat))" }
                    'Key' { "`$key='$secret' * $repeat;[ordered]@{`$key='value'}" }
                }
                $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
                $over=$repeat*10 -gt 32768
                Assert-Guest ($answer.success -and $answer.output.Length -le 32768 -and $answer.outputTruncated -eq $over -and
                    (-not $over -or $answer.output -eq '')) 'Every string/object/array/key expansion class respects the final publication bound'
            }
        }
        $GuestProbe.Secret='LabP@ss9'
        foreach ($tail in @(8,9)) {
            $secretRequest.script="'LabP@ss9' * 3276 + ('x' * $tail)"
            $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
            Assert-Guest ($answer.success -and $answer.outputTruncated -eq ($tail -eq 9) -and
                $answer.output.Length -eq $(if ($tail -eq 8) {32768} else {0})) 'Exact 32768 publication succeeds and 32769 is explicitly withheld'
        }
    }
    finally {$GuestProbe.Secret='fixture-secret'}
    try {
        foreach ($case in @(
            @{Secret="left`r`nright";Code="'left';'right'"},
            @{Secret='\n';Code='"line`nnext"'},
            @{Secret='":';Code='[pscustomobject]@{A=1}'},
            @{Secret='true';Code='$true'},
            @{Secret='null';Code='$null'},
            @{Secret='[REDACTED]';Code="'[REDACTED]'"},
            @{Secret='REDACTED';Code="'REDACTED'"},
            @{Secret='[TRUNCATED]';Code="'[TRUNCATED]'"}
        )) {
            $GuestProbe.Secret=$case.Secret;$secretRequest.script=$case.Code
            $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
            Assert-Guest ($answer.success -and -not $answer.output.Contains($case.Secret)) 'Final rendering/joining/tokens and overlapping redaction markers cannot republish the credential'
            $secretRequest.script="throw '"+$case.Secret.Replace("'","''")+"'"
            $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
            Assert-Guest (-not $answer.success -and -not $answer.error.Contains($case.Secret)) 'Final error text cannot republish overlapping replacement markers'
        }
        $GuestProbe.Secret='[TRUNCATED]';$secretRequest.script='throw ("x"*5000)'
        $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
        Assert-Guest (-not $answer.success -and $answer.errorWithheldForRedaction -and $answer.error -eq '') 'An error-bounding suffix cannot assemble the credential after sanitization'
        $GuestProbe.Secret='fixture-secret'
        $secretRequest.script='[ordered]@{"fixture-secret"=1;"[REDACTED]"=2}'
        $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $secretRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
        Assert-Guest (-not $answer.success -and $answer.executionSucceeded -and $answer.postconditionPassed -and
            $answer.journalOperationId -eq 'fixture-journal' -and $answer.journalPath -eq 'fixture.jsonl') 'A post-execution publication failure retains verified execution and journal correlation'
    }
    finally {$GuestProbe.Secret='fixture-secret'}
    $falseRequest=$request.Clone();$falseRequest.postcondition='$false'
    $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $falseRequest -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Guest (-not $answer.success -and -not $answer.postconditionPassed -and $answer.journalOperationId -eq 'fixture-journal') 'Failed independent checks retain failure/journal identity'
    $answer=Invoke-MemLabsControlGuestOperation -VmId $id -GuestRequest $destructive -ClientSid 'fixture' -RequestId ([guid]::NewGuid()) -PackagePath $fixture
    Assert-Guest $answer.success 'Destructive execution preserves acknowledgement, loss and recovery at the coordinator boundary'

    $state=[pscustomobject]@{Active=$null;Runtime=@{guestCommandsSupported=$false};ClientSid='fixture';PackagePath=$fixture}
    Assert-GuestThrows {Invoke-MemLabsControlDispatch -State $state -Method run_vm_command -Arguments $request} 'upgrade' 'An old worker fails explicitly instead of elevating or restarting'
    $state.Active=[pscustomobject]@{Id='busy'}
    Assert-GuestThrows {Invoke-MemLabsControlDispatch -State $state -Method run_vm_command -Arguments $request} 'busy' 'A busy worker cannot queue a second guest mutation'
    & {
        function Get-MemLabsControlRuntime { @{guestCommandsSupported=$false} }
        function Initialize-MemLabsControlTransport { throw 'Transport must not start for an unsupported operation.' }
        function Start-Process { throw 'No client elevation or process fallback is allowed.' }
        Assert-GuestThrows {Invoke-MemLabsControlRequest -Method run_vm_command -Arguments $request} 'upgrade' `
            'The ordinary client rejects an old worker before transport, startup or UAC fallback'
    }
    Write-Output "PASS: $script:assertions guest broker assertions; no Hyper-V, UAC, actual guest or privileged worker was used."
}
finally {
    foreach ($name in @('Invoke-Command','Wait-Job','Receive-Job','Stop-Job','Remove-Job','Get-VM')) { Remove-Item -LiteralPath ('Function:\global:'+$name) -ErrorAction Stop }
    Remove-Variable GuestProbe -Scope Global
    [IO.Directory]::Delete($fixture,$true)
}
