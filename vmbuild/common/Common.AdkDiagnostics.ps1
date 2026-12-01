function Save-AdkAcquisitionDiagnosticsFromVm {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$DomainName,
        [ValidateRange(1, 60)][int]$TimeoutSeconds = 15,
        [ValidateSet(3, 4, 5, 7)][int]$Phase = 3,
        [Nullable[DateTime]]$PhaseStartedUtc
    )

    $logDir = if ($Common -and $Common.LogPath) { Split-Path $Common.LogPath -Parent } else { '' }
    if (-not $logDir -or -not (Test-Path -LiteralPath $logDir -PathType Container)) {
        Write-Log "$VmName`: ADK diagnostic log directory is unavailable." -Warning
        return $false
    }

    $reference = @{ HelperSha256 = $null; ModuleSha256 = $null; TaskTemplates = @{}; Error = $null }
    try {
        $buildRoot = Split-Path $PSScriptRoot -Parent
        $helper = Join-Path $buildRoot 'baseimagestaging\filesToInject\staging\Enable-LogMachine.ps1'
        $reference.HelperSha256 = (Get-FileHash -LiteralPath $helper -Algorithm SHA256 -ErrorAction Stop).Hash
        $reference.ModuleSha256 = (Get-FileHash -LiteralPath (Join-Path $buildRoot 'DSC\TemplateHelpDSC\TemplateHelpDSC.psm1') -Algorithm SHA256 -ErrorAction Stop).Hash
        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($helper, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw 'Proxy helper reference has parse errors.' }
        foreach ($name in @('$taskScript', '$machineTaskScript')) {
            $assignments = @($ast.FindAll({
                        param($node)
                        $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq $name
                    }, $true))
            if ($assignments.Count -ne 1) { throw "Proxy helper reference is missing $name." }
            $strings = @($assignments[0].Right.FindAll({
                        param($node)
                        $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value.Contains('DefaultConnectionSettings')
                    }, $true))
            if ($strings.Count -ne 1) { throw "Proxy helper reference has no unambiguous $name payload." }
            $reference.TaskTemplates[$name] = $strings[0].Value
        }
    }
    catch {
        $reference.Error = Protect-MemLabsLogText -Text "Proxy helper reference could not be read: $($_.Exception.Message)"
        Write-Log $reference.Error -Warning
    }

    $probe = {
        param([string]$DscRoot, [string]$InstallerRoot, [int]$Phase = 3,
            [Nullable[DateTime]]$PhaseStartedUtc, [hashtable]$Reference)

        $protect = {
            param([AllowNull()][string]$Text)
            if ($null -eq $Text) { return '' }
            $safe = $Text
            $queryMarker = [regex]::new('(?i)[?&](?:amp;)?(?:sig|signature|token|password|passwd|secret|access_token|client_secret)=',
                [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromSeconds(2))
            $isSensitive = {
                param([string]$Value)
                $decoded = if ($Value.Contains('%')) { [Uri]::UnescapeDataString($Value) } else { $Value }
                return ($decoded.Contains('@') -or $queryMarker.IsMatch($decoded))
            }
            if ($safe.Contains('"')) {
                $quoted = [regex]::new('"(?:\\.|[^"\\])*"',
                    [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromSeconds(2))
                $safe = $quoted.Replace($safe, {
                        param($match)
                        $value = $match.Value
                        if ($value -match '\\u[0-9a-fA-F]{4}') {
                            try { $value = [string](ConvertFrom-Json -InputObject $value -ErrorAction Stop) }
                            catch { return '"[REDACTED]"' }
                        }
                        if (& $isSensitive $value) { return '"[REDACTED]"' }
                        return $match.Value
                    })
            }
            $marker = 'MEMLABS_REDACTED_' + [guid]::NewGuid().ToString('N')
            if ($safe.Contains('@')) {
                $pattern = [regex]::new('(?i)(?<scheme>(?:https?|socks[45]h?)://)[^\s/@''"]+@',
                    [Text.RegularExpressions.RegexOptions]::None, [TimeSpan]::FromSeconds(2))
                $safe = $pattern.Replace($safe, {
                        param($match)
                        $match.Groups['scheme'].Value + $marker
                    })
            }
            # Do not guess where a bare credential or query secret ends.
            if (& $isSensitive $safe) { return '[REDACTED: sensitive record withheld]' }
            return $safe.Replace($marker, '[REDACTED]@')
        }
        $out = [ordered]@{
            CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
            ComputerName = $env:COMPUTERNAME
            CollectionContext = 'Read-only PowerShell Direct; not an effective native-installer connectivity test'
            ProcessBitness = [IntPtr]::Size * 8
            Bootstrappers = @()
            Proxy = [ordered]@{ WinHttp = $null; Registry = @(); Connections = @(); Environment = @(); ScheduledTasks = @(); Helper = $null }
            Reference = [ordered]@{ HelperSha256 = $Reference.HelperSha256; ModuleSha256 = $Reference.ModuleSha256; Error = $Reference.Error }
            Sources = [ordered]@{ DscLogExists = $false; AdkLogDirectoryExists = $false; RecentAdkLogCount = 0; ProcessProxyFileCount = 0; CurrentPhaseProcessProxyFileCount = 0 }
            Artifacts = @()
            Errors = @()
        }
        foreach ($name in @('adksetup.exe', 'adksetupwinpe.exe', 'adkwinpesetup.exe')) {
            $path = Join-Path $InstallerRoot $name
            $entry = [ordered]@{ Path = $path; Exists = $false; Bytes = 0; LastWriteTimeUtc = $null; FileVersion = $null; ProductVersion = $null; SHA256 = $null; Error = $null }
            try {
                if (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop) {
                    $file = Get-Item -LiteralPath $path -ErrorAction Stop
                    $entry.Exists = $true
                    $entry.Bytes = $file.Length
                    $entry.LastWriteTimeUtc = $file.LastWriteTimeUtc
                    $entry.FileVersion = $file.VersionInfo.FileVersion
                    $entry.ProductVersion = $file.VersionInfo.ProductVersion
                    if ($file.Length -gt 32MB) { throw 'Bootstrapper exceeds the 32 MB diagnostic hashing limit.' }
                    $entry.SHA256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
                }
            }
            catch {
                $entry.Error = & $protect $_.Exception.Message
                $out.Errors += "Bootstrapper ${path}: $($entry.Error)"
            }
            $out.Bootstrappers += [pscustomobject]$entry
        }

        $savedPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $proxyLines = @(& netsh.exe winhttp show proxy 2>&1)
            $proxyExit = $LASTEXITCODE
            $proxyErrors = @($proxyLines | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
            $proxyText = & $protect (($proxyLines | ForEach-Object { "$_" }) -join "`r`n")
            if ($proxyText.Length -gt 4096) { $proxyText = $proxyText.Substring(0, 4096) + ' [truncated]' }
            $out.Proxy.WinHttp = [ordered]@{ ExitCode = $proxyExit; Output = $proxyText }
            if ($null -eq $proxyExit -or $proxyExit -ne 0 -or $proxyErrors.Count -gt 0) {
                $out.Errors += "netsh winhttp show proxy did not complete cleanly (exit='$proxyExit', errors=$($proxyErrors.Count))."
            }
        }
        catch { $out.Errors += "WinHTTP: $(& $protect $_.Exception.Message)" }
        finally { $ErrorActionPreference = $savedPreference }

        $decodeConnection = {
            param([byte[]]$Bytes)
            $decoded = [ordered]@{ Bytes = $Bytes.Length; Version = $null; Counter = $null; Flags = $null; ProxyServer = $null; ProxyOverride = $null; AutoConfigURL = $null; Decoded = $false; Error = $null }
            try {
                if ($Bytes.Length -lt 12 -or $Bytes.Length -gt 64KB) { throw 'Connection blob length is outside the diagnostic bounds.' }
                $decoded.Version = [BitConverter]::ToUInt32($Bytes, 0)
                $decoded.Counter = [BitConverter]::ToUInt32($Bytes, 4)
                $decoded.Flags = [BitConverter]::ToUInt32($Bytes, 8)
                if ($decoded.Version -ne 0x46) { throw 'Connection blob does not have the Windows version DWORD 0x46.' }
                $readString = {
                    param([ref]$Offset)
                    if ([uint64]$Offset.Value + 4 -gt [uint64]$Bytes.Length) { throw 'Connection blob is missing a string length.' }
                    $length = [BitConverter]::ToUInt32($Bytes, $Offset.Value)
                    $Offset.Value += 4
                    if ([uint64]$Offset.Value + $length -gt [uint64]$Bytes.Length) { throw 'Connection blob string exceeds its payload.' }
                    $value = [Text.Encoding]::ASCII.GetString($Bytes, $Offset.Value, [int]$length)
                    $Offset.Value += [int]$length
                    return (& $protect $value)
                }
                $offset = 12
                $decoded.ProxyServer = & $readString ([ref]$offset)
                $decoded.ProxyOverride = & $readString ([ref]$offset)
                $decoded.AutoConfigURL = & $readString ([ref]$offset)
                $decoded.Decoded = $true
            }
            catch { $decoded.Error = & $protect $_.Exception.Message }
            [pscustomobject]$decoded
        }
        $machineIeValues = $null
        foreach ($key in @(
                'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings',
                'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Internet Settings',
                'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CurrentVersion\Internet Settings',
                'Registry::HKEY_USERS\.DEFAULT\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
            )) {
            $entry = [ordered]@{ Path = $key; Exists = $false; Values = [ordered]@{}; Error = $null }
            try {
                if (Test-Path -LiteralPath $key -ErrorAction Stop) {
                    $values = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
                    if ($key -eq 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings') { $machineIeValues = $values }
                    $entry.Exists = $true
                    foreach ($name in @('ProxyEnable', 'ProxyServer', 'ProxyOverride', 'ProxySettingsPerUser', 'AutoConfigURL', 'AutoDetect')) {
                        $property = $values.PSObject.Properties[$name]
                        if ($property) { $entry.Values[$name] = & $protect "$($property.Value)" }
                    }
                }
            }
            catch {
                $entry.Error = & $protect $_.Exception.Message
                $out.Errors += "Proxy registry ${key}: $($entry.Error)"
            }
            $out.Proxy.Registry += [pscustomobject]$entry
            $connection = [ordered]@{ Path = (Join-Path $key 'Connections'); Exists = $false; ValueType = $null; DefaultConnectionSettings = $null; Error = $null }
            try {
                if (Test-Path -LiteralPath $connection.Path -ErrorAction Stop) {
                    $settings = Get-ItemProperty -LiteralPath $connection.Path -ErrorAction Stop
                    $property = $settings.PSObject.Properties['DefaultConnectionSettings']
                    if ($property) {
                        $connection.Exists = $true
                        if ($null -ne $property.Value) { $connection.ValueType = $property.Value.GetType().FullName }
                        if ($property.Value -isnot [byte[]]) { throw 'DefaultConnectionSettings is present but is not a binary registry value.' }
                        $connection.DefaultConnectionSettings = & $decodeConnection $property.Value
                    }
                }
            }
            catch {
                $connection.Error = & $protect $_.Exception.Message
                $out.Errors += "Proxy connection $($connection.Path): $($connection.Error)"
            }
            $out.Proxy.Connections += [pscustomobject]$connection
        }
        foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY')) {
            $value = [Environment]::GetEnvironmentVariable($name, 'Machine')
            $out.Proxy.Environment += [pscustomobject]@{ Name = $name; Value = (& $protect $value) }
        }
        $helperPath = Join-Path (Split-Path $DscRoot -Parent) 'Enable-LogMachine.ps1'
        $helper = [ordered]@{ Path = $helperPath; Exists = $false; SHA256 = $null; MatchesReference = $null; Error = $null }
        try {
            if (Test-Path -LiteralPath $helperPath -PathType Leaf -ErrorAction Stop) {
                $helper.Exists = $true
                if ((Get-Item -LiteralPath $helperPath -ErrorAction Stop).Length -gt 1MB) { throw 'Proxy helper exceeds the diagnostic hashing limit.' }
                $helper.SHA256 = (Get-FileHash -LiteralPath $helperPath -Algorithm SHA256 -ErrorAction Stop).Hash
                if ($Reference.HelperSha256) { $helper.MatchesReference = $helper.SHA256 -eq $Reference.HelperSha256 }
            }
        }
        catch {
            $helper.Error = & $protect $_.Exception.Message
            $out.Errors += "Proxy helper: $($helper.Error)"
        }
        $out.Proxy.Helper = [pscustomobject]$helper
        foreach ($name in @('EnableLogMachine', 'MemLabs-SetUserProxy', 'MemLabs-SetMachineProxy')) {
            $taskEntry = [ordered]@{ Name = $name; Exists = $false; State = $null; Principal = $null; Actions = @(); LastRunTime = $null; LastTaskResult = $null; Error = $null }
            try {
                $task = Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction Stop
                $taskEntry.Exists = $true
                $taskEntry.State = "$($task.State)"
                $taskEntry.Principal = [ordered]@{ UserId = (& $protect "$($task.Principal.UserId)"); GroupId = (& $protect "$($task.Principal.GroupId)"); RunLevel = "$($task.Principal.RunLevel)" }
                foreach ($action in @($task.Actions)) {
                    $arguments = [string]$action.Arguments
                    $expected = $null
                    if ($name -eq 'MemLabs-SetUserProxy' -and $Reference.TaskTemplates['$taskScript']) {
                        $expected = $Reference.TaskTemplates['$taskScript']
                    }
                    elseif ($name -eq 'MemLabs-SetMachineProxy' -and $Reference.TaskTemplates['$machineTaskScript'] -and $machineIeValues.ProxyServer) {
                        $expected = $Reference.TaskTemplates['$machineTaskScript'].Replace('__PROXY_SERVER__', ([string]$machineIeValues.ProxyServer).Replace("'", "''")).Replace('__PROXY_BYPASS__', ([string]$machineIeValues.ProxyOverride).Replace("'", "''"))
                    }
                    $matchesReference = $null
                    if ($null -ne $expected) {
                        $expected = '-NoProfile -NonInteractive -WindowStyle Hidden -Command "' + $expected.Replace('"', '\"') + '"'
                        $matchesReference = [string]::Equals($arguments, $expected, [StringComparison]::Ordinal)
                    }
                    $taskEntry.Actions += [pscustomobject]@{
                        Execute = (& $protect "$($action.Execute)")
                        ArgumentsLength = $arguments.Length
                        ArgumentsMatchCurrentHelperAndSettings = $matchesReference
                        HasWindowsBlobHeader = $arguments.Contains('0x46')
                        HasCounterBoundaryGuard = $arguments.Contains('MaxValue')
                        HasProxyBypass = $arguments.Contains('ProxyOverride')
                    }
                }
                $info = Get-ScheduledTaskInfo -TaskPath '\' -TaskName $name -ErrorAction Stop
                $taskEntry.LastRunTime = $info.LastRunTime
                $taskEntry.LastTaskResult = $info.LastTaskResult
            }
            catch {
                if ($_.CategoryInfo.Category -ne [Management.Automation.ErrorCategory]::ObjectNotFound) {
                    $taskEntry.Error = & $protect $_.Exception.Message
                    $out.Errors += "Proxy task ${name}: $($taskEntry.Error)"
                }
            }
            $out.Proxy.ScheduledTasks += [pscustomobject]$taskEntry
        }
        if ($Reference.Error) { $out.Errors += $Reference.Error }

        $sources = New-Object System.Collections.Generic.List[object]
        $dscLog = Join-Path $DscRoot 'DSC_Log.log'
        try {
            if (Test-Path -LiteralPath $dscLog -PathType Leaf -ErrorAction Stop) {
                $out.Sources.DscLogExists = $true
                $sources.Add((Get-Item -LiteralPath $dscLog -ErrorAction Stop))
            }
        }
        catch { $out.Errors += "DSC log discovery: $(& $protect $_.Exception.Message)" }
        $adkLogDir = Join-Path $DscRoot 'ADKSetupLogs'
        try {
            if (Test-Path -LiteralPath $adkLogDir -PathType Container -ErrorAction Stop) {
                $out.Sources.AdkLogDirectoryExists = $true
                $cutoff = (Get-Date).AddHours(-8)
                foreach ($file in @(Get-ChildItem -LiteralPath $adkLogDir -File -ErrorAction Stop |
                        Where-Object { $_.LastWriteTime -ge $cutoff -and $_.Extension -in @('.log', '.txt', '.json') } |
                        Sort-Object LastWriteTime -Descending | Select-Object -First 8)) {
                    $sources.Add($file)
                    $out.Sources.RecentAdkLogCount++
                }
            }
        }
        catch { $out.Errors += "ADK log discovery: $(& $protect $_.Exception.Message)" }
        $processDirectory = Join-Path $DscRoot 'ProxyEvidence'
        try {
            if (Test-Path -LiteralPath $processDirectory -PathType Container -ErrorAction Stop) {
                foreach ($file in @(Get-ChildItem -LiteralPath $processDirectory -Filter '*.json' -File -ErrorAction Stop |
                        Where-Object { $_.LastWriteTime -ge (Get-Date).AddHours(-8) } |
                        Sort-Object LastWriteTime -Descending | Select-Object -First 16)) {
                    $sources.Add($file)
                    $out.Sources.ProcessProxyFileCount++
                    if (-not $PhaseStartedUtc -or $file.LastWriteTimeUtc -ge $PhaseStartedUtc) { $out.Sources.CurrentPhaseProcessProxyFileCount++ }
                }
            }
        }
        catch { $out.Errors += "DSC process proxy discovery: $(& $protect $_.Exception.Message)" }
        if (-not $out.Sources.DscLogExists) { $out.Errors += 'Current DSC log is absent.' }
        if ($Phase -eq 3 -and $out.Sources.RecentAdkLogCount -eq 0) { $out.Errors += 'No ADK diagnostic logs modified in the last eight hours were found.' }
        if ($out.Sources.CurrentPhaseProcessProxyFileCount -eq 0) { $out.Errors += 'No current-phase DSC process proxy evidence was found; saved older records do not prove this attempt used the expected proxy.' }
        foreach ($file in $sources) {
            $entry = [ordered]@{ Name = $file.Name; SourcePath = $file.FullName; Bytes = $file.Length; LastWriteTimeUtc = $file.LastWriteTimeUtc; BeforeCurrentPhase = [bool]($PhaseStartedUtc -and $file.LastWriteTimeUtc -lt $PhaseStartedUtc); Truncated = $false; Redacted = $false; ContentWithheld = $false; Content = $null; Error = $null }
            try {
                if ($file.Length -le 512KB) {
                    $text = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop
                }
                else {
                    $head = @(Get-Content -LiteralPath $file.FullName -TotalCount 1000 -ErrorAction Stop)
                    $tail = @(Get-Content -LiteralPath $file.FullName -Tail 1000 -ErrorAction Stop)
                    $text = (@($head) + @('***** MEMLABS: middle omitted *****') + @($tail)) -join "`r`n"
                    $entry.Truncated = $true
                }
                $rawText = $text
                $text = & $protect $rawText
                $entry.Redacted = ($text -cne $rawText)
                $entry.ContentWithheld = $text.StartsWith('[REDACTED: sensitive record withheld]')
                if ($text.Length -gt 262144) {
                    $text = $text.Substring(0, 131000) + "`r`n***** MEMLABS: middle omitted *****`r`n" + $text.Substring($text.Length - 131000)
                    $entry.Truncated = $true
                }
                $entry.Content = $text
            }
            catch {
                $entry.Error = & $protect $_.Exception.Message
                $out.Errors += "ADK log $($file.FullName): $($entry.Error)"
            }
            $out.Artifacts += [pscustomobject]$entry
        }
        [pscustomobject]$out
    }

    $record = [ordered]@{
        CapturedAtUtc = [DateTime]::UtcNow.ToString('o')
        VmName = $VmName
        Trigger = "Phase${Phase}DidNotComplete"
        PhaseStartedUtc = $(if ($PhaseStartedUtc) { ([DateTime]$PhaseStartedUtc).ToUniversalTime().ToString('o') } else { $null })
        CaptureStatus = 'Unavailable'
        TimedOut = $false
        Evidence = $null
        Errors = @()
    }
    $base = "$VmName-Phase$Phase-$(Get-Date -Format 'yyyyMMdd-HHmmssfff')"
    try {
        $result = Invoke-VmCommand -VmName $VmName -VmDomainName $DomainName -ScriptBlock $probe `
            -ArgumentList @('C:\staging\DSC', 'C:\temp', $Phase, $PhaseStartedUtc, $reference) -AsJob -TimeoutSeconds $TimeoutSeconds `
            -SessionMaxRetries 1 -SuppressLog -DisplayName 'Capture interrupted dependency acquisition evidence'
        if (-not $result -or $result.ScriptBlockFailed -or -not $result.ScriptBlockOutput) {
            $record.TimedOut = [bool]($result -and $result.TimedOut)
            $detail = if ($result -and $result.ErrorDetails) { @($result.ErrorDetails) -join '; ' } else { 'Guest diagnostic query returned no usable response.' }
            throw $detail
        }
        $evidence = $result.ScriptBlockOutput
        $record.CaptureStatus = if (@($evidence.Errors).Count) { 'Partial' } else { 'Collected' }
        foreach ($artifact in @($evidence.Artifacts)) {
            if ($artifact.Error -or $null -eq $artifact.Content) { continue }
            $safeName = [IO.Path]::GetFileName("$($artifact.Name)")
            if (-not $safeName) { continue }
            try {
                $text = Protect-MemLabsLogText -Text "$($artifact.Content)"
                if ($text -cne "$($artifact.Content)") {
                    $artifact | Add-Member -NotePropertyName Redacted -NotePropertyValue $true -Force
                }
                Set-Content -LiteralPath (Join-Path $logDir "$base-$safeName") -Value $text -Encoding UTF8 -ErrorAction Stop
            }
            catch {
                $record.CaptureStatus = 'Partial'
                $record.Errors += "Writing $safeName failed: $($_.Exception.Message)"
            }
            $artifact.Content = $null
        }
        $record.Evidence = $evidence
    }
    catch {
        $record.Errors += $_.Exception.Message
        Write-Log "$VmName`: ADK acquisition diagnostics could not be collected: $($_.Exception.Message)" -Warning
    }
    try {
        $json = Protect-MemLabsLogText -Text ($record | ConvertTo-Json -Depth 12 -ErrorAction Stop)
        $kind = if ($Phase -eq 3) { 'AdkAcquisition' } else { 'PackageAcquisition' }
        $path = Join-Path $logDir "$base-$kind.json"
        Set-Content -LiteralPath $path -Value $json -Encoding UTF8 -ErrorAction Stop
        Write-Log "$VmName`: ADK acquisition diagnostics $($record.CaptureStatus) -> $path"
    }
    catch {
        Write-Log "$VmName`: ADK diagnostic manifest could not be written: $($_.Exception.Message)" -Warning
        return $false
    }
    return ($record.CaptureStatus -eq 'Collected')
}

function Save-InterruptedAdkDiagnostics {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$DeployConfig,
        [ValidateSet(3, 4, 5, 7)][int]$Phase = 3,
        [Nullable[DateTime]]$PhaseStartedUtc)

    $domainName = "$($DeployConfig.vmOptions.domainName)"
    if (-not $domainName) { $domainName = "$($DeployConfig.parameters.domainName)" }
    if (-not $domainName) {
        Write-Log 'Interrupted ADK diagnostics skipped: deployment domain is unavailable.' -Warning
        return
    }
    if ($Phase -eq 3) {
        $targets = @($DeployConfig.virtualMachines | Where-Object {
                -not $_.hidden -and $_.vmName -and
                ($_.role -in @('CAS', 'Primary', 'PassiveSite') -or $_.InstallSMSProv -eq $true)
            } | Select-Object -ExpandProperty vmName -Unique)
    }
    else {
        try {
            # Use only the pure node builders, not Get-ConfigurationData, which starts VMs.
            $nodes = & "Get-Phase${Phase}ConfigurationData" -deployConfig $DeployConfig
            $targets = @($nodes.AllNodes | Where-Object {
                    $_.NodeName -and $_.NodeName -ne '*' -and $_.Role -ne 'DC' -and
                    ($Phase -eq 4 -or ($Phase -eq 5 -and $_.Role -in @('ClusterNode1', 'ClusterNode2')) -or
                        ($Phase -eq 7 -and $_.Role -eq 'PBIRS'))
                } | ForEach-Object { $_.NodeName } | Select-Object -Unique)
        }
        catch {
            Write-Log "Phase $Phase dependency diagnostic targets could not be resolved: $(Protect-MemLabsLogText -Text $_.Exception.Message)" -Warning
            return
        }
    }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    foreach ($vmName in $targets) {
        if ($watch.Elapsed.TotalSeconds -ge 60) {
            Write-Log "$vmName`: interrupted ADK diagnostic scheduling budget exhausted; remaining targets were not queried." -Warning
            break
        }
        $remaining = [Math]::Max(1, [Math]::Min(15, [int](60 - $watch.Elapsed.TotalSeconds)))
        try {
            $null = Save-AdkAcquisitionDiagnosticsFromVm -VmName $vmName -DomainName $domainName -TimeoutSeconds $remaining -Phase $Phase -PhaseStartedUtc $PhaseStartedUtc
        }
        catch {
            Write-Log "$vmName`: interrupted ADK diagnostic collection threw: $($_.Exception.Message)" -Warning
        }
    }
}
