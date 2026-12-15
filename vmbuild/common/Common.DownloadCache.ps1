# Common.DownloadCache.ps1
#
# Host-side download cache for the small "Tier-1" installers that DSC downloads
# per-VM (SSMS, .NET 4.8, ODBC, OleDB, SQLClient, VCredist[x86], ReportBuilder,
# PatchMyPC). Instead of every VM downloading these over its slow internal NAT
# (and PSDirect being slow for large files), we download each once on the host,
# bake them into a READ-ONLY Hyper-V virtual DVD, and mount that DVD to the VMs.
# The guest's Invoke-DownloadFile checks the DVD first and copies the file off it;
# on any miss it falls through to the normal download chain. Pure optimization.
#
# Concurrency model: ISOs are CONTENT-ADDRESSED and IMMUTABLE. The ISO file name
# encodes a hash of its contents (cache-<hash>.iso), so a mounted ISO is never
# rewritten. The cache always bakes the FULL Tier-1 toolset (independent of
# StartPhase and the deployment's role mix), so every deployment normally
# resolves the SAME content set and shares a SINGLE canonical ISO; only a
# transient download difference (a tool's URL temporarily unreachable) would ever
# produce a second one. Mount/eject is scoped to the deploying domain's own VMs;
# eviction never deletes an ISO that any VM on the host still has mounted.
#
# EXCLUDED by design: ADK/ADKPE (~1GB) and ConfigMgr media (newest CM is ISO-based;
# downloaded CM versions are legacy). Those keep their existing delivery paths.
#
# PS5.1-safe (this file is dot-sourced by Common.ps1, which is loaded under both
# Windows PowerShell 5.1 and PowerShell 7). All ISO/Hyper-V work only runs on the
# PS7 host.

# $global:, not $script:: these are set at dot-source time but read from functions running on
# other script scopes' call chains (e.g. genconfig.ps1 -InternalUseOnly), where $script: is $null.
$global:MemlabsCacheTier1Keys = @('DotNet', 'SSMS', 'ODBC', 'OleDB', 'SQLClient', 'VCredist', 'VCredistX86', 'ReportBuilder', 'PMPC')
$global:MemlabsCacheVolumeLabel = 'MEMLABSCACHE'
$global:MemlabsDscVolumeLabel = 'MEMLABSDSC'
$global:MemlabsToolsVolumeLabel = 'MEMLABSTOOLS'

function Test-MemlabsDownloadCacheEnabled {
    # Kill switch.
    if ($env:MEMLABS_NO_DOWNLOAD_CACHE) { return $false }
    return $true
}

function Get-MemlabsCacheRoot {
    # The download store (azureFiles\cache). Created on demand. This is the
    # accumulating set of downloaded installers; the cache ISO is built from it.
    if ($env:MEMLABS_DOWNLOAD_CACHE) {
        $root = $env:MEMLABS_DOWNLOAD_CACHE
    }
    else {
        $root = Join-Path (Split-Path $PSScriptRoot -Parent) 'azureFiles\cache'
    }
    if (-not (Test-Path $root)) {
        New-Item -Path $root -ItemType Directory -Force | Out-Null
    }
    return $root
}

function Get-MemlabsCacheIsoDir {
    # Where cache-*.iso live (azureFiles, the parent of the store) so building an
    # ISO via AddTree over the store never tries to include the ISO itself.
    return (Split-Path (Get-MemlabsCacheRoot) -Parent)
}

function Get-MemlabsCacheLeaf {
    # Internal file name (in the store and on the ISO) for a cacheable key. The
    # extension is taken from the URL leaf when it has one (so the file is at least
    # human-recognizable); the guest never relies on this name -- it reads the file
    # name out of the manifest.
    param($Key, $Url)
    $ext = ''
    try {
        $leaf = Split-Path ([uri]$Url).AbsolutePath -Leaf
        if ($leaf -and $leaf.Contains('.')) { $ext = [System.IO.Path]::GetExtension($leaf) }
    }
    catch { $ext = '' }
    if (-not $ext) { $ext = '.dat' }
    return "$Key$ext"
}

function Get-MemlabsCacheUrlForKey {
    # Resolve a cacheable key to its URL from the resolved file list.
    param($Key)
    if (-not $Common.AzureFileList -or -not $Common.AzureFileList.Urls) { return $null }
    if ($Key -eq 'ODBC') {
        $versionText = "$($Common.AzureFileList.UrlsMeta.ODBC.version)".Trim()
        $fwlinkText = "$($Common.AzureFileList.UrlsMeta.ODBC.fwlink)".Trim()
        [version]$version = $null
        [int]$fwlink = 0
        if (-not ([version]::TryParse($versionText, [ref]$version) -and
                [int]::TryParse($fwlinkText, [ref]$fwlink) -and $fwlink -gt 0)) {
            if ($null -ne $Common.AzureFileList.UrlsMeta.ODBC) {
                Write-Warning "ODBC UrlsMeta is incomplete or invalid; caching compatibility payload linkid=2358430."
            }
            $fwlink = 2358430
        }
        return "https://go.microsoft.com/fwlink/?linkid=$fwlink"
    }
    foreach ($u in $Common.AzureFileList.Urls) {
        $p = $u.psobject.properties[$Key]
        if ($p -and $p.Value) { return [string]$p.Value }
    }
    return $null
}

function Get-MemlabsRemoteFileSignature {
    # Best-effort HEAD probe (following redirects) returning the server's change
    # signals -- Content-Length, Last-Modified, ETag. Returns $null on any failure
    # so callers treat "can't probe" as "no change" and keep the cached copy.
    # The filelist carries no per-URL hashes, so this is how we detect that a
    # rolling "latest" redirect (aka.ms/...) changed underneath a stable URL.
    param([string] $Url)
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method Head -MaximumRedirection 5 -TimeoutSec 15 -UseBasicParsing -ErrorAction Stop
        $h = $resp.Headers
        $val = {
            param($name)
            if ($h -and $h.ContainsKey($name)) {
                $v = $h[$name]
                if ($v -is [System.Array]) { return [string]($v | Select-Object -First 1) }
                return [string]$v
            }
            return ''
        }
        return [PSCustomObject]@{
            Size         = (& $val 'Content-Length')
            LastModified = (& $val 'Last-Modified')
            ETag         = (& $val 'ETag')
        }
    }
    catch { return $null }
}

function Get-MemlabsCacheNeededKeys {
    # The set of Tier-1 cacheable keys to bake into the cache ISO. By DESIGN this
    # is the COMPLETE Tier-1 toolset and is INDEPENDENT of StartPhase and of the
    # deployment's role mix: every deployment -- whether it starts at Phase 2 or
    # Phase 5, with or without SQL/site-server/PMPC roles -- asks for the SAME
    # content set, so they all share a SINGLE content-addressed cache-<hash>.iso
    # instead of accumulating per-phase / per-role subset ISOs.
    #
    # Always asking for the full set is safe: a key whose URL isn't in the
    # resolved filelist, or whose download fails, is simply skipped by the
    # populate loop in Get-MemlabsCacheIsoForDeploy, and the content hash reflects
    # whatever actually landed on the ISO. The extra installers are all small
    # Tier-1 items (ADK/ADKPE and CM media are excluded), so baking them all costs
    # little disk and a one-time download.
    #
    # $DeployConfig / $StartPhase are accepted for call-site compatibility but are
    # intentionally not used to narrow the set (that's what produced multiple
    # ISOs); the only thing that scopes inclusion is whether a tool is downloadable.
    param($DeployConfig, [int]$StartPhase = 1)
    return @($global:MemlabsCacheTier1Keys)
}

function Get-MemlabsCacheIsoForDeploy {
    # Populate the store with this deployment's needed installers and return the
    # path to a content-addressed ISO containing them (building it if necessary).
    # Returns $null when the cache is disabled, nothing is needed, or anything
    # fails -- callers must treat $null as "no cache, deploy normally".
    param($DeployConfig, [int]$StartPhase = 1)

    if (-not (Test-MemlabsDownloadCacheEnabled)) { return $null }

    try {
        $keys = Get-MemlabsCacheNeededKeys -DeployConfig $DeployConfig -StartPhase $StartPhase
        if (-not $keys -or $keys.Count -eq 0) { return $null }

        $store = Get-MemlabsCacheRoot
        $entries = @()
        $resolvableKeys = @()

        # Sweep orphaned per-PID staging dirs (cache-build-<hash>-<PID>) left by a
        # prior crashed/killed/failed build. The build's own try/finally cleans the
        # CURRENT process's dir, but a dir whose owning PID is already dead has no
        # one to clean it -- so we remove any cache-build-* dir whose trailing PID
        # is not a live process. Live builds (their PID still running) are skipped,
        # so a concurrent builder is never disturbed. Runs on every call, including
        # the pre-phase pre-build in New-Lab, so leftovers self-clean next deploy.
        try {
            foreach ($bd in (Get-ChildItem -Path (Get-MemlabsCacheIsoDir) -Directory -Filter 'cache-build-*' -ErrorAction SilentlyContinue)) {
                $bpid = ($bd.Name -split '-')[-1]
                $alive = $false
                if ($bpid -as [int]) {
                    if (Get-Process -Id ([int]$bpid) -ErrorAction SilentlyContinue) { $alive = $true }
                }
                if (-not $alive) { Remove-Item $bd.FullName -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }
        catch { }

        foreach ($key in $keys) {
            $url = Get-MemlabsCacheUrlForKey -Key $key
            if (-not $url) { continue }
            $resolvableKeys += $key
            $leaf = Get-MemlabsCacheLeaf -Key $key -Url $url
            $path = Join-Path $store $leaf
            $sidecarPath = "$path.src"

            # No time-based expiry: the store keeps files indefinitely. We
            # re-download ONLY when the source actually changed, detected by
            # comparing the configured URL plus the server's HEAD signature
            # (Content-Length / Last-Modified / ETag) against what we recorded
            # in the per-file sidecar when we last fetched it. This catches a
            # filelist URL bump (pinned keys) AND a rolling 'latest' redirect
            # changing underneath a stable URL (SSMS, VCredist, PMPC, ...).
            $force = $false
            $remoteSig = $null
            $preExisting = Test-Path $path
            if (-not $preExisting) {
                $force = $true
            }
            else {
                $prev = $null
                if (Test-Path $sidecarPath) {
                    try { $prev = Get-Content -Path $sidecarPath -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $prev = $null }
                }
                if (-not $prev -or [string]$prev.url -ne $url) {
                    $force = $true
                }
                else {
                    $remoteSig = Get-MemlabsRemoteFileSignature -Url $url
                    if ($remoteSig) {
                        if ($remoteSig.Size -and ([string]$prev.size -ne [string]$remoteSig.Size)) { $force = $true }
                        if ($remoteSig.LastModified -and ([string]$prev.lastModified -ne [string]$remoteSig.LastModified)) { $force = $true }
                        if ($remoteSig.ETag -and ([string]$prev.etag -ne [string]$remoteSig.ETag)) { $force = $true }
                    }
                    # HEAD unavailable (server doesn't answer / no headers) => keep the cached copy.
                }
            }

            # (Re)download with completeness verification. A FORCED re-download
            # goes to a temp file first so a failed/partial fetch (URL down /
            # offline / truncated) never clobbers the good cached copy -- we only
            # swap it in once it's verified complete. Completeness = the bytes on
            # disk match the server's Content-Length (from HEAD) when that's
            # known; if the server doesn't report a size we fall back to a
            # non-empty check. A pre-populated host with all files current does
            # no network at all (handled by the not-forced skip-if-exists path).
            $freshDownload = $false
            if ($force) {
                if (-not $remoteSig) { $remoteSig = Get-MemlabsRemoteFileSignature -Url $url }
                [int64]$expectedSize = 0
                if ($remoteSig -and $remoteSig.Size) { [void][int64]::TryParse([string]$remoteSig.Size, [ref]$expectedSize) }

                if ($preExisting) {
                    $tmp = "$path.download"
                    if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
                    $ok = Get-File -Source $url -Destination $tmp -Action Downloading -Silent -ForceDownload
                    $tmpLen = 0; if (Test-Path $tmp) { $tmpLen = (Get-Item $tmp).Length }
                    $complete = $ok -and ($tmpLen -gt 0) -and (($expectedSize -le 0) -or ($tmpLen -eq $expectedSize))
                    if ($complete) {
                        Move-Item -Path $tmp -Destination $path -Force
                        $freshDownload = $true
                    }
                    else {
                        if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
                        if ($expectedSize -gt 0 -and $tmpLen -gt 0 -and $tmpLen -ne $expectedSize) {
                            Write-Log "DownloadCache: '$key' re-download incomplete ($tmpLen of $expectedSize bytes); keeping previously-cached copy." -LogOnly
                        }
                        else {
                            Write-Log "DownloadCache: '$key' re-download failed (URL down?); keeping previously-cached copy." -LogOnly
                        }
                    }
                }
                else {
                    $ok = Get-File -Source $url -Destination $path -Action Downloading -Silent -ForceDownload
                    $dlLen = 0; if (Test-Path $path) { $dlLen = (Get-Item $path).Length }
                    $complete = $ok -and ($dlLen -gt 0) -and (($expectedSize -le 0) -or ($dlLen -eq $expectedSize))
                    if ($complete) {
                        $freshDownload = $true
                    }
                    else {
                        # Truncated/bad download and nothing to fall back to: drop it
                        # so a half file never lands on the ISO (the guest downloads
                        # directly), and leave no sidecar so the next run retries.
                        if ($expectedSize -gt 0 -and $dlLen -gt 0 -and $dlLen -ne $expectedSize) {
                            Write-Log "DownloadCache: '$key' download incomplete ($dlLen of $expectedSize bytes); discarding." -LogOnly
                        }
                        if (Test-Path $path) { Remove-Item $path -Force -ErrorAction SilentlyContinue }
                    }
                }
            }
            else {
                # Not forced: the cached copy is current (or HEAD was unreachable,
                # so we keep it). Get-File is skip-if-exists, so this is a no-op
                # network-wise when the file is already present.
                $ok = Get-File -Source $url -Destination $path -Action Downloading -Silent
                if ($ok -and -not $preExisting -and (Test-Path $path)) { $freshDownload = $true }
            }

            if (-not (Test-Path $path)) {
                Write-Log "DownloadCache: skipping '$key' (no cached copy and download failed); guests will fetch it directly." -LogOnly
                continue
            }
            $fi = Get-Item $path
            if ($fi.Length -le 0) { continue }

            # Record the source signature only on a real fresh download so the
            # next run can detect a change (and so an offline fallback keeps the
            # sidecar matching the copy we actually still have on disk).
            if ($freshDownload) {
                if (-not $remoteSig) { $remoteSig = Get-MemlabsRemoteFileSignature -Url $url }
                $sidecar = [ordered]@{
                    url           = $url
                    size          = if ($remoteSig) { [string]$remoteSig.Size } else { '' }
                    lastModified  = if ($remoteSig) { [string]$remoteSig.LastModified } else { '' }
                    etag          = if ($remoteSig) { [string]$remoteSig.ETag } else { '' }
                    downloadedUtc = (Get-Date).ToUniversalTime().ToString('o')
                }
                try { ($sidecar | ConvertTo-Json) | Out-File -FilePath $sidecarPath -Encoding utf8 -Force } catch {}
            }

            $entries += [ordered]@{ Key = $key; Url = $url; File = $leaf; Size = $fi.Length; Ticks = $fi.LastWriteTimeUtc.Ticks; Path = $path; Sha1 = $null }
        }

        if ($entries.Count -eq 0) { return $null }

        # COMPLETENESS GATE: only ever build an ISO from the FULL resolvable tool
        # set. The ISO is content-addressed over the files actually included, so
        # baking a partial set (e.g. one tool's download transiently failed this
        # pass while the rest succeeded) mints a DIFFERENT-hash ISO than the full
        # set -- which is exactly how a second ISO appears once the missing tool
        # later lands in the store. If anything expected is still missing, DON'T
        # build a partial ISO: return no-cache for this pass (guests direct-
        # download) and let a later pass -- with the store fully populated --
        # build the single canonical full-set ISO. This self-heals within one
        # deploy: the up-front pre-build downloads the whole set synchronously,
        # and each per-VM call re-attempts any missing download, so the first
        # call that sees a complete store builds the one canonical ISO.
        $haveKeys = @($entries | ForEach-Object { $_.Key })
        $missingKeys = @($resolvableKeys | Where-Object { $haveKeys -notcontains $_ })
        if ($missingKeys.Count -gt 0) {
            Write-Log "DownloadCache: tool set incomplete ($($haveKeys.Count)/$($resolvableKeys.Count) present; missing: $($missingKeys -join ', ')). Deferring ISO build until the full set is in the store (avoids minting a partial-set ISO)." -LogOnly
            return $null
        }

        $isoDir = Get-MemlabsCacheIsoDir

        # FAST PATH (warm cache): a "light signature" over key+size+mtime (no file
        # hashing) maps to a pointer file recording the already-built ISO. This is
        # what every per-VM call hits once the cache is warm, so we never re-hash
        # large installers (e.g. SSMS) on every VM. Only the first build hashes.
        $lightSig = (($entries | Sort-Object { $_.Url } | ForEach-Object { "$($_.Url)|$($_.Size)|$($_.Ticks)" }) -join "`n")
        $lightHash = Get-MemlabsCacheStringHash -Text $lightSig
        $ptrPath = Join-Path $store ".ptr-$lightHash.txt"
        if (Test-Path $ptrPath) {
            $ptIso = (Get-Content -Path $ptrPath -First 1 -ErrorAction SilentlyContinue)
            if ($ptIso) { $ptIso = $ptIso.Trim() }
            if ($ptIso -and (Test-Path $ptIso)) { return $ptIso }
        }

        # SLOW PATH: hash each file (for the manifest + the immutable, content-
        # addressed ISO name), then build the ISO if it doesn't already exist.
        foreach ($e in $entries) {
            $e.Sha1 = (Get-FileHash -Algorithm SHA1 -Path $e.Path).Hash.ToLowerInvariant()
        }
        $sig = (($entries | Sort-Object { $_.Url } | ForEach-Object { "$($_.Url)|$($_.Sha1)|$($_.Size)" }) -join "`n")
        $hash = (Get-MemlabsCacheStringHash -Text $sig).Substring(0, 12)
        $isoPath = Join-Path $isoDir "cache-$hash.iso"

        if (-not (Test-Path $isoPath)) {
            # Serialize the build (IMAPI COM is not thread-safe; same mutex the
            # Linux seed-ISO builder uses). The mutex is reentrant on this thread,
            # so the nested acquisition inside New-NoCloudSeedIsoWithImapi is fine.
            $mutex = [System.Threading.Mutex]::new($false, 'Global\MemlabsImapi2fsLock')
            $null = $mutex.WaitOne()
            try {
                if (-not (Test-Path $isoPath)) {
                    $stage = Join-Path $isoDir "cache-build-$hash-$PID"
                    $tmpIso = "$isoPath.$PID.tmp"
                    try {
                        if (Test-Path $stage) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
                        New-Item -Path $stage -ItemType Directory -Force | Out-Null

                        $manifest = [ordered]@{
                            version = 1
                            created = (Get-Date).ToUniversalTime().ToString('o')
                            files   = [ordered]@{}
                        }
                        foreach ($e in $entries) {
                            $dst = Join-Path $stage $e.File
                            if (Test-Path $dst) { Remove-Item $dst -Force -ErrorAction SilentlyContinue }
                            # HARDLINK the tool into the stage instead of copying it. A hardlink is a
                            # second NTFS directory entry to the SAME file data (zero extra bytes, and
                            # instant -- no 700MB copy), and IMAPI's AddTree reads the content through
                            # it exactly like a normal file (a hardlink is NOT a reparse point). The
                            # store and the stage are both under azureFiles (same volume), which
                            # hardlinks require, and no admin is needed (unlike symlinks). Deleting the
                            # stage in the finally only drops this extra entry; the store's own entry
                            # keeps the bytes alive. Falls back to a real copy if the link can't be made
                            # (different volume / non-NTFS / unsupported) so the ISO always gets built.
                            $linked = $false
                            try {
                                New-Item -ItemType HardLink -Path $dst -Target $e.Path -ErrorAction Stop | Out-Null
                                $linked = (Test-Path $dst)
                            }
                            catch { $linked = $false }
                            if (-not $linked) { Copy-Item -Path $e.Path -Destination $dst -Force }
                            $manifest.files[$e.Url] = [ordered]@{ file = $e.File; size = $e.Size; sha1 = $e.Sha1 }
                        }
                        ($manifest | ConvertTo-Json -Depth 6) | Out-File (Join-Path $stage 'manifest.json') -Encoding utf8 -Force

                        if (Test-Path $tmpIso) { Remove-Item $tmpIso -Force -ErrorAction SilentlyContinue }
                        New-NoCloudSeedIsoWithImapi -SourceDir $stage -OutputIsoPath $tmpIso -VolumeLabel $global:MemlabsCacheVolumeLabel
                        if (-not (Test-Path $tmpIso)) { throw "ISO build produced no output for $isoPath" }

                        if (-not (Test-Path $isoPath)) {
                            Move-Item -Path $tmpIso -Destination $isoPath -Force
                        }
                        Write-Log "DownloadCache: built $([System.IO.Path]::GetFileName($isoPath)) with $($entries.Count) file(s) [$([string]::Join(', ', $keys))]." -LogOnly
                    }
                    finally {
                        # Always clean the per-PID staging dir + temp ISO, even if the
                        # IMAPI build threw, so failed/contended attempts never leak
                        # cache-build-* folders (or *.tmp) next to the store.
                        if (Test-Path $stage) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
                        if (Test-Path $tmpIso) { Remove-Item $tmpIso -Force -ErrorAction SilentlyContinue }
                    }
                }
            }
            finally {
                $mutex.ReleaseMutex()
                $mutex.Dispose()
            }
        }

        # Record the warm-cache pointer so future per-VM calls skip the hashing.
        try { Set-Content -Path $ptrPath -Value $isoPath -Force -ErrorAction SilentlyContinue } catch {}
        return $isoPath
    }
    catch {
        Write-Log "DownloadCache: Get-MemlabsCacheIsoForDeploy failed: $($_.Exception.Message). Continuing without cache." -Warning
        return $null
    }
}

function Get-MemlabsCacheStringHash {
    # Lowercase hex SHA1 of a UTF-8 string (used for both the light-signature
    # pointer and the content-addressed ISO name).
    param([string] $Text)
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    try {
        return [System.BitConverter]::ToString($sha1.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha1.Dispose() }
}

function Test-VmMediaChangeReadiness {
    # Gate every DVD-set mutation on the VM actually being in a state Hyper-V will
    # accept one in. Set-VMDvdDrive / Add-VMDvdDrive throw on a Saved or Paused VM
    # and race a VM that is still Starting or Stopping, and a mount performed at
    # the wrong moment produces the worst outcome of all: it "succeeds" at the
    # hypervisor while the guest never enumerates the disc, which then reads as a
    # media fault. Off is deliberately OK -- a disc attached to a stopped VM is
    # enumerated cleanly at boot (there is just nothing to probe in-guest yet).
    #
    # Waits (bounded) through transient states, resumes Paused/Saved, and returns a
    # STRUCTURED result so callers can say WHY they did nothing. Never throws.
    param(
        [Parameter(Mandatory)][string]$VmName,
        [int]$TimeoutSeconds = 60
    )
    $result = @{
        Ok         = $false
        VmFound    = $false
        State      = 'Unknown'
        Running    = $false
        Generation = 0
        HotPlugOk  = $false
        Uptime     = ''
        Heartbeat  = ''
        Reason     = ''
        Actions    = @()
    }
    $deadline = (Get-Date).AddSeconds([Math]::Max(0, $TimeoutSeconds))
    while ($true) {
        $vm = $null
        try { $vm = Get-VM2 -Name $VmName -Fallback }
        catch { $result.Reason = "Get-VM failed: $($_.Exception.Message)"; return $result }
        if (-not $vm) { $result.Reason = "VM not found in Hyper-V"; return $result }

        $result.VmFound = $true
        $result.State = "$($vm.State)"
        $result.Generation = [int]$vm.Generation
        try { $result.Uptime = "$($vm.Uptime)" } catch { }
        try {
            $hb = @($vm | Get-VMIntegrationService -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Heartbeat' })
            if ($hb.Count -gt 0) { $result.Heartbeat = "enabled=$($hb[0].Enabled) status=$($hb[0].PrimaryStatusDescription)" }
        }
        catch { }

        switch ("$($vm.State)") {
            'Running' {
                $result.Ok = $true
                $result.Running = $true
                # Gen1 uses IDE: media can be swapped in an existing drive while
                # running, but a NEW drive cannot be hot-added (Mount-IsoOnVm case 3).
                $result.HotPlugOk = ($result.Generation -ne 1)
                return $result
            }
            'Off' {
                $result.Ok = $true
                $result.HotPlugOk = $true
                return $result
            }
            'Paused' {
                if ((Get-Date) -ge $deadline) { $result.Reason = "VM is Paused and could not be resumed in time"; return $result }
                $result.Actions += 'Resume-VM (was Paused)'
                try { Resume-VM -Name $VmName -ErrorAction Stop } catch { $result.Reason = "Resume-VM failed: $($_.Exception.Message)"; return $result }
            }
            { $_ -in 'Saved', 'FastSaved' } {
                if ((Get-Date) -ge $deadline) { $result.Reason = "VM is $($vm.State) and could not be restored in time"; return $result }
                $result.Actions += "Start-VM (was $($vm.State))"
                try { Start-VM -Name $VmName -ErrorAction Stop } catch { $result.Reason = "Start-VM failed: $($_.Exception.Message)"; return $result }
            }
            default {
                # Starting / Stopping / Saving / Pausing / Resuming / Reset /
                # *Critical -- transient or broken. Wait it out, then report.
                if ((Get-Date) -ge $deadline) {
                    $result.Reason = "VM stayed in state '$($vm.State)' for $TimeoutSeconds`s"
                    return $result
                }
                if ($result.Actions -notcontains "waited on state '$($vm.State)'") { $result.Actions += "waited on state '$($vm.State)'" }
            }
        }
        Start-Sleep -Seconds 5
    }
}

function Write-VmMediaHostDiag {
    # Host-side answer to "was there anything to see?" -- logged whenever a guest
    # media probe comes back empty. Without it a miss is indistinguishable from a
    # VM that was off, wedged, or never had the disc attached at all.
    param(
        [Parameter(Mandatory)][string]$VmName,
        [string]$IsoPath,
        [string]$Context = 'ISO',
        [int]$Phase = 0
    )
    $tag = ""
    if ($Phase -gt 0) { $tag = "[Phase $Phase]: " }
    try {
        $vm = Get-VM2 -Name $VmName -Fallback
        if (-not $vm) {
            Write-Log "$tag$($VmName): [$Context media host diag] VM not found in Hyper-V." -Warning -LogOnly
            return
        }
        $hb = ''
        try {
            $svc = @($vm | Get-VMIntegrationService -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Heartbeat' })
            if ($svc.Count -gt 0) { $hb = "heartbeat=$($svc[0].PrimaryStatusDescription) enabled=$($svc[0].Enabled)" }
        }
        catch { }
        Write-Log "$tag$($VmName): [$Context media host diag] state=$($vm.State) status='$($vm.Status)' gen=$($vm.Generation) uptime=$($vm.Uptime) $hb" -Warning -LogOnly
        $dvds = @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)
        if ($dvds.Count -eq 0) {
            Write-Log "$tag$($VmName): [$Context media host diag] the VM has NO DVD drives attached." -Warning -LogOnly
        }
        foreach ($d in $dvds) {
            $p = if ($d.Path) { $d.Path } else { '<empty>' }
            Write-Log "$tag$($VmName): [$Context media host diag] DVD ctrl=$($d.ControllerNumber):$($d.ControllerLocation) type=$($d.ControllerType) path=$p" -Warning -LogOnly
        }
        if ($IsoPath) {
            $isoInfo = 'MISSING ON HOST'
            try {
                $f = Get-Item -LiteralPath $IsoPath -ErrorAction Stop
                $isoInfo = "size=$([Math]::Round($f.Length / 1MB))MB modified=$($f.LastWriteTime.ToString('s'))"
            }
            catch { }
            Write-Log "$tag$($VmName): [$Context media host diag] ISO '$IsoPath' $isoInfo" -Warning -LogOnly
        }
    }
    catch {
        Write-Log "$tag$($VmName): [$Context media host diag] failed: $($_.Exception.Message)" -Warning -LogOnly
    }
}

function Mount-IsoOnVm {
    # Idempotent, per-drive, multi-drive-safe ISO mount. Manages ONLY the DVD drive
    # that holds (or will hold) THIS exact ISO and never touches another disc:
    #   1. This ISO already attached to some drive  -> verified, no-op (return $true).
    #   2. An EMPTY DVD drive exists                 -> mount there (controller-specific).
    #   3. No empty drive (all busy with other ISOs) -> Add a NEW DVD drive for it.
    # Because every mount targets a specific controller/location and every eject is
    # keyed by ISO path (Dismount-IsoFromVm), multiple ISOs can be mounted on the
    # same VM at once (e.g. cache + SQL + CM). Returns $true only after verifying the
    # ISO is actually attached; never throws.
    #
    # Gen2 (SCSI) supports hot-add of a new DVD drive while running. Gen1 (IDE)
    # cannot hot-add while running -- Add-VMDvdDrive then throws, is caught, and the
    # function returns $false (opportunistic callers like the cache simply yield).
    #
    # -RepresentIfAttached: when the ISO is ALREADY attached, rebuild the VM's DVD
    # topology so the guest gets a device-arrival rather than an unreliable same-drive
    # media-arrival. Off by default (case 1 stays a cheap no-op) so opportunistic
    # callers pay nothing.
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$IsoPath,
        [string]$Context = "ISO",
        [int]$Phase = 0,
        [switch]$RepresentIfAttached,
        [int]$ReadinessTimeoutSeconds = 60
    )
    if (-not $IsoPath -or -not (Test-Path $IsoPath)) {
        Write-Log "$($VmName): $Context ISO mount skipped -- path missing: $IsoPath" -LogOnly
        return $false
    }
    $tag = ""
    if ($Phase -gt 0) { $tag = "[Phase $Phase]: " }

    # PRECONDITION: the VM must be in a state Hyper-V will accept a DVD change in.
    # A mount attempted on a Saved/Paused/half-started VM either throws or lands
    # somewhere the guest never enumerates, and the failure then surfaces much later
    # as an unexplained "media not visible in guest".
    $ready = Test-VmMediaChangeReadiness -VmName $VmName -TimeoutSeconds $ReadinessTimeoutSeconds
    if ($ready.Actions.Count -gt 0) {
        Write-Log "$tag$($VmName): $Context ISO mount readiness: state=$($ready.State) [$($ready.Actions -join '; ')]" -LogOnly
    }
    if (-not $ready.Ok) {
        Write-Log "$tag$($VmName): $Context ISO mount skipped -- VM is not in a state that accepts a DVD change (state=$($ready.State), $($ready.Reason))." -Warning
        return $false
    }

    # A same-drive eject/remount can briefly verify as attached and then settle back
    # to an empty drive. Rebuild the DVD devices instead; this is also the proven
    # recovery for guests that missed the original media-arrival event.
    if ($RepresentIfAttached) {
        try {
            $existing = @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue) | Where-Object { $_.Path -eq $IsoPath }
            if ($existing) {
                if ($ready.Running -and -not $ready.HotPlugOk) {
                    foreach ($drive in $existing) {
                        Set-VMDvdDrive -VMName $VmName -ControllerNumber $drive.ControllerNumber -ControllerLocation $drive.ControllerLocation -Path $null -ErrorAction Stop
                    }
                    Write-Log "$tag$($VmName): re-presenting $Context ISO with a same-drive eject/remount because running Gen1 cannot hot-add DVD devices" -LogOnly
                    Start-Sleep -Seconds 3
                }
                else {
                    Write-Log "$tag$($VmName): re-presenting $Context ISO with a clean DVD rebuild for a fresh guest device-arrival event" -LogOnly
                    return (Reset-AllDvdDrivesOnVm -VmName $VmName -RequiredIsoPath $IsoPath -Context $Context -Phase $Phase)
                }
            }
        }
        catch {
            Write-Log "$tag$($VmName): $Context ISO re-presentation failed: $($_.Exception.Message)" -LogOnly
            return $false
        }
    }
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $dvds = @(Get-VMDvdDrive -VMName $VmName -ErrorAction Stop)
            # 1. Already mounted with this exact ISO (idempotent).
            if ($dvds | Where-Object { $_.Path -eq $IsoPath }) { return $true }
            # 2. Reuse an empty drive.
            $empty = $dvds | Where-Object { -not $_.Path } | Select-Object -First 1
            if ($empty) {
                Set-VMDvdDrive -VMName $VmName -ControllerNumber $empty.ControllerNumber -ControllerLocation $empty.ControllerLocation -Path $IsoPath -ErrorAction Stop
            }
            else {
                # 3. All existing drives are busy with OTHER ISOs -> add a new one.
                Add-VMDvdDrive -VMName $VmName -Path $IsoPath -ErrorAction Stop
            }
            # Verify the mount landed.
            $dvds = @(Get-VMDvdDrive -VMName $VmName -ErrorAction Stop)
            if ($dvds | Where-Object { $_.Path -eq $IsoPath }) {
                Write-Log "$tag$($VmName): Mounted $Context ISO $IsoPath" -LogOnly
                # A disc was just (re)attached at the hypervisor. Any host-side
                # PSDirect session for this VM that was created BEFORE this change
                # holds a STALE optical / DOS-device view: a process can't refresh
                # its own device map, so the cached session keeps enumerating the
                # pre-mount disc set and never sees the disc we just added -- the
                # exact cached-vs-fresh split behind the CM media "cmMedia=False" and
                # SQL ISO letterless misses. Evict the cached session so the NEXT
                # Invoke-VmCommand builds a fresh, validated session that enumerates
                # the current media. Cheap (~1-2s rebuild), never throws.
                Invoke-VmSessionRefreshAfterMediaChange -VmName $VmName
                return $true
            }
        }
        catch {
            Write-Log "$tag$($VmName): $Context ISO mount attempt $attempt failed: $($_.Exception.Message)" -LogOnly
        }
        if ($attempt -lt 3) { Start-Sleep -Seconds ([Math]::Min(20, 5 * $attempt)) }
    }
    Write-Log "$tag$($VmName): Failed to mount $Context ISO $IsoPath after 3 attempts" -LogOnly
    return $false
}

# Evict a VM's cached host-side PSDirect session(s) after the host has changed
# the VM's optical/DVD layout (mount / eject / reset). Centralizes the fix for
# the whole "an existing session can't see the new drive/letter" class: rather
# than each call site remembering to refresh, every ISO primitive that mutates
# the DVD set calls this, so no host code path ever reads a stale optical view.
# The next Get-VmSession then rebuilds a fresh session that enumerates the
# current media. No-op + never throws if the eviction helper isn't loaded (e.g.
# a primitive used from a standalone script/unit test).
function Invoke-VmSessionRefreshAfterMediaChange {
    param([Parameter(Mandatory)][string]$VmName)
    try {
        if (Get-Command -Name Remove-VmSessionFromCache -ErrorAction SilentlyContinue) {
            Remove-VmSessionFromCache -VmName $VmName
        }
    }
    catch { }
}

function Confirm-IsoVisibleInGuest {
    # Host-side POSTCONDITION for a mount: confirm the GUEST actually enumerates the
    # disc we just attached, probing on a FRESH PSDirect session each attempt so a
    # stale optical view never sticks (Mount-IsoOnVm already evicted the cached
    # session; we re-evict per attempt for safety). The disc is identified by a
    # content marker at its root ($MarkerRelativePath, e.g. 'setup.exe' for SQL,
    # 'SMSSETUP\BIN\X64\Setup.exe' for CM) rather than by drive-type classification,
    # which is unreliable while a disc is busy / letterless. Any letterless optical
    # is given a temporary letter so the content probe can see it. Returns $true as
    # soon as the guest sees it, $false after the timeout. Never throws.
    #
    # This front-loads visibility to the host -- where we hold the fresh-session
    # lever -- instead of relying solely on the in-guest DSC resource to re-find the
    # media, generalizing the CM media probe as a reusable postcondition.
    #
    # A MISS IS NOT A MEASUREMENT. The probe distinguishes, and reports, the three
    # ways it can come back empty -- the guest answered and the disc genuinely is not
    # there / the guest never answered (off, booting, wedged transport) / the guest
    # rebooted underneath us -- because the correct response differs for each and the
    # old version reported all three as "media NOT visible". Pass -Diagnostics a
    # hashtable to read the classification back (Answered, Rebooted, Reason, Root).
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$VmDomainName,
        [Parameter(Mandatory)][string]$MarkerRelativePath,
        [string]$Context = 'ISO',
        [int]$TimeoutSeconds = 120,
        [int]$Phase = 0,
        [hashtable]$Diagnostics
    )
    $tag = ""
    if ($Phase -gt 0) { $tag = "[Phase $Phase]: " }
    if ($null -ne $Diagnostics) {
        $Diagnostics['Found'] = $false
        $Diagnostics['Root'] = ''
        $Diagnostics['Attempts'] = 0
        $Diagnostics['Answered'] = 0
        $Diagnostics['Rebooted'] = $false
        $Diagnostics['Reason'] = ''
    }

    # Runs IN THE GUEST. Returns a flat hashtable (string scalars + string arrays
    # only, so PSDirect serialization can't shear off a nested object) describing
    # everything needed to tell a real media fault from an unreachable/rebooting
    # guest. -deep adds the expensive collection (PnP status, System event log) and
    # is only requested on the final attempt.
    $probe = {
        param($marker, $deep)

        $r = @{
            Found         = $false
            Root          = ''
            Marker        = "$marker"
            Computer      = "$env:COMPUTERNAME"
            ProbePid      = "$PID"
            UptimeSec     = -1
            BootTimeUtc   = ''
            PendingReboot = ''
            Optical       = @()
            Volumes       = @()
            Letters       = @()
            Listing       = @()
            Assigned      = @()
            Rescan        = @()
            Events        = @()
            Errors        = @()
        }

        $scan = {
            foreach ($n in 67..90) {
                $dl = [char]$n
                try { if (Test-Path ("${dl}:\$marker")) { return "${dl}:" } } catch { }
            }
            return $null
        }

        # Boot time first: a drop in UptimeSec between attempts is the ONLY way the
        # host can tell "the guest rebooted underneath the probe" from "the guest
        # never had the disc".
        try {
            $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
            $r.BootTimeUtc = $os.LastBootUpTime.ToUniversalTime().ToString('s')
            $r.UptimeSec = [int]((Get-Date) - $os.LastBootUpTime).TotalSeconds
        }
        catch { $r.Errors += "uptime: $($_.Exception.Message)" }

        $root = & $scan
        if ($root) {
            $r.Found = $true
            $r.Root = $root
            return $r
        }

        # Give any letterless optical volume a letter so the content probe sees it.
        try {
            $letterless = @(Get-CimInstance -ClassName Win32_Volume -Filter 'DriveType = 5' -ErrorAction SilentlyContinue | Where-Object { -not $_.DriveLetter })
            if ($letterless.Count -gt 0) {
                $free = @()
                foreach ($n in 70..90) { $l = [char]$n; if (-not (Test-Path "${l}:\")) { $free += $l } }
                $i = 0
                foreach ($vol in $letterless) {
                    if ($i -ge $free.Count) { $r.Assigned += "no free letter left for '$($vol.Label)'"; break }
                    $want = "$($free[$i]):"
                    try {
                        Set-CimInstance -InputObject $vol -Property @{ DriveLetter = $want } -ErrorAction Stop
                        $r.Assigned += "letterless '$($vol.Label)' cap=$([Math]::Round($vol.Capacity / 1MB))MB -> $want"
                    }
                    catch { $r.Assigned += "letterless '$($vol.Label)' -> $want FAILED: $($_.Exception.Message)" }
                    $i++
                }
            }
            else { $r.Assigned += 'no letterless optical volumes' }
        }
        catch { $r.Errors += "letter assign: $($_.Exception.Message)" }

        $root = & $scan
        if (-not $root) {
            # Nudge a device rescan and re-scan once more before giving up this attempt.
            # Both exit codes are recorded: a rescan that never ran (pnputil 5 =
            # access denied, diskpart absent) is otherwise indistinguishable from a
            # rescan that ran and found nothing. Output is CAPTURED, never sent to
            # `*>$null` -- that form makes PowerShell 7 throw on a native command
            # ("StandardOutputEncoding is only supported when standard output is
            # redirected"), which is how the old diskpart rescan silently never ran.
            $ep = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                try {
                    $pnpOut = @(& pnputil.exe /scan-devices 2>&1)
                    $r.Rescan += "pnputil /scan-devices exit=$LASTEXITCODE '$(($pnpOut | Select-Object -Last 1) -replace '\s+', ' ')'"
                }
                catch { $r.Rescan += "pnputil threw: $($_.Exception.Message)" }
                $dpScript = Join-Path $env:TEMP "memlabs-rescan-$PID.txt"
                try {
                    Set-Content -LiteralPath $dpScript -Value 'rescan' -Encoding ASCII -Force
                    $dpOut = @(& diskpart.exe /s $dpScript 2>&1 | Where-Object { "$_".Trim() })
                    $r.Rescan += "diskpart rescan exit=$LASTEXITCODE '$(($dpOut | Select-Object -Last 1) -replace '\s+', ' ')'"
                }
                catch { $r.Rescan += "diskpart threw: $($_.Exception.Message)" }
                finally { Remove-Item -LiteralPath $dpScript -Force -ErrorAction SilentlyContinue }
            }
            finally { $ErrorActionPreference = $ep }
            $root = & $scan
        }
        if ($root) {
            $r.Found = $true
            $r.Root = $root
            return $r
        }

        # ---- Miss. Collect what the guest DOES see so the log answers "why". ----
        try {
            $cd = @(Get-CimInstance -ClassName Win32_CDROMDrive -ErrorAction Stop)
            if ($cd.Count -eq 0) { $r.Optical += 'Win32_CDROMDrive: none' }
            foreach ($c in $cd) { $r.Optical += "$($c.Drive) mediaLoaded=$($c.MediaLoaded) status=$($c.Status) id='$($c.DeviceID)'" }
        }
        catch { $r.Errors += "Win32_CDROMDrive: $($_.Exception.Message)" }

        try {
            $vols = @(Get-CimInstance -ClassName Win32_Volume -Filter 'DriveType = 5' -ErrorAction Stop)
            if ($vols.Count -eq 0) { $r.Volumes += 'Win32_Volume DriveType=5: none' }
            foreach ($v in $vols) {
                $dl = if ($v.DriveLetter) { $v.DriveLetter } else { '<none>' }
                $r.Volumes += "$dl label='$($v.Label)' fs=$($v.FileSystem) cap=$([Math]::Round($v.Capacity / 1MB))MB"
            }
        }
        catch { $r.Errors += "Win32_Volume: $($_.Exception.Message)" }

        try {
            foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
                if ($d.DriveType -ne [System.IO.DriveType]::CDRom) { continue }
                $ready = $d.IsReady
                $label = ''
                if ($ready) { try { $label = $d.VolumeLabel } catch { } }
                $r.Letters += "$($d.Name) ready=$ready label='$label'"
            }
            if ($r.Letters.Count -eq 0) { $r.Letters += '.NET DriveInfo: no CDRom drives' }
        }
        catch { $r.Errors += "DriveInfo: $($_.Exception.Message)" }

        # Directory listing of every optical root -- proves whether a disc is
        # mounted but holding the WRONG content (e.g. the cache disc, not SQL).
        try {
            foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
                if ($d.DriveType -ne [System.IO.DriveType]::CDRom -or -not $d.IsReady) { continue }
                $names = @(Get-ChildItem -LiteralPath $d.RootDirectory.FullName -Force -ErrorAction SilentlyContinue |
                        Select-Object -First 12 -ExpandProperty Name)
                $r.Listing += "$($d.Name) [$($names -join ', ')]"
            }
            if ($r.Listing.Count -eq 0) { $r.Listing += 'no readable optical roots to list' }
        }
        catch { $r.Errors += "listing: $($_.Exception.Message)" }

        try {
            $pend = @()
            if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $pend += 'CBS' }
            if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $pend += 'WU' }
            $sessionManagerPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
            $sessionManager = Get-ItemProperty -LiteralPath $sessionManagerPath -ErrorAction Stop
            $pfroProperty = $sessionManager.PSObject.Properties['PendingFileRenameOperations']
            $pfro = if ($pfroProperty) { $pfroProperty.Value } else { $null }
            if ($pfro) { $pend += 'PendingFileRename' }
            $r.PendingReboot = if ($pend.Count -gt 0) { $pend -join '+' } else { 'no' }
        }
        catch { $r.Errors += "pendingReboot: $($_.Exception.Message)" }

        if ($deep) {
            try {
                if (Get-Command -Name Get-PnpDevice -ErrorAction SilentlyContinue) {
                    foreach ($p in @(Get-PnpDevice -Class CDROM -ErrorAction SilentlyContinue)) {
                        $r.Optical += "PnP '$($p.FriendlyName)' status=$($p.Status) problem=$($p.ProblemCode) id='$($p.InstanceId)'"
                    }
                }
            }
            catch { $r.Errors += "Get-PnpDevice: $($_.Exception.Message)" }
            try {
                $since = (Get-Date).AddMinutes(-20)
                $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since } -MaxEvents 200 -ErrorAction SilentlyContinue |
                        Where-Object { $_.ProviderName -match 'cdrom|storvsc|disk|partmgr|volmgr|Kernel-PnP|volsnap' } |
                        Select-Object -First 15)
                foreach ($e in $ev) {
                    $m = "$($e.Message)" -replace '\s+', ' '
                    if ($m.Length -gt 160) { $m = $m.Substring(0, 160) + '...' }
                    $r.Events += "$($e.TimeCreated.ToString('HH:mm:ss')) $($e.ProviderName)/$($e.Id) $m"
                }
                if ($r.Events.Count -eq 0) { $r.Events += 'no storage/PnP System events in the last 20 min (the guest saw NO device or media arrival)' }
            }
            catch { $r.Errors += "Get-WinEvent: $($_.Exception.Message)" }
        }

        return $r
    }

    $deadline = (Get-Date).AddSeconds([int]$TimeoutSeconds)
    $attempt = 0
    $answered = 0
    $rebooted = $false
    $lastUptime = -1
    $lastOut = $null
    $failReasons = New-Object System.Collections.Generic.List[string]
    while ((Get-Date) -lt $deadline) {
        $attempt++
        # Fresh session each attempt: a runspace created before the disc arrived
        # holds a stale optical view and would never see it (the whole bug class).
        Invoke-VmSessionRefreshAfterMediaChange -VmName $VmName
        $deep = ((Get-Date).AddSeconds(8) -ge $deadline)
        $r = Invoke-VmCommand -VmName $VmName -VmDomainName $VmDomainName -ScriptBlock $probe -ArgumentList @($MarkerRelativePath, $deep) -SuppressLog -DisplayName "$Context media visible? ($attempt)"
        $out = if ($r) { $r.ScriptBlockOutput } else { $null }

        if (-not $r -or ($r.ScriptBlockFailed -and $out -isnot [hashtable])) {
            # The guest never ran the probe. This is NOT evidence about the media.
            $why = if (-not $r) { 'Invoke-VmCommand returned nothing' }
            elseif ($r.ChannelBroken) { 'PSDirect transport broken (no session)' }
            elseif ($r.TimedOut) { 'probe timed out' }
            elseif ($r.ErrorDetails) { "error: $($r.ErrorDetails)" }
            else { 'no session / no output' }
            $failReasons.Add("attempt $attempt`: $why")
            Write-Log "$tag$($VmName): $Context media probe could not run [attempt $attempt]: $why" -LogOnly
            Start-Sleep -Seconds 8
            continue
        }

        if ($out -isnot [hashtable]) {
            $failReasons.Add("attempt $attempt`: guest returned '$($out.GetType().Name)' instead of a result")
            Start-Sleep -Seconds 8
            continue
        }

        $answered++
        $lastOut = $out
        $up = [int]$out.UptimeSec
        if ($lastUptime -ge 0 -and $up -ge 0 -and $up -lt $lastUptime) {
            $rebooted = $true
            Write-Log "$tag$($VmName): $Context media probe: the guest REBOOTED mid-probe (uptime $lastUptime`s -> $up`s, boot $($out.BootTimeUtc)Z). A disc already inserted is not re-announced across a guest reboot." -Warning -LogOnly
        }
        $lastUptime = $up

        if ($out.Found) {
            Write-Log "$tag$($VmName): $Context media visible in guest at $($out.Root) [attempt $attempt, sessionPid=$($out.ProbePid), guest uptime $($up)s]." -LogOnly
            if ($null -ne $Diagnostics) {
                $Diagnostics['Found'] = $true
                $Diagnostics['Root'] = "$($out.Root)"
                $Diagnostics['Attempts'] = $attempt
                $Diagnostics['Answered'] = $answered
                $Diagnostics['Rebooted'] = $rebooted
            }
            return $true
        }
        Start-Sleep -Seconds 8
    }

    if ($null -ne $Diagnostics) {
        $Diagnostics['Attempts'] = $attempt
        $Diagnostics['Answered'] = $answered
        $Diagnostics['Rebooted'] = $rebooted
    }

    if ($answered -eq 0) {
        # Nothing was measured. Saying "media not visible" here would be a
        # confident report about a probe that never ran.
        $summary = if ($failReasons.Count -gt 0) { ($failReasons | Select-Object -Last 3) -join ' | ' } else { 'no reason captured' }
        Write-Log "$tag$($VmName): $Context media state UNKNOWN -- the guest did not answer any of $attempt probe(s) in ~$([int]$TimeoutSeconds)s, so nothing about the media was measured. Last: $summary" -Warning -LogOnly
        if ($null -ne $Diagnostics) { $Diagnostics['Reason'] = 'guest-unreachable' }
        Write-VmMediaHostDiag -VmName $VmName -Context $Context -Phase $Phase
        return $false
    }

    Write-Log "$tag$($VmName): $Context media NOT visible in guest after ~$([int]$TimeoutSeconds)s (marker '$MarkerRelativePath'); $answered of $attempt probe(s) answered$(if ($rebooted) { ', guest rebooted mid-probe' }); leaving it to the in-guest re-enumeration." -Warning -LogOnly
    if ($null -ne $Diagnostics) { $Diagnostics['Reason'] = if ($rebooted) { 'guest-rebooted' } else { 'marker-absent' } }
    if ($lastOut) {
        Write-Log "$tag$($VmName): [$Context media guest diag] host=$($lastOut.Computer) sessionPid=$($lastOut.ProbePid) uptime=$($lastOut.UptimeSec)s boot=$($lastOut.BootTimeUtc)Z pendingReboot=$($lastOut.PendingReboot)" -Warning -LogOnly
        foreach ($k in @('Optical', 'Volumes', 'Letters', 'Listing', 'Assigned', 'Rescan', 'Events', 'Errors')) {
            foreach ($line in @($lastOut.$k)) {
                if ($line) { Write-Log "$tag$($VmName): [$Context media guest diag] $k`: $line" -Warning -LogOnly }
            }
        }
    }
    Write-VmMediaHostDiag -VmName $VmName -Context $Context -Phase $Phase
    return $false
}

function Dismount-IsoFromVm {
    # Idempotent, per-drive eject. Ejects ONLY the drive(s) whose media is this exact
    # ISO path -- leaves every other mounted ISO and every empty drive untouched.
    # No-op when the ISO isn't mounted. Never throws.
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$IsoPath,
        [string]$Context = "ISO",
        [int]$Phase = 0
    )
    $tag = ""
    if ($Phase -gt 0) { $tag = "[Phase $Phase]: " }
    try {
        foreach ($d in @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)) {
            if ($d.Path -and $d.Path -eq $IsoPath) {
                Set-VMDvdDrive -VMName $VmName -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -Path $null -ErrorAction SilentlyContinue
                Write-Log "$tag$($VmName): Ejected $Context ISO $IsoPath" -LogOnly
            }
        }
    }
    catch {
        Write-Log "$tag$($VmName): $Context ISO eject failed: $($_.Exception.Message)" -LogOnly
    }
}

function Repair-PrimaryPrepopulationPayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$VirtualMachine,
        [Parameter(Mandatory)][string]$VmDomainName,
        [Parameter(Mandatory)][object]$AzureFileList,
        [Parameter(Mandatory)][string]$AzureFilesPath,
        [int]$Phase = 8,
        [switch]$RequireDomainIdentity,
        [hashtable]$Diagnostics = @{}
    )

    if ($null -eq $Diagnostics) { $Diagnostics = @{} }
    $Diagnostics.Retryable = $false
    $vmName = "$($VirtualMachine.vmName)"
    if (-not $vmName -or "$($VirtualMachine.role)" -ne 'Primary') {
        Write-Log "[Phase $Phase]: Primary prepopulation repair requires a Primary VM with a name." -Failure
        return $false
    }
    if (-not $VirtualMachine.cmInstallDir) {
        Write-Log "[Phase $Phase]: ${vmName}: Cannot repair prepopulation payload because cmInstallDir is missing." -Failure
        return $false
    }

    $driveLetter = Split-Path -Path "$($VirtualMachine.cmInstallDir)" -Qualifier
    if (-not $driveLetter) {
        Write-Log "[Phase $Phase]: ${vmName}: Cannot derive the OSD drive from cmInstallDir '$($VirtualMachine.cmInstallDir)'." -Failure
        return $false
    }
    $osdRoot = "$($driveLetter.TrimEnd('\'))\OSD"
    $requiredOs = @('Windows 11 24h2', 'Windows 10 22h2')
    $applicationPayloads = @()
    foreach ($tool in @($AzureFileList.Tools | Where-Object { $_.Appinstall -eq $true })) {
        $fileName = "$($tool.AppMsi)"
        $directoryName = "$($tool.Name)"
        if (-not $fileName -or [IO.Path]::GetFileName($fileName) -ne $fileName -or [IO.Path]::GetExtension($fileName) -ne '.msi' -or
            -not $directoryName -or [IO.Path]::GetFileName($directoryName) -ne $directoryName -or $directoryName -in @('.', '..')) {
            Write-Log "[Phase $Phase]: ${vmName}: Application '$directoryName' must declare a source directory name and MSI filename without path components." -Failure
            return $false
        }
        $applicationSource = Join-Path $AzureFilesPath "tools\$fileName"
        $sha256 = ''
        $sourceError = "Host installer is missing: $applicationSource"
        try {
            if (Test-Path -LiteralPath $applicationSource -PathType Leaf -ErrorAction Stop) {
                $sha256 = (Get-FileHash -LiteralPath $applicationSource -Algorithm SHA256 -ErrorAction Stop).Hash
            }
        }
        catch { $sourceError = "Host installer could not be verified: $applicationSource. $($_.Exception.Message)" }
        $applicationPayloads += [pscustomobject]@{
            DirectoryName = $directoryName
            FileName      = $fileName
            Sha256        = $sha256
            SourceError   = $sourceError
        }
    }
    $probeScript = {
        param($osdRoot, $applicationPayloads)
        $required = @('Windows 11 24h2', 'Windows 10 22h2')
        $missing = @($required | Where-Object {
                -not (Test-Path -LiteralPath (Join-Path $osdRoot "$_\sources\install.wim") -PathType Leaf) -or
                (Test-Path -LiteralPath (Join-Path $osdRoot "$_\.memlabs-copy.pending") -PathType Leaf)
            })
        $sitePresent = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -ErrorAction Stop
        if ($sitePresent) {
            $installedSiteCode = Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -Name 'Site Code' -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace($installedSiteCode)) { throw 'Existing ConfigMgr identification has no site code.' }
        }
        $missingApplications = @()
        $applicationReadErrors = @()
        foreach ($application in $applicationPayloads) {
            $path = Join-Path "C:\Apps\$($application.DirectoryName)" $application.FileName
            try {
                if (-not $application.Sha256 -or -not (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop) -or
                    (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $application.Sha256 -or
                    (Get-Item -LiteralPath $path -ErrorAction Stop).LinkType -eq 'HardLink') {
                    $missingApplications += "$($application.DirectoryName)\$($application.FileName)"
                }
            }
            catch {
                $missingApplications += "$($application.DirectoryName)\$($application.FileName)"
                $applicationReadErrors += "Could not inspect optional application source '$path': $($_.Exception.Message)"
            }
        }
        [pscustomobject]@{
            BaselinesPresent = (Test-Path -LiteralPath 'C:\tools\baselines.zip' -PathType Leaf) -and
                -not (Test-Path -LiteralPath 'C:\tools\.memlabs-baselines.pending' -PathType Leaf)
            MissingOs        = [string[]]$missing
            MissingApplications = [string[]]$missingApplications
            SitePresent = [bool]$sitePresent
            ApplicationReadErrors = [string[]]$applicationReadErrors
        }
    }
    $readState = {
        param([string]$DisplayName)
        $Diagnostics.Retryable = $true
        $result = Invoke-VmCommand -VmName $vmName -VmDomainName $VmDomainName `
            -RequireDomainIdentity:$RequireDomainIdentity -AsJob -TimeoutSeconds 120 `
            -DisplayName $DisplayName -ScriptBlock $probeScript -ArgumentList $osdRoot, $applicationPayloads
        if (-not $result -or $result.ScriptBlockFailed -isnot [bool]) {
            $Diagnostics.Retryable = $false
            Write-Log "[Phase $Phase]: ${vmName}: Primary prepopulation probe returned an invalid result envelope." -Failure
            return $null
        }
        if ($result.ScriptBlockFailed) {
            $detail = (@($result.ErrorDetails) + @($result.ScriptBlockOutput) | Where-Object { $_ }) -join '; '
            Write-Log "[Phase $Phase]: ${vmName}: Could not inspect Primary prepopulation payload: $detail" -Failure
            return $null
        }
        $states = @($result.ScriptBlockOutput | Where-Object {
                $_ -and $_.PSObject.Properties['BaselinesPresent'] -and $_.PSObject.Properties['MissingOs'] -and
                $_.PSObject.Properties['MissingApplications'] -and $_.PSObject.Properties['SitePresent']
            })
        if ($states.Count -ne 1 -or $states[0].BaselinesPresent -isnot [bool] -or $states[0].SitePresent -isnot [bool]) {
            $Diagnostics.Retryable = $false
            Write-Log "[Phase $Phase]: ${vmName}: Primary prepopulation probe returned invalid or ambiguous state." -Failure
            return $null
        }
        $Diagnostics.Retryable = $false
        return $states[0]
    }

    $state = & $readState 'Inspect Primary prepopulation payload'
    if ($null -eq $state) { return $false }
    $Diagnostics.RetainedSite = $state.SitePresent
    foreach ($readError in $state.ApplicationReadErrors) { Write-Log "[Phase $Phase]: ${vmName}: $readError. Source repair will be attempted." -LogOnly }
    $missingOs = @($state.MissingOs | ForEach-Object { "$_" })
    $missingApplications = @($state.MissingApplications | ForEach-Object { "$_" })
    if ($state.BaselinesPresent -and $missingOs.Count -eq 0 -and $missingApplications.Count -eq 0) {
        Write-Log "[Phase $Phase]: ${vmName}: Primary prepopulation payload is complete." -LogOnly
        return $true
    }

    Write-Log "[Phase $Phase]: ${vmName}: Repairing Primary prepopulation payload (baselinesPresent=$($state.BaselinesPresent), missingOS=$($missingOs -join ', '), missingMSI=$($missingApplications -join ', '))."
    Write-Progress2 -Activity "${vmName}: Pre-populating ConfigMgr content" -Status 'Repairing missing payload' -Force

    if (-not $state.BaselinesPresent) {
        Write-Progress2 -Activity "${vmName}: Pre-populating ConfigMgr content" -Status 'Copying baselines.zip' -Force
        $baselineSource = Join-Path $AzureFilesPath 'support\baselines.zip'
        if (-not (Test-Path -LiteralPath $baselineSource -PathType Leaf)) {
            Write-Log "[Phase $Phase]: ${vmName}: Cannot repair baselines.zip; host source is missing: $baselineSource" -Failure
            return $false
        }
        $baselineLength = (Get-Item -LiteralPath $baselineSource -ErrorAction Stop).Length
        $Diagnostics.Retryable = $true
        $pendingBaseline = Invoke-VmCommand -VmName $vmName -VmDomainName $VmDomainName `
            -RequireDomainIdentity:$RequireDomainIdentity -AsJob -TimeoutSeconds 120 `
            -DisplayName 'Prepare Primary baseline copy' -ScriptBlock {
            New-Item -Path 'C:\tools' -ItemType Directory -Force -ErrorAction Stop | Out-Null
            Set-Content -LiteralPath 'C:\tools\.memlabs-baselines.pending' -Value 'Copy pending' -Encoding ASCII -ErrorAction Stop
            'BASELINE_COPY_PENDING'
        }
        if (-not $pendingBaseline -or $pendingBaseline.ScriptBlockFailed -isnot [bool]) {
            $Diagnostics.Retryable = $false
            Write-Log "[Phase $Phase]: ${vmName}: Baseline preparation returned an invalid result envelope." -Failure
            return $false
        }
        if ($pendingBaseline.ScriptBlockFailed -or $pendingBaseline.ScriptBlockOutput -notcontains 'BASELINE_COPY_PENDING') {
            Write-Log "[Phase $Phase]: ${vmName}: Could not mark baselines.zip as incomplete before copying." -Failure
            return $false
        }
        $baselineCopied = Copy-ItemSafe -VmName $vmName -VMDomainName $VmDomainName `
            -Path $baselineSource -Destination 'C:\tools' -Recurse -Container -Force `
            -RequireDomainIdentity:$RequireDomainIdentity
        if (-not $baselineCopied) {
            Write-Log "[Phase $Phase]: ${vmName}: Failed to copy baselines.zip to C:\tools." -Failure
            return $false
        }
        $verifiedBaseline = Invoke-VmCommand -VmName $vmName -VmDomainName $VmDomainName `
            -RequireDomainIdentity:$RequireDomainIdentity -AsJob -TimeoutSeconds 120 `
            -DisplayName 'Verify Primary baseline copy' -ScriptBlock {
            param([long]$expectedLength)
            $baseline = Get-Item -LiteralPath 'C:\tools\baselines.zip' -ErrorAction Stop
            if ($baseline.Length -ne $expectedLength) { throw 'Copied baselines.zip length does not match the host source.' }
            Remove-Item -LiteralPath 'C:\tools\.memlabs-baselines.pending' -Force -ErrorAction Stop
            'BASELINE_COPY_VERIFIED'
        } -ArgumentList $baselineLength
        if (-not $verifiedBaseline -or $verifiedBaseline.ScriptBlockFailed -isnot [bool]) {
            $Diagnostics.Retryable = $false
            Write-Log "[Phase $Phase]: ${vmName}: Baseline verification returned an invalid result envelope." -Failure
            return $false
        }
        if ($verifiedBaseline.ScriptBlockFailed -or $verifiedBaseline.ScriptBlockOutput -notcontains 'BASELINE_COPY_VERIFIED') {
            Write-Log "[Phase $Phase]: ${vmName}: Could not verify the completed baselines.zip copy." -Failure
            return $false
        }
    }

    foreach ($sourceId in $missingApplications) {
        $matchingPayloads = @($applicationPayloads | Where-Object { "$($_.DirectoryName)\$($_.FileName)" -eq $sourceId })
        if ($matchingPayloads.Count -ne 1) {
            $Diagnostics.Retryable = $false
            Write-Log "[Phase $Phase]: ${vmName}: Application source '$sourceId' is not uniquely identified by the configured tool name and MSI filename." -Failure
            return $false
        }
        $application = $matchingPayloads[0]
        $fileName = $application.FileName
        try {
            $Diagnostics.Retryable = $false
            if (-not $application.Sha256) { throw [IO.IOException]::new($application.SourceError) }
            $destination = "C:\Apps\$($application.DirectoryName)"
            Write-Progress2 -Activity "${vmName}: Pre-populating ConfigMgr content" -Status "Copying $fileName" -Force
            $Diagnostics.Retryable = $true
            $preparedApplication = Invoke-VmCommand -VmName $vmName -VmDomainName $VmDomainName `
                -RequireDomainIdentity:$RequireDomainIdentity -AsJob -TimeoutSeconds 120 `
                -DisplayName "Prepare Primary application source ($fileName)" -ScriptBlock {
                param($destination)
                New-Item -Path $destination -ItemType Directory -Force -ErrorAction Stop | Out-Null
                'APPLICATION_SOURCE_READY'
            } -ArgumentList $destination
            if (-not $preparedApplication -or $preparedApplication.ScriptBlockFailed -isnot [bool] -or
                $preparedApplication.ScriptBlockFailed -or $preparedApplication.ScriptBlockOutput -notcontains 'APPLICATION_SOURCE_READY') {
                throw "Could not prepare application source directory '$destination'."
            }
            $pendingPath = Join-Path $destination ".$fileName.memlabs-pending"
            if (-not (Copy-ItemSafe -VmName $vmName -VMDomainName $VmDomainName `
                        -Path (Join-Path $AzureFilesPath "tools\$fileName") -Destination $pendingPath -Force `
                        -RequireDomainIdentity:$RequireDomainIdentity)) {
                throw "Could not copy '$fileName' to '$pendingPath'."
            }
            $applicationVerified = Invoke-VmCommand -VmName $vmName -VmDomainName $VmDomainName `
                -RequireDomainIdentity:$RequireDomainIdentity -AsJob -TimeoutSeconds 120 `
                -DisplayName "Verify Primary application source ($fileName)" -ScriptBlock {
                param($pendingPath, $finalPath, $expectedHash)
                if ((Get-FileHash -LiteralPath $pendingPath -Algorithm SHA256 -ErrorAction Stop).Hash -ne $expectedHash) {
                    throw "Application source copy has an unexpected SHA-256: $pendingPath"
                }
                Move-Item -LiteralPath $pendingPath -Destination $finalPath -Force -ErrorAction Stop
                'APPLICATION_SOURCE_VERIFIED'
            } -ArgumentList $pendingPath, (Join-Path $destination $fileName), $application.Sha256
            if (-not $applicationVerified -or $applicationVerified.ScriptBlockFailed -isnot [bool] -or
                $applicationVerified.ScriptBlockFailed -or $applicationVerified.ScriptBlockOutput -notcontains 'APPLICATION_SOURCE_VERIFIED') {
                throw "Application source verification failed for '$fileName'; the previous source was not intentionally removed."
            }
        }
        catch {
            if (-not $state.SitePresent) {
                Write-Log "[Phase $Phase]: ${vmName}: Application source '$fileName' failed: $($_.Exception.Message)" -Failure
                return $false
            }
            Write-Log "[Phase $Phase]: ${vmName}: Optional application source '$fileName' could not be refreshed on this retained site: $($_.Exception.Message). Phase 8 will warn and skip unavailable demo applications." -Warning
        }
    }

    $Diagnostics.Retryable = $false
    $isoById = @{}
    foreach ($osId in $requiredOs) {
        $entries = @($AzureFileList.OSISO | Where-Object { $_.id -eq $osId })
        $isoNames = @()
        if ($entries.Count -eq 1) {
            $isoNames = @($entries[0].filename | Where-Object { $_ -and $_.ToLowerInvariant().EndsWith('.iso') })
        }
        if ($entries.Count -eq 1 -and $isoNames.Count -eq 1) {
            $isoById[$osId] = Join-Path $AzureFilesPath $isoNames[0]
        }
        elseif ($missingOs -contains $osId) {
            Write-Log "[Phase $Phase]: ${vmName}: Cannot repair '$osId'; expected exactly one ISO entry but found entries=$($entries.Count), isoFiles=$($isoNames.Count)." -Failure
            return $false
        }
    }

    foreach ($osId in $missingOs) {
        $Diagnostics.Retryable = $false
        $isoPath = $isoById[$osId]
        if (-not $isoPath -or -not (Test-Path -LiteralPath $isoPath -PathType Leaf)) {
            Write-Log "[Phase $Phase]: ${vmName}: Cannot repair '$osId'; host ISO is missing: $isoPath" -Failure
            return $false
        }

        foreach ($knownIsoPath in @($isoById.Values | Where-Object { $_ })) {
            Dismount-IsoFromVm -VmName $vmName -IsoPath $knownIsoPath -Context 'OS prepopulation' -Phase $Phase
        }
        $Diagnostics.Retryable = $true
        if (-not (Mount-IsoOnVm -VmName $vmName -IsoPath $isoPath -Context "OS prepopulation ($osId)" -Phase $Phase)) {
            Write-Log "[Phase $Phase]: ${vmName}: Failed to mount '$osId' ISO for prepopulation repair." -Failure
            return $false
        }
        if (-not (Confirm-IsoVisibleInGuest -VmName $vmName -VmDomainName $VmDomainName `
                    -MarkerRelativePath 'sources\install.wim' -Context "OS prepopulation ($osId)" `
                    -TimeoutSeconds 120 -Phase $Phase)) {
            Dismount-IsoFromVm -VmName $vmName -IsoPath $isoPath -Context "OS prepopulation ($osId)" -Phase $Phase
            Write-Log "[Phase $Phase]: ${vmName}: '$osId' ISO mounted on the host but never became visible in the guest." -Failure
            return $false
        }

        try {
            $destination = "$osdRoot\$osId"
            Write-Progress2 -Activity "${vmName}: Pre-populating ConfigMgr content" -Status "Copying $osId" -Force
            $copyResult = Invoke-VmCommand -VmName $vmName -VmDomainName $VmDomainName `
                -RequireDomainIdentity:$RequireDomainIdentity -AsJob -TimeoutSeconds 3600 `
                -DisplayName "Repair Primary OSD media ($osId)" -ScriptBlock {
                param($destination)
                $media = @(Get-Volume -ErrorAction Stop |
                        Where-Object { $_.DriveType -eq 'CD-ROM' -and $_.DriveLetter } |
                        Where-Object { Test-Path -LiteralPath "$($_.DriveLetter):\sources\install.wim" })
                if ($media.Count -ne 1) {
                    $visible = @($media | ForEach-Object { "$($_.DriveLetter): '$($_.FileSystemLabel)'" }) -join ', '
                    throw "Expected exactly one mounted OS ISO with sources\install.wim; found $($media.Count): $visible"
                }
                $sourceRoot = "$($media[0].DriveLetter):\"
                $sourceWim = Get-Item -LiteralPath (Join-Path $sourceRoot 'sources\install.wim') -ErrorAction Stop
                New-Item -Path $destination -ItemType Directory -Force -ErrorAction Stop | Out-Null
                $pendingPath = Join-Path $destination '.memlabs-copy.pending'
                Set-Content -LiteralPath $pendingPath -Value 'Copy pending' -Encoding ASCII -ErrorAction Stop
                Copy-Item -Path "$sourceRoot*" -Destination $destination -Recurse -Force -Confirm:$false -ErrorAction Stop
                $wim = Get-Item -LiteralPath (Join-Path $destination 'sources\install.wim') -ErrorAction Stop
                if ($wim.Length -ne $sourceWim.Length) { throw 'Copied install.wim length does not match the mounted media.' }
                Remove-Item -LiteralPath $pendingPath -Force -ErrorAction Stop
                [pscustomobject]@{ Path = $wim.FullName; Length = $wim.Length }
            } -ArgumentList $destination
            if ($copyResult.ScriptBlockFailed) {
                $detail = (@($copyResult.ErrorDetails) + @($copyResult.ScriptBlockOutput) | Where-Object { $_ }) -join '; '
                Write-Log "[Phase $Phase]: ${vmName}: Failed to copy '$osId' media into '$destination': $detail" -Failure
                return $false
            }
        }
        finally {
            Dismount-IsoFromVm -VmName $vmName -IsoPath $isoPath -Context "OS prepopulation ($osId)" -Phase $Phase
        }
    }

    $verified = & $readState 'Verify Primary prepopulation payload'
    if ($null -eq $verified) { return $false }
    $stillMissing = @($verified.MissingOs | ForEach-Object { "$_" })
    $stillMissingApplications = @($verified.MissingApplications | ForEach-Object { "$_" })
    if (-not $verified.BaselinesPresent -or $stillMissing.Count -gt 0 -or
        ($stillMissingApplications.Count -gt 0 -and -not $state.SitePresent)) {
        $Diagnostics.Retryable = $true
        Write-Log "[Phase $Phase]: ${vmName}: Prepopulation repair verification failed (baselinesPresent=$($verified.BaselinesPresent), missingOS=$($stillMissing -join ', '), missingMSI=$($stillMissingApplications -join ', '))." -Failure
        return $false
    }
    if ($stillMissingApplications.Count -gt 0) {
        Write-Log "[Phase $Phase]: ${vmName}: Required Primary payload is ready; optional retained-site MSI sources remain unverified: $($stillMissingApplications -join ', '). These applications may be skipped." -Warning
        Write-Progress2 -Activity "${vmName}: Pre-populating ConfigMgr content" -Status 'Required payload ready; optional app warnings' -Completed -Force
        return $true
    }

    Write-Log "[Phase $Phase]: ${vmName}: Primary prepopulation payload repair completed and verified." -Success
    Write-Progress2 -Activity "${vmName}: Pre-populating ConfigMgr content" -Status 'Done' -Completed -Force
    return $true
}

function Reset-IsoDriveOnVm {
    # Strongest guest re-enumeration short of a reboot: REMOVE the DVD drive that
    # holds this exact ISO and ADD a brand-new one back. The guest then sees a
    # device-arrival (a whole new optical device), not merely a media-arrival, so
    # it reliably surfaces a disc that a plain media toggle (eject+remount on the
    # same drive) failed to -- e.g. an ISO left inserted across a guest reboot,
    # where Hyper-V never re-raises any arrival event. Touches ONLY the drive(s)
    # whose media is this exact ISO path; every other DVD drive / ISO is left
    # alone. Requires a Gen2 (SCSI) VM to hot-add while running (Gen1/IDE can't --
    # Mount-IsoOnVm catches that and returns $false). Returns $true only after
    # verifying the ISO is attached again; never throws.
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$IsoPath,
        [string]$Context = "ISO",
        [int]$Phase = 0
    )
    $tag = ""
    if ($Phase -gt 0) { $tag = "[Phase $Phase]: " }
    try {
        foreach ($d in @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)) {
            if ($d.Path -and $d.Path -eq $IsoPath) {
                Remove-VMDvdDrive -VMName $VmName -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -ErrorAction SilentlyContinue
                Write-Log "$tag$($VmName): Removed $Context DVD drive (held $IsoPath) for a fresh device re-add" -LogOnly
            }
        }
    }
    catch {
        Write-Log "$tag$($VmName): $Context DVD drive remove failed: $($_.Exception.Message)" -LogOnly
    }
    Start-Sleep -Seconds 3
    # Add a fresh DVD drive back with the ISO (Mount-IsoOnVm case 3: all drives
    # busy / none present -> Add-VMDvdDrive), which fires the device-arrival event.
    return (Mount-IsoOnVm -VmName $VmName -IsoPath $IsoPath -Context $Context -Phase $Phase)
}

function Reset-AllDvdDrivesOnVm {
    # De-churn a VM's optical layout by rebuilding it from scratch, preserving
    # every disc that should be mounted. Repeated per-disc add/eject/remove churn
    # (e.g. an escalating "make the guest see it" loop) leaves a Gen2 guest with
    # orphan empty drives and discs pushed to high, climbing SCSI controller
    # locations, which WEDGES the guest's storvsc/optical enumeration -- it then
    # shows a stale/phantom disc and can't see the real media (observed: host had
    # the CM ISO at SCSI 0:5 + an empty drive at 0:1, guest saw only a phantom
    # 700MB disc). The clean fix, verified by hand, is to remove EVERY DVD drive
    # (clearing orphans + the climbing locations) and re-add each wanted ISO fresh
    # at a low location. This preserves co-mounts (cache + SQL + CM can all be
    # present at once -- multiple DVDs are fine; the churn, not the count, is what
    # wedges the guest). Returns $true only after confirming every drive was
    # removed and every captured ISO was restored exactly once. Gen2/SCSI only
    # (hot remove/add while running). Never throws.
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$RequiredIsoPath,
        [string]$Context = "ISO",
        [int]$Phase = 0
    )
    $tag = ""
    if ($Phase -gt 0) { $tag = "[Phase $Phase]: " }
    $ready = Test-VmMediaChangeReadiness -VmName $VmName -TimeoutSeconds 60
    if (-not $ready.Ok) {
        Write-Log "$tag$($VmName): $Context DVD reset skipped -- VM is not in a state that accepts a DVD change (state=$($ready.State), $($ready.Reason))." -Warning
        return $false
    }
    $wanted = @()
    $removedIsoPaths = [Collections.Generic.List[string]]::new()
    $removeFailures = @()
    $restoreFailures = @()
    $cleared = $false
    $finalDrives = @()
    try {
        # Capture the ISOs currently mounted (drop empty/orphan drives), and make
        # sure the required ISO is in the set to re-add.
        $initialDrives = @(Get-VMDvdDrive -VMName $VmName -ErrorAction Stop)
        $wanted = @($initialDrives | Where-Object { $_.Path } | Select-Object -ExpandProperty Path)
        $wanted = @($wanted + $RequiredIsoPath | Where-Object { $_ } | Select-Object -Unique)

        # Remove EVERY DVD drive (orphan empties included) for a clean slate.
        foreach ($d in $initialDrives) {
            try {
                Remove-VMDvdDrive -VMName $VmName -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -ErrorAction Stop
                if ($d.Path) { $removedIsoPaths.Add([string]$d.Path) }
            }
            catch {
                $removeFailures += "$($d.ControllerNumber):$($d.ControllerLocation) $($_.Exception.Message)"
            }
        }
        Start-Sleep -Seconds 3
        try {
            $remaining = @(Get-VMDvdDrive -VMName $VmName -ErrorAction Stop)
        }
        catch {
            Write-Log "$tag$($VmName): $Context DVD inventory failed after removal; restoring $($removedIsoPaths.Count) successfully removed disc(s): $($_.Exception.Message)" -Warning -LogOnly
            foreach ($iso in @($removedIsoPaths | Select-Object -Unique)) {
                if (-not (Test-Path -LiteralPath $iso)) {
                    Write-Log "$tag$($VmName): cannot restore removed $Context ISO '$iso' because the host file is missing." -Warning -LogOnly
                    continue
                }
                try { Add-VMDvdDrive -VMName $VmName -Path $iso -ErrorAction Stop }
                catch { Write-Log "$tag$($VmName): emergency re-add of removed ISO '$iso' failed: $($_.Exception.Message)" -Warning -LogOnly }
            }
            Invoke-VmSessionRefreshAfterMediaChange -VmName $VmName
            return $false
        }
        $cleared = ($remaining.Count -eq 0)
        if ($cleared) {
            Write-Log "$tag$($VmName): $Context DVD reset -- removed all DVD drives; re-adding $($wanted.Count) disc(s) cleanly." -LogOnly
        }
        else {
            $remainingText = @($remaining | ForEach-Object {
                    $path = if ($_.Path) { $_.Path } else { '<empty>' }
                    "$($_.ControllerNumber):$($_.ControllerLocation)=$path"
                }) -join ', '
            Write-Log "$tag$($VmName): $Context DVD reset did not reach an empty topology; remaining drives: $remainingText" -Warning -LogOnly
        }

        # Restore every missing captured ISO. After a clean removal this re-adds
        # them all; after a partial removal it limits damage by restoring only the
        # discs that were actually removed, while the final result remains false.
        $attachedPaths = @($remaining | Where-Object { $_.Path } | Select-Object -ExpandProperty Path)
        foreach ($iso in $wanted) {
            if ($attachedPaths -contains $iso) { continue }
            if (-not (Test-Path -LiteralPath $iso)) {
                $restoreFailures += "missing host file '$iso'"
                Write-Log "$tag$($VmName): cannot restore $Context ISO '$iso' because the host file is missing." -Warning -LogOnly
                continue
            }
            try {
                Add-VMDvdDrive -VMName $VmName -Path $iso -ErrorAction Stop
                $attachedPaths += $iso
                Start-Sleep -Seconds 2
            }
            catch {
                $restoreFailures += "'$iso' $($_.Exception.Message)"
                Write-Log "$tag$($VmName): re-add of '$iso' failed: $($_.Exception.Message)" -Warning -LogOnly
            }
        }
        $finalDrives = @(Get-VMDvdDrive -VMName $VmName -ErrorAction Stop)
    }
    catch {
        Write-Log "$tag$($VmName): $Context DVD reset failed: $($_.Exception.Message)" -Warning -LogOnly
        Invoke-VmSessionRefreshAfterMediaChange -VmName $VmName
        return $false
    }
    # The optical topology was just rebuilt (all drives removed + discs re-added).
    # Evict the cached host session so the next probe sees the fresh device set,
    # not the pre-reset view (this is the reset path's equivalent of the mount
    # eviction -- without it the very DVD reset done to un-wedge enumeration would
    # be re-read through the same stale session that couldn't see the disc).
    Invoke-VmSessionRefreshAfterMediaChange -VmName $VmName
    $actualPaths = @($finalDrives | Where-Object { $_.Path } | Select-Object -ExpandProperty Path)
    $missingPaths = @($wanted | Where-Object { $actualPaths -notcontains $_ })
    $unexpectedPaths = @($actualPaths | Where-Object { $wanted -notcontains $_ })
    $emptyCount = @($finalDrives | Where-Object { -not $_.Path }).Count
    $complete = ($cleared -and $removeFailures.Count -eq 0 -and $restoreFailures.Count -eq 0 -and
        $missingPaths.Count -eq 0 -and $unexpectedPaths.Count -eq 0 -and $emptyCount -eq 0 -and
        $finalDrives.Count -eq $wanted.Count)
    if (-not $complete) {
        Write-Log "$tag$($VmName): $Context DVD reset verification failed (cleared=$cleared removeFailures=$($removeFailures.Count) restoreFailures=$($restoreFailures.Count) expected=$($wanted.Count) actual=$($finalDrives.Count) empty=$emptyCount missing=[$($missingPaths -join '; ')] unexpected=[$($unexpectedPaths -join '; ')])." -Warning -LogOnly
    }
    return $complete
}

function Dismount-IsoFromAllVMs {
    # Host-wide safety gate: eject a specific ISO (by full path) from EVERY VM's DVD
    # drive BEFORE the host deletes / re-downloads that ISO on disk. A VM that still
    # has the ISO mounted locks the file (the delete/redownload then fails and leaves a
    # stale copy) and, if the file were swapped underneath it, would read torn content.
    # So any re-download of an ISO we manage must first confirm no VM has it mounted --
    # this makes that true by ejecting it. Ejects ONLY the drive(s) whose media is this
    # exact path; leaves every other mounted ISO and every empty drive untouched. Never
    # throws (Hyper-V unavailable / access denied -> logs and returns). Returns the list
    # of VM names it ejected the ISO from (empty when nothing was mounted).
    param(
        [Parameter(Mandatory)][string]$IsoPath
    )
    $ejected = New-Object System.Collections.Generic.List[string]
    $target = $IsoPath
    try { $target = [System.IO.Path]::GetFullPath($IsoPath) } catch { }
    try {
        $vms = @(Get-VM -ErrorAction SilentlyContinue)
    }
    catch {
        Write-Log -LogOnly "Dismount-IsoFromAllVMs: Get-VM failed ($($_.Exception.Message)); skipping mount check for $IsoPath"
        return $ejected
    }
    foreach ($vm in $vms) {
        try {
            foreach ($d in @(Get-VMDvdDrive -VMName $vm.Name -ErrorAction SilentlyContinue)) {
                if (-not $d.Path) { continue }
                $mounted = $d.Path
                try { $mounted = [System.IO.Path]::GetFullPath($d.Path) } catch { }
                if ($mounted -ieq $target) {
                    Set-VMDvdDrive -VMName $vm.Name -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -Path $null -ErrorAction SilentlyContinue
                    $ejected.Add($vm.Name)
                    Write-Log "Ejected ISO '$IsoPath' from VM '$($vm.Name)' (state: $($vm.State)) before re-download." -Warning
                }
            }
        }
        catch {
            Write-Log -LogOnly "Dismount-IsoFromAllVMs: eject from $($vm.Name) failed: $($_.Exception.Message)"
        }
    }
    return $ejected
}

function Dismount-MissingMemlabsTransientIsosFromVm {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$VmName)

    $isoRoot = $null
    foreach ($drive in @(Get-VMDvdDrive -VMName $VmName -ErrorAction Stop)) {
        if (-not $drive.Path) { continue }
        $leaf = [System.IO.Path]::GetFileName($drive.Path)
        if ($leaf -notmatch '^(cache|dsc|tools)-[0-9a-f]{12}\.iso$') { continue }
        if (-not $isoRoot) {
            $isoRoot = [System.IO.Path]::GetFullPath((Get-MemlabsCacheIsoDir)).TrimEnd('\')
        }
        $mediaPath = [System.IO.Path]::GetFullPath($drive.Path)
        if ([System.IO.Path]::GetDirectoryName($mediaPath).TrimEnd('\') -ine $isoRoot) { continue }

        try {
            $null = Get-Item -LiteralPath $mediaPath -ErrorAction Stop
        }
        catch [System.Management.Automation.ItemNotFoundException] {
            Set-VMDvdDrive -VMName $VmName -ControllerNumber $drive.ControllerNumber `
                -ControllerLocation $drive.ControllerLocation -Path $null -ErrorAction Stop
            Write-Log "${VmName}: ejected missing transient ISO '$mediaPath' before startup; current media will be resolved by the normal provisioning phase." -Warning
        }
    }
}

function Dismount-AllManagedIsosFromVm {
    # Guaranteed, idempotent end-of-build teardown of EVERY memlabs-managed ISO
    # from one VM's DVD drives. "Managed" = any mounted ISO whose file lives under
    # our azureFiles tree (OS install / SQL / CM media) PLUS the transient
    # cache-<hash>.iso, dsc-<hash>.iso, and tools-<hash>.iso. Ejects media only
    # (leaves the empty DVD drive); touches nothing that isn't ours; never throws.
    #
    # This is the safety net that makes the whole ISO lifecycle reliable regardless
    # of which per-phase eject ran. The per-phase ejects (Dismount-SqlIsoForPhase,
    # Dismount-CmIsoForPhase) are gated on WHOLE-PHASE success, so a single VM
    # failing a phase leaves install media mounted on every sibling that succeeded,
    # and a killed / -StartPhase-partial run can leave media mounted indefinitely --
    # which then bakes a host ISO path into checkpoints / .memlabs exports and trips
    # the Phase 11 leftover-ISO validator. Called once per VM from New-Lab's finally
    # on a SUCCESSFUL build, this sweeps the lab clean no matter what the per-phase
    # ejects skipped. On a FAILED build it is deliberately NOT called, so the media
    # stays mounted on the failed VM for inspection and an idempotent -StartPhase
    # retry (the retry's eventual success then triggers the sweep).
    param([Parameter(Mandatory)][string]$VmName)

    $azureRoot = $null
    try {
        if ($Common -and $Common.AzureFilesPath) { $azureRoot = [System.IO.Path]::GetFullPath($Common.AzureFilesPath) }
    }
    catch { $azureRoot = $null }

    try {
        foreach ($d in @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)) {
            if (-not $d.Path) { continue }
            $name = [System.IO.Path]::GetFileName($d.Path)
            $isManaged = $false
            if ($name -like 'cache-*.iso' -or $name -like 'dsc-*.iso' -or $name -like 'tools-*.iso') {
                $isManaged = $true
            }
            elseif ($azureRoot) {
                # Any ISO staged from our azureFiles tree (OS/SQL/CM). Full-path
                # compare so a same-named ISO from another root is never touched.
                $full = $d.Path
                try { $full = [System.IO.Path]::GetFullPath($d.Path) } catch { $full = $d.Path }
                if ($full.StartsWith($azureRoot, [System.StringComparison]::OrdinalIgnoreCase)) { $isManaged = $true }
            }
            if ($isManaged) {
                Set-VMDvdDrive -VMName $VmName -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -Path $null -ErrorAction SilentlyContinue
                Write-Log "$($VmName): end-of-build ISO teardown -- ejected $($d.Path)" -LogOnly
            }
        }
    }
    catch {
        Write-Log "$($VmName): end-of-build ISO teardown failed (non-fatal): $($_.Exception.Message)" -LogOnly
    }
}

function Mount-MemlabsCacheIsoToVm {
    # Mount the cache ISO read-only on a VM's DVD drive. Idempotent + per-drive +
    # multi-drive via Mount-IsoOnVm: reuses an empty drive, or adds its own drive
    # when the existing drives are busy with other ISOs (cache no longer has to
    # yield). Dismount-MemlabsCacheIsoFromVm ejects only cache-*.iso by name, so
    # the cache never disturbs a co-mounted CM/SQL/OS disc.
    param([string]$VmName, [string]$IsoPath)
    return (Mount-IsoOnVm -VmName $VmName -IsoPath $IsoPath -Context "cache")
}


function Dismount-MemlabsCacheIsoFromVm {
    # Eject only OUR cache-*.iso from this VM (leaves any OS/other DVD untouched).
    param([string]$VmName)
    try {
        foreach ($d in @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)) {
            if ($d.Path -and ([System.IO.Path]::GetFileName($d.Path)) -like 'cache-*.iso') {
                Set-VMDvdDrive -VMName $VmName -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -Path $null -ErrorAction SilentlyContinue
            }
        }
    }
    catch {}
}

function Remove-StaleMemlabsCacheIso {
    # Evict old cache ISOs. Host-wide safe: never deletes an ISO any VM still has
    # mounted, never deletes the newest, and never deletes one younger than a day.
    param([string]$KeepIsoPath)
    try {
        $all = @(Get-ChildItem -Path (Get-MemlabsCacheIsoDir) -Filter 'cache-*.iso' -File -ErrorAction SilentlyContinue)
        if ($all.Count -le 1) { return }

        $mounted = @{}
        foreach ($d in (Get-VM | Get-VMDvdDrive -ErrorAction SilentlyContinue)) {
            if ($d.Path) { $mounted[$d.Path.ToLowerInvariant()] = $true }
        }

        $newest = $all | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        foreach ($iso in $all) {
            if ($KeepIsoPath -and $iso.FullName -eq $KeepIsoPath) { continue }
            if ($iso.FullName -eq $newest.FullName) { continue }
            if ($mounted.ContainsKey($iso.FullName.ToLowerInvariant())) { continue }
            if ((New-TimeSpan -Start $iso.LastWriteTime -End (Get-Date)).TotalDays -lt 1) { continue }
            Remove-Item $iso.FullName -Force -ErrorAction SilentlyContinue
            Write-Log "DownloadCache: evicted stale cache ISO $($iso.Name)." -LogOnly
        }
    }
    catch {}
}

function Get-MemlabsDscIsoForPayload {
    # Build (once per content) a read-only, content-addressed ISO that carries the
    # ENTIRE host DSC payload -- DSC.zip (the compiled modules) PLUS the loose phase
    # scripts -- i.e. exactly what Copy-ItemSafe ships to C:\staging\DSC today. The
    # ISO is just a faster TRANSPORT for that same payload: mounting it + copying off
    # the local DVD in-guest beats a host->guest PSDirect transfer of the zip and the
    # many small loose scripts (PSDirect's worst case). Named dsc-<sig12>.iso where
    # sig = the caller's whole-folder signature (DSC.zip MD5 + newest loose-file
    # mtime + loose count), so the ISO is immutable and rebuilt ONLY when the DSC
    # payload actually changes. Old ones are evicted by Remove-StaleMemlabsDscIso.
    #
    # Returns the ISO path, or $null on any failure (caller then direct-copies).
    param([string]$RootPath, [string]$Signature)
    try {
        $srcDir = Join-Path $RootPath 'DSC'
        if (-not (Test-Path $srcDir)) { return $null }
        if ([string]::IsNullOrWhiteSpace($Signature)) { return $null }

        $isoDir = Get-MemlabsCacheIsoDir
        $hash = (Get-MemlabsCacheStringHash -Text $Signature).Substring(0, 12)
        $isoPath = Join-Path $isoDir "dsc-$hash.iso"
        if (Test-Path $isoPath) { return $isoPath }

        # Serialize the complete check/build/publish sequence per content hash.
        # The IMAPI mutex inside New-NoCloudSeedIsoWithImapi protects COM, but it
        # does not stop each waiting VM_Config process from building the same ISO
        # after the previous process publishes it. Recheck under this lock so one
        # process builds and every waiter immediately reuses the finished artifact.
        $mutex = [System.Threading.Mutex]::new($false, "Global\MemlabsDscIsoBuild-$hash")
        $null = $mutex.WaitOne()
        try {
            if (Test-Path $isoPath) { return $isoPath }

            # AddTree reads the live DSC folder directly ($false puts its contents
            # at the ISO root, matching the C:\staging\DSC layout).
            $tmpIso = "$isoPath.$PID.tmp"
            try {
                if (Test-Path $tmpIso) { Remove-Item $tmpIso -Force -ErrorAction SilentlyContinue }
                New-NoCloudSeedIsoWithImapi -SourceDir $srcDir -OutputIsoPath $tmpIso -VolumeLabel $global:MemlabsDscVolumeLabel
                if (-not (Test-Path $tmpIso)) { throw "DSC ISO build produced no output for $isoPath" }
                Move-Item -Path $tmpIso -Destination $isoPath -Force
                Write-Log "DownloadCache: built $([System.IO.Path]::GetFileName($isoPath)) (DSC payload)." -LogOnly
            }
            finally {
                if (Test-Path $tmpIso) { Remove-Item $tmpIso -Force -ErrorAction SilentlyContinue }
            }
        }
        finally {
            $mutex.ReleaseMutex()
            $mutex.Dispose()
        }
        return $isoPath
    }
    catch {
        Write-Log "DownloadCache: Get-MemlabsDscIsoForPayload failed: $($_.Exception.Message). Caller will direct-copy DSC." -Warning
        return $null
    }
}

function Mount-MemlabsDscIsoToVm {
    # Mount the DSC payload ISO read-only on the VM. Idempotent + per-drive +
    # multi-drive via Mount-IsoOnVm (reuses an empty drive or adds its own). The
    # caller ejects it right after the in-guest copy (Dismount-MemlabsDscIsoFromVm,
    # by dsc-*.iso name), so it never disturbs a co-mounted CM/SQL/OS/cache disc.
    param([string]$VmName, [string]$IsoPath)
    return (Mount-IsoOnVm -VmName $VmName -IsoPath $IsoPath -Context "DSC")
}


function Dismount-MemlabsDscIsoFromVm {
    # Eject only OUR dsc-*.iso from this VM (leaves any OS/cache/other DVD alone).
    param([string]$VmName)
    try {
        foreach ($d in @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)) {
            if ($d.Path -and ([System.IO.Path]::GetFileName($d.Path)) -like 'dsc-*.iso') {
                Set-VMDvdDrive -VMName $VmName -ControllerNumber $d.ControllerNumber -ControllerLocation $d.ControllerLocation -Path $null -ErrorAction SilentlyContinue
            }
        }
    }
    catch {}
}

function Remove-StaleMemlabsDscIso {
    # Evict old dsc-*.iso (dev rebuilds mint a new one each time the DSC payload
    # changes). Same host-wide-safe rules as Remove-StaleMemlabsCacheIso: never the
    # newest, never one younger than a day, never one any VM still has mounted.
    param([string]$KeepIsoPath)
    try {
        $all = @(Get-ChildItem -Path (Get-MemlabsCacheIsoDir) -Filter 'dsc-*.iso' -File -ErrorAction SilentlyContinue)
        if ($all.Count -le 1) { return }

        $mounted = @{}
        foreach ($d in (Get-VM | Get-VMDvdDrive -ErrorAction SilentlyContinue)) {
            if ($d.Path) { $mounted[$d.Path.ToLowerInvariant()] = $true }
        }

        $newest = $all | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        foreach ($iso in $all) {
            if ($KeepIsoPath -and $iso.FullName -eq $KeepIsoPath) { continue }
            if ($iso.FullName -eq $newest.FullName) { continue }
            if ($mounted.ContainsKey($iso.FullName.ToLowerInvariant())) { continue }
            if ((New-TimeSpan -Start $iso.LastWriteTime -End (Get-Date)).TotalDays -lt 1) { continue }
            Remove-Item $iso.FullName -Force -ErrorAction SilentlyContinue
            Write-Log "DownloadCache: evicted stale DSC ISO $($iso.Name)." -LogOnly
        }
    }
    catch {}
}

function Get-MemlabsToolsIsoForBundles {
    # Build one immutable ISO containing the already-created common/role tools
    # zip bundles. The bundle hash is the content address and is also written
    # inside the ISO so the guest can verify it mounted the expected payload.
    # Returns $null on any failure; Copy-ToolToVM then uses its direct-copy path.
    param(
        [string[]]$ZipPaths,
        [string]$BundleHash
    )

    try {
        $bundles = @($ZipPaths | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique)
        if ($bundles.Count -eq 0 -or [string]::IsNullOrWhiteSpace($BundleHash)) { return $null }

        $hash = $BundleHash.ToLowerInvariant().Substring(0, [Math]::Min(12, $BundleHash.Length))
        $isoPath = Join-Path (Get-MemlabsCacheIsoDir) "tools-$hash.iso"
        if (Test-Path $isoPath) { return $isoPath }

        $mutex = [System.Threading.Mutex]::new($false, "Global\MemlabsToolsIsoBuild-$hash")
        $lockTaken = $false
        try {
            try { $lockTaken = $mutex.WaitOne(600000) }
            catch [System.Threading.AbandonedMutexException] { $lockTaken = $true }
            if (-not $lockTaken) { throw 'Timed out waiting for the tools ISO build lock' }
            if (Test-Path $isoPath) { return $isoPath }

            $stage = Join-Path $Common.TempPath "tools-iso-$hash-$PID"
            $tmpIso = "$isoPath.$PID.tmp"
            try {
                if (Test-Path $stage) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
                if (Test-Path $tmpIso) { Remove-Item $tmpIso -Force -ErrorAction SilentlyContinue }
                New-Item -Path $stage -ItemType Directory -Force | Out-Null

                $bundleNames = @()
                foreach ($bundle in $bundles) {
                    $leaf = Split-Path $bundle -Leaf
                    $dest = Join-Path $stage $leaf
                    try {
                        New-Item -Path $dest -ItemType HardLink -Target $bundle -ErrorAction Stop | Out-Null
                    }
                    catch {
                        Copy-Item -Path $bundle -Destination $dest -Force -ErrorAction Stop
                    }
                    $bundleNames += $leaf
                }

                $BundleHash | Set-Content -Path (Join-Path $stage 'Tools.Bundle.md5') -Encoding ascii -Force
                $bundleNames | Set-Content -Path (Join-Path $stage 'Tools.Bundles.txt') -Encoding ascii -Force

                New-NoCloudSeedIsoWithImapi -SourceDir $stage -OutputIsoPath $tmpIso -VolumeLabel $global:MemlabsToolsVolumeLabel
                if (-not (Test-Path $tmpIso)) { throw "Tools ISO build produced no output for $isoPath" }
                Move-Item -Path $tmpIso -Destination $isoPath -Force
                Write-Log "DownloadCache: built $([System.IO.Path]::GetFileName($isoPath)) ($($bundles.Count) tools bundle(s))." -LogOnly
            }
            finally {
                if (Test-Path $tmpIso) { Remove-Item $tmpIso -Force -ErrorAction SilentlyContinue }
                if (Test-Path $stage) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }
        finally {
            if ($lockTaken) { $mutex.ReleaseMutex() }
            $mutex.Dispose()
        }
        return $isoPath
    }
    catch {
        Write-Log "DownloadCache: Get-MemlabsToolsIsoForBundles failed: $($_.Exception.Message). Caller will direct-copy tools." -Warning
        return $null
    }
}

function Mount-MemlabsToolsIsoToVm {
    param([string]$VmName, [string]$IsoPath)
    return (Mount-IsoOnVm -VmName $VmName -IsoPath $IsoPath -Context 'tools')
}

function Dismount-MemlabsToolsIsoFromVm {
    # Eject only tools-*.iso and invalidate the pre-eject optical session view.
    param([string]$VmName)
    $changed = $false
    try {
        foreach ($drive in @(Get-VMDvdDrive -VMName $VmName -ErrorAction SilentlyContinue)) {
            if ($drive.Path -and ([System.IO.Path]::GetFileName($drive.Path)) -like 'tools-*.iso') {
                Set-VMDvdDrive -VMName $VmName -ControllerNumber $drive.ControllerNumber -ControllerLocation $drive.ControllerLocation -Path $null -ErrorAction SilentlyContinue
                $changed = $true
            }
        }
    }
    catch {}
    if ($changed) { Invoke-VmSessionRefreshAfterMediaChange -VmName $VmName }
}

function Remove-StaleMemlabsToolsIso {
    # Keep the newest tools ISO and any mounted ISO. Retire older content only
    # after a day so concurrent and recently interrupted deployments can retry.
    try {
        $all = @(Get-ChildItem -Path (Get-MemlabsCacheIsoDir) -Filter 'tools-*.iso' -File -ErrorAction SilentlyContinue)
        if ($all.Count -le 1) { return }

        $mounted = @{}
        foreach ($drive in (Get-VM | Get-VMDvdDrive -ErrorAction SilentlyContinue)) {
            if ($drive.Path) { $mounted[$drive.Path.ToLowerInvariant()] = $true }
        }

        $newest = $all | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        foreach ($iso in $all) {
            if ($iso.FullName -eq $newest.FullName) { continue }
            if ($mounted.ContainsKey($iso.FullName.ToLowerInvariant())) { continue }
            if ((New-TimeSpan -Start $iso.LastWriteTime -End (Get-Date)).TotalDays -lt 1) { continue }
            Remove-Item $iso.FullName -Force -ErrorAction SilentlyContinue
            Write-Log "DownloadCache: evicted stale tools ISO $($iso.Name)." -LogOnly
        }
    }
    catch {}
}
