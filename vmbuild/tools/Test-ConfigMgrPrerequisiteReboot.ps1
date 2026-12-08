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
        Assert-True ($afterGate -match '(?s)^\s*WriteStatus Complete\s*\{\s*DependsOn\s*=\s*\$nextDepend') `
            'Standalone WSUS completion does not depend on its servicing gate.'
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
    param([Parameter(Mandatory)][string]$Scenario, [string]$Mode = 'Complete')

    & {
        $fixtureState = @{
            Starts = 0; Reads = 0; ActiveReads = 0; Sleeps = 0
            State = 'Ready'; LastResult = 0; Boot = [datetime]'2026-12-07T10:00:00'
            LastRun = [datetime]'2026-12-07T09:00:00'
        }
        if ($Scenario -eq 'Complete') { $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(1) }
        if ($Scenario -eq 'Disabled') { $fixtureState.State = 'Disabled' }
        if ($Scenario -eq 'Running') {
            $fixtureState.State = 'Running'
            $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(1)
            $fixtureState.LastResult = 267009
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
            if (($fixtureState.Starts -gt 0 -or $Scenario -eq 'Running') -and
                $Scenario -notin @('Timeout', 'NeverStarts')) {
                $fixtureState.ActiveReads++
                if ($fixtureState.ActiveReads -ge 3) {
                    $fixtureState.State = 'Ready'
                    $fixtureState.LastRun = $fixtureState.Boot.AddMinutes(2)
                    $fixtureState.LastResult = if ($Scenario -eq 'Failed') { 5 } else { 0 }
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
            $fixtureState.Starts++
            if ($Scenario -ne 'NeverStarts') {
                $fixtureState.State = 'Running'
                $fixtureState.LastResult = 267009
            }
        }
        function Start-Sleep {
            param($Seconds)
            $fixtureState.Sleeps++
        }
        function Test-Path {
            [CmdletBinding()]
            param($LiteralPath)
            if ($LiteralPath -notlike '*Component Based Servicing\RebootPending') {
                throw "Unexpected registry probe: $LiteralPath"
            }
            return $Scenario -eq 'Reboot'
        }
        function Stop-ScheduledTask { throw 'Cleanup must not stop servicing.' }
        function Remove-WindowsCapability { throw 'Cleanup must not force a capability-removal policy.' }
        function Restart-Computer { throw 'The guest cleanup helper must not own a reboot.' }

        try {
            $output = & ([scriptblock]::Create($cleanupSource)) -Mode $Mode
            [pscustomobject]@{ Output = $output; Error = $null; State = $fixtureState }
        }
        catch { [pscustomobject]@{ Output = $null; Error = $_.Exception.Message; State = $fixtureState } }
    }
}

foreach ($scenario in @('Complete', 'Missing', 'Disabled')) {
    $case = Invoke-La57Fixture -Scenario $scenario -Mode Test
    Assert-True ($case.Output -eq $true -and -not $case.Error -and $case.State.Starts -eq 0) `
        "$scenario did not preserve an already-ready, absent, or disabled Windows task."
}
$case = Invoke-La57Fixture -Scenario OldSuccess -Mode Test
Assert-True ($case.Output -eq $false -and $case.State.Starts -eq 0) `
    'A successful task result from an earlier boot was accepted, or a Test operation started maintenance.'
foreach ($scenario in @('OldSuccess', 'Reboot', 'Running')) {
    $case = Invoke-La57Fixture -Scenario $scenario
    $expectedStarts = if ($scenario -eq 'Running') { 0 } else { 1 }
    Assert-True (-not $case.Error -and $case.Output.Status -eq 'Completed' -and
        $case.State.Starts -eq $expectedStarts -and $case.Output.RebootRequired -eq ($scenario -eq 'Reboot')) `
        "$scenario did not wait for successful current-boot cleanup and report its real reboot requirement."
}
foreach ($scenario in @('Denied', 'Modified', 'Failed', 'Timeout', 'NeverStarts')) {
    $case = Invoke-La57Fixture -Scenario $scenario
    Assert-True ($case.Error -and $null -eq $case.Output) "$scenario was converted into successful Windows readiness."
    if ($scenario -in @('Timeout', 'NeverStarts')) {
        Assert-True ($case.Error -match 'bounded wait' -and $case.State.Reads -eq 181 -and
            $case.State.Starts -eq 1 -and $case.State.Sleeps -eq 179) `
            "$scenario was not bounded or accepted stale task success before the requested cleanup ran."
    }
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
        $success = Invoke-MemLabsWindowsStartupPreparation -VmName NODE1 -VmDomainName example.test -RootPath $root
        [pscustomobject]@{ Success = $success; State = $fixtureState }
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

Write-Host 'PASS -- early Windows cleanup is bounded and hardware-aware; Phase8 site servers, SiteSystem and WSUS producers gate required servicing reboots before consumer waits or completion.'
