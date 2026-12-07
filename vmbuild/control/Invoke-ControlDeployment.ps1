#requires -Version 7.4
[CmdletBinding()]
param(
    [string]$Domain,
    [string]$ComputerName,
    [Parameter(Mandatory)][guid]$RequestId,
    [Parameter(Mandatory)][string]$ClientSid,
    [Parameter(Mandatory)][string]$PackageHash,
    [guid]$ResumeOperationId = [guid]::Empty,
    [ValidateSet('DomainMember','PrepareLab','ReplaceLab','VerifyLab','PkiTestDomain')][string]$Mode = 'DomainMember',
    [guid[]]$RetireVmIds,
    [string]$Prefix,
    [string]$SiteCode,
    [guid]$PlanId = [guid]::Empty,
    [guid]$SourceOperationId = [guid]::Empty,
    [ValidateSet('StandalonePki2609','DpStaging2509Http')][string]$DeploymentProfile='StandalonePki2609',
    [string]$Network,
    [int]$KeyLength
)

$ErrorActionPreference = 'Stop'
$system = [Environment]::GetFolderPath('System')
$env:PATH = $system + ';' + [Environment]::GetFolderPath('Windows') + ';' +
    (Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Git\cmd')
$env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules') + ';' +
    [IO.Path]::Combine($system, 'WindowsPowerShell\v1.0\Modules') + ';' +
    [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell\Modules')
$env:MEMLABS_AUTOMATION = '1'
. (Join-Path $PSScriptRoot 'Common.Control.ps1')
Assert-MemLabsControlPackage -Path $PSScriptRoot -Hash $PackageHash
. (Join-Path $PSScriptRoot 'Common.ControlDeployment.ps1')
Import-MemLabsControlHyperV
if ($Mode -ceq 'VerifyLab') {
    Invoke-MemLabsControlLabReverification -ClientSid $ClientSid -RequestId $RequestId `
        -SourceOperationId $SourceOperationId -PackagePath $PSScriptRoot
    return
}
if ($Mode -cnotin @('DomainMember','PkiTestDomain')) {
    Invoke-MemLabsControlLabWorkflow -Mode $Mode -ClientSid $ClientSid -RequestId $RequestId -PackageHash $PackageHash `
        -PackagePath $PSScriptRoot -Domain $Domain -Prefix $Prefix -SiteCode $SiteCode -RetireVmIds $RetireVmIds -PlanId $PlanId -DeploymentProfile $DeploymentProfile
    return
}
$pkiTest=$Mode -ceq 'PkiTestDomain'
if (-not $Domain -or (-not $pkiTest -and -not $ComputerName)) { throw 'Deployment requires a domain and the fixed profile target fields.' }
$paths = Get-MemLabsControlPaths -ClientSid $ClientSid
$jobsRoot = Join-Path $paths.RuntimeRoot 'Deployments'
New-MemLabsControlPrivateDirectory -Path $jobsRoot
$jobRoot = Join-Path $jobsRoot $RequestId.ToString('D')
if (Test-Path -LiteralPath $jobRoot) {throw 'The deployment operation directory already exists; no accepted request was replayed.'}
New-MemLabsControlPrivateDirectory -Path $jobRoot
$progressPath = Join-Path $jobRoot 'progress.json'
$process = $null
$plan = $null
$startedUtc = [datetime]::UtcNow

function Write-ControlDeploymentProgress {
    param([string]$Stage, [int]$Phase = 0, [string]$VmName = '')
    Write-MemLabsControlJson -Path $progressPath -Value @{
        stage = $Stage; phase = $Phase; vmName = $VmName; domain = $Domain
        updatedUtc = [datetime]::UtcNow.ToString('o'); startedUtc = $startedUtc.ToString('o')
    }
}

try {
    Write-ControlDeploymentProgress -Stage 'Verifying protected deployment release'
    $receipt = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'package.json') -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    Assert-MemLabsControlDeploymentSource -PackagePath $PSScriptRoot -ExpectedHash $receipt.deploymentHash
    if ($pkiTest) {
        $plan=Get-MemLabsControlPkiTestDomainPlan -Domain $Domain -Prefix $Prefix -Network $Network -KeyLength $KeyLength
    }
    else {
        $plan = Get-MemLabsControlDomainMemberPlan -Domain $Domain -Name $ComputerName -ClientSid $ClientSid -ResumeOperationId $ResumeOperationId
    }
    $preservationClock = [Diagnostics.Stopwatch]::StartNew()
    if ($ResumeOperationId -eq [guid]::Empty -and (Test-Path -LiteralPath $plan.TargetPath)) { throw 'The target VM directory already exists; no files or existing VMs will be replaced.' }
    Write-ControlDeploymentProgress -Stage 'Preparing private deployment workspace' -VmName $plan.Name
    Write-ControlDeploymentProgress -Stage 'Verifying and preparing approved OS media, tools and catalogs' -VmName $plan.Name
    $workspaceArguments=@{ClientSid=$ClientSid;JobRoot=$jobRoot;PackagePath=$PSScriptRoot}
    if ($pkiTest) {$workspaceArguments.DeploymentProfile='PkiRsaTest'}
    $vmbuild = New-MemLabsControlDeploymentWorkspace @workspaceArguments
    $configuration = Join-Path $vmbuild ('config\mcp-' + $RequestId.ToString('N') + '.json')
    Write-MemLabsControlJson -Path $configuration -Value $plan.Configuration
    if ($pkiTest) {
        Write-MemLabsControlJson -Path (Join-Path $jobRoot 'pki-plan.json') -Value $plan
        Write-ControlDeploymentProgress -Stage 'Validating new PKI domain without retiring existing VMs' -VmName $plan.Name
        $validation=Invoke-MemLabsControlLabValidation -VmBuildRoot $vmbuild -ConfigurationPath $configuration -RetiringVmIds @()
        if ($validation.ProjectedAvailableMemoryGB -lt 8) {throw 'The new PKI test domain requires 8 GiB of currently deployable memory; existing VMs were not changed.'}
        Set-MemLabsControlPkiTestNetwork -Plan $plan -PackagePath $PSScriptRoot -RequestId $RequestId
    }
    $stdout = Join-Path $jobRoot 'deployment.stdout.log'
    $stderr = Join-Path $jobRoot 'deployment.stderr.log'
    $info = [Diagnostics.ProcessStartInfo]::new($paths.PowerShell)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $vmbuild
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File',
            (Join-Path $vmbuild 'tools\Invoke-MemLabsMonitoredDeployment.ps1'),
            '-Configuration', $configuration, '-Automation', '-KeepFailedVMs', '-NoSnapshot',
            '-PollSeconds', '10', '-MaxHours', '2', '-NoProgressMinutes', '30')) { $info.ArgumentList.Add($argument) }
    if ($pkiTest) {
        $ownership=Join-Path $jobRoot 'Ownership'
        New-MemLabsControlPrivateDirectory -Path $ownership
        foreach ($argument in @('-RequireNewVMs','-AutomationProfile','PkiRsaTest','-OwnershipReceiptDirectory',$ownership,
                '-McpOperationId',$RequestId.ToString('D'))) {$info.ArgumentList.Add($argument)}
    }
    elseif ($ResumeOperationId -eq [guid]::Empty) {
        foreach ($argument in @('-RequireNewVMs', '-OwnershipReceiptPath', (Join-Path $jobRoot 'ownership.json'),
                '-McpOperationId', $RequestId.ToString('D'))) { $info.ArgumentList.Add($argument) }
    }
    else {
        foreach ($argument in @('-StartPhase', '2', '-ExpectedVmId', $plan.ResumeVmId.ToString('D'))) { $info.ArgumentList.Add($argument) }
    }
    $startingStage = if ($ResumeOperationId -eq [guid]::Empty) { 'Starting full MemLabs provisioning' } else { 'Resuming retained domain member from Phase 2 without rebuilding' }
    Write-ControlDeploymentProgress -Stage $startingStage -VmName $plan.Name
    $process = [Diagnostics.Process]::Start($info)
    $outputStream = [IO.File]::Create($stdout)
    $errorStream = [IO.File]::Create($stderr)
    try {
        $copyOutput = $process.StandardOutput.BaseStream.CopyToAsync($outputStream)
        $copyError = $process.StandardError.BaseStream.CopyToAsync($errorStream)
        $domainLog = Join-Path $vmbuild "logs\VMBuild.$($plan.Domain).jsonl"
        while (-not $process.WaitForExit(1000)) {
            if (-not (Test-Path -LiteralPath $domainLog)) { continue }
            $phase = 0
            foreach ($line in Get-Content -LiteralPath $domainLog -Tail 100 -ErrorAction Stop) {
                try { $record = $line | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
                catch { continue }
                if ($record.msg -match '^Phase (?<Number>\d+) - ') { $phase = [int]$Matches.Number }
            }
            if ($phase -gt 0) { Write-ControlDeploymentProgress -Stage 'MemLabs provisioning' -Phase $phase -VmName $plan.Name }
        }
        $null = $copyOutput.GetAwaiter().GetResult()
        $null = $copyError.GetAwaiter().GetResult()
    }
    finally { $outputStream.Dispose(); $errorStream.Dispose() }
    if ($process.ExitCode -ne 0) {
        $exception = [InvalidOperationException]::new('Full MemLabs provisioning failed.')
        $exception.Data['ControlFailure'] = Get-MemLabsControlDeploymentFailure -JobRoot $jobRoot -ExitCode $process.ExitCode
        throw $exception
    }
    $pkiProof=$null
    if ($pkiTest) {
        Write-ControlDeploymentProgress -Stage 'Publishing and independently reading back real RSA templates' -Phase 11 -VmName $plan.Name
        $pkiProof=Complete-MemLabsControlPkiTestDomain -Plan $plan -VmBuildRoot $vmbuild `
            -ConfigurationPath $configuration -PackagePath $PSScriptRoot -RequestId $RequestId -ClientSid $ClientSid
    }
    else {
        $vm = @(Get-VM -ErrorAction Stop | Where-Object Name -ieq $plan.Name)
        if ($vm.Count -ne 1 -or "$($vm[0].State)" -ne 'Running') { throw 'The new VM is not uniquely Running after provisioning.' }
        if ($ResumeOperationId -ne [guid]::Empty -and $vm[0].Id -ne $plan.ResumeVmId) { throw 'The retained VM identity changed during resumption.' }
        $note = $vm[0].Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($note.domain -ine $plan.Domain -or $note.role -ne 'DomainMember' -or $note.inProgress -or $note.success -ne $true -or $note.lastPhaseComplete -lt 11) {
            throw 'MemLabs did not verify completion through Phase 11 for the new domain member.'
        }
    }
    $current = @(Get-VM -ErrorAction Stop)
    foreach ($old in $plan.PreservedVms) {
        $retained = @($current | Where-Object Id -eq $old.Id)
        if ($retained.Count -ne 1 -or $retained[0].Name -ne $old.Name -or "$($retained[0].State)" -ne $old.State -or
            ($old.State -eq 'Running' -and $retained[0].Uptime.TotalSeconds -lt
                ($old.UptimeSeconds + $preservationClock.Elapsed.TotalSeconds - 5))) {
            throw 'An existing VM identity, power state, or uptime changed during deployment; the operation is not reported as successful.'
        }
    }
    if ($pkiTest -and -not (Test-MemLabsControlPkiPreservedVms -Baseline $plan.PreservedVms -ObservedUtc $plan.ObservedUtc)) {
        throw 'Existing VM storage, attachments, checkpoints or metadata changed; PKI deployment is not reported as preserved.'
    }
    Write-ControlDeploymentProgress -Stage 'Completed and verified' -Phase 11 -VmName $plan.Name
    if ($pkiTest) {
        [pscustomobject]@{
            success=$true;operationId=$RequestId.ToString('D');domain=$plan.Domain;network=$plan.Network;keyLength=$plan.KeyLength
            completedPhase=11;existingVmsPreserved=$true;dhcpPreserved=$true;caKeyLength=$pkiProof.caKeyLength
            caThumbprint=$pkiProof.caThumbprint;templates=@($pkiProof.templates)
            vms=@($pkiProof.vms)
            certificateIssuanceVerified=$false;diagnosticsPath=$jobRoot
        }
        return
    }
    [pscustomobject]@{
        success = $true; operationId = $RequestId.ToString('D'); vmId = $vm[0].Id.ToString('D')
        name = $plan.Name; domain = $plan.Domain; role = 'DomainMember'; state = "$($vm[0].State)"
        completedPhase = 11; guestProvisioned = $true; existingVmsPreserved = $true; diagnosticsPath = $jobRoot
        resumedOperationId = $(if ($ResumeOperationId -ne [guid]::Empty) { $ResumeOperationId.ToString('D') } else { $null })
    }
}
catch {
    Write-ControlDeploymentProgress -Stage 'Failed; retained for diagnosis' -VmName $(if ($plan) { $plan.Name } else { '' })
    $failure = if ($_.Exception.Data.Contains('ControlFailure')) { $_.Exception.Data['ControlFailure'] } else {
        @{ code = 'DeploymentFailed'; message = $_.Exception.Message; conflictingProcessIds = @()
            remediation = 'Inspect the protected deployment logs. No existing VM is rebuilt automatically, and a failed new VM is retained for diagnosis.' }
    }
    [pscustomobject]@{
        success = $false; operationId = $RequestId.ToString('D'); code = $failure.code
        error = $failure.message; diagnosticsPath = $jobRoot; conflictingProcessIds = @($failure.conflictingProcessIds)
        remediation = $failure.remediation
    }
}
finally {
    if ($process) {
        if (-not $process.HasExited) { $process.WaitForExit() }
        $process.Dispose()
    }
}
