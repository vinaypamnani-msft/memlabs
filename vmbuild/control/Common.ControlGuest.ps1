function Invoke-MemLabsControlGuestScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][guid]$VmId,
        [Parameter(Mandatory)][pscredential]$Credential,
        [Parameter(Mandatory)][string]$ScriptText,
        [switch]$Verify,
        [ValidateRange(1,1200)][int]$TimeoutSeconds=120
    )

    $job=$null;$answer=$null;$failure=$null
    $cleanupErrors=[Collections.Generic.List[string]]::new()
    try {
        $job=Invoke-Command -VMId $VmId -Credential $Credential -AsJob -ErrorAction Stop `
            -ArgumentList $ScriptText,$Verify.IsPresent -ScriptBlock {
                param([string]$Text,[bool]$Verification)
                $ErrorActionPreference='Stop'
                $global:LASTEXITCODE=0
                $work=[scriptblock]::Create($Text)
                if ($Verification) {
                    $values=@(& $work 3>$null 4>$null 5>$null 6>$null)
                    if ($LASTEXITCODE -ne 0) { throw 'Native guest verification command returned a nonzero exit code.' }
                    if ($values.Count -ne 1 -or $values[0] -isnot [bool]) {
                        throw 'Guest postcondition must return exactly one Boolean.'
                    }
                    [pscustomobject]@{verified=$values[0];text='';truncated=$false}
                }
                else {
                    $buffer=[Text.StringBuilder]::new()
                    $bounds=@{Truncated=$false}
                    & $work 3>$null 4>$null 5>$null 6>$null | ForEach-Object {
                        $json=if ($null -eq $_) { 'null' }
                              elseif ($_ -is [array] -and $_.Count -eq 0) { '[]' }
                              else { ConvertTo-Json -InputObject $_ -Depth 8 -Compress -WarningAction Stop }
                        $part=$json+"`n"
                        $remaining=32768-$buffer.Length
                        if ($part.Length -gt $remaining) { $bounds.Truncated=$true }
                        if ($remaining -gt 0) { $null=$buffer.Append($part.Substring(0,[Math]::Min($remaining,$part.Length))) }
                    }
                    if ($LASTEXITCODE -ne 0) { throw 'Native guest command returned a nonzero exit code.' }
                    [pscustomobject]@{verified=$false;text=$buffer.ToString();truncated=$bounds.Truncated}
                }
            }
        if (-not (Wait-Job -Job $job -Timeout $TimeoutSeconds -ErrorAction Stop)) {
            throw "Guest command exceeded $TimeoutSeconds seconds; its remoting pipeline is being stopped. Detached guest work is not supported."
        }
        $values=@(Receive-Job -Job $job -ErrorAction Stop)
        if ($job.State -ne 'Completed' -or $values.Count -ne 1 -or $null -eq $values[0] -or
            $values[0].verified -isnot [bool] -or $values[0].text -isnot [string] -or
            $values[0].truncated -isnot [bool] -or $values[0].text.Length -gt 32768) {
            throw 'Guest execution returned an invalid completion envelope.'
        }
        $answer=$values[0]
    }
    catch {$failure=$_}
    finally {
        if ($job) {
            Remove-MemLabsControlRemoteJob -Job $job -CleanupErrors $cleanupErrors
        }
    }
    if ($failure) {
        if ($cleanupErrors.Count) {$failure.Exception.Data['GuestCleanupErrors']=@($cleanupErrors)}
        throw $failure
    }
    if ($cleanupErrors.Count) {throw ('Guest remoting cleanup failed; no success was published. '+($cleanupErrors -join '; '))}
    return $answer
}

function ConvertFrom-MemLabsControlGuestOutput {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text,[Parameter(Mandatory)][string]$Secret)

    function Protect-GuestJsonElement {
        param($Element)
        switch ($Element.ValueKind.ToString()) {
            'String' {return $Element.GetString().Replace($Secret,'[REDACTED]')}
            'Object' {
                $value=[ordered]@{}
                foreach ($property in $Element.EnumerateObject()) {
                    $key=$property.Name.Replace($Secret,'[REDACTED]')
                    if ($value.Contains($key)) {throw 'Guest output keys collide after redaction; output was withheld.'}
                    $value[$key]=Protect-GuestJsonElement $property.Value
                }
                return $value
            }
            'Array' {
                $items=[Collections.Generic.List[object]]::new()
                foreach ($item in $Element.EnumerateArray()) {$items.Add((Protect-GuestJsonElement $item))}
                return ,$items.ToArray()
            }
            'True' {return $true}
            'False' {return $false}
            'Null' {return $null}
            'Number' {
                $raw=$Element.GetRawText()
                if ($raw.Contains($Secret)) {return '[REDACTED]'}
                return (ConvertFrom-Json -InputObject $raw -ErrorAction Stop)
            }
            default {throw 'Guest output has an unsupported JSON value; output was withheld.'}
        }
    }
    $rendered=[Collections.Generic.List[string]]::new()
    foreach ($line in $Text.Split("`n",[StringSplitOptions]::RemoveEmptyEntries)) {
        $document=[Text.Json.JsonDocument]::Parse($line)
        try {
            $safe=Protect-GuestJsonElement $document.RootElement
            if ($document.RootElement.ValueKind.ToString() -eq 'String') {$rendered.Add([string]$safe)}
            else {$rendered.Add((ConvertTo-Json -InputObject $safe -Depth 12 -Compress -WarningAction Stop))}
        }
        finally {$document.Dispose()}
    }
    return ($rendered -join [Environment]::NewLine)
}

function Invoke-MemLabsControlGuestOperation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][guid]$VmId,
        [Parameter(Mandatory)][Collections.IDictionary]$GuestRequest,
        [Parameter(Mandatory)][string]$ClientSid,
        [Parameter(Mandatory)][guid]$RequestId,
        [Parameter(Mandatory)][string]$PackagePath
    )

    Assert-MemLabsControlArguments -Method run_vm_command -Arguments $GuestRequest
    if ($VmId -ne [guid]$GuestRequest.vmId) { throw 'Guest request and execution VM identities differ.' }
    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $context=@{Secret=$null;Credential=$null;GuestResult=$null;Name='';Postcondition=$false;Failure=$null}
    $guestCall=${function:Invoke-MemLabsControlGuestScript}
    $readPrivate=${function:Read-MemLabsControlPrivateText}
    $operation={
        try {
        $vm=Get-VM -Id $VmId -ErrorAction Stop
        if ("$($vm.State)" -ne 'Running') { throw 'The exact VM is no longer Running.' }
        $context.Name=$vm.Name
        $context.Secret=(& $readPrivate `
            -Path (Join-Path $paths.RuntimeRoot 'Secrets\vmbuildadmin.txt') -Boundary $paths.RuntimeRoot -MaximumBytes 4096).Trim()
        if ([string]::IsNullOrWhiteSpace($context.Secret)) { throw 'Approved guest credentials are unavailable; update controller inputs explicitly.' }
        $user='vmbuildadmin'
        if (-not [string]::IsNullOrWhiteSpace($vm.Notes)) {
            try { $note=$vm.Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
            catch { throw 'VM notes are not valid MemLabs JSON; guest credential identity cannot be resolved.' }
            if ($note -isnot [Collections.IDictionary]) { throw 'VM notes do not contain a MemLabs object.' }
            if ($note.Contains('domain') -and $note.domain -and $note.domain -ine 'WORKGROUP') {
                if ($note.domain -isnot [string] -or $note.domain -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,251}[A-Za-z0-9]$') {
                    throw 'VM domain metadata is invalid.'
                }
                $user='vmbuildadmin@'+$note.domain
            }
        }
        $secure=[Security.SecureString]::new()
        foreach ($character in $context.Secret.ToCharArray()) {$secure.AppendChar($character)}
        $secure.MakeReadOnly()
        $context.Credential=[pscredential]::new($user,$secure)
        $timeout=if ($GuestRequest.Contains('timeoutSeconds')) { [int]$GuestRequest.timeoutSeconds } else { 120 }
        $context.GuestResult=& $guestCall -VmId $VmId -Credential $context.Credential `
            -ScriptText $GuestRequest.script -TimeoutSeconds $timeout
        }
        catch {$context.Failure=$_.Exception.Message;throw}
    }.GetNewClosure()
    $postcondition={
        try {
        $vm=Get-VM -Id $VmId -ErrorAction Stop
        if ("$($vm.State)" -ne 'Running') { throw 'Guest postcondition cannot run: VM is not Running.' }
        $timeout=if ($GuestRequest.Contains('timeoutSeconds')) { [int]$GuestRequest.timeoutSeconds } else { 120 }
        $check=& $guestCall -VmId $VmId -Credential $context.Credential `
            -ScriptText $GuestRequest.postcondition -Verify -TimeoutSeconds $timeout
        $context.Postcondition=$check.verified
        return [bool]$context.Postcondition
        }
        catch {$context.Failure=$_.Exception.Message;throw}
    }.GetNewClosure()
    $diagnostics={
        $vm=Get-VM -Id $VmId -ErrorAction Stop
        [pscustomobject]@{vmId=$VmId.ToString('D');state="$($vm.State)";guestPostconditionPassed=$context.Postcondition}
    }.GetNewClosure()
    $result=$null
    try {
        $arguments=@{
            Mode=$GuestRequest.mode;Intent=$GuestRequest.intent;TargetType='HostResource';Target=@("VM:$($VmId.ToString('D'))")
            SessionId=('mcp-'+$RequestId.ToString('D'));Operation=$operation;Postcondition=$postcondition;FailureDiagnostics=$diagnostics
        }
        if ($GuestRequest.mode -ceq 'Destructive') {
            $arguments.AcknowledgeDestructive=$true
            $arguments.ExpectedLoss=$GuestRequest.expectedLoss
            $arguments.RecoveryPath=$GuestRequest.recoveryPath
        }
        $result=& (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') @arguments
        $text=if ($context.GuestResult.truncated) { '' } else {
            ConvertFrom-MemLabsControlGuestOutput -Text $context.GuestResult.text -Secret $context.Secret
        }
        $truncated=$context.GuestResult.truncated -or $text.Length -gt 32768
        if ($truncated) { $text='' }
        $withheld=$text.Contains($context.Secret)
        if ($withheld) { $text='' }
        [pscustomobject]@{
            success=$true;operationId=$RequestId.ToString('D');vmId=$VmId.ToString('D');name=$context.Name
            journalOperationId=$result.OperationId;journalPath=$result.JournalPath
            postconditionPassed=$result.PostconditionPassed;output=$text;outputTruncated=$truncated;outputWithheldForRedaction=$withheld
        }
    }
    catch {
        $safeFailure=Get-MemLabsControlFailure -Exception $_.Exception -Phase Request
        $message=if ($context.Failure) {$context.Failure} else {$safeFailure.message}
        if ($context.Secret) { $message=$message.Replace($context.Secret,'[REDACTED]') }
        if ($message.Length -gt 4000) { $message=$message.Substring(0,4000)+' [TRUNCATED]' }
        $errorWithheld=$false
        if ($context.Secret -and $message.Contains($context.Secret)) { $message='';$errorWithheld=$true }
        $journalId=$_.Exception.Data['OperationId']
        $journalPath=$_.Exception.Data['JournalPath']
        if ($result) {
            if (-not $journalId) { $journalId=$result.OperationId }
            if (-not $journalPath) { $journalPath=$result.JournalPath }
        }
        [pscustomobject]@{
            success=$false;operationId=$RequestId.ToString('D');vmId=$VmId.ToString('D');error=$message
            journalOperationId=$journalId;journalPath=$journalPath;executionSucceeded=($null -ne $result)
            postconditionPassed=$context.Postcondition;code=$safeFailure.code;errorWithheldForRedaction=$errorWithheld
            remediation=$safeFailure.remediation
        }
    }
    finally {
        if ($context.Credential) { $context.Credential.Password.Dispose() }
        $context.Secret=$null
    }
}
