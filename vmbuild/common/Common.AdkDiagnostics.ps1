function Save-AdkAcquisitionDiagnosticsFromVm {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$DomainName,
        [ValidateRange(1, 60)][int]$TimeoutSeconds = 15
    )

    $logDir = if ($Common -and $Common.LogPath) { Split-Path $Common.LogPath -Parent } else { '' }
    if (-not $logDir -or -not (Test-Path -LiteralPath $logDir -PathType Container)) {
        Write-Log "$VmName`: ADK diagnostic log directory is unavailable." -Warning
        return $false
    }

    $probe = {
        param([string]$DscRoot, [string]$InstallerRoot)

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
            Proxy = [ordered]@{ WinHttp = $null; Registry = @(); Environment = @() }
            Sources = [ordered]@{ DscLogExists = $false; AdkLogDirectoryExists = $false; RecentAdkLogCount = 0 }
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
        }
        foreach ($name in @('HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY')) {
            $value = [Environment]::GetEnvironmentVariable($name, 'Machine')
            $out.Proxy.Environment += [pscustomobject]@{ Name = $name; Value = (& $protect $value) }
        }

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
                        Where-Object { $_.LastWriteTime -ge $cutoff -and $_.Extension -in @('.log', '.txt') } |
                        Sort-Object LastWriteTime -Descending | Select-Object -First 8)) {
                    $sources.Add($file)
                    $out.Sources.RecentAdkLogCount++
                }
            }
        }
        catch { $out.Errors += "ADK log discovery: $(& $protect $_.Exception.Message)" }
        if (-not $out.Sources.DscLogExists) { $out.Errors += 'Current DSC log is absent.' }
        if ($out.Sources.RecentAdkLogCount -eq 0) { $out.Errors += 'No ADK diagnostic logs modified in the last eight hours were found.' }
        foreach ($file in $sources) {
            $entry = [ordered]@{ Name = $file.Name; SourcePath = $file.FullName; Bytes = $file.Length; LastWriteTimeUtc = $file.LastWriteTimeUtc; Truncated = $false; Redacted = $false; ContentWithheld = $false; Content = $null; Error = $null }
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
        Trigger = 'Phase3DidNotComplete'
        CaptureStatus = 'Unavailable'
        TimedOut = $false
        Evidence = $null
        Errors = @()
    }
    $base = "$VmName-Phase3-$(Get-Date -Format 'yyyyMMdd-HHmmssfff')"
    try {
        $result = Invoke-VmCommand -VmName $VmName -VmDomainName $DomainName -ScriptBlock $probe `
            -ArgumentList @('C:\staging\DSC', 'C:\temp') -AsJob -TimeoutSeconds $TimeoutSeconds `
            -SessionMaxRetries 1 -SuppressLog -DisplayName 'Capture interrupted ADK acquisition evidence'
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
        $path = Join-Path $logDir "$base-AdkAcquisition.json"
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
    param([Parameter(Mandatory)]$DeployConfig)

    $domainName = "$($DeployConfig.vmOptions.domainName)"
    if (-not $domainName) { $domainName = "$($DeployConfig.parameters.domainName)" }
    if (-not $domainName) {
        Write-Log 'Interrupted ADK diagnostics skipped: deployment domain is unavailable.' -Warning
        return
    }
    $targets = @($DeployConfig.virtualMachines | Where-Object {
            -not $_.hidden -and $_.vmName -and
            ($_.role -in @('CAS', 'Primary', 'PassiveSite') -or $_.InstallSMSProv -eq $true)
        } | Select-Object -ExpandProperty vmName -Unique)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    foreach ($vmName in $targets) {
        if ($watch.Elapsed.TotalSeconds -ge 60) {
            Write-Log "$vmName`: interrupted ADK diagnostic scheduling budget exhausted; remaining targets were not queried." -Warning
            break
        }
        $remaining = [Math]::Max(1, [Math]::Min(15, [int](60 - $watch.Elapsed.TotalSeconds)))
        try {
            $null = Save-AdkAcquisitionDiagnosticsFromVm -VmName $vmName -DomainName $domainName -TimeoutSeconds $remaining
        }
        catch {
            Write-Log "$vmName`: interrupted ADK diagnostic collection threw: $($_.Exception.Message)" -Warning
        }
    }
}
