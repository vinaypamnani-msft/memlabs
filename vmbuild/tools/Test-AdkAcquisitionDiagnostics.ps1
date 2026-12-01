<#
.SYNOPSIS
    Exercises interrupted ADK evidence capture without remoting or changing host settings.
#>
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$helperPath = Join-Path $RootPath 'common\Common.AdkDiagnostics.ps1'
. $helperPath
$script:Assertions = 0
function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ("$Expected" -ne "$Actual") { throw "${Message}: expected '$Expected', got '$Actual'." }
    $script:Assertions++
    Write-Host "PASS $Message"
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('adk-evidence-' + [guid]::NewGuid().ToString('N'))
$guestDsc = Join-Path $work 'guest-dsc'
$guestInstallers = Join-Path $work 'guest-installers'
$hostLogs = Join-Path $work 'host-logs'
$adkLogs = Join-Path $guestDsc 'ADKSetupLogs'
New-Item -ItemType Directory -Path $guestDsc, $guestInstallers, $hostLogs, $adkLogs | Out-Null
$script:Common = [pscustomobject]@{ LogPath = Join-Path $hostLogs 'VMBuild.fixture.log' }
$script:Mode = 'Normal'
$script:NativeExit = 0
$script:Calls = [Collections.Generic.List[object]]::new()
$script:Messages = [Collections.Generic.List[string]]::new()
$script:LastGuestEvidenceJson = ''

function Write-Log {
    param([string]$Message, [switch]$Warning)
    $script:Messages.Add("$Warning $Message")
}
function Protect-MemLabsLogText {
    param([string]$Text)
    $Text.Replace('known-admin-secret', '[REDACTED]')
}
function Test-Path {
    [CmdletBinding()]
    param([string]$LiteralPath, [string]$Path, [string]$PathType)
    $target = if ($LiteralPath) { $LiteralPath } else { $Path }
    if ($target -match '^(?:HKLM:|Registry::)') { return $true }
    Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
}
function Get-ItemProperty {
    [CmdletBinding()]
    param([string]$LiteralPath)
    if ($LiteralPath -notmatch '^(?:HKLM:|Registry::)') { throw "Unexpected registry fixture: $LiteralPath" }
    [pscustomobject]@{ ProxyEnable = 1; ProxyServer = 'http://fixture:proxy-secret@proxy.example:3128'; ProxySettingsPerUser = 0 }
}
function Get-Item {
    [CmdletBinding()]
    param([string]$LiteralPath)
    if ($script:Mode -eq 'DscDiscovery' -and $LiteralPath -eq (Join-Path $guestDsc 'DSC_Log.log')) {
        throw 'fixture DSC file disappeared'
    }
    Microsoft.PowerShell.Management\Get-Item @PSBoundParameters
}
function Get-ChildItem {
    [CmdletBinding()]
    param([string]$LiteralPath, [string]$Filter, [switch]$File)
    if ($script:Mode -eq 'AdkDiscovery' -and $LiteralPath -eq $adkLogs) {
        throw 'fixture ADK directory enumeration failed'
    }
    Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters
}
function netsh.exe {
    $global:LASTEXITCODE = $script:NativeExit
    'Proxy Server(s): http://fixture:proxy-secret@proxy.example:3128'
}
function Invoke-VmCommand {
    param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, [switch]$AsJob,
        [int]$TimeoutSeconds, [int]$SessionMaxRetries, [switch]$SuppressLog, $DisplayName)
    $script:Calls.Add([pscustomobject]@{
            VmName = $VmName; Domain = $VmDomainName; AsJob = $AsJob.IsPresent
            Timeout = $TimeoutSeconds; Retries = $SessionMaxRetries; Arguments = $ArgumentList
            SuppressLog = $SuppressLog.IsPresent; DisplayName = $DisplayName
        })
    if ($script:Mode -eq 'Throw') { throw 'fixture transport exception' }
    if ($script:Mode -eq 'Timeout') {
        return [pscustomobject]@{ ScriptBlockFailed = $true; ScriptBlockOutput = $null; TimedOut = $true; ErrorDetails = @('fixture timeout') }
    }
    $evidence = & $ScriptBlock $guestDsc $guestInstallers
    $script:LastGuestEvidenceJson = $evidence | ConvertTo-Json -Depth 12
    [pscustomobject]@{ ScriptBlockFailed = $false; ScriptBlockOutput = $evidence; TimedOut = $false }
}

try {
    $adkExe = Join-Path $guestInstallers 'adksetup.exe'
    [IO.File]::WriteAllText($adkExe, 'fixture bootstrapper')
    [IO.File]::WriteAllText((Join-Path $guestDsc 'DSC_Log.log'), 'current DSC evidence known-admin-secret')
    [IO.File]::WriteAllText((Join-Path $adkLogs 'adksetup-winpe.log'),
        'native failure https://fixture:proxy-secret@download.example/file?sig=sas-secret&sv=1')
    $oldLog = Join-Path $adkLogs 'old.log'
    [IO.File]::WriteAllText($oldLog, 'old-run evidence')
    (Get-Item -LiteralPath $oldLog).LastWriteTime = (Get-Date).AddHours(-9)

    $output = @(Save-AdkAcquisitionDiagnosticsFromVm -VmName 'ADK-OK' -DomainName 'example.test')
    Assert-Equal 1 $output.Count 'collector emits one Boolean, not log objects'
    Assert-Equal $true $output[0] 'available evidence is collected'
    $manifestPath = (Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-OK-*-AdkAcquisition.json').FullName
    $text = Get-Content -LiteralPath $manifestPath -Raw
    $manifest = $text | ConvertFrom-Json
    Assert-Equal 'Collected' $manifest.CaptureStatus 'manifest distinguishes capture from installation success'
    Assert-Equal 3 @($manifest.Evidence.Bootstrappers).Count 'both WinPE filename conventions are inventoried'
    Assert-Equal ((Get-FileHash -LiteralPath $adkExe -Algorithm SHA256).Hash) $manifest.Evidence.Bootstrappers[0].SHA256 'actual bootstrapper bytes are hashed'
    Assert-Equal $false $manifest.Evidence.Bootstrappers[1].Exists 'missing bootstrapper is explicit'
    Assert-Equal 1 $manifest.Evidence.Sources.RecentAdkLogCount 'old-run ADK logs are excluded'
    Assert-Equal $true ($manifest.Evidence.CollectionContext -match 'not an effective') 'proxy collection does not claim connectivity validation'
    Assert-Equal 0 $manifest.Evidence.Proxy.WinHttp.ExitCode 'native proxy exit code is retained'
    Assert-Equal 4 @($manifest.Evidence.Proxy.Registry).Count 'machine, 32-bit, policy and SYSTEM keys are captured'
    Assert-Equal $false ($text -match 'proxy-secret|sas-secret|known-admin-secret') 'manifest excludes proxy, SAS and known admin secrets'
    Assert-Equal $true @($manifest.Evidence.Artifacts | Where-Object Name -eq 'DSC_Log.log')[0].Redacted 'host-side credential redaction is reflected in the manifest'
    $captured = @(Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-OK-*.log')
    Assert-Equal 2 $captured.Count 'current DSC and native ADK logs reach the host'
    Assert-Equal $false ((($captured | Get-Content -Raw) -join "`n") -match 'proxy-secret|sas-secret|known-admin-secret') 'saved logs are redacted'
    Assert-Equal $true $script:Calls[0].AsJob 'guest read uses a bounded remote job'
    Assert-Equal 15 $script:Calls[0].Timeout 'normal remote capture timeout is fifteen seconds'
    Assert-Equal 1 $script:Calls[0].Retries 'capture does not run the default session retry ladder'

    $helperAst = [Management.Automation.Language.Parser]::ParseFile($helperPath, [ref]$null, [ref]$null)
    $protectAssignments = @($helperAst.FindAll({
                param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq '$protect'
            }, $true))
    if ($protectAssignments.Count -ne 1) { throw 'Expected one shipped guest sanitizer.' }
    $sanitize = & ([scriptblock]::Create($protectAssignments[0].Right.Extent.Text))
    $credentialCases = @(
        'https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file',
        ' https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file',
        "'https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file'",
        '"https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file"',
        "DownloadUrl='https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file'",
        'DownloadUrl="https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file"',
        '<Url>https://USERIDENTITY:CREDPREFIX;CREDSUFFIX@proxy.example/file</Url>',
        '{"Proxy":"https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file"}',
        'http=USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example:3128',
        'http=USERIDENTITY:CREDPREFIX;CREDSUFFIX@proxy.example:3128;https=USERIDENTITY:CREDPREFIX=CREDSUFFIX@other.example:3128',
        'http=https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example;https=USERIDENTITY:CREDPREFIX=CREDSUFFIX@other.example',
        'socks5://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example:1080',
        'https://USERIDENTITY:CREDPREFIX@CREDSUFFIX@proxy.example/file'
    )
    foreach ($inputText in $credentialCases) {
        $safe = & $sanitize $inputText
        Assert-Equal $false ($safe -match 'USERIDENTITY|CREDPREFIX|CREDSUFFIX') 'shipped sanitizer removes complete userinfo across URI and bare forms'
    }
    $publicUrl = 'https://download.example/file?version=1'
    Assert-Equal $publicUrl (& $sanitize $publicUrl) 'URLs without credentials are unchanged'
    $jsonControl = '{"Proxy":"https://USERIDENTITY:CREDPREFIX=CREDSUFFIX@proxy.example/file"}'
    $sanitizedJson = (& $sanitize $jsonControl) | ConvertFrom-Json
    Assert-Equal '[REDACTED]' $sanitizedJson.Proxy 'quoted JSON URI remains valid JSON with its sensitive value withheld'
    [IO.File]::WriteAllText((Join-Path $adkLogs 'redaction.log'), ($credentialCases -join "`r`n"))
    $null = Save-AdkAcquisitionDiagnosticsFromVm -VmName 'ADK-REDACT' -DomainName 'example.test'
    Assert-Equal $false ($script:LastGuestEvidenceJson -match 'USERIDENTITY|CREDPREFIX|CREDSUFFIX') 'guest response contains no credential fragments'
    $savedRedaction = (Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-REDACT-*-redaction.log').FullName
    Assert-Equal $false ((Get-Content -LiteralPath $savedRedaction -Raw) -match 'USERIDENTITY|CREDPREFIX|CREDSUFFIX') 'persisted diagnostic log contains no credential fragments'

    $keys = @('sig', 'signature', 'token', 'password', 'passwd', 'secret', 'access_token', 'client_secret')
    $wrappers = @('{0}', ' {0}', "'{0}'", '"{0}"', "DownloadUrl='{0}'",
        'DownloadUrl="{0}"', '<Url>{0}</Url>', '{{"Proxy":"{0}"}}')
    $cases = [Collections.Generic.List[string]]::new()
    foreach ($scheme in @('http', 'https', 'socks4', 'socks5', 'socks5h', 'ftp')) {
        foreach ($delimiter in @('!', '$', '&', "'", '(', ')', '*', '+', ',', ';', '=', ':')) {
            $uri = "${scheme}://USERIDENTITY:CREDPREFIX${delimiter}CREDSUFFIX@proxy.example/file"
            foreach ($wrapper in $wrappers) { $cases.Add(($wrapper -f $uri)) }
        }
        foreach ($key in $keys) {
            $uri = "${scheme}://USERIDENTITY:CREDPREFIX&${key}=CREDSUFFIX@proxy.example/file"
            foreach ($wrapper in $wrappers) { $cases.Add(($wrapper -f $uri)) }
        }
    }
    foreach ($key in $keys) {
        foreach ($delimiter in @('!', '$', "'", '(', ')', '*', '+', ',', ';', '=', ':', '/', '?', '@')) {
            $uri = "https://download.example/file?${key}=CREDPREFIX${delimiter}CREDSUFFIX&sv=1"
            foreach ($wrapper in $wrappers) { $cases.Add(($wrapper -f $uri)) }
        }
    }
    foreach ($inputText in @(
            '{"Proxy":"https://USERIDENTITY:CREDPREFIX%3DCREDSUFFIX\u0040proxy.example"}',
            '{"Proxy":"https://download.example/file?client\u005Fsecret=CREDPREFIX''CREDSUFFIX"}',
            'https%3A%2F%2FUSERIDENTITY%3ACREDPREFIX%26token%3DCREDSUFFIX%40proxy.example'
        )) { $cases.Add($inputText) }
    $leaks = [Collections.Generic.List[int]]::new()
    for ($index = 0; $index -lt $cases.Count; $index++) {
        $safe = & $sanitize $cases[$index]
        if ($safe -match 'USERIDENTITY|CREDPREFIX|CREDSUFFIX') { $leaks.Add($index) }
    }
    Assert-Equal 0 $leaks.Count "userinfo/query delimiter equivalence class has no credential fragments ($($cases.Count) cases)"
    $publicJson = '{"Proxy":"https://download.example/file?version=1","Enabled":true}'
    Assert-Equal $publicJson (& $sanitize $publicJson) 'ordinary JSON evidence is unchanged'
    $queryJson = '{"Proxy":"https://download.example/file?client_secret=CREDPREFIX''CREDSUFFIX&sv=1"}'
    Assert-Equal '[REDACTED]' ((& $sanitize $queryJson) | ConvertFrom-Json).Proxy 'apostrophe-bearing signed query stays valid JSON without fragments'
    $persistedCases = [Collections.Generic.List[string]]::new()
    foreach ($key in $keys) {
        $persistedCases.Add("https://USERIDENTITY:CREDPREFIX&${key}=CREDSUFFIX@proxy.example/file")
        $persistedCases.Add("https://download.example/file?${key}=CREDPREFIX'CREDSUFFIX&sv=1")
    }
    [IO.File]::WriteAllText((Join-Path $adkLogs 'query-redaction.log'), ($persistedCases -join "`r`n"))
    $null = Save-AdkAcquisitionDiagnosticsFromVm -VmName 'ADK-QUERY' -DomainName 'example.test'
    Assert-Equal $false ($script:LastGuestEvidenceJson -match 'USERIDENTITY|CREDPREFIX|CREDSUFFIX') 'userinfo/query collision fragments do not leave the guest'
    $savedQuery = (Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-QUERY-*-query-redaction.log').FullName
    Assert-Equal $false ((Get-Content -LiteralPath $savedQuery -Raw) -match 'USERIDENTITY|CREDPREFIX|CREDSUFFIX') 'userinfo/query collision fragments do not reach persisted logs'
    $queryManifest = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-QUERY-*-AdkAcquisition.json').FullName -Raw | ConvertFrom-Json
    Assert-Equal $true @($queryManifest.Evidence.Artifacts | Where-Object Name -eq 'query-redaction.log')[0].ContentWithheld 'ambiguous sensitive log content is explicitly marked withheld'

    $longAmbiguous = 'HEAD' + ('x' * 400000) + ' contact@example.test'
    $redactionWatch = [Diagnostics.Stopwatch]::StartNew()
    $withheld = & $sanitize $longAmbiguous
    $redactionWatch.Stop()
    Assert-Equal $true ($redactionWatch.Elapsed.TotalSeconds -lt 10) 'large ambiguous records are withheld without unbounded matching'
    Assert-Equal $true $withheld.StartsWith('[REDACTED:') 'ambiguous credential-like records are withheld whole'
    [IO.File]::WriteAllText((Join-Path $adkLogs 'large.log'), ('HEAD-CONTROL' + ('x' * 400000) + 'TAIL-CONTROL https://fixture:proxy-secret@proxy.example/file'))
    $largeWatch = [Diagnostics.Stopwatch]::StartNew()
    $null = Save-AdkAcquisitionDiagnosticsFromVm -VmName 'ADK-LARGE' -DomainName 'example.test'
    $largeWatch.Stop()
    Assert-Equal $true ($largeWatch.Elapsed.TotalSeconds -lt 10) 'large single-line logs do not stall diagnostic redaction'
    $large = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-LARGE-*-large.log').FullName -Raw
    Assert-Equal $true ($large.Length -le 262144) 'large log output is bounded'
    Assert-Equal $true ($large -match 'HEAD-CONTROL' -and $large -match 'TAIL-CONTROL') 'large logs retain bootstrapper headers and terminal evidence'
    $largeManifest = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-LARGE-*-AdkAcquisition.json').FullName -Raw | ConvertFrom-Json
    Assert-Equal $true @($largeManifest.Evidence.Artifacts | Where-Object Name -eq 'large.log')[0].Truncated 'truncation is recorded'

    $script:NativeExit = 5
    $null = Save-AdkAcquisitionDiagnosticsFromVm -VmName 'ADK-PROXY' -DomainName 'example.test'
    $partial = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $hostLogs -Filter 'ADK-PROXY-*-AdkAcquisition.json').FullName -Raw | ConvertFrom-Json
    Assert-Equal 'Partial' $partial.CaptureStatus 'a failed proxy probe is not presented as complete evidence'
    $script:NativeExit = 0
    foreach ($mode in @('Timeout', 'Throw')) {
        $script:Mode = $mode
        $ok = Save-AdkAcquisitionDiagnosticsFromVm -VmName "ADK-$mode" -DomainName 'example.test'
        Assert-Equal $false $ok "$mode remains an explicit collection failure"
        $failure = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $hostLogs -Filter "ADK-$mode-*-AdkAcquisition.json").FullName -Raw | ConvertFrom-Json
        Assert-Equal 'Unavailable' $failure.CaptureStatus "$mode writes a host-visible failure manifest"
        Assert-Equal $true (@($failure.Errors).Count -gt 0) "$mode retains its reason"
    }
    $script:Mode = 'Normal'
    foreach ($mode in @('DscDiscovery', 'AdkDiscovery')) {
        $script:Mode = $mode
        $null = Save-AdkAcquisitionDiagnosticsFromVm -VmName "ADK-$mode" -DomainName 'example.test'
        $partial = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $hostLogs -Filter "ADK-$mode-*-AdkAcquisition.json").FullName -Raw | ConvertFrom-Json
        Assert-Equal 'Partial' $partial.CaptureStatus "$mode preserves partial evidence"
        Assert-Equal ((Get-FileHash -LiteralPath $adkExe -Algorithm SHA256).Hash) $partial.Evidence.Bootstrappers[0].SHA256 "$mode retains bootstrapper identity"
        Assert-Equal 0 $partial.Evidence.Proxy.WinHttp.ExitCode "$mode retains proxy evidence"
        $unaffected = if ($mode -eq 'DscDiscovery') { 'adksetup-winpe.log' } else { 'DSC_Log.log' }
        Assert-Equal 1 @(Get-ChildItem -LiteralPath $hostLogs -Filter "ADK-$mode-*-$unaffected").Count "$mode retains the unaffected log"
    }
    $script:Mode = 'Normal'
    $config = [pscustomobject]@{
        vmOptions = [pscustomobject]@{ domainName = 'example.test' }
        virtualMachines = @(
            [pscustomobject]@{ vmName = 'VISIBLE-CAS'; role = 'CAS'; hidden = $false }
            [pscustomobject]@{ vmName = 'HIDDEN-PRI'; role = 'Primary'; hidden = $true }
            [pscustomobject]@{ vmName = 'CLIENT'; role = 'DomainMember' }
            [pscustomobject]@{ vmName = 'VISIBLE-PROVIDER'; role = 'SiteSystem'; InstallSMSProv = $true }
        )
    }
    $script:Calls.Clear()
    Save-InterruptedAdkDiagnostics -DeployConfig $config
    Assert-Equal 'VISIBLE-CAS,VISIBLE-PROVIDER' ($script:Calls.VmName -join ',') 'interruption targets only selected ADK-dependent VMs'

    $launcher = Join-Path $RootPath 'New-Lab.ps1'
    $launcherAst = [Management.Automation.Language.Parser]::ParseFile($launcher, [ref]$null, [ref]$null)
    $guards = @($launcherAst.FindAll({
                param($node)
                $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Extent.Text.Contains('Save-InterruptedAdkDiagnostics -DeployConfig')
            }, $true) | Sort-Object { $_.Extent.Text.Length })
    if (-not $guards.Count) { throw 'Launcher interruption capture guard is missing.' }
    $guard = [scriptblock]::Create($guards[0].Extent.Text)
    $deployConfig = $config
    $null = $deployConfig # Consumed dynamically by the extracted launcher guard.
    $script:Calls.Clear()
    foreach ($case in @(
            @{ Success = $true; Phase = 3; Count = 0 },
            @{ Success = $false; Phase = 2; Count = 0 },
            @{ Success = $false; Phase = 3; Count = 2 }
        )) {
        $NewLabsuccess = $case.Success
        $currentPhase = $case.Phase
        $null = $NewLabsuccess, $currentPhase # Consumed dynamically by the extracted guard.
        $script:Calls.Clear()
        . $guard
        Assert-Equal $case.Count $script:Calls.Count "launcher capture guard success=$NewLabsuccess phase=$currentPhase"
        Assert-Equal $case.Success $NewLabsuccess 'diagnostics do not change the deployment outcome'
    }
    $launcherText = [IO.File]::ReadAllText($launcher)
    $captureAt = $launcherText.IndexOf('Save-InterruptedAdkDiagnostics -DeployConfig')
    Assert-Equal $true ($captureAt -gt $launcherText.IndexOf('Killing job child process PID')) 'capture does not delay stopping active workers'
    Assert-Equal $true ($captureAt -lt $launcherText.IndexOf('foreach ($session in $global:ps_cache.Keys)')) 'capture occurs before cached sessions are closed'

    if ($PSVersionTable.PSVersion.Major -ge 7) {
        $cancelDir = Join-Path $work 'pipeline-cancel'
        New-Item -ItemType Directory -Path $cancelDir | Out-Null
        $cancelBody = {
            param($HelperPath, $Directory, $GuardText)
            $ErrorActionPreference = 'Stop'
            . $HelperPath
            $script:Common = [pscustomobject]@{ LogPath = Join-Path $Directory 'VMBuild.cancel.log' }
            function Write-Log { param($Message, [switch]$Warning) $null = $Message, $Warning }
            function Protect-MemLabsLogText { param($Text) $Text }
            function Invoke-VmCommand {
                param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, [switch]$AsJob,
                    $TimeoutSeconds, $SessionMaxRetries, [switch]$SuppressLog, $DisplayName)
                $null = $VmName, $VmDomainName, $ScriptBlock, $ArgumentList, $AsJob,
                    $TimeoutSeconds, $SessionMaxRetries, $SuppressLog, $DisplayName
                [pscustomobject]@{
                    ScriptBlockFailed = $false
                    ScriptBlockOutput = [pscustomobject]@{
                        Errors = @()
                        Artifacts = @([pscustomobject]@{ Name = 'adksetup-winpe.log'; Content = 'cancel evidence'; Error = $null })
                    }
                }
            }
            $NewLabsuccess = $false
            $currentPhase = 3
            $deployConfig = [pscustomobject]@{
                vmOptions = [pscustomobject]@{ domainName = 'example.test' }
                virtualMachines = @([pscustomobject]@{ vmName = 'CANCEL-VM'; role = 'Primary' })
            }
            $null = $NewLabsuccess, $currentPhase, $deployConfig
            try {
                [IO.File]::WriteAllText((Join-Path $Directory 'ready'), 'ready')
                Start-Sleep -Seconds 60
            }
            finally {
                . ([scriptblock]::Create($GuardText))
                $captured = @(Get-ChildItem -LiteralPath $Directory -Filter '*-AdkAcquisition.json')
                $marker = if ($captured.Count -eq 1) { 'captured-before-close' } else { 'missing' }
                [IO.File]::WriteAllText((Join-Path $Directory 'sessions-closed'), $marker)
            }
        }
        $pipeline = [PowerShell]::Create()
        try {
            $null = $pipeline.AddScript($cancelBody.ToString()).AddArgument($helperPath).AddArgument($cancelDir).AddArgument($guards[0].Extent.Text)
            $invocation = $pipeline.BeginInvoke()
            $readyWatch = [Diagnostics.Stopwatch]::StartNew()
            while (-not (Test-Path -LiteralPath (Join-Path $cancelDir 'ready')) -and $readyWatch.Elapsed.TotalSeconds -lt 10) {
                Start-Sleep -Milliseconds 20
            }
            Assert-Equal $true (Test-Path -LiteralPath (Join-Path $cancelDir 'ready')) 'cancellation fixture entered the live pipeline'
            $stopping = $pipeline.BeginStop($null, $null)
            Assert-Equal $true $stopping.AsyncWaitHandle.WaitOne(10000) 'actual pipeline cancellation completes within ten seconds'
            $pipeline.EndStop($stopping)
            $wasStopped = $false
            try { $null = $pipeline.EndInvoke($invocation) }
            catch {
                if ($_.Exception -isnot [Management.Automation.PipelineStoppedException] -and
                    $_.Exception.InnerException -isnot [Management.Automation.PipelineStoppedException]) { throw }
                $wasStopped = $true
            }
            Assert-Equal $true $wasStopped 'fixture observes actual PipelineStoppedException'
            Assert-Equal 'captured-before-close' ([IO.File]::ReadAllText((Join-Path $cancelDir 'sessions-closed'))) 'finally writes evidence before session closure after cancellation'
            $cancelManifest = Get-Content -LiteralPath (Get-ChildItem -LiteralPath $cancelDir -Filter '*-AdkAcquisition.json').FullName -Raw | ConvertFrom-Json
            Assert-Equal 'Collected' $cancelManifest.CaptureStatus 'cancelled pipeline retains a usable manifest'
            Assert-Equal 'cancel evidence' ((Get-Content -LiteralPath (Get-ChildItem -LiteralPath $cancelDir -Filter '*-adksetup-winpe.log').FullName -Raw).Trim()) 'cancelled pipeline persists the guest artifact'
        }
        finally {
            if ($pipeline.InvocationStateInfo.State -in @('Running', 'Stopping')) {
                $stopping = $pipeline.BeginStop($null, $null)
                if (-not $stopping.AsyncWaitHandle.WaitOne(10000)) { throw 'Cancellation fixture cleanup timed out.' }
                $pipeline.EndStop($stopping)
            }
            $pipeline.Dispose()
        }
    }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Stop
}
Write-Host "PASS -- $script:Assertions interrupted ADK diagnostic assertions; no VM or proxy changes."
