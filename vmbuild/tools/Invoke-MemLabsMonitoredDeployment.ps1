<#
.SYNOPSIS
    Runs New-Lab under the Live Ops lease with semantic progress monitoring.

.DESCRIPTION
    New-Lab runs in a child process assigned to a Windows kill-on-close Job
    Object. The monitor polls the structured domain log and resets its clock
    only for a new phase, DSC status, completion, validation result, or error.
#>
#requires -Version 7.4
[CmdletBinding()]
param (
    [string] $Configuration,
    [int] $StartPhase = 0,
    [int[]] $Phase,
    [ValidateRange(2, 11)]
    [int] $StopPhase = 0,
    [ValidateRange(1, 1440)]
    [int] $NoProgressMinutes = 45,
    [ValidateRange(10, 3600)]
    [int] $PollSeconds = 60,
    [ValidateRange(1, 168)]
    [int] $MaxHours = 12,
    [ValidateRange(1, 11)]
    [int] $ExpectedCompletedPhase = 11,
    [switch] $KeepFailedVMs,
    [switch] $NoSnapshot,
    [switch] $Restore,
    [switch] $Automation,
    [ValidateSet('DomainMember', 'StandalonePki2609', 'DpStaging2509Http', 'PkiRsaTest')][string] $AutomationProfile = 'DomainMember',
    [switch] $RequireNewVMs,
    [guid] $ExpectedVmId = [guid]::Empty,
    [string] $OwnershipReceiptPath = '',
    [string] $OwnershipReceiptDirectory = '',
    [guid] $McpOperationId = [guid]::Empty
)

$ErrorActionPreference = 'Stop'

if (-not ('MemLabsNativeJob' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class MemLabsNativeJob {
    [StructLayout(LayoutKind.Sequential)]
    private struct BasicLimitInformation {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimitInformation {
        public BasicLimitInformation BasicLimitInformation;
        public IoCounters IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimitInformation info, uint length);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);

    public static IntPtr CreateKillOnClose() {
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        ExtendedLimitInformation info = new ExtendedLimitInformation();
        info.BasicLimitInformation.LimitFlags = 0x00002000;
        if (!SetInformationJobObject(job, 9, ref info, (uint)Marshal.SizeOf(info))) {
            int error = Marshal.GetLastWin32Error();
            CloseHandle(job);
            throw new Win32Exception(error);
        }
        return job;
    }
    public static void Assign(IntPtr job, IntPtr process) {
        if (!AssignProcessToJobObject(job, process)) throw new Win32Exception(Marshal.GetLastWin32Error());
    }
}
'@
}

function Get-MemLabsDeploymentProgressRecords {
    param (
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][datetime] $SinceUtc
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }

    $records = [Collections.Generic.List[object]]::new()
    foreach ($line in Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue) {
        try { $record = $line | ConvertFrom-Json -ErrorAction Stop }
        catch { continue }
        try {
            if ($record.t -is [datetime]) { $time = ([datetime]$record.t).ToUniversalTime() }
            else { $time = [datetimeoffset]::Parse([string]$record.t).UtcDateTime }
        }
        catch { continue }
        if ($time -lt $SinceUtc.ToUniversalTime()) { continue }

        $message = [string]$record.msg
        $signature = $null
        if ($message -match '^### START DEPLOYMENT') { $signature = 'deployment-start' }
        elseif ($message -match '^Phase (?<Phase>\d+) - ') { $signature = "phase-start|$($Matches.Phase)" }
        elseif ($message -match '^\[Phase (?<Phase>\d+)\] Jobs completed;') { $signature = "phase-complete|$($Matches.Phase)|$message" }
        elseif ($message -match '^\[Phase (?<Phase>\d+)\]: (?<VM>[^:]+): DSC: Current Status for [^:]+: (?<Status>.+)$') {
            $signature = "dsc-status|$($Matches.Phase)|$($Matches.VM)|$($Matches.Status.Trim())"
        }
        elseif ($message -match 'Functional validation (?:PASSED|FAILED)') { $signature = "validation|$message" }
        elseif ($message -match '^### SCRIPT FINISHED') { $signature = 'deployment-finished' }
        elseif ($message -match 'JOBFAILURE:| Exception:|^ERROR:') { $signature = "terminal|$message" }
        if (-not $signature) { continue }

        $records.Add([pscustomobject]@{ TimeUtc = $time; Signature = $signature; Message = $message })
    }
    return @($records)
}

function Assert-MemLabsNewDeploymentTargets {
    param([Parameter(Mandatory)][string[]]$Names, [Parameter(Mandatory)][string]$BasePath, [Parameter(Mandatory)][string]$DomainName)

    $existing = @(Get-VM -ErrorAction Stop | Where-Object Name -in $Names)
    if ($existing.Count -gt 0) { throw "New-VM-only deployment refuses to rebuild existing VM(s): $($existing.Name -join ', ')." }
    foreach ($name in $Names) {
        $path = Join-Path (Join-Path $BasePath $DomainName) $name
        if (Test-Path -LiteralPath $path) { throw "New-VM-only deployment refuses to replace existing target storage: '$path'." }
    }
}

function Assert-MemLabsResumedDeploymentTarget {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][guid]$Id, [Parameter(Mandatory)][string]$DomainName)

    $targets = @(Get-VM -Name $Name -ErrorAction Stop)
    if ($Id -eq [guid]::Empty -or $targets.Count -ne 1 -or $targets[0].Id -ne $Id) {
        throw 'Retained deployment target identity changed before lease-held resumption; no VM was modified.'
    }
    $note = $targets[0].Notes | ConvertFrom-Json -ErrorAction Stop
    if ($note.domain -ine $DomainName -or $note.role -ne 'DomainMember' -or $note.operatingSystem -ne 'Server 2025' -or
        $note.inProgress -eq $true -or [int]$note.lastPhaseComplete -lt 1) {
        throw 'Retained deployment target no longer matches the authorized domain-member profile.'
    }
}

function Write-MemLabsCreatedDeploymentReceipt {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$ConfigurationPath,
        [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$DomainName,
        [Parameter(Mandatory)][guid]$OperationId, [Parameter(Mandatory)][datetime]$StartedUtc,
        [switch]$PkiTest)

    $targets = @(Get-VM -ErrorAction Stop | Where-Object Name -ieq $Name)
    if ($targets.Count -eq 0) { Write-Log "No created VM ownership receipt was written for absent target '$Name'." -LogOnly; return }
    if ($targets.Count -ne 1 -or $OperationId -eq [guid]::Empty -or $targets[0].CreationTime.ToUniversalTime() -lt $StartedUtc.ToUniversalTime().AddSeconds(-5)) {
        throw 'A created VM ownership receipt requires one new VM from this lease-held operation.'
    }
    $note = $targets[0].Notes | ConvertFrom-Json -ErrorAction Stop
    $expectedRole='DomainMember'
    $pkiConfig=$null
    if ($PkiTest) {
        $pkiConfig=Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $configured=@($pkiConfig.virtualMachines | Where-Object {($pkiConfig.vmOptions.prefix+$_.vmName) -ceq $Name})
        if ($pkiConfig.controlProfile -cne 'PkiRsaTest' -or @($pkiConfig.virtualMachines).Count -ne 2 -or
            $pkiConfig.pkiOptions.KeyLength -notin @(3072,4096) -or $configured.Count -ne 1 -or
            $configured[0].role -cnotin @('DC','DomainMember')) {throw 'PKI creation receipts require the exact closed two-VM configuration.'}
        $expectedRole=$configured[0].role
        $directory=Join-Path (Join-Path $pkiConfig.vmOptions.basePath $DomainName) $Name
        $adapters=@(Get-VMNetworkAdapter -VM $targets[0] -ErrorAction Stop)
        if ([IO.Path]::GetFullPath($targets[0].Path).TrimEnd('\') -ine [IO.Path]::GetFullPath($directory).TrimEnd('\') -or
            $adapters.Count -ne 1 -or $adapters[0].SwitchName -cne $pkiConfig.vmOptions.network) {
            throw 'The new PKI VM storage/network does not match the lease-held configuration.'
        }
    }
    if ($note.domain -ine $DomainName -or $note.role -cne $expectedRole -or $note.operatingSystem -ne 'Server 2025') {
        throw 'The created VM does not match the fixed MCP domain-member profile; no ownership was certified.'
    }
    $record = @{
        SchemaVersion = 1; OperationId = $OperationId.ToString('D'); Name = $Name; Domain = $DomainName
        VmId = $targets[0].Id.ToString('D'); ConfigurationHash = (Get-FileHash -LiteralPath $ConfigurationPath -Algorithm SHA256 -ErrorAction Stop).Hash
        ApprovalMode = 'CreatedUnderLease'; InitialTargetAbsent = $true; ApprovedUtc = [datetime]::UtcNow.ToString('o')
    }
    if ($PkiTest) {
        $record.Profile='PkiRsaTest';$record.Role=$expectedRole;$record.Path=$targets[0].Path
        $record.Network=$pkiConfig.vmOptions.network;$record.KeyLength=$pkiConfig.pkiOptions.KeyLength
    }
    if (Test-Path -LiteralPath $Path) {
        $existing = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($existing.SchemaVersion -ne 1 -or $existing.VmId -cne $record.VmId -or $existing.OperationId -cne $record.OperationId -or
            $existing.ConfigurationHash -cne $record.ConfigurationHash -or $existing.Name -ine $Name -or $existing.Domain -ine $DomainName -or
            $existing.ApprovalMode -cne 'CreatedUnderLease' -or $existing.InitialTargetAbsent -ne $true) {
            throw 'An existing private ownership receipt cannot be reassigned to another VM or configuration.'
        }
        if ($PkiTest -and ($existing.Profile -cne $record.Profile -or $existing.Role -cne $record.Role -or
                $existing.Path -ine $record.Path -or $existing.Network -cne $record.Network -or $existing.KeyLength -ne $record.KeyLength)) {
            throw 'An existing PKI creation receipt changed its closed profile binding.'
        }
        return
    }
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, ($record | ConvertTo-Json -Depth 5 -Compress), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporary, $Path)
    }
    finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Write-MemLabsMonitorRecord {
    param (
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][object] $Record,
        [ValidateRange(1, 120)][int] $RetryCount = 20,
        [ValidateRange(1, 5000)][int] $RetryDelayMilliseconds = 250
    )

    $json = $Record | ConvertTo-Json -Compress
    for ($attempt = 1; $attempt -le $RetryCount; $attempt++) {
        try {
            $json | Add-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop
            return
        }
        catch [IO.IOException] {
            $windowsError = $_.Exception.HResult -band 0xFFFF
            if ($windowsError -notin 32, 33 -or $attempt -eq $RetryCount) { throw }
            [Threading.Thread]::Sleep($RetryDelayMilliseconds)
        }
    }
}

function New-MemLabsDeploymentProcess {
    param ([Parameter(Mandatory)][string] $LauncherPath, [Parameter(Mandatory)][hashtable] $Arguments)
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = (Get-Command pwsh.exe -ErrorAction Stop).Source
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.ArgumentList.Add('-NoProfile')
    $info.ArgumentList.Add('-File')
    $info.ArgumentList.Add($LauncherPath)
    foreach ($entry in $Arguments.GetEnumerator()) {
        if ($entry.Value -is [bool]) {
            if ($entry.Value) { $info.ArgumentList.Add("-$($entry.Key)") }
            continue
        }
        foreach ($value in @($entry.Value)) {
            $info.ArgumentList.Add("-$($entry.Key)")
            $info.ArgumentList.Add([string]$value)
        }
    }
    return [Diagnostics.Process]::Start($info)
}

function Resolve-MemLabsDeploymentExitAction {
    param (
        [Parameter(Mandatory)][int] $ExitCode,
        [Parameter(Mandatory)][ValidateRange(1, 4)][int] $Attempt,
        [AllowEmptyString()][string] $RestartIdentity = '',
        [string[]] $AcceptedRestartIdentities = @()
    )

    if ($ExitCode -eq 0) { return 'Complete' }
    if ($ExitCode -ne 55) { return 'Fail' }
    if ([string]::IsNullOrWhiteSpace($RestartIdentity)) {
        throw 'New-Lab requested a DSC archive restart without publishing a valid artifact identity.'
    }
    if ($AcceptedRestartIdentities -contains $RestartIdentity) {
        throw "New-Lab repeatedly requested a restart for the same DSC artifact '$RestartIdentity'."
    }
    if ($Attempt -lt 4) { return 'Restart' }
    throw 'New-Lab exceeded the bounded limit of three distinct DSC archive refreshes.'
}

function Get-MemLabsDscRestartIdentity {
    param ([Parameter(Mandatory)][string] $DscRoot)

    $receiptPath = Join-Path $DscRoot 'DSC.build.json'
    try {
        $firstState = Get-MemLabsDscArtifactState -DscRoot $DscRoot
        if (-not $firstState.Current) { return '' }
        $firstReceipt = Get-Content -LiteralPath $receiptPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $secondState = Get-MemLabsDscArtifactState -DscRoot $DscRoot
        if (-not $secondState.Current) { return '' }
        $secondReceipt = Get-Content -LiteralPath $receiptPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch { return '' }

    $firstIdentity = "$( [string]$firstReceipt.SchemaVersion)|$( [string]$firstReceipt.ArchiveSha256)|$( [string]$firstReceipt.TemplateHelpDscPsd1Sha256)|$( [string]$firstReceipt.TemplateHelpDscPsm1Sha256)|$( [string]$firstReceipt.MemLabsVersion)|$( [string]$firstReceipt.LatestHotfixVersion)"
    $secondIdentity = "$( [string]$secondReceipt.SchemaVersion)|$( [string]$secondReceipt.ArchiveSha256)|$( [string]$secondReceipt.TemplateHelpDscPsd1Sha256)|$( [string]$secondReceipt.TemplateHelpDscPsm1Sha256)|$( [string]$secondReceipt.MemLabsVersion)|$( [string]$secondReceipt.LatestHotfixVersion)"
    if ($firstIdentity -ne $secondIdentity -or $firstIdentity -match '(?:^|\|)\s*(?:\||$)') { return '' }
    return $firstIdentity
}

function Add-MemLabsDeploymentProcessToJob {
    param (
        [Parameter(Mandatory)][IntPtr] $JobHandle,
        [Parameter(Mandatory)][Diagnostics.Process] $Process,
        [switch] $TestAssignmentFailure
    )

    try {
        if ($TestAssignmentFailure) { throw 'Injected job-assignment failure.' }
        [MemLabsNativeJob]::Assign($JobHandle, $Process.Handle)
    }
    catch {
        if (-not $Process.HasExited) {
            $Process.Kill($true)
            if (-not $Process.WaitForExit(30000)) {
                throw 'Deployment job assignment failed and the unowned child did not exit within 30 seconds.'
            }
        }
        throw
    }
}

function Resolve-MemLabsConfigurationPath {
    param (
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $BasePath
    )

    if ([IO.Path]::IsPathFullyQualified($Path)) {
        return [IO.Path]::GetFullPath($Path)
    }
    return [IO.Path]::GetFullPath((Join-Path $BasePath $Path))
}

function Resolve-MemLabsExpectedCompletedPhase {
    param(
        [int[]] $Phase,
        [int] $StopPhase,
        [int] $ExpectedCompletedPhase,
        [bool] $ExpectedPhaseWasBound
    )

    if ($ExpectedPhaseWasBound) { return $ExpectedCompletedPhase }
    if ($Phase) { return [int](($Phase | Measure-Object -Maximum).Maximum) }
    if ($StopPhase) { return $StopPhase }
    return $ExpectedCompletedPhase
}

function Save-MemLabsDeploymentFailure {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Stage,
        [AllowEmptyString()][string] $ErrorMessage = '',
        [AllowEmptyString()][string] $OperationId = '',
        [AllowEmptyString()][string] $JournalPath = '',
        [AllowNull()][object] $ActiveOwnerMetadata,
        [AllowNull()][object[]] $FailureDiagnostics,
        [AllowNull()][object] $ExistingRecord,
        [AllowNull()][object] $Process,
        [Parameter(Mandatory)][string] $OutputPath,
        [Parameter(Mandatory)][string] $MonitorPath,
        [Parameter(Mandatory)][AllowEmptyString()][string] $DiagnosticsPath,
        [AllowEmptyString()][string] $DiagnosticsCaptureError = '',
        [AllowEmptyString()][string] $FailureReason = '',
        [AllowEmptyString()][string] $SafeMessage = '',
        [AllowEmptyString()][string] $Remediation = '',
        [int[]] $ConflictingProcessIds = @(),
        [AllowEmptyString()][string] $CrashSourcePath = '',
        [AllowEmptyString()][string] $CrashExportPath = ''
    )

    $exitCode = if ($Process -and $Process.HasExited) { $Process.ExitCode } elseif ($ExistingRecord) { $ExistingRecord.ExitCode } else { $null }
    $processId = if ($Process) { $Process.Id } elseif ($ExistingRecord) { $ExistingRecord.ProcessId } else { $null }
    $outputTail = if (Test-Path -LiteralPath $OutputPath -PathType Leaf) {
        @(Get-Content -LiteralPath $OutputPath -Tail 120 -ErrorAction SilentlyContinue)
    }
    else { @() }
    $crashText = ''
    $crashCaptureError = ''
    $crashExportSucceeded = $false
    if ($CrashSourcePath -and (Test-Path -LiteralPath $CrashSourcePath -PathType Leaf)) {
        try {
            $crashItem = Get-Item -LiteralPath $CrashSourcePath -ErrorAction Stop
            $crashOutsideLifetime = $Process -and (
                $crashItem.LastWriteTimeUtc -lt $Process.StartTime.ToUniversalTime() -or
                ($Process.HasExited -and $crashItem.LastWriteTimeUtc -gt $Process.ExitTime.ToUniversalTime().AddSeconds(2))
            )
            if ($crashOutsideLifetime) {
                $crashCaptureError = "Ignored crash file outside child lifetime: $CrashSourcePath"
            }
            else {
                $crashText = Get-Content -LiteralPath $CrashSourcePath -Raw -ErrorAction Stop
                if ($CrashExportPath) {
                    $crashTempPath = "$CrashExportPath.$([guid]::NewGuid().ToString('N')).tmp"
                    try {
                        Set-Content -LiteralPath $crashTempPath -Value $crashText -Encoding UTF8 -ErrorAction Stop
                        Move-Item -LiteralPath $crashTempPath -Destination $CrashExportPath -Force -ErrorAction Stop
                        $crashExportSucceeded = $true
                    }
                    finally { Remove-Item -LiteralPath $crashTempPath -Force -ErrorAction SilentlyContinue }
                }
            }
        }
        catch { $crashCaptureError = $_.Exception.Message }
    }

    $failureRecord = [pscustomobject]@{
        CapturedUtc = [datetime]::UtcNow.ToString('o')
        Stage       = $Stage
        Error       = $ErrorMessage
        FailureReason = $FailureReason
        SafeMessage = $SafeMessage
        Remediation = $Remediation
        ConflictingProcessIds = @($ConflictingProcessIds)
        OperationId = $OperationId
        Journal     = $JournalPath
        ActiveOwner = $ActiveOwnerMetadata
        FailureDiagnostics = @($FailureDiagnostics)
        ProcessId   = $processId
        ExitCode    = $exitCode
        Output      = $OutputPath
        OutputTail  = @($outputTail)
        Monitor     = $MonitorPath
        Diagnostics = $DiagnosticsPath
        DiagnosticsCaptureError = $DiagnosticsCaptureError
        CrashSource = if ($CrashSourcePath) { $CrashSourcePath } elseif ($ExistingRecord) { [string]$ExistingRecord.CrashSource } else { '' }
        CrashExport = if ($crashExportSucceeded) { $CrashExportPath } elseif ($ExistingRecord) { [string]$ExistingRecord.CrashExport } else { '' }
        Crash       = if ($crashText) { $crashText } elseif ($ExistingRecord) { [string]$ExistingRecord.Crash } else { '' }
        CrashCaptureError = if ($crashCaptureError) { $crashCaptureError } elseif ($ExistingRecord) { [string]$ExistingRecord.CrashCaptureError } else { '' }
    }
    $failureTempPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $failureRecord | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $failureTempPath -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $failureTempPath -Destination $Path -Force -ErrorAction Stop
    }
    finally { Remove-Item -LiteralPath $failureTempPath -Force -ErrorAction SilentlyContinue }
}

function New-MemLabsDeploymentStamp {
    return '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff'), [guid]::NewGuid().ToString('N').Substring(0, 8)
}

function Save-MemLabsDeploymentDiagnostics {
    param (
        [Parameter(Mandatory)][string[]] $VMName,
        [Parameter(Mandatory)][string] $DomainName,
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Reason
    )

    $guestDiagnostics = foreach ($name in $VMName) {
        $vm = Get-VM -Name $name -ErrorAction SilentlyContinue
        if (-not $vm) { continue }
        $guest = $null
        try {
            $result = Invoke-VmCommand -VmName $name -VmDomainName $DomainName -AsJob -TimeoutSeconds 90 -SuppressLog -ScriptBlock {
                $latest = @(Get-ChildItem 'C:\Windows\System32\Configuration\ConfigurationStatus' -Filter '*.details.json' -File -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending | Select-Object -First 3 | ForEach-Object {
                        [pscustomobject]@{ Name = $_.Name; LastWriteTime = $_.LastWriteTime; Raw = Get-Content $_.FullName -Raw -ErrorAction SilentlyContinue }
                    })
                $lcm = Get-DscLocalConfigurationManager -ErrorAction SilentlyContinue
                [pscustomobject]@{
                    LCMState       = [string]$lcm.LCMState
                    LCMStateDetail = [string]$lcm.LCMStateDetail
                    PendingMof     = Test-Path 'C:\Windows\System32\Configuration\pending.mof'
                    StatusText     = Get-Content 'C:\staging\DSC\DSC_Status.txt' -Raw -ErrorAction SilentlyContinue
                    Details        = $latest
                }
            }
            if ($result -and -not $result.ScriptBlockFailed) { $guest = $result.ScriptBlockOutput | Select-Object -First 1 }
            else { $guest = [pscustomobject]@{ Error = [string]$result.ScriptBlockOutput } }
        }
        catch { $guest = [pscustomobject]@{ Error = $_.Exception.Message } }

        [pscustomobject]@{
            VMName    = $name
            Id        = [string]$vm.Id
            State     = [string]$vm.State
            Status    = [string]$vm.Status
            Heartbeat = [string]$vm.Heartbeat
            Notes     = [string]$vm.Notes
            Guest     = $guest
        }
    }

    $diagnostics = [pscustomobject]@{
        CapturedUtc = [datetime]::UtcNow.ToString('o')
        Reason      = $Reason
        Guests      = @($guestDiagnostics)
        FatalEvents = @(Get-WinEvent -FilterHashtable @{
                LogName = 'Microsoft-Windows-Hyper-V-Worker-Admin'
                Id = 18560, 18590, 18602
                StartTime = (Get-Date).AddHours(-12)
            } -ErrorAction SilentlyContinue | Select-Object TimeCreated, Id, Message)
    }
    $tempPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        $diagnostics | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $tempPath -Encoding UTF8 -ErrorAction Stop
        $null = Get-Content -LiteralPath $tempPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop
    }
    finally { Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue }
}

function Test-MemLabsJsonArtifact {
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][ValidateSet('Diagnostics', 'Failure')][string] $Kind
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try {
        $artifact = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $artifact -or $artifact -is [array] -or $artifact -is [string] -or $artifact.GetType().IsPrimitive) { return $false }
        $requiredProperties = if ($Kind -eq 'Diagnostics') {
            'CapturedUtc', 'Reason', 'Guests', 'FatalEvents'
        }
        else {
            'CapturedUtc', 'Stage', 'Error', 'Output', 'Monitor', 'Diagnostics'
        }
        foreach ($propertyName in $requiredProperties) {
            if ($null -eq $artifact.PSObject.Properties[$propertyName]) { return $false }
        }
        return $true
    }
    catch { return $false }
}

function Save-MemLabsDeploymentDiagnosticsSafely {
    param (
        [Parameter(Mandatory)][string[]] $VMName,
        [Parameter(Mandatory)][string] $DomainName,
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $Reason
    )

    if (Test-MemLabsJsonArtifact -Path $Path -Kind Diagnostics) {
        $existing = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $existingError = if ($existing.PSObject.Properties['DiagnosticCaptureError']) { [string]$existing.DiagnosticCaptureError } else { '' }
        return [pscustomobject]@{ Succeeded = $true; Path = $Path; Error = $existingError }
    }
    $richCaptureError = ''
    try {
        Save-MemLabsDeploymentDiagnostics -VMName $VMName -DomainName $DomainName -Path $Path -Reason $Reason
        if (-not (Test-MemLabsJsonArtifact -Path $Path -Kind Diagnostics)) { throw 'Rich diagnostics writer did not publish valid JSON.' }
        return [pscustomobject]@{ Succeeded = $true; Path = $Path; Error = '' }
    }
    catch {
        $richCaptureError = $_.Exception.Message
        $tempPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            [pscustomobject]@{
                CapturedUtc           = [datetime]::UtcNow.ToString('o')
                Reason                = $Reason
                DiagnosticCaptureError = $richCaptureError
                Guests                = @()
                FatalEvents           = @()
            } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $tempPath -Encoding UTF8 -ErrorAction Stop
            $null = Get-Content -LiteralPath $tempPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop
            if (-not (Test-MemLabsJsonArtifact -Path $Path -Kind Diagnostics)) { throw 'Fallback diagnostics writer did not publish valid JSON.' }
            return [pscustomobject]@{ Succeeded = $true; Path = $Path; Error = $richCaptureError }
        }
        catch {
            return [pscustomobject]@{ Succeeded = $false; Path = ''; Error = "Rich capture failed: $richCaptureError Fallback publication failed: $($_.Exception.Message)" }
        }
        finally { Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue }
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }
if ([string]::IsNullOrWhiteSpace($Configuration)) { throw '-Configuration is required.' }
if ($StartPhase -and $Phase) { throw 'Specify either -StartPhase or -Phase, not both.' }
if ($StopPhase -and ($StartPhase -or $Phase)) { throw 'Specify -StopPhase only for a fresh sequential deployment.' }
if ($ExpectedVmId -ne [guid]::Empty -and (-not $Automation -or $RequireNewVMs -or $StartPhase -ne 2 -or $Phase -or $Restore -or $StopPhase)) {
    throw 'An exact retained VM identity requires non-rebuild automation resumption from Phase 2.'
}
if ($OwnershipReceiptPath -and $OwnershipReceiptDirectory) { throw 'Specify a single-member receipt or fixture receipt directory, not both.' }
if (($OwnershipReceiptPath -or $OwnershipReceiptDirectory -or $McpOperationId -ne [guid]::Empty) -and
    ((-not $OwnershipReceiptPath -and -not $OwnershipReceiptDirectory) -or $McpOperationId -eq [guid]::Empty -or -not $Automation -or -not $RequireNewVMs -or $ExpectedVmId -ne [guid]::Empty)) {
    throw 'Private creation receipts require a fresh, new-only automated MCP operation.'
}
if ($OwnershipReceiptDirectory -and $AutomationProfile -cnotin @('DpStaging2509Http','PkiRsaTest')) { throw 'Fixture receipt directories require the fixed DP staging or PKI test profile.' }
if ($AutomationProfile -ceq 'PkiRsaTest' -and -not $OwnershipReceiptDirectory) {throw 'PKI test automation requires lease-created receipts for both new VMs.'}
if ($AutomationProfile -cne 'DomainMember' -and (-not $Automation -or -not $RequireNewVMs -or $StartPhase -or $Phase -or $Restore -or $StopPhase -or $OwnershipReceiptPath)) {
    throw 'Standalone PKI automation requires a fresh, complete new-only deployment without single-member receipts or restore.'
}
$ExpectedCompletedPhase = Resolve-MemLabsExpectedCompletedPhase -Phase $Phase -StopPhase $StopPhase `
    -ExpectedCompletedPhase $ExpectedCompletedPhase -ExpectedPhaseWasBound $PSBoundParameters.ContainsKey('ExpectedCompletedPhase')

$vmbuildRoot = Split-Path -Parent $PSScriptRoot
$configurationPath = Resolve-MemLabsConfigurationPath -Path $Configuration -BasePath (Get-Location).ProviderPath
if (-not (Test-Path -LiteralPath $configurationPath -PathType Leaf)) { throw "Configuration not found: $configurationPath" }
$config = Get-Content -LiteralPath $configurationPath -Raw | ConvertFrom-Json -ErrorAction Stop
$domainName = [string]$config.vmOptions.domainName
$prefix = [string]$config.vmOptions.prefix
$vmNames = @($config.virtualMachines | Where-Object { -not $_.hidden } | ForEach-Object { "$prefix$($_.vmName)" })
$diagnosticVmNames = @($config.virtualMachines | ForEach-Object { "$prefix$($_.vmName)" } | Sort-Object -Unique)
if (-not $domainName -or $vmNames.Count -eq 0) { throw 'Configuration must define a domain and at least one visible VM.' }
if ($ExpectedVmId -ne [guid]::Empty -and $vmNames.Count -ne 1) { throw 'Retained deployment resumption must target exactly one VM.' }
if ($OwnershipReceiptPath -and $vmNames.Count -ne 1) { throw 'Private creation receipts require exactly one new target.' }

$stamp = New-MemLabsDeploymentStamp
$domainLogPath = Join-Path $vmbuildRoot "logs\VMBuild.$domainName.jsonl"
$monitorLogPath = Join-Path $vmbuildRoot "logs\MonitoredDeployment-$stamp.jsonl"
$outputPath = Join-Path $vmbuildRoot "logs\MonitoredDeployment-$stamp.out.txt"
$diagnosticsPath = Join-Path $vmbuildRoot "logs\MonitoredDeployment-$stamp.diagnostics.json"
$failurePath = Join-Path $vmbuildRoot "logs\MonitoredDeployment-$stamp.failure.json"
$childCrashPath = Join-Path $vmbuildRoot "logs\MonitoredDeployment-$stamp.child-crash.log"
$crashExportPath = Join-Path $vmbuildRoot "logs\MonitoredDeployment-$stamp.crash.txt"
$launcherPath = Join-Path $PSScriptRoot 'Invoke-MemLabsDeploymentChild.ps1'
$liveOpsPath = Join-Path $PSScriptRoot 'Invoke-MemLabsLiveOperation.ps1'

Set-Location $vmbuildRoot
. (Join-Path $vmbuildRoot 'Common.ps1') -SkipMaintenanceRefresh -SkipVmCacheRefresh -SkipEnvironmentDetection -SkipHostPreparation `
    -DevBranch:($AutomationProfile -cne 'DomainMember')
if (-not (Get-LocalAdminCredential)) { throw 'Local administrator credential initialization failed.' }

$operation = {
    $startedUtc = [datetime]::UtcNow
    $deadlineUtc = $startedUtc.AddHours($MaxHours)
    $lastProgressUtc = $startedUtc
    $lastSignature = ''
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $arguments = @{ Configuration = $configurationPath; OutputPath = $outputPath; CrashPath = $childCrashPath }
    if ($RequireNewVMs) { Assert-MemLabsNewDeploymentTargets -Names $vmNames -BasePath $config.vmOptions.basePath -DomainName $domainName }
    if ($ExpectedVmId -ne [guid]::Empty) { Assert-MemLabsResumedDeploymentTarget -Name $vmNames[0] -Id $ExpectedVmId -DomainName $domainName }
    if ($StartPhase) { $arguments.StartPhase = $StartPhase }
    if ($Phase) { $arguments.Phase = $Phase }
    if ($StopPhase) { $arguments.StopPhase = $StopPhase }
    if ($KeepFailedVMs) { $arguments.KeepFailedVMs = $true }
    if ($NoSnapshot) { $arguments.NoSnapshot = $true }
    if ($Restore) { $arguments.Restore = $true }
    if ($Automation) { $arguments.Automation = $true; $arguments.AutomationProfile = $AutomationProfile }
    $jobHandle = [MemLabsNativeJob]::CreateKillOnClose()
    $process = $null
    $acceptedRestartIdentities = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    try {
        for ($attempt = 1; $attempt -le 4; $attempt++) {
            if ($process) {
                $process.Dispose()
                $process = $null
            }

            $gateName = 'Local\MemLabsDeployment-' + [guid]::NewGuid().ToString('N')
            $gateReadyName = $gateName + '-Ready'
            $startGate = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $gateName)
            $gateReady = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::ManualReset, $gateReadyName)
            try {
                $arguments.GateName = $gateName
                $arguments.GateReadyName = $gateReadyName
                $process = New-MemLabsDeploymentProcess -LauncherPath $launcherPath -Arguments $arguments
                if (-not $gateReady.WaitOne([TimeSpan]::FromSeconds(30))) {
                    throw 'Deployment child did not acknowledge the start gate within 30 seconds.'
                }
                Add-MemLabsDeploymentProcessToJob -JobHandle $jobHandle -Process $process
                if (-not $startGate.Set()) { throw 'Could not release the deployment child start gate.' }
            }
            finally {
                $gateReady.Dispose()
                $startGate.Dispose()
            }
            while (-not $process.HasExited) {
                [Threading.Thread]::Sleep($PollSeconds * 1000)
                $progress = @(Get-MemLabsDeploymentProgressRecords -Path $domainLogPath -SinceUtc $startedUtc)
                foreach ($record in $progress) {
                    if ($seen.Add($record.Signature)) {
                        $lastProgressUtc = [datetime]::UtcNow
                        $lastSignature = $record.Signature
                    }
                }

                $nowUtc = [datetime]::UtcNow
                $noProgressSeconds = [math]::Round(($nowUtc - $lastProgressUtc).TotalSeconds, 1)
                Write-MemLabsMonitorRecord -Path $monitorLogPath -Record ([pscustomobject]@{
                    TimeUtc = $nowUtc.ToString('o')
                    ProcessId = $process.Id
                    LastSignature = $lastSignature
                    NoProgressSeconds = $noProgressSeconds
                })

                $reason = $null
                if ($nowUtc -ge $deadlineUtc) { $reason = "maximum runtime of $MaxHours hour(s) exceeded" }
                elseif ($noProgressSeconds -ge ($NoProgressMinutes * 60)) { $reason = "no new semantic progress for $NoProgressMinutes minute(s); last='$lastSignature'" }
                if ($reason) {
                    if (-not [MemLabsNativeJob]::CloseHandle($jobHandle)) {
                        throw "Could not terminate the stalled deployment process tree: Win32 error $([Runtime.InteropServices.Marshal]::GetLastWin32Error())."
                    }
                    $jobHandle = [IntPtr]::Zero
                    if (-not $process.WaitForExit(30000)) {
                        throw 'The stalled deployment process tree did not exit within 30 seconds; diagnostics were not started while mutation could continue.'
                    }
                    $diagnosticResult = Save-MemLabsDeploymentDiagnosticsSafely -VMName $diagnosticVmNames -DomainName $domainName -Path $diagnosticsPath -Reason $reason
                    throw "Monitored deployment stopped: $reason. Diagnostics: $diagnosticsPath"
                }
            }

            $restartIdentity = ''
            if ($process.ExitCode -eq 55) {
                $restartIdentity = Get-MemLabsDscRestartIdentity -DscRoot (Join-Path $vmbuildRoot 'DSC')
            }
            $exitAction = Resolve-MemLabsDeploymentExitAction -ExitCode $process.ExitCode -Attempt $attempt `
                -RestartIdentity $restartIdentity -AcceptedRestartIdentities @($acceptedRestartIdentities)
            if ($exitAction -eq 'Complete') { break }
            if ($exitAction -eq 'Fail') { throw "New-Lab exited with code $($process.ExitCode). Output: $outputPath" }

            [void]$acceptedRestartIdentities.Add($restartIdentity)
            $lastProgressUtc = [datetime]::UtcNow
            $lastSignature = 'child-restart|dsc-archive'
            Write-MemLabsMonitorRecord -Path $monitorLogPath -Record ([pscustomobject]@{
                TimeUtc = $lastProgressUtc.ToString('o')
                ProcessId = $process.Id
                Event = 'ChildRestartRequested'
                ExitCode = $process.ExitCode
                Attempt = $attempt
                ArtifactIdentity = $restartIdentity
            })
        }
    }
    catch {
        $operationFailure = $_
        $diagnosticResult = Save-MemLabsDeploymentDiagnosticsSafely -VMName $diagnosticVmNames -DomainName $domainName -Path $diagnosticsPath -Reason $operationFailure.Exception.Message
        try {
            Save-MemLabsDeploymentFailure -Path $failurePath -Stage Operation -ErrorMessage $operationFailure.Exception.Message `
                -Process $process -OutputPath $outputPath -MonitorPath $monitorLogPath -DiagnosticsPath $diagnosticResult.Path `
                -DiagnosticsCaptureError $diagnosticResult.Error `
                -CrashSourcePath $childCrashPath -CrashExportPath $crashExportPath
        }
        catch { $operationFailure.Exception.Data['FailureArtifactWriteError'] = $_.Exception.Message }
        if (-not [string]::IsNullOrWhiteSpace($diagnosticResult.Error)) { $operationFailure.Exception.Data['DiagnosticsCaptureError'] = $diagnosticResult.Error }
        throw $operationFailure
    }
    finally {
        if ($jobHandle -ne [IntPtr]::Zero) { [MemLabsNativeJob]::CloseHandle($jobHandle) | Out-Null }
        if ($process) {
            if (-not $process.HasExited) {
                try { $process.Kill($true) }
                catch [InvalidOperationException] { }
                if (-not $process.WaitForExit(30000)) {
                    throw 'Deployment process tree remained active after containment cleanup.'
                }
            }
            $process.Dispose()
        }
        if ($OwnershipReceiptPath) {
            Write-MemLabsCreatedDeploymentReceipt -Path $OwnershipReceiptPath -ConfigurationPath $configurationPath `
                -Name $vmNames[0] -DomainName $domainName -OperationId $McpOperationId -StartedUtc $startedUtc
        }
        if ($OwnershipReceiptDirectory) {
            $pkiReceipts=$null -ne $config.PSObject.Properties['controlProfile'] -and $config.controlProfile -ceq 'PkiRsaTest'
            $extraReceiptArguments=@{}
            if ($pkiReceipts) {$extraReceiptArguments.PkiTest=$true}
            foreach ($fixture in @($config.virtualMachines | Where-Object {
                -not $_.hidden -and ($_.role -ceq 'DomainMember' -or ($pkiReceipts -and $_.role -ceq 'DC')) -and $_.operatingSystem -ceq 'Server 2025'
            })) {
                $fixtureName=$prefix+$fixture.vmName
                Write-MemLabsCreatedDeploymentReceipt -Path (Join-Path $OwnershipReceiptDirectory ($fixtureName+'.json')) `
                    -ConfigurationPath $configurationPath -Name $fixtureName -DomainName $domainName -OperationId $McpOperationId -StartedUtc $startedUtc @extraReceiptArguments
            }
        }
    }

    [pscustomobject]@{ MonitorLog = $monitorLogPath; Output = $outputPath; Diagnostics = $diagnosticsPath }
}

$postcondition = {
    param($OperationOutput)
    foreach ($name in $vmNames) {
        $vm = Get-VM -Name $name -ErrorAction SilentlyContinue
        if (-not $vm -or $vm.State -ne 'Running') { return $false }
        if ($ExpectedVmId -ne [guid]::Empty -and $vm.Id -ne $ExpectedVmId) { return $false }
        try { $note = $vm.Notes | ConvertFrom-Json -ErrorAction Stop }
        catch { return $false }
        if ([bool]$note.inProgress -or [int]$note.lastPhaseComplete -lt $ExpectedCompletedPhase) { return $false }
        if ($Automation -and ($RequireNewVMs -or $ExpectedVmId -ne [guid]::Empty)) {
            $membershipResult = Invoke-VmCommand -VmName $name -VmDomainName $domainName -SuppressLog -AsJob -FailOnRemoteError `
                -TimeoutSeconds 60 -SessionMaxRetries 1 -DisplayName 'Verify new domain membership' -ScriptBlock {
                    $system = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
                    [pscustomobject]@{ Name = $system.Name; Domain = $system.Domain; PartOfDomain = $system.PartOfDomain }
                }
            $membership = @($membershipResult.ScriptBlockOutput)
            if ($membershipResult.CommandResult -ne $true -or $membershipResult.ScriptBlockFailed -ne $false -or
                $membership.Count -ne 1 -or $membership[0].PartOfDomain -ne $true -or
                $membership[0].Domain -ine $domainName -or $membership[0].Name -ine $name) {
                return $false
            }
        }
    }
    return $true
}

try {
    $liveOpsMode = if ($Restore) { 'Destructive' } else { 'Mutate' }
    $allowMissingTargets = -not ($StartPhase -or $Phase -or $Restore)
    $liveOpsExpectedLoss = if ($Restore) { 'All VM state after the selected MemLabs checkpoint will be discarded before deployment resumes.' } else { '' }
    $liveOpsRecoveryPath = if ($Restore) { 'Retain the selected checkpoint until Phase 11 validation succeeds; preserve failed VMs and diagnostics on retry failure.' } else { '' }
    & $liveOpsPath -Mode $liveOpsMode -Intent "Monitored deployment of $configurationPath" -Target $vmNames -TargetType VM `
        -AllowMissingTargets:$allowMissingTargets `
        -ExpectedLoss $liveOpsExpectedLoss -RecoveryPath $liveOpsRecoveryPath -AcknowledgeDestructive:$Restore `
        -Operation $operation -Postcondition $postcondition -FailureDiagnostics {
            Get-VM -Name $vmNames -ErrorAction SilentlyContinue | Select-Object Name, State, Status, Uptime, Notes
        } -IncludeOperationOutput
}
catch {
    $liveFailure = $_
    $stage = [string]$liveFailure.Exception.Data['FailureStage']
    if ([string]::IsNullOrWhiteSpace($stage)) { $stage = 'Unhandled' }
    $operationId = [string]$liveFailure.Exception.Data['OperationId']
    $diagnosticResult = Save-MemLabsDeploymentDiagnosticsSafely -VMName $diagnosticVmNames -DomainName $domainName -Path $diagnosticsPath -Reason $liveFailure.Exception.Message
    $failureArtifactWriteError = [string]$liveFailure.Exception.Data['FailureArtifactWriteError']
    $existingFailure = $null
    if (Test-MemLabsJsonArtifact -Path $failurePath -Kind Failure) {
        try { $existingFailure = Get-Content -LiteralPath $failurePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
        catch { $failureArtifactWriteError = $_.Exception.Message }
    }
    $failureErrorMessage = if ($existingFailure -and -not [string]::IsNullOrWhiteSpace([string]$existingFailure.Error)) { [string]$existingFailure.Error } else { $liveFailure.Exception.Message }
    try {
        Save-MemLabsDeploymentFailure -Path $failurePath -Stage $stage -ErrorMessage $failureErrorMessage -OperationId $operationId `
            -JournalPath ([string]$liveFailure.Exception.Data['JournalPath']) -ActiveOwnerMetadata $liveFailure.Exception.Data['ActiveOwnerMetadata'] `
            -FailureDiagnostics @($liveFailure.Exception.Data['FailureDiagnostics']) -ExistingRecord $existingFailure `
            -OutputPath $outputPath -MonitorPath $monitorLogPath -DiagnosticsPath $diagnosticResult.Path `
            -DiagnosticsCaptureError $diagnosticResult.Error -CrashExportPath $crashExportPath `
            -FailureReason ([string]$liveFailure.Exception.Data['FailureReason']) -SafeMessage ([string]$liveFailure.Exception.Data['SafeMessage']) `
            -Remediation ([string]$liveFailure.Exception.Data['Remediation']) -ConflictingProcessIds @($liveFailure.Exception.Data['ConflictingProcessIds'] | Where-Object { $null -ne $_ })
    }
    catch { $failureArtifactWriteError = $_.Exception.Message }
    $crashEvidence = if (Test-Path -LiteralPath $crashExportPath -PathType Leaf) { $crashExportPath } elseif (Test-Path -LiteralPath $childCrashPath -PathType Leaf) { $childCrashPath } else { '<none>' }
    $failureEvidence = if (Test-MemLabsJsonArtifact -Path $failurePath -Kind Failure) { $failurePath } else { '<unavailable>' }
    $diagnosticsEvidence = if ($diagnosticResult.Succeeded) { $diagnosticResult.Path } else { '<unavailable>' }
    $secondaryErrors = @($failureArtifactWriteError, [string]$liveFailure.Exception.Data['DiagnosticsCaptureError'], $diagnosticResult.Error) |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
    $secondaryText = if ($secondaryErrors.Count -gt 0) { " EvidenceErrors=$($secondaryErrors -join ' | ')" } else { '' }
    throw "Monitored deployment failed during Live Ops stage '$stage'. Cause=$($liveFailure.Exception.Message) OperationId=$operationId Failure=$failureEvidence Crash=$crashEvidence Output=$outputPath Monitor=$monitorLogPath Diagnostics=$diagnosticsEvidence$secondaryText"
}