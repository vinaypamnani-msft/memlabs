#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$phase = [IO.File]::ReadAllText((Join-Path $root 'DSC\phases\Phase8.ps1'))
$nodeSources = @{}
foreach ($nodeMatch in [regex]::Matches($phase,
        '(?ms)^    Node (?<Selector>[^\r\n]+)\r?\n    \{\r?\n(?<Body>.*?)^    \}')) {
    foreach ($role in @('SiteSystem', 'WSUS', 'CAS')) {
        if ($nodeMatch.Groups['Selector'].Value.Contains("'$role'")) {
            $nodeSources[$role] = $nodeMatch.Groups['Body'].Value
        }
    }
}
Assert-True ($nodeSources.ContainsKey('CAS') -and $nodeSources.ContainsKey('SiteSystem') -and
    $nodeSources.ContainsKey('WSUS')) 'Expected distinct site-server and producer node blocks.'
$casPhase = $nodeSources.CAS
$gate = [regex]::Match($casPhase,
    '(?ms)^\s*PendingReboot\s+(\w+)\s*\{(.*?)^\s*\}\s*\$nextDepend\s*=\s*"\[PendingReboot\]\1"')
Assert-True $gate.Success 'CAS/Primary setup has no pending-reboot dependency gate.'
$body = $gate.Groups[2].Value
$name = [regex]::Match($body, "Name\s*=\s*'([^']+)'").Groups[1].Value
$odbc = $casPhase.LastIndexOf('$nextDepend = "[InstallODBCDriver]ODBCDriverInstall"', $gate.Index)
Assert-True ($name -and $odbc -ge 0 -and $gate.Index -gt $odbc -and
    $body -match 'DependsOn\s*=\s*\$nextDepend' -and
    $body -notmatch 'SkipComponentBasedServicing\s*=\s*\$true') `
    'The reboot gate does not follow prerequisite installation or bypasses CBS reboot requests.'
$following = $casPhase.Substring($gate.Index + $gate.Length)
Assert-True ($following -match '(?s)^\s*WriteStatus RunScriptWorkflow\s*\{\s*DependsOn\s*=\s*\$nextDepend' -and
    $following -match '(?s)WriteFileOnce CMSvc\s*\{.*?DependsOn\s*=\s*"\[WriteStatus\]RunScriptWorkflow"' -and
    $following -match '(?s)RegisterTaskScheduler RunScriptWorkflow\s*\{.*?DependsOn\s*=\s*"\[WriteFileOnce\]CMSvc"') `
    'The workflow task can start before the reboot gate completes.'

$startup = [regex]::Match($casPhase,
    '(?ms)^\s*Script CompleteWindowsStartupCleanup\s*\{(.*?)^\s{8}\}\s*\$nextDepend\s*=\s*"\[Script\]CompleteWindowsStartupCleanup"')
Assert-True ($startup.Success -and $startup.Index -lt $gate.Index -and
    $startup.Groups[1].Value -match 'Complete-WindowsLa57Cleanup\.ps1.+?-Mode Test' -and
    $startup.Groups[1].Value -match 'Complete-WindowsLa57Cleanup\.ps1.+?-Mode Complete') `
    'Phase 8 does not complete the shared Windows cleanup before checking reboot state.'
$startupBody = $startup.Groups[1].Value
$gateFixtures = @(@{
        Label = 'CASPrimary'; GateName = $gate.Groups[1].Value
        GateBody = $body; StartupBody = $startupBody
    })
foreach ($role in @('SiteSystem', 'WSUS')) {
    $producer = $nodeSources[$role]
    $producerStartup = [regex]::Match($producer,
        '(?ms)^\s*Script CompleteWindowsStartupCleanup\s*\{(.*?)^\s{8}\}\s*\$nextDepend\s*=\s*"\[Script\]CompleteWindowsStartupCleanup"')
    $producerGate = [regex]::Match($producer,
        '(?ms)^\s*PendingReboot\s+(ConfigMgrProducerPrerequisites)\s*\{(.*?)^\s*\}\s*\$nextDepend\s*=\s*"\[PendingReboot\]\1"')
    Assert-True ($producerStartup.Success -and $producerGate.Success -and
        $producerStartup.Index -lt $producerGate.Index -and
        $producerStartup.Groups[1].Value -match 'Complete-WindowsLa57Cleanup\.ps1.+?-Mode Test' -and
        $producerStartup.Groups[1].Value -match 'Complete-WindowsLa57Cleanup\.ps1.+?-Mode Complete' -and
        $producerGate.Groups[2].Value -match 'DependsOn\s*=\s*\$nextDepend' -and
        $producerGate.Groups[2].Value -notmatch 'SkipComponentBasedServicing\s*=\s*\$true') `
        "$role can finish without ordered startup cleanup and an unsuppressed CBS reboot gate."
    $afterGate = $producer.Substring($producerGate.Index + $producerGate.Length)
    if ($role -eq 'SiteSystem') {
        Assert-True ($producerGate.Index -lt $producer.IndexOf('WriteStatus ImportWsusBaselineStatus') -and
            $producerGate.Index -lt $producer.IndexOf('WaitForWorkflowReceipt WaitSCCM')) `
            'A SiteSystem can wait for its consumer or WSUS import before completing its own servicing.'
    }
    else {
        $scopedWait = [regex]::Match($afterGate,
            '(?s)WaitForWorkflowReceipt ScopedSiteRoles\s*\{(?<Body>.*?)\}\s*\$nextDepend\s*=\s*''\[WaitForWorkflowReceipt\]ScopedSiteRoles''')
        if ($scopedWait.Success) {
            Assert-True ($scopedWait.Groups['Body'].Value -match 'DependsOn\s*=\s*\$nextDepend' -and
                $scopedWait.Index -lt $afterGate.IndexOf('WriteStatus Complete')) `
                'Standalone WSUS scoped receipt can bypass the servicing gate or completion chain.'
        }
        else {
            Assert-True ($afterGate -match '(?s)^\s*WriteStatus Complete\s*\{\s*DependsOn\s*=\s*\$nextDepend') `
                'Standalone WSUS completion does not depend on its servicing gate.'
        }
    }
    Assert-True ($afterGate -match '(?s)WriteStatus Complete\s*\{\s*DependsOn\s*=\s*\$nextDepend') `
        "$role completion bypasses its producer dependency chain."
    $gateFixtures += @{
        Label = $role; GateName = $producerGate.Groups[1].Value
        GateBody = $producerGate.Groups[2].Value; StartupBody = $producerStartup.Groups[1].Value
    }
}
$cleanupSource = [IO.File]::ReadAllText((Join-Path $root 'DSC\phases\Complete-WindowsLa57Cleanup.ps1'))

function Invoke-La57Fixture {
    param(
        [Parameter(Mandatory)][string]$Scenario,
        [string]$Mode = 'Complete',
        [string]$SourceText = $cleanupSource
    )

    & {
        $caseRoot = Join-Path ([IO.Path]::GetTempPath()) "memlabs-la57-$([guid]::NewGuid().ToString('N'))"
        $oldProgramData = $env:ProgramData
        $env:ProgramData = $caseRoot
        $fixtureState = @{
            Starts = 0; Reads = 0; ActiveReads = 0; Sleeps = 0
            TaskStarts = 0; Disposals = 0; Retest = $null
            State = 'Ready'; LastResult = 0; Boot = [datetime]'2026-12-07T10:00:00'
            LastRun = [datetime]'2026-12-07T09:00:00'
            Timeout = $Scenario -eq 'NativeTimeout'
        }
        if ($Scenario -eq 'Complete') { $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(1) }
        if ($Scenario -eq 'UInt32TaskZero') {
            $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(1)
            $fixtureState.LastResult = [uint32]0
        }
        if ($Scenario -eq 'Disabled') { $fixtureState.State = 'Disabled' }
        if ($Scenario -like 'Queued*' -or $Scenario -in @('UnsupportedReceipt', 'StaleReceipt', 'BadHashReceipt', 'CorruptReceipt', 'StaleUnsupportedReceipt', 'BadHashUnsupportedReceipt', 'CoerciveUnsupportedReceipt', 'LegacySuccessReceipt')) {
            $fixtureState.State = 'Queued'
        }
        if ($Scenario -eq 'QueuedCurrentZero') { $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(1) }
        if ($Scenario -eq 'CoerciveTaskResult') { $fixtureState.LastResult = '0' }
        if ($Scenario -in @('Running', 'RunningTimeout')) {
            $fixtureState.State = 'Running'
            $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(1)
            $fixtureState.LastResult = 267009
        }
        $caseReceiptPath = Join-Path $caseRoot 'MemLabs\La57StartupCleanup.json'
        if ($Scenario -in @('QueuedReceipt', 'StaleReceipt', 'BadHashReceipt', 'CorruptReceipt', 'UnsupportedReceipt', 'StaleUnsupportedReceipt', 'BadHashUnsupportedReceipt', 'CoerciveUnsupportedReceipt', 'LegacySuccessReceipt')) {
            $null = New-Item -ItemType Directory -Path (Split-Path $caseReceiptPath -Parent) -Force
            $fixtureReceipt = @{
                SchemaVersion = 1; ExitCode = 0
                UnsupportedPlatform = $false
                BootTimeUtc = $fixtureState.Boot.ToUniversalTime().ToString('o')
                BootTimeUtcTicks = $fixtureState.Boot.ToUniversalTime().Ticks
                ExecutablePath = Join-Path $env:windir 'System32\la57setup.exe'
                ExecutableSha256 = 'FIXTURE-HASH'
            }
            if ($Scenario -in @('UnsupportedReceipt', 'StaleUnsupportedReceipt', 'BadHashUnsupportedReceipt')) {
                $fixtureReceipt.ExitCode = 1
                $fixtureReceipt.UnsupportedPlatform = $true
            }
            if ($Scenario -eq 'CoerciveUnsupportedReceipt') {
                $fixtureReceipt.SchemaVersion = '1'
                $fixtureReceipt.ExitCode = '1'
                $fixtureReceipt.UnsupportedPlatform = 'true'
            }
            if ($Scenario -eq 'LegacySuccessReceipt') {
                $fixtureReceipt.Remove('UnsupportedPlatform')
            }
            if ($Scenario -eq 'StaleReceipt') {
                $fixtureReceipt.BootTimeUtc = $fixtureState.Boot.AddDays(-1).ToUniversalTime().ToString('o')
                $fixtureReceipt.BootTimeUtcTicks = $fixtureState.Boot.AddDays(-1).ToUniversalTime().Ticks
            }
            if ($Scenario -eq 'StaleUnsupportedReceipt') {
                $fixtureReceipt.BootTimeUtc = $fixtureState.Boot.AddDays(-1).ToUniversalTime().ToString('o')
                $fixtureReceipt.BootTimeUtcTicks = $fixtureState.Boot.AddDays(-1).ToUniversalTime().Ticks
            }
            if ($Scenario -eq 'BadHashReceipt') { $fixtureReceipt.ExecutableSha256 = 'OLD-BINARY' }
            if ($Scenario -eq 'BadHashUnsupportedReceipt') { $fixtureReceipt.ExecutableSha256 = 'OLD-BINARY' }
            $fixtureReceipt | ConvertTo-Json | Set-Content -LiteralPath $caseReceiptPath -Encoding UTF8
            if ($Scenario -eq 'CorruptReceipt') { '{invalid' | Set-Content -LiteralPath $caseReceiptPath }
        }
        function Get-ScheduledTask {
            [CmdletBinding()]
            param($TaskName, $TaskPath)
            $fixtureState.Reads++
            if ($Scenario -eq 'Missing') {
                $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
                        [InvalidOperationException]::new('Fixture task is absent.'),
                        'CmdletizationQuery_NotFound', 'ObjectNotFound', $TaskName))
            }
            if ($Scenario -eq 'Denied') { throw 'Fixture task lookup denied.' }
            if ($Scenario -eq 'Running') {
                $fixtureState.ActiveReads++
                if ($fixtureState.ActiveReads -ge 3) {
                    $fixtureState.State = 'Ready'
                    $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(2)
                    $fixtureState.LastResult = 0
                }
            }
            [pscustomobject]@{
                State = $fixtureState.State
                Actions = @([pscustomobject]@{
                        Execute = if ($Scenario -eq 'Modified') { 'C:\unexpected.exe' }
                            else { Join-Path $env:windir 'System32\la57setup.exe' }
                        Arguments = ''
                    })
                Settings = [pscustomobject]@{ AllowDemandStart = $true }
            }
        }
        function Get-ScheduledTaskInfo {
            [CmdletBinding()]
            param($InputObject)
            [pscustomobject]@{ LastRunTime = $fixtureState.LastRun; LastTaskResult = $fixtureState.LastResult }
        }
        function Get-CimInstance {
            [CmdletBinding()]
            param($ClassName, $OperationTimeoutSec)
            [pscustomobject]@{ LastBootUpTime = $fixtureState.Boot }
        }
        function Start-ScheduledTask {
            [CmdletBinding()]
            param($InputObject)
            $fixtureState.TaskStarts++
            throw 'First-boot cleanup must not depend on maintenance-task demand scheduling.'
        }
        function Get-FileHash {
            [CmdletBinding()]
            param($LiteralPath, $Algorithm)
            Assert-True ($LiteralPath -eq (Join-Path $env:windir 'System32\la57setup.exe') -and
                $Algorithm -eq 'SHA256') 'The receipt was not bound to the validated Windows utility.'
            [pscustomobject]@{ Hash = 'FIXTURE-HASH' }
        }
        function Start-Process {
            [CmdletBinding()]
            param($FilePath, $WorkingDirectory, [switch]$NoNewWindow, [switch]$PassThru,
                $RedirectStandardOutput, $RedirectStandardError)
            Assert-True ($FilePath -eq (Join-Path $env:windir 'System32\la57setup.exe') -and
                $PassThru -and $NoNewWindow) 'Cleanup launched an unexpected process or delegated completion.'
            $fixtureState.Starts++
            'native fixture stdout' | Set-Content -LiteralPath $RedirectStandardOutput
            if ($Scenario -eq 'UnsupportedPlatform' -or $Scenario -like '*UnsupportedReceipt') {
                '5-level paging is not supported on this platform. The check for the Windows feature package for 5-level paging has failed.' |
                    Set-Content -LiteralPath $RedirectStandardError
            }
            elseif ($Scenario -eq 'NativeExitOneUnrelated') {
                'native fixture exit 1 without the unsupported-platform diagnostic' |
                    Set-Content -LiteralPath $RedirectStandardError
            }
            else {
                'native fixture stderr' | Set-Content -LiteralPath $RedirectStandardError
            }
            $process = [pscustomobject]@{
                Id = 12345; Handle = [IntPtr]1
                ExitCode = if ($Scenario -eq 'NativeFailed') { 5 }
                    elseif ($Scenario -eq 'UnsupportedPlatform' -or $Scenario -like '*UnsupportedReceipt') { 1 }
                    elseif ($Scenario -eq 'NativeExitOneUnrelated') { 1 } else { 0 }
                State = $fixtureState
            }
            $process | Add-Member ScriptMethod WaitForExit {
                param($Milliseconds)
                if ($null -eq $Milliseconds) { return }
                if ($Milliseconds -le 0 -or $Milliseconds -gt 360000) { throw 'Invalid native wait bound.' }
                return -not $this.State.Timeout
            }
            $process | Add-Member ScriptMethod Refresh {}
            $process | Add-Member ScriptMethod Dispose { $this.State.Disposals++ }
            return $process
        }
        function Start-Sleep {
            param($Seconds)
            $fixtureState.Sleeps++
        }
        function Test-Path {
            [CmdletBinding()]
            param($LiteralPath)
            if ($LiteralPath -like '*Component Based Servicing\RebootPending') {
                return $Scenario -eq 'Reboot'
            }
            return Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath -ErrorAction Stop
        }
        function Stop-ScheduledTask { throw 'Cleanup must not stop servicing.' }
        function Remove-WindowsCapability { throw 'Cleanup must not force a capability-removal policy.' }
        function Restart-Computer { throw 'The guest cleanup helper must not own a reboot.' }

        try {
            $fixtureWarnings = @()
            $output = & ([scriptblock]::Create($SourceText)) -Mode $Mode `
                -WarningVariable fixtureWarnings -WarningAction SilentlyContinue
            if ($Scenario -eq 'Queued' -and $Mode -eq 'Complete') {
                $fixtureState.Retest = & ([scriptblock]::Create($SourceText)) -Mode Test
            }
            [pscustomobject]@{
                Output = $output; Error = $null; State = $fixtureState
                ReceiptExists = Microsoft.PowerShell.Management\Test-Path -LiteralPath $caseReceiptPath
                Warnings = @($fixtureWarnings)
            }
        }
        catch {
            [pscustomobject]@{
                Output = $null; Error = $_.Exception.Message; State = $fixtureState
                ReceiptExists = Microsoft.PowerShell.Management\Test-Path -LiteralPath $caseReceiptPath
            }
        }
        finally {
            $env:ProgramData = $oldProgramData
            if (Microsoft.PowerShell.Management\Test-Path -LiteralPath $caseRoot) {
                Remove-Item -LiteralPath $caseRoot -Recurse -Force
            }
        }
    }
}

foreach ($scenario in @('Complete', 'Missing', 'Disabled', 'QueuedReceipt', 'UnsupportedReceipt', 'UInt32TaskZero', 'LegacySuccessReceipt')) {
    $case = Invoke-La57Fixture -Scenario $scenario -Mode Test
    Assert-True ($case.Output -eq $true -and -not $case.Error -and $case.State.Starts -eq 0) `
        "$scenario did not preserve an already-ready, absent, or disabled Windows task."
}
foreach ($scenario in @('OldSuccess', 'Queued', 'QueuedCurrentZero', 'StaleReceipt', 'BadHashReceipt', 'StaleUnsupportedReceipt', 'BadHashUnsupportedReceipt', 'CoerciveUnsupportedReceipt', 'CoerciveTaskResult')) {
    $case = Invoke-La57Fixture -Scenario $scenario -Mode Test
    Assert-True ($case.Output -eq $false -and $case.State.Starts -eq 0) `
        "$scenario accepted stale scheduler/receipt success or started work during Test."
}
foreach ($scenario in @('OldSuccess', 'Reboot', 'Running', 'Queued', 'QueuedCurrentZero', 'StaleReceipt', 'BadHashReceipt', 'CorruptReceipt', 'UnsupportedPlatform', 'UnsupportedReceipt', 'StaleUnsupportedReceipt', 'BadHashUnsupportedReceipt', 'CoerciveUnsupportedReceipt', 'CoerciveTaskResult', 'UInt32TaskZero', 'LegacySuccessReceipt')) {
    $case = Invoke-La57Fixture -Scenario $scenario
    $expectedStarts = if ($scenario -in @('Running', 'UnsupportedReceipt', 'UInt32TaskZero', 'LegacySuccessReceipt')) { 0 } else { 1 }
    Assert-True (-not $case.Error -and $case.Output.Status -eq 'Completed' -and
        $case.State.Starts -eq $expectedStarts -and $case.State.TaskStarts -eq 0 -and
        $case.Output.RebootRequired -eq ($scenario -eq 'Reboot')) `
        "$scenario did not establish actual Windows completion independently of the maintenance queue."
    if ($expectedStarts -gt 0) {
        $expectedMethod = if ($scenario -in @('UnsupportedPlatform', 'StaleUnsupportedReceipt', 'BadHashUnsupportedReceipt', 'CoerciveUnsupportedReceipt')) { 'UnsupportedPlatform' } else { 'Foreground' }
        $expectedExit = if ($scenario -in @('UnsupportedPlatform', 'StaleUnsupportedReceipt', 'BadHashUnsupportedReceipt', 'CoerciveUnsupportedReceipt')) { 1 } else { 0 }
        Assert-True ($case.Output.CompletionMethod -eq $expectedMethod -and
            $case.Output.ProcessExitCode -eq $expectedExit -and $case.ReceiptExists -and $case.State.Disposals -eq 1) `
            "$scenario did not retain an observed successful process outcome."
    }
    if ($scenario -eq 'UnsupportedReceipt') {
        Assert-True ($case.Output.CompletionMethod -eq 'UnsupportedPlatform' -and
            $case.Output.ProcessExitCode -eq $null -and $case.ReceiptExists -and $case.State.Disposals -eq 0) `
            'A valid unsupported-platform receipt was not accepted for the matching boot and binary.'
    }
    if ($scenario -eq 'LegacySuccessReceipt') {
        Assert-True ($case.Output.CompletionMethod -eq 'Foreground' -and
            $case.Output.ProcessExitCode -eq $null -and $case.ReceiptExists -and $case.State.Disposals -eq 0) `
            'A legacy exit-0 receipt without UnsupportedPlatform was not accepted for the matching boot and binary.'
    }
    if ($scenario -eq 'Queued') {
        Assert-True ($case.State.Retest -eq $true -and $case.State.State -eq 'Queued') `
            'A completed foreground cleanup still depends on the maintenance task leaving its queue.'
    }
    if ($scenario -eq 'CorruptReceipt') {
        Assert-True ($case.Warnings.Count -gt 0) 'Invalid receipt recovery was silently hidden.'
    }
}
foreach ($scenario in @('Denied', 'Modified', 'NativeFailed', 'NativeExitOneUnrelated', 'NativeTimeout', 'RunningTimeout')) {
    $case = Invoke-La57Fixture -Scenario $scenario
    Assert-True ($case.Error -and $null -eq $case.Output) "$scenario was converted into successful Windows readiness."
    if ($scenario -eq 'RunningTimeout') {
        Assert-True ($case.Error -match 'bounded wait' -and $case.State.Reads -eq 181 -and
            $case.State.Starts -eq 0 -and $case.State.Sleeps -eq 180) `
            'An actually running Windows instance was duplicated, stopped, or awaited without a bound.'
    }
    if ($scenario -in @('NativeFailed', 'NativeExitOneUnrelated', 'NativeTimeout')) {
        Assert-True (-not $case.ReceiptExists -and $case.State.Disposals -eq 1) `
            "$scenario published successful completion or failed to release its process handle."
        if ($scenario -eq 'NativeFailed') {
            Assert-True ($case.Error -match 'exited with code 5' -and $case.Error -match 'native fixture stderr') `
                'A real native failure lost its exit code or redirected diagnostic output.'
        }
        if ($scenario -eq 'NativeExitOneUnrelated') {
            Assert-True ($case.Error -match 'exited with code 1' -and $case.Error -match 'native fixture exit 1') `
                'An unrelated native exit 1 was accepted as the unsupported-platform result.'
        }
    }
}

$cleanupTokens = $null; $cleanupErrors = $null
$cleanupAst = [Management.Automation.Language.Parser]::ParseInput($cleanupSource, [ref]$cleanupTokens, [ref]$cleanupErrors)
Assert-True ($cleanupErrors.Count -eq 0) 'The shared cleanup helper has parser errors.'
$nativeDefinition = @($cleanupAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Invoke-La57CleanupProcess'
        }, $true))
Assert-True ($nativeDefinition.Count -eq 1) 'Expected one native cleanup process adapter.'
. ([scriptblock]::Create($nativeDefinition[0].Extent.Text))
$nativeFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) "memlabs-la57-native-$([guid]::NewGuid().ToString('N'))"
try {
    $null = New-Item -ItemType Directory -Path $nativeFixtureRoot -Force
    $compiler = "`$ErrorActionPreference = 'Stop'`n"
    foreach ($exitCode in @(0, 5)) {
        $executablePath = Join-Path $nativeFixtureRoot "OwnedNative$exitCode.exe"
        $escapedPath = $executablePath.Replace("'", "''")
        $compiler += "Add-Type -OutputType ConsoleApplication -OutputAssembly '$escapedPath' -TypeDefinition 'public static class OwnedNative$exitCode { public static int Main() { System.Console.WriteLine(`"owned native fixture`"); return $exitCode; } }'`n"
    }
    $encodedCompiler = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($compiler))
    & (Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe') `
        -NoLogo -NoProfile -NonInteractive -EncodedCommand $encodedCompiler
    Assert-True ($LASTEXITCODE -eq 0) 'Could not compile the owned native-process fixtures.'
    $nativeResult = Invoke-La57CleanupProcess -ExecutablePath (Join-Path $nativeFixtureRoot 'OwnedNative0.exe') `
        -LogDirectory (Join-Path $nativeFixtureRoot 'SuccessLogs') -TimeoutMilliseconds 15000
    Assert-True ($nativeResult.ExitCode -eq 0 -and $nativeResult.ProcessId -gt 0) `
        'The actual process API did not return observed native completion and exit status.'
    $nativeFailure = $null
    try {
        $null = Invoke-La57CleanupProcess -ExecutablePath (Join-Path $nativeFixtureRoot 'OwnedNative5.exe') `
            -LogDirectory (Join-Path $nativeFixtureRoot 'FailureLogs') -TimeoutMilliseconds 15000
    }
    catch { $nativeFailure = $_.Exception.Message }
    Assert-True ($nativeFailure -match 'exited with code 5' -and $nativeFailure -match 'owned native fixture') `
        'The actual native-process failure lost its exit code or captured output.'
}
finally {
    if (Test-Path -LiteralPath $nativeFixtureRoot) { Remove-Item -LiteralPath $nativeFixtureRoot -Recurse -Force }
}

$commonPath = Join-Path $root 'common\Common.ScriptBlocks.ps1'
$tokens = $null; $errors = $null
$commonAst = [Management.Automation.Language.Parser]::ParseFile($commonPath, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'Common.ScriptBlocks.ps1 has parser errors.'
$preparation = @($commonAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Invoke-MemLabsWindowsStartupPreparation'
        }, $true))
Assert-True ($preparation.Count -eq 1) 'Expected one shared early Windows preparation function.'
. ([scriptblock]::Create($preparation[0].Extent.Text))
function Invoke-StartupPreparationFixture {
    param([Parameter(Mandatory)][string]$Scenario)

    & {
        $fixtureState = @{ Calls = 0; Restarts = 0; Failures = [Collections.Generic.List[string]]::new() }
        function Invoke-VmCommand {
            param($VmName, $VmDomainName, [switch]$AsJob, $TimeoutSeconds, [switch]$FailOnRemoteError,
                [switch]$SuppressLog, $DisplayName, $ScriptBlock, $ArgumentList)
            $fixtureState.Calls++
            Assert-True ($AsJob -and $TimeoutSeconds -eq 420 -and $FailOnRemoteError -and
                $ArgumentList -eq 'Complete') 'Early cleanup was not dispatched with bounded guest transport.'
            [pscustomobject]@{
                ScriptBlockFailed = $Scenario -eq 'RemoteFailure'
                ErrorDetails = if ($Scenario -eq 'RemoteFailure') { @('Fixture remote failure.') } else { @() }
                ScriptBlockOutput = [pscustomobject]@{
                    Status = 'Completed'; LastTaskResult = 0
                    CompletionMethod = 'Foreground'; ProcessExitCode = 0
                    RebootRequired = if ($Scenario -eq 'Malformed') { 'false' }
                        else { $Scenario -in @('Reboot', 'Persistent', 'RestartFailure') -and
                            ($fixtureState.Calls -eq 1 -or $Scenario -eq 'Persistent') }
                }
            }
        }
        function Write-Log {
            param($Message, [switch]$Failure, [switch]$LogOnly)
            if ($Failure) { $fixtureState.Failures.Add("$Message") }
        }
        function Restart-VM2Smart {
            param($Name, $Reason)
            $fixtureState.Restarts++
            return $Scenario -ne 'RestartFailure'
        }
        function Wait-ForVM {
            param($VmName, $VmDomainName, $PathToVerify)
            return $true
        }
        function Wait-MemLabsWindowsClientSetup {
            param($VmName, $VmDomainName)
            return $true
        }
        $preparationResult = Invoke-MemLabsWindowsStartupPreparation -VmName NODE1 -VmDomainName example.test -RootPath $root
        [pscustomobject]@{ Success = $preparationResult.Success; Error = $preparationResult.Error; State = $fixtureState }
    }
}
$case = Invoke-StartupPreparationFixture -Scenario Ready
Assert-True ($case.Success -eq $true -and $case.State.Calls -eq 1 -and $case.State.Restarts -eq 0) `
    'Healthy first-boot preparation introduced an unconditional restart.'
$case = Invoke-StartupPreparationFixture -Scenario Reboot
Assert-True ($case.Success -eq $true -and $case.State.Calls -eq 2 -and $case.State.Restarts -eq 1) `
    'Early preparation did not honor and recheck a single proven servicing reboot.'
foreach ($scenario in @('Persistent', 'RemoteFailure', 'Malformed', 'RestartFailure')) {
    $case = Invoke-StartupPreparationFixture -Scenario $scenario
    Assert-True ($case.Success -eq $false -and $case.State.Restarts -le 1 -and $case.State.Failures.Count -gt 0) `
        "$scenario was reported ready or entered an unbounded restart loop."
    Assert-True (-not [string]::IsNullOrWhiteSpace($case.Error)) "$scenario lost its caller-visible failure detail."
}
$case = Invoke-StartupPreparationFixture -Scenario RemoteFailure
Assert-True ($case.Error -match 'Fixture remote failure') 'The preparation result discarded the underlying guest error.'
$startupFailureGuard = @($commonAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text.Contains('$startupPreparation.Success -isnot [bool]')
        }, $true))
Assert-True ($startupFailureGuard.Count -eq 1) 'Expected one Phase1 startup-failure presentation boundary.'
& {
    $fixtureMessages = [Collections.Generic.List[string]]::new()
    $startupPreparation = [pscustomobject]@{ Success = $false; Error = 'Observed native fixture detail.' }
    $currentItem = [pscustomobject]@{ vmName = 'NODE1' }
    $Phase = 1
    function Write-Log {
        param($Message, [switch]$Failure, [switch]$OutputStream)
        Assert-True ($Failure -and $OutputStream) 'The underlying startup failure was not sent to the human-visible stream.'
        $fixtureMessages.Add("$Message")
    }
    . ([scriptblock]::Create("function Invoke-SourceStartupFailureGuard {`n$($startupFailureGuard[0].Extent.Text)`n}"))
    Invoke-SourceStartupFailureGuard
    Assert-True ($fixtureMessages.Count -eq 1 -and $fixtureMessages[0] -match 'Observed native fixture detail') `
        'Phase1 still displayed only a generic failure instead of the actual cause.'
}
$earlyCalls = @($commonAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Invoke-MemLabsWindowsStartupPreparation'
        }, $true))
Assert-True ($earlyCalls.Count -eq 1) 'Expected one first-boot Windows preparation call.'
$earlyGuard = $earlyCalls[0].Parent
while ($earlyGuard -and $earlyGuard -isnot [Management.Automation.Language.IfStatementAst]) {
    $earlyGuard = $earlyGuard.Parent
}
Assert-True ($earlyGuard -and $earlyGuard.Extent.Text -match '-not \$Migrate' -and
    $earlyGuard.Extent.Text -match 'AADClient') `
    'Early Windows cleanup is not gated away from migration and AAD OOBE preparation.'

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $root 'DSC\DSC.zip'))
try {
    $entry = $zip.GetEntry('ComputerManagementDsc\DSCResources\DSC_PendingReboot\DSC_PendingReboot.psm1')
    if (-not $entry) { throw 'PendingReboot is not included in the shipped guest modules.' }
    $reader = [IO.StreamReader]::new($entry.Open())
    try { $source = $reader.ReadToEnd() } finally { $reader.Dispose() }
}
finally { $zip.Dispose() }
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Bundled PendingReboot resource has parser errors.' }
foreach ($functionName in @('Test-TargetResource', 'Set-TargetResource')) {
    $definition = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
            }, $true))
    Assert-True ($definition.Count -eq 1) "Cannot import the bundled $functionName implementation."
    . ([scriptblock]::Create($definition[0].Extent.Text))
}
$script:localizedData = @{
    TestingPendingRebootStateMessage = 'Testing {0}'
    SettingPendingRebootStateMessage = 'Setting {0}'
}
$script:Pending = $true
function Get-PendingRebootState {
    [CmdletBinding()]
    param($Name, $SkipComponentBasedServicing, $SkipWindowsUpdate, $SkipPendingFileRename,
        $SkipPendingComputerRename, $SkipCcmClientSDK)
    @{ RebootRequired = $script:Pending -and -not $SkipComponentBasedServicing }
}

$global:DSCMachineStatus = 0
Assert-True (-not (Test-TargetResource -Name $name)) 'Pending CBS servicing was treated as setup-ready.'
Set-TargetResource -Name $name
Assert-True ($global:DSCMachineStatus -eq 1) 'The bundled gate did not request an LCM-owned reboot.'
$script:Pending = $false
$global:DSCMachineStatus = 0
Assert-True (Test-TargetResource -Name $name) 'The gate did not clear after servicing completed.'
Set-TargetResource -Name $name
Assert-True ($global:DSCMachineStatus -eq 0) 'A healthy node was unnecessarily rebooted.'

if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $fixtureRoot = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ("memlabs-reboot-gate-" + [guid]::NewGuid().ToString('N'))))
    $moduleRoot = Join-Path $fixtureRoot 'Modules'
    $oldModulePath = $env:PSModulePath
    try {
        [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $root 'DSC\DSC.zip'), $moduleRoot)
        $env:PSModulePath = "$moduleRoot;$(Join-Path $PSHOME 'Modules')"
        $configurationTemplate = @'
configuration MemLabsRebootGateFixture {
    Import-DscResource -ModuleName PSDesiredStateConfiguration -Name Script
    Import-DscResource -ModuleName ComputerManagementDsc -Name PendingReboot
    Node localhost {
        Script Prerequisites {
            GetScript = { @{ Result = 'fixture' } }
            TestScript = { $true }
            SetScript = {}
        }
        $nextDepend = '[Script]Prerequisites'
        Script CompleteWindowsStartupCleanup {
__STARTUP_BODY__
        }
        $nextDepend = '[Script]CompleteWindowsStartupCleanup'
        PendingReboot __GATE__ {
__BODY__
        }
    }
}
'@
        foreach ($fixture in $gateFixtures) {
            $configuration = $configurationTemplate.Replace('__STARTUP_BODY__', $fixture.StartupBody)
            $configuration = $configuration.Replace('__GATE__', $fixture.GateName).Replace('__BODY__', $fixture.GateBody)
            . ([scriptblock]::Create($configuration))
            $mofPath = Join-Path $fixtureRoot "Mof-$($fixture.Label)"
            $null = MemLabsRebootGateFixture -OutputPath $mofPath
            $mof = [IO.File]::ReadAllText((Join-Path $mofPath 'localhost.mof'))
            Assert-True ($mof -match ('ResourceID\s*=\s*"\[PendingReboot\]' + $fixture.GateName + '"') -and
                $mof -match 'DependsOn\s*=\s*\{\s*"\[Script\]CompleteWindowsStartupCleanup"\s*\}' -and
                $mof -match 'ResourceID\s*=\s*"\[Script\]CompleteWindowsStartupCleanup"') `
                "$($fixture.Label) did not compile with its shipped startup/reboot dependency."
        }
    }
    finally {
        $env:PSModulePath = $oldModulePath
        if (Test-Path -LiteralPath $fixtureRoot) { Remove-Item -LiteralPath $fixtureRoot -Recurse -Force }
    }
}

Write-Host 'PASS -- queued maintenance is completed through observed foreground exit/current-boot proof; native process APIs, visible failures, required-reboot rechecks and all Phase8 producer MOF chains are verified.'
