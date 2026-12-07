function Assert-MemLabsControlInputDescriptor {
    param([Parameter(Mandatory)]$InputFile)

    if ($InputFile.Name -isnot [string] -or $InputFile.Name -cnotmatch '^azureFiles/(?:_fileList(?:_develop)?\.json|os/(?:SERVER-2025|win11-25h2)\.vhdx|CM/(?:ConfigMgr_2609|mul_microsoft_configuration_manager_version_2509_x64_dvd_8685bb23)\.iso|iso/SQL-2022/enu_sql_server_2022_enterprise_edition_x64_dvd_aa36de9e\.iso|support/baselines\.zip|tools/.+)$' -or
        $InputFile.Name.Contains('\') -or ($InputFile.Name -split '/') -contains '..' -or
        ($InputFile.Name -split '/') -contains '.' -or ($InputFile.Name -split '/') -contains '' -or
        $InputFile.Name.EndsWith('.md5', [StringComparison]::OrdinalIgnoreCase) -or
        $InputFile.Hash -cnotmatch '^[A-F0-9]{64}$' -or $InputFile.Length -lt 0 -or $InputFile.Length -gt 64GB) {
        throw 'Invalid approved deployment input descriptor; paths and cache hash markers cannot be supplied as media.'
    }
    foreach ($segment in $InputFile.Name -split '/') {
        if ($segment.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $segment.TrimEnd(' ', '.') -cne $segment) {
            throw 'Invalid approved deployment input filename.'
        }
    }
}

function Get-MemLabsControlDeploymentFingerprint {
    param([Parameter(Mandatory)][object[]]$Files, [AllowEmptyCollection()][object[]]$Inputs = @())

    if ($Inputs.Count -gt 1024 -or ($Inputs.Count -gt 0 -and ($Inputs | Measure-Object -Property Length -Sum).Sum -gt 128GB)) { throw 'Approved deployment inputs exceed their bounded inventory size.' }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($inputFile in $Inputs) {
        Assert-MemLabsControlInputDescriptor -InputFile $inputFile
        if (-not $names.Add($inputFile.Name)) { throw 'Approved deployment input paths must be unique.' }
    }
    $description = @(
        $Files | Sort-Object Name -CaseSensitive | ForEach-Object { "$($_.Name):$($_.Hash)" }
        $Inputs | Sort-Object Name -CaseSensitive | ForEach-Object { "input:$($_.Name):$($_.Hash)" }
    ) -join "`n"
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($description))).ToLowerInvariant()
}

function Get-MemLabsControlDeploymentInputs {
    param([Parameter(Mandatory)][string]$VmBuildRoot)

    $paths = [Collections.Generic.List[string]]::new()
    foreach ($relative in @('azureFiles\os\SERVER-2025.vhdx', 'azureFiles\os\win11-25h2.vhdx',
            'azureFiles\CM\ConfigMgr_2609.iso', 'azureFiles\CM\mul_microsoft_configuration_manager_version_2509_x64_dvd_8685bb23.iso',
            'azureFiles\iso\SQL-2022\enu_sql_server_2022_enterprise_edition_x64_dvd_aa36de9e.iso',
            'azureFiles\support\baselines.zip', 'azureFiles\_fileList.json', 'azureFiles\_fileList_develop.json')) {
        $path = Join-Path $VmBuildRoot $relative
        if (Test-Path -LiteralPath $path -PathType Leaf) { $paths.Add($path) }
    }
    $tools = Join-Path $VmBuildRoot 'azureFiles\tools'
    if (Test-Path -LiteralPath $tools) {
        Assert-MemLabsControlNoReparsePoint -Path $tools
        $items = @(Get-ChildItem -LiteralPath $tools -Recurse -Force -ErrorAction Stop)
        if (@($items | Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 }).Count -gt 0) { throw 'Cached tool inputs contain a reparse point.' }
        foreach ($file in $items | Where-Object { -not $_.PSIsContainer -and -not $_.Name.EndsWith('.md5', [StringComparison]::OrdinalIgnoreCase) }) { $paths.Add($file.FullName) }
    }
    if ($paths.Count -gt 1024) { throw 'Cached deployment inputs exceed their bounded inventory size.' }
    foreach ($path in $paths) {
        Assert-MemLabsControlNoReparsePoint -Path $path
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($file.Length -gt 64GB) { throw 'A cached deployment input exceeds its bounded media size.' }
        $stream = [IO.FileStream]::new($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1MB, [IO.FileOptions]::SequentialScan)
        try { $hash = (Get-FileHash -InputStream $stream -Algorithm SHA256 -ErrorAction Stop).Hash }
        finally { $stream.Dispose() }
        $entry = [pscustomobject]@{
            Name = [IO.Path]::GetRelativePath($VmBuildRoot, $path).Replace('\', '/')
            Path = $path; Length = $file.Length; Hash = $hash
        }
        Assert-MemLabsControlInputDescriptor -InputFile $entry
        $entry
    }
}

function Save-MemLabsControlHostCredential {
    param([Parameter(Mandatory)][string]$VmBuildRoot, [Parameter(Mandatory)][string]$RuntimeRoot)

    $secrets = Join-Path $RuntimeRoot 'Secrets'
    New-MemLabsControlPrivateDirectory -Path $secrets
    $files = @([pscustomobject]@{ Source = Join-Path $VmBuildRoot 'cache\vmbuildadmin.txt'; Relative = 'vmbuildadmin.txt'; Maximum = 4096 })
    $config = Join-Path $VmBuildRoot 'config'
    $approvedNames = @()
    if (Test-Path -LiteralPath $config -PathType Container) {
        Assert-MemLabsControlNoReparsePoint -Path $config
        foreach ($file in Get-ChildItem -LiteralPath $config -Filter '_storageConfig*.json' -File -ErrorAction Stop) {
            if ($file.Name -notmatch '^_storageConfig[0-9]{4}(?:\.[0-9]+)?\.json$') { continue }
            $approvedNames += $file.Name
            $files += [pscustomobject]@{ Source = $file.FullName; Relative = 'config\' + $file.Name; Maximum = 64KB }
        }
    }
    $privateConfig = Join-Path $secrets 'config'
    New-MemLabsControlPrivateDirectory -Path $privateConfig
    foreach ($old in Get-ChildItem -LiteralPath $privateConfig -Filter '_storageConfig*.json' -File -ErrorAction Stop) {
        if ($old.Name -match '^_storageConfig[0-9]{4}(?:\.[0-9]+)?\.json$' -and $old.Name -notin $approvedNames) {
            Remove-Item -LiteralPath $old.FullName -Force -ErrorAction Stop
        }
    }
    foreach ($file in $files) {
        $destination = Join-Path $secrets $file.Relative
        if (-not (Test-Path -LiteralPath $file.Source -PathType Leaf)) {
            if (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Force -ErrorAction Stop }
            continue
        }
        Assert-MemLabsControlNoReparsePoint -Path $file.Source
        $stream = [IO.File]::Open($file.Source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $bytes = $null
        try {
            if ($stream.Length -lt 1 -or $stream.Length -gt $file.Maximum) { throw 'An approved private deployment input has an invalid size.' }
            $bytes = [byte[]]::new([int]$stream.Length)
            $stream.ReadExactly($bytes, 0, $bytes.Length)
            [IO.File]::WriteAllBytes($destination, $bytes)
        }
        finally {
            $stream.Dispose()
            if ($null -ne $bytes) { [Array]::Clear($bytes) }
        }
        $acl = Get-Acl -LiteralPath $destination -ErrorAction Stop
        $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
        Set-Acl -LiteralPath $destination -AclObject $acl -ErrorAction Stop
        Assert-MemLabsControlProtectedPath -Path $destination -Boundary $secrets
    }
}

function Get-MemLabsControlDeploymentFailure {
    param([Parameter(Mandatory)][string]$JobRoot, [Parameter(Mandatory)][int]$ExitCode)

    $answer = @{
        code = 'DeploymentFailed'; phase = 'Deployment'
        message = "Full MemLabs provisioning failed with exit code $ExitCode. Inspect the protected diagnostics at '$JobRoot'."
        remediation = 'Call memlabs_get_diagnostics with this operation ID. No existing VM is rebuilt automatically, and a failed new VM is retained for diagnosis; raw protected logs remain administrator-only.'
        conflictingProcessIds = @()
    }
    $logs = Join-Path $JobRoot 'vmbuild\logs'
    $file = Get-ChildItem -LiteralPath $logs -Filter 'MonitoredDeployment-*.failure.json' -File -ErrorAction Stop |
        Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if ($file) {
        $failure = Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($failure.Contains('FailureReason') -and $failure.FailureReason) {
            if ($failure.FailureReason -isnot [string] -or $failure.FailureReason -cnotmatch '^[A-Za-z][A-Za-z0-9]{0,63}$') { throw 'Invalid structured deployment failure reason.' }
            $answer.code = $failure.FailureReason
        }
        if ($failure.Contains('SafeMessage') -and $failure.SafeMessage) { $answer.message = [string]$failure.SafeMessage }
        if ($failure.Contains('Remediation') -and $failure.Remediation) { $answer.remediation = [string]$failure.Remediation }
        $processIds = if ($failure.Contains('ConflictingProcessIds')) { @($failure.ConflictingProcessIds) } else { @() }
        $answer.conflictingProcessIds = @($processIds | Where-Object { $null -ne $_ } | ForEach-Object {
                if ($_ -isnot [int] -and $_ -isnot [long]) { throw 'Invalid structured deployment blocking-process ID.' }
                if ($_ -le 0 -or $_ -gt [int]::MaxValue) { throw 'Invalid structured deployment blocking-process ID.' }
                [int]$_
            })
    }
    return $answer
}

function Copy-MemLabsControlApprovedInput {
    param([Parameter(Mandatory)]$InputFile, [Parameter(Mandatory)][string]$SourceRoot, [Parameter(Mandatory)][string]$DestinationRoot)

    Assert-MemLabsControlInputDescriptor -InputFile $InputFile
    $relative = $InputFile.Name.Replace('/', '\')
    $source = Join-Path $SourceRoot $relative
    $destination = Join-Path $DestinationRoot $relative
    Assert-MemLabsControlNoReparsePoint -Path $source
    Assert-MemLabsControlNoReparsePoint -Path $destination
    $inputStream = [IO.FileStream]::new($source, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1MB, [IO.FileOptions]::SequentialScan)
    $outputStream = $null
    $created = $false
    $completed = $false
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $actual = [Convert]::ToHexString($sha.ComputeHash($inputStream)) }
        finally { $sha.Dispose() }
        if ($inputStream.Length -ne $InputFile.Length -or $actual -cne $InputFile.Hash) {
            throw "Cached deployment input changed since control approval: '$($InputFile.Name)'. Stop/Start control to approve the updated media; deployment was not started."
        }
        $inputStream.Position = 0
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
        $outputStream = [IO.FileStream]::new($destination, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1MB, [IO.FileOptions]::SequentialScan)
        $created = $true
        $inputStream.CopyTo($outputStream)
        $outputStream.Position = 0
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $copiedHash = [Convert]::ToHexString($sha.ComputeHash($outputStream)) }
        finally { $sha.Dispose() }
        if ($copiedHash -cne $InputFile.Hash) { throw "Copied deployment input failed verification: '$($InputFile.Name)'." }
        $completed = $true
    }
    finally {
        if ($outputStream) { $outputStream.Dispose() }
        $inputStream.Dispose()
        if ($created -and -not $completed -and [IO.File]::Exists($destination)) { [IO.File]::Delete($destination) }
    }
    Assert-MemLabsControlProtectedPath -Path $destination -Boundary $DestinationRoot
}

function Get-MemLabsControlDeploymentSource {
    param([Parameter(Mandatory)][string]$VmBuildRoot)

    $git = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Git\cmd\git.exe'
    Assert-MemLabsControlNoReparsePoint -Path $git
    $signature = Get-AuthenticodeSignature -LiteralPath $git -ErrorAction Stop
    if ($signature.Status -ne 'Valid') { throw 'Deployment snapshot enumeration requires the signed system-wide Git installation.' }
    $repository = Split-Path -Parent $VmBuildRoot
    $info = [Diagnostics.ProcessStartInfo]::new($git)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = Split-Path -Parent $git
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.Environment['PATH'] = [Environment]::GetFolderPath('System')
    foreach ($argument in @('-C', $repository, '-c', 'core.fsmonitor=false', 'ls-files', '-z', '--', 'vmbuild')) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw ('Cannot enumerate the deployment release: ' + $stderr.GetAwaiter().GetResult()) }
        $tracked = @($stdout.GetAwaiter().GetResult() -split "`0" | Where-Object { $_ -and $_ -notlike 'vmbuild/control/*' })
    }
    finally { $process.Dispose() }
    if ($tracked.Count -lt 10 -or $tracked.Count -gt 4096) { throw 'The deployment source inventory is empty or outside its bounded release size.' }
    $rows = foreach ($relative in $tracked | Sort-Object -CaseSensitive) {
        if ($relative -cnotmatch '^vmbuild/[A-Za-z0-9._ /()-]+$' -or ($relative -split '/') -contains '..') {
            throw "Unsupported deployment source path '$relative'."
        }
        $path = Join-Path $repository $relative.Replace('/', '\')
        Assert-MemLabsControlNoReparsePoint -Path $path
        $file = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($file.Length -gt 20MB) { throw "Deployment source file exceeds its release limit: '$relative'." }
        [pscustomobject]@{ Name = $relative; Path = $path; Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash; Length = $file.Length }
    }
    if (($rows | Measure-Object -Property Length -Sum).Sum -gt 128MB) { throw 'Deployment source release exceeds 128 MiB.' }
    foreach ($required in @('vmbuild/New-Lab.ps1', 'vmbuild/Common.ps1', 'vmbuild/version.json',
            'vmbuild/DSC/DSC.zip', 'vmbuild/tools/Invoke-MemLabsMonitoredDeployment.ps1', 'vmbuild/tools/Invoke-MemLabsDeploymentChild.ps1')) {
        if ($required -cnotin $rows.Name) { throw "Deployment release is missing '$required'." }
    }
    $inputs = @(Get-MemLabsControlDeploymentInputs -VmBuildRoot $VmBuildRoot)
    $hash = Get-MemLabsControlDeploymentFingerprint -Files @($rows) -Inputs $inputs
    return [pscustomobject]@{ Hash = $hash; Files = @($rows); Inputs = $inputs; RepositoryRoot = $repository }
}

function New-MemLabsControlDeploymentArchive {
    param([Parameter(Mandatory)]$Source, [Parameter(Mandatory)][string]$Path)

    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $completed = $false
    try {
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($file in $Source.Files) {
                $inputStream = [IO.File]::Open($file.Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
                try {
                    $sha = [Security.Cryptography.SHA256]::Create()
                    try { $actual = [Convert]::ToHexString($sha.ComputeHash($inputStream)) }
                    finally { $sha.Dispose() }
                    if ($actual -cne $file.Hash) { throw "Deployment source changed before approval: '$($file.Name)'." }
                    $inputStream.Position = 0
                    $entry = $zip.CreateEntry($file.Name, [IO.Compression.CompressionLevel]::Fastest)
                    $entryStream = $entry.Open()
                    try { $inputStream.CopyTo($entryStream) }
                    finally { $entryStream.Dispose() }
                }
                finally { $inputStream.Dispose() }
            }
            $manifest = $zip.CreateEntry('source-manifest.json').Open()
            $writer = [IO.StreamWriter]::new($manifest, [Text.UTF8Encoding]::new($false))
            try {
                $writer.Write((@{
                            hash = $Source.Hash; files = @($Source.Files | Select-Object Name, Hash, Length)
                            inputs = @($Source.Inputs | Select-Object Name, Hash, Length)
                        } | ConvertTo-Json -Depth 6 -Compress))
            }
            finally { $writer.Dispose() }
        }
        finally { $zip.Dispose() }
        $completed = $true
    }
    finally {
        $stream.Dispose()
        if (-not $completed -and [IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }
    }
    return @{
        path = $Path
        archiveHash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
        sourceHash = $Source.Hash
        repositoryRoot = $Source.RepositoryRoot
    }
}

function New-MemLabsControlPrivateDirectory {
    param([Parameter(Mandatory)][string]$Path)

    Assert-MemLabsControlNoReparsePoint -Path $Path
    if (Test-Path -LiteralPath $Path) {
        Assert-MemLabsControlProtectedPath -Path $Path -Boundary $Path
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -notin @('S-1-5-18', 'S-1-5-32-544')) {
                throw "A deployment-private directory has an unexpected reader: '$Path'."
            }
        }
        return
    }
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($sid), [Security.AccessControl.FileSystemRights]::FullControl,
                [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
                [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow))
    }
    $null = [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($Path), $security)
    Assert-MemLabsControlProtectedPath -Path $Path -Boundary $Path
}

function Publish-MemLabsControlDeploymentSource {
    param([Parameter(Mandatory)]$Deployment, [Parameter(Mandatory)][string]$PackagePath)

    $destination = Join-Path $PackagePath 'deployment'
    if (Test-Path -LiteralPath $destination) {
        Assert-MemLabsControlDeploymentSource -PackagePath $PackagePath -ExpectedHash $Deployment.sourceHash
        return
    }
    if ($Deployment.archiveHash -cnotmatch '^[A-F0-9]{64}$' -or $Deployment.sourceHash -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid deployment archive identity.' }
    Assert-MemLabsControlNoReparsePoint -Path $Deployment.path
    $archiveStream = [IO.File]::Open($Deployment.path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        if ($archiveStream.Length -gt 128MB) { throw 'The frozen deployment archive exceeds its bounded release size.' }
        $bytes = [byte[]]::new([int]$archiveStream.Length)
        $archiveStream.ReadExactly($bytes, 0, $bytes.Length)
    }
    finally { $archiveStream.Dispose() }
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -cne $Deployment.archiveHash) {
        throw 'The frozen deployment archive changed after elevation approval.'
    }
    $staging = Join-Path $PackagePath ('.deployment-' + [guid]::NewGuid().ToString('N'))
    $memory = [IO.MemoryStream]::new($bytes)
    try {
        $zip = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Read)
        try {
            $entry = $zip.GetEntry('source-manifest.json')
            if ($null -eq $entry -or $entry.Length -gt 2MB) { throw 'Deployment archive has no bounded source manifest.' }
            $reader = [IO.StreamReader]::new($entry.Open(), [Text.UTF8Encoding]::new($false, $true))
            try { $manifest = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable -Depth 8 -ErrorAction Stop }
            finally { $reader.Dispose() }
            if ($manifest.hash -cne $Deployment.sourceHash -or $manifest.files.Count -lt 10 -or
                $manifest.files.Count -gt 4096 -or $zip.Entries.Count -ne $manifest.files.Count + 1 -or
                ($manifest.files | Measure-Object -Property Length -Sum).Sum -gt 128MB) {
                throw 'Deployment archive file set does not match the approved release.'
            }
            if ((Get-MemLabsControlDeploymentFingerprint -Files @($manifest.files) -Inputs @($manifest.inputs)) -cne $Deployment.sourceHash) {
                throw 'Deployment manifest fingerprint is invalid.'
            }
            New-MemLabsControlPrivateDirectory -Path $staging
            foreach ($file in $manifest.files) {
                if ($file.Name -cnotmatch '^vmbuild/[A-Za-z0-9._ /()-]+$' -or ($file.Name -split '/') -contains '..' -or $file.Hash -cnotmatch '^[A-F0-9]{64}$') {
                    throw 'Unsafe deployment archive entry.'
                }
                $source = @($zip.Entries | Where-Object FullName -CEQ $file.Name)
                if ($source.Count -ne 1 -or $source[0].Length -gt 20MB -or $source[0].Length -ne $file.Length) { throw 'Deployment archive entry is absent, duplicated, or oversized.' }
                $path = Join-Path $staging $file.Name.Replace('/', '\')
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
                $inputStream = $source[0].Open()
                $outputStream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { $inputStream.CopyTo($outputStream) }
                finally { $outputStream.Dispose(); $inputStream.Dispose() }
                $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
                $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
                Set-Acl -LiteralPath $path -AclObject $acl -ErrorAction Stop
                Assert-MemLabsControlProtectedPath -Path $path -Boundary $staging
                if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $file.Hash) { throw "Extracted deployment file failed verification: '$($file.Name)'." }
            }
            Write-MemLabsControlJson -Path (Join-Path $staging 'source-manifest.json') -Value $manifest
            [IO.Directory]::Move($staging, $destination)
            $staging = $null
        }
        finally { $zip.Dispose() }
    }
    finally {
        $memory.Dispose()
        if ($staging -and [IO.Directory]::Exists($staging)) {
            Assert-MemLabsControlNoReparsePoint -Path $staging
            [IO.Directory]::Delete($staging, $true)
        }
    }
}

function Assert-MemLabsControlDeploymentSource {
    param([Parameter(Mandatory)][string]$PackagePath, [Parameter(Mandatory)][string]$ExpectedHash)

    $root = Join-Path $PackagePath 'deployment'
    Assert-MemLabsControlProtectedPath -Path $root -Boundary $PackagePath
    $manifestPath = Join-Path $root 'source-manifest.json'
    Assert-MemLabsControlProtectedPath -Path $manifestPath -Boundary $root
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $actualHash = Get-MemLabsControlDeploymentFingerprint -Files @($manifest.files) -Inputs @($manifest.inputs)
    if ($manifest.hash -cne $ExpectedHash -or $actualHash -cne $ExpectedHash -or
        $manifest.files.Count -lt 10 -or $manifest.files.Count -gt 4096) { throw 'The installed deployment release identity is invalid.' }
    foreach ($file in $manifest.files) {
        $path = Join-Path $root $file.Name.Replace('/', '\')
        Assert-MemLabsControlProtectedPath -Path $path -Boundary $root
        if (-not [IO.Path]::GetFullPath($path).StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $file.Hash) {
            throw 'The protected deployment source no longer matches its approved release.'
        }
    }
}

function Get-MemLabsControlRetainedDeploymentContext {
    param([Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$OperationId,
        [Parameter(Mandatory)][string]$ExpectedName, [Parameter(Mandatory)][string]$Domain, [switch]$AllowCompleted)

    if ($OperationId -eq [guid]::Empty) { throw 'A retained deployment requires its original nonempty operation ID.' }
    $paths = Get-MemLabsControlPaths -ClientSid $ClientSid
    $job = Join-Path $paths.RuntimeRoot ('Deployments\' + $OperationId.ToString('D'))
    $configurationPath = Join-Path $job ('vmbuild\config\mcp-' + $OperationId.ToString('N') + '.json')
    $progressPath = Join-Path $job 'progress.json'
    foreach ($path in @($configurationPath, $progressPath)) { Assert-MemLabsControlProtectedPath -Path $path -Boundary $paths.RuntimeRoot }
    $configuration = Read-MemLabsControlPrivateJson -Path $configurationPath -Boundary $paths.RuntimeRoot
    $progress = Read-MemLabsControlPrivateJson -Path $progressPath -Boundary $paths.RuntimeRoot
    $failed = $progress.stage -like 'Failed*'
    if (-not $failed -and (-not $AllowCompleted -or $progress.stage -cne 'Completed and verified' -or $progress.phase -ne 11)) {
        throw 'Only a failed retained MCP deployment can be explicitly resumed; deletion also accepts a verified completed original deployment.'
    }
    $targets = @($configuration.virtualMachines)
    if ($targets.Count -ne 1 -or $targets[0].role -ne 'DomainMember' -or $targets[0].operatingSystem -ne 'Server 2025' -or
        $configuration.vmOptions.domainName -ine $Domain -or $progress.domain -ine $Domain -or
        ($progress.vmName -and $progress.vmName -ine $ExpectedName)) {
        throw 'The original private MCP operation does not authorize this domain-member target.'
    }
    $configuredName = [string]$targets[0].vmName
    if ($configuredName -ine $ExpectedName) { $configuredName = [string]$configuration.vmOptions.prefix + $configuredName }
    if ($configuredName -ine $ExpectedName) { throw 'The retained deployment configuration does not identify this exact VM.' }
    if ($failed) {
        $failureFile = Get-ChildItem -LiteralPath (Join-Path $job 'vmbuild\logs') -Filter 'MonitoredDeployment-*.failure.json' -File -ErrorAction Stop |
            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        if (-not $failureFile) { throw 'The original operation has no protected failure record; it cannot be resumed.' }
        Assert-MemLabsControlProtectedPath -Path $failureFile.FullName -Boundary $paths.RuntimeRoot
    }
    return [pscustomobject]@{
        JobPath = $job; RuntimeRoot = $paths.RuntimeRoot; ConfigurationPath = $configurationPath
        ConfigurationHash = (Get-FileHash -LiteralPath $configurationPath -Algorithm SHA256 -ErrorAction Stop).Hash
        OwnershipPath = Join-Path $job 'ownership.json'
        TargetPath = Join-Path (Join-Path $configuration.vmOptions.basePath $Domain) $ExpectedName
    }
}

function Get-MemLabsControlOwnedDeploymentVmId {
    param([Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$OperationId,
        [Parameter(Mandatory)][string]$ExpectedName, [Parameter(Mandatory)][string]$Domain, [switch]$AllowCompleted)

    $context = Get-MemLabsControlRetainedDeploymentContext @PSBoundParameters
    if (-not (Test-Path -LiteralPath $context.OwnershipPath -PathType Leaf)) {
        throw 'This older retained deployment has no private ownership receipt. An administrator must approve its exact VM identity before MCP can resume it.'
    }
    Assert-MemLabsControlProtectedPath -Path $context.OwnershipPath -Boundary $context.RuntimeRoot
    $receipt = Read-MemLabsControlPrivateJson -Path $context.OwnershipPath -Boundary $context.RuntimeRoot
    $vmId = [guid]::Empty
    if ($receipt.SchemaVersion -ne 1 -or $receipt.OperationId -cne $OperationId.ToString('D') -or
        $receipt.Name -ine $ExpectedName -or $receipt.Domain -ine $Domain -or
        $receipt.ConfigurationHash -cne $context.ConfigurationHash -or
        $receipt.ApprovalMode -cnotin @('CreatedUnderLease', 'AdministratorApprovedLegacy') -or
        -not [guid]::TryParseExact([string]$receipt.VmId, 'D', [ref]$vmId) -or $vmId -eq [guid]::Empty) {
        throw 'The private ownership receipt does not authorize this exact retained VM and original configuration.'
    }
    if ($receipt.ApprovalMode -ceq 'CreatedUnderLease' -and $receipt.InitialTargetAbsent -ne $true) {
        throw 'A creation receipt must attest the lease-held target-absence check.'
    }
    return $vmId
}

function Approve-MemLabsControlRetainedDeployment {
    param([Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$OperationId,
        [Parameter(Mandatory)][string]$ExpectedName, [Parameter(Mandatory)][string]$Domain,
        [Parameter(Mandatory)][guid]$ExpectedVmId)

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        if (-not ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Legacy retained-VM approval requires explicit administrator elevation.'
        }
    }
    finally { $identity.Dispose() }
    $context = Get-MemLabsControlRetainedDeploymentContext -ClientSid $ClientSid -OperationId $OperationId -ExpectedName $ExpectedName -Domain $Domain
    $targets = @(Get-VM -Name $ExpectedName -ErrorAction Stop)
    if ($ExpectedVmId -eq [guid]::Empty -or $targets.Count -ne 1 -or $targets[0].Id -ne $ExpectedVmId -or
        [IO.Path]::GetFullPath($targets[0].Path).TrimEnd('\') -ine $context.TargetPath) {
        throw 'The current VM does not match the explicitly approved retained identity and storage.'
    }
    $note = $targets[0].Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($note.domain -ine $Domain -or $note.role -ne 'DomainMember' -or $note.operatingSystem -ne 'Server 2025' -or $note.inProgress -eq $true) {
        throw 'The explicitly approved VM no longer matches the retained domain-member profile.'
    }
    Write-MemLabsControlJson -Path $context.OwnershipPath -Value @{
        SchemaVersion = 1; OperationId = $OperationId.ToString('D'); Name = $ExpectedName; Domain = $Domain
        VmId = $ExpectedVmId.ToString('D'); ConfigurationHash = $context.ConfigurationHash
        ApprovalMode = 'AdministratorApprovedLegacy'; ApprovedUtc = [datetime]::UtcNow.ToString('o')
    }
    Assert-MemLabsControlProtectedPath -Path $context.OwnershipPath -Boundary $context.RuntimeRoot
}

function Get-MemLabsControlLabProfileDefinition {
    param([ValidateSet('StandalonePki2609','DpStaging2509Http')][string]$DeploymentProfile='StandalonePki2609')

    if ($DeploymentProfile -ceq 'DpStaging2509Http') {
        return [pscustomobject]@{
            Name=$DeploymentProfile;Release='2509';UsePki=$false;StartupMemoryGB=23;ExpectedBaselineBuild=9141
            SetupInput='azureFiles/CM/mul_microsoft_configuration_manager_version_2509_x64_dvd_8685bb23.iso'
            OsIds=@('Server 2025');Label='ConfigMgr 2509 HTTP remote DP staging fixtures'
        }
    }
    return [pscustomobject]@{
        Name=$DeploymentProfile;Release='2609';UsePki=$true;StartupMemoryGB=20;ExpectedBaselineBuild=0
        SetupInput='azureFiles/CM/ConfigMgr_2609.iso';OsIds=@('Server 2025','Windows 11 25H2')
        Label='Standalone ConfigMgr 2609 + PKI'
    }
}

function Get-MemLabsControlWorkspaceInputs {
    param([Parameter(Mandatory)]$Manifest,
        [ValidateSet('DomainMember','StandalonePki2609','DpStaging2509Http','PkiRsaTest')][string]$DeploymentProfile='DomainMember')

    $definition=if ($DeploymentProfile -cin @('StandalonePki2609','DpStaging2509Http')) { Get-MemLabsControlLabProfileDefinition -DeploymentProfile $DeploymentProfile } else { $null }
    foreach ($inputFile in $Manifest.inputs) {
        Assert-MemLabsControlInputDescriptor -InputFile $inputFile
        $shared=$inputFile.Name -cmatch '^azureFiles/(?:_fileList(?:_develop)?\.json|os/SERVER-2025\.vhdx|tools/.+)$'
        if ($shared -or ($null -ne $definition -and ($inputFile.Name -ceq $definition.SetupInput -or
                $inputFile.Name -ceq 'azureFiles/iso/SQL-2022/enu_sql_server_2022_enterprise_edition_x64_dvd_aa36de9e.iso' -or
                $inputFile.Name -ceq 'azureFiles/support/baselines.zip' -or
                ($DeploymentProfile -ceq 'StandalonePki2609' -and $inputFile.Name -ceq 'azureFiles/os/win11-25h2.vhdx')))) {
            $inputFile
        }
    }
}

function New-MemLabsControlDeploymentWorkspace {
    param([Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][string]$JobRoot,
        [Parameter(Mandatory)][string]$PackagePath, [switch]$LabProfile,
        [ValidateSet('DomainMember','StandalonePki2609','DpStaging2509Http','PkiRsaTest')][string]$DeploymentProfile='DomainMember')

    $paths = Get-MemLabsControlPaths -ClientSid $ClientSid
    Assert-MemLabsControlProtectedPath -Path $JobRoot -Boundary $paths.RuntimeRoot
    Copy-Item -LiteralPath (Join-Path $PackagePath 'deployment\vmbuild') -Destination (Join-Path $JobRoot 'vmbuild') -Recurse -ErrorAction Stop
    $vmbuild = Join-Path $JobRoot 'vmbuild'
    $settings = Read-MemLabsControlPrivateJson -Path (Join-Path $paths.RuntimeRoot 'host.json') -Boundary $paths.RuntimeRoot
    $source = Join-Path $settings.repositoryRoot 'vmbuild'
    Assert-MemLabsControlNoReparsePoint -Path $source
    $null = [IO.Directory]::CreateDirectory((Join-Path $vmbuild 'cache'))
    $credential = Join-Path $paths.RuntimeRoot 'Secrets\vmbuildadmin.txt'
    Assert-MemLabsControlProtectedPath -Path $credential -Boundary $paths.RuntimeRoot
    Copy-Item -LiteralPath $credential -Destination (Join-Path $vmbuild 'cache\vmbuildadmin.txt') -ErrorAction Stop
    $config = Join-Path $paths.RuntimeRoot 'Secrets\config'
    Assert-MemLabsControlProtectedPath -Path $config -Boundary $paths.RuntimeRoot
    $storage = @(Get-ChildItem -LiteralPath $config -Filter '_storageConfig*.json' -File -ErrorAction Stop |
        Where-Object Name -Match '^_storageConfig[0-9]{4}(?:\.[0-9]+)?\.json$')
    if ($storage.Count -eq 0) { throw 'No private storage configuration was approved. Stop/Start control after preparing storage authentication.' }
    foreach ($file in $storage) {
        Assert-MemLabsControlProtectedPath -Path $file.FullName -Boundary $paths.RuntimeRoot
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $vmbuild ('config\' + $file.Name)) -ErrorAction Stop
    }
    Write-MemLabsControlRedactionInventory -RuntimeRoot $paths.RuntimeRoot -JobRoot $JobRoot
    $manifest = Read-MemLabsControlPrivateJson -Path (Join-Path $PackagePath 'deployment\source-manifest.json') -Boundary $PackagePath -MaximumBytes 2MB
    if ('azureFiles/os/SERVER-2025.vhdx' -cnotin $manifest.inputs.Name) { throw 'No Server 2025 base image was approved. Prepare it and Stop/Start control.' }
    if ($LabProfile -and $DeploymentProfile -ceq 'DomainMember') { $DeploymentProfile='StandalonePki2609' }
    foreach ($inputFile in @(Get-MemLabsControlWorkspaceInputs -Manifest $manifest -DeploymentProfile $DeploymentProfile)) {
        Copy-MemLabsControlApprovedInput -InputFile $inputFile -SourceRoot $source -DestinationRoot $vmbuild
    }
    $null = [IO.Directory]::CreateDirectory((Join-Path $vmbuild 'logs'))
    return $vmbuild
}

function Get-MemLabsControlLabStorageLocations {
    param([Parameter(Mandatory)]$Object,[switch]$IncludeFieldNames)

    foreach ($field in @('Path','ConfigurationLocation','CheckpointFileLocation','SnapshotFileLocation','SmartPagingFilePath')) {
        $property=$Object.PSObject.Properties[$field]
        if ($property -and $property.Value) {
            if (-not [IO.Path]::IsPathFullyQualified([string]$property.Value)) { throw 'A VM/checkpoint storage location is not absolute.' }
            $path=[IO.Path]::GetFullPath([string]$property.Value).TrimEnd('\')
            Assert-MemLabsControlNoReparsePoint -Path $path
            if ($IncludeFieldNames) {[pscustomobject]@{Field=$field;Path=$path}}
            else {$path}
        }
    }
}

function Get-MemLabsControlLabAttachmentInfo {
    param([Parameter(Mandatory)]$Device, [Parameter(Mandatory)][string]$Kind, [AllowEmptyString()][string]$SnapshotId='')

    $values=@{ControllerType=$Kind;ControllerNumber=0;ControllerLocation=0}
    foreach ($field in @('ControllerType','ControllerNumber','ControllerLocation')) {
        $property=$Device.PSObject.Properties[$field]
        if ($property -and $null -ne $property.Value) { $values[$field]=[string]$property.Value }
    }
    return [pscustomobject]@{
        SnapshotId=$SnapshotId;Kind=$Kind;ControllerType=[string]$values.ControllerType
        ControllerNumber=[string]$values.ControllerNumber;ControllerLocation=[string]$values.ControllerLocation
        Path=$(if ($Device.Path) { [IO.Path]::GetFullPath([string]$Device.Path) } else { '' })
    }
}

function Get-MemLabsControlLabInventory {
    param([Parameter(Mandatory)][guid[]]$RetireVmIds, [Parameter(Mandatory)][string]$RepositoryRoot)

    if ($RetireVmIds.Count -lt 1 -or $RetireVmIds.Count -gt 16 -or
        @($RetireVmIds | Sort-Object -Unique).Count -ne $RetireVmIds.Count -or $RetireVmIds -contains [guid]::Empty) {
        throw 'A replacement requires 1-16 unique, exact nonempty retirement VM IDs.'
    }
    $all = @(Get-VM -ErrorAction Stop)
    $records = [Collections.Generic.List[object]]::new()
    $appliances = [Collections.Generic.List[object]]::new()
    $preservedDiskPaths = [Collections.Generic.List[string]]::new()
    $standardRoot = Join-Path ([IO.Path]::GetPathRoot([Environment]::GetFolderPath('Windows'))) 'MemLabs-VMs'
    foreach ($vm in $all) {
        $note = @{}
        if ($vm.Notes -and $vm.Notes.TrimStart().StartsWith('{')) {
            try { $note = $vm.Notes | ConvertFrom-Json -AsHashtable -Depth 20 -ErrorAction Stop }
            catch { throw 'A VM has unreadable ownership metadata; replacement was refused.' }
            if ($note -isnot [Collections.IDictionary]) { throw 'VM ownership metadata is not an object.' }
        }
        $isAppliance = $note.Contains('infrastructureType') -and $note.infrastructureType -ceq 'MemLabsDhcpAppliance'
        if ($vm.Id -in $RetireVmIds) {
            if ($isAppliance -or $vm.Name -like 'MemLabs-DHCP-*') { throw 'Shared DHCP appliances cannot be retirement targets.' }
            if ("$($vm.State)" -cnotin @('Running','Off') -or ($note.Contains('inProgress') -and $note.inProgress)) { throw 'Retirement requires quiescent Running/Off targets, not saved, changing or in-progress VMs.' }
            $directory = [IO.Path]::GetFullPath($vm.Path).TrimEnd('\')
            if ([IO.Path]::GetFileName($directory) -cne $vm.Name) { throw 'Every retirement VM requires a dedicated configuration directory named for that VM.' }
            $domain = if ($note.Contains('domain')) { [string]$note.domain } else { '' }
            $role = if ($note.Contains('role')) { [string]$note.role } else { '' }
            $ordinary = $domain -cmatch '^(?:[A-Za-z0-9][A-Za-z0-9-]{0,62}\.)+[A-Za-z]{2,6}$' -and
                $directory -ieq (Join-Path (Join-Path $standardRoot $domain) $vm.Name)
            $staging = $directory -ieq (Join-Path $RepositoryRoot ("vmbuild\baseimagestaging\vm\" + $vm.Name))
            $qualification = $directory.StartsWith((Join-Path $RepositoryRoot 'vmbuild\temp\'), [StringComparison]::OrdinalIgnoreCase) -and
                $directory -match '\\BaseImageQualification-[a-f0-9]{32}\\Compare-[a-f0-9]{32}\\Control\\[^\\]+$'
            if (-not ($ordinary -or $staging -or $qualification)) { throw 'A retirement VM is outside recognized dedicated MemLabs/test storage.' }
            foreach ($location in @($vm.CheckpointFileLocation, $vm.SmartPagingFilePath)) {
                if (-not $location -or [IO.Path]::GetFullPath($location).TrimEnd('\') -ine $directory) { throw 'Retirement configuration/checkpoint/paging storage is not co-located.' }
            }
            Assert-MemLabsControlNoReparsePoint -Path $directory
            $children = @(Get-ChildItem -LiteralPath $directory -Recurse -Force -ErrorAction Stop | Select-Object -First 10001)
            if ($children.Count -gt 10000 -or @($children | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) {
                throw 'Retirement storage contains a reparse point or exceeds the bounded inventory.'
            }
            $records.Add([pscustomobject]@{
                Id=$vm.Id.ToString('D'); Name=$vm.Name; Directory=$directory; Domain=$domain; Role=$role
                Network=$(if ($note.Contains('network')) { [string]$note.network } else { '' })
                Qualification=$qualification; DiskFiles=@(); SnapshotIds=@(); MacAddresses=@(); AdapterConnections=@()
                ConfigurationLocations=@(Get-MemLabsControlLabStorageLocations -Object $vm | Sort-Object -Unique)
                DiskAttachments=@();MediaAttachments=@();VhdEdges=@()
            })
        }
        else {
            if (-not $isAppliance -or "$($vm.State)" -cne 'Running') { throw 'Select every non-infrastructure VM explicitly; only a proven Running DHCP appliance may survive this fixed replacement profile.' }
            $appliances.Add([pscustomobject]@{
                Id=$vm.Id.ToString('D'); Name=$vm.Name; State="$($vm.State)"; UptimeSeconds=$vm.Uptime.TotalSeconds
                OwnedScopeIds=@($note.ownedScopeIds)
                ConfigurationLocations=@(Get-MemLabsControlLabStorageLocations -Object $vm | Sort-Object -Unique)
                DiskFiles=@();SnapshotIds=@();DiskAttachments=@();MediaAttachments=@();VhdEdges=@()
            })
        }
    }
    if ($records.Count -ne $RetireVmIds.Count -or @($records.Id | Sort-Object -Unique).Count -ne $RetireVmIds.Count -or $appliances.Count -ne 1) { throw 'The exact retirement set or single preserved DHCP appliance was not verified.' }
    $controllers = @($records | Where-Object Role -CEQ 'DC')
    if ($controllers.Count -ne 1) { throw 'Replacement requires exactly one complete existing lab domain; every VM from that domain must be selected.' }
    $dc = $controllers[0]
    if (@($records | Where-Object { $_.Domain -and $_.Domain -ine $dc.Domain }).Count) { throw 'The fixed profile cannot retire multiple domains.' }
    if ($dc.Network -cnotmatch '^10\.\d{1,3}\.\d{1,3}\.0$' -or $dc.Network -notin $appliances[0].OwnedScopeIds) { throw 'The preserved DHCP appliance does not own the original DC network.' }
    $switches = @(Get-VMSwitch -Name $dc.Network -ErrorAction Stop)
    $dcAdapters = @(Get-VMNetworkAdapter -VM (Get-VM -Id ([guid]$dc.Id) -ErrorAction Stop) -ErrorAction Stop | Where-Object SwitchName -CEQ $dc.Network)
    if ($switches.Count -ne 1 -or "$($switches[0].SwitchType)" -cne 'Internal' -or $dcAdapters.Count -ne 1 -or
        ($switches[0].Notes -and $switches[0].Notes -ine $dc.Domain)) { throw 'The existing DC/switch ownership proof changed or is ambiguous.' }
    $serverAdapters = @(Get-VMNetworkAdapter -VM (Get-VM -Id ([guid]$appliances[0].Id) -ErrorAction Stop) -ErrorAction Stop | Where-Object SwitchName -CEQ $dc.Network)
    if ($serverAdapters.Count -ne 1) { throw 'The preserved DHCP appliance must already have exactly one adapter on the reused network.' }
    foreach ($owner in $all) {
        $record = @($records | Where-Object Id -CEQ $owner.Id.ToString('D'))
        $ownerRow = if ($record.Count -eq 1) { $record[0] } else { @($appliances | Where-Object Id -CEQ $owner.Id.ToString('D'))[0] }
        $snapshots = @(Get-VMSnapshot -VM $owner -ErrorAction Stop)
        $drives = @(Get-VMHardDiskDrive -VM $owner -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{Device=$_;SnapshotId=''}
        })
        $media = @(Get-VMDvdDrive -VM $owner -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{Device=$_;SnapshotId='';Kind='DVD'}
        })
        if ($owner.Generation -eq 1) { $media += @(Get-VMFloppyDiskDrive -VM $owner -ErrorAction Stop | ForEach-Object {
            [pscustomobject]@{Device=$_;SnapshotId='';Kind='Floppy'}
        }) }
        foreach ($snapshot in $snapshots) {
            $ownerRow.ConfigurationLocations += @(Get-MemLabsControlLabStorageLocations -Object $snapshot)
            $snapshotId=$snapshot.Id.ToString('D')
            $drives += @(Get-VMHardDiskDrive -VMSnapshot $snapshot -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{Device=$_;SnapshotId=$snapshotId}
            })
            $media += @(Get-VMDvdDrive -VMSnapshot $snapshot -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{Device=$_;SnapshotId=$snapshotId;Kind='DVD'}
            })
            if ($owner.Generation -eq 1) { $media += @(Get-VMFloppyDiskDrive -VMSnapshot $snapshot -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{Device=$_;SnapshotId=$snapshotId;Kind='Floppy'}
            }) }
        }
        $ownerRow.SnapshotIds=@($snapshots | ForEach-Object { $_.Id.ToString('D') } | Sort-Object)
        $ownerRow.ConfigurationLocations=@($ownerRow.ConfigurationLocations | Sort-Object -Unique)
        if ($record.Count -eq 0) {
            foreach ($location in $ownerRow.ConfigurationLocations) {
                if (@($records | Where-Object { $location -ieq $_.Directory -or $location.StartsWith($_.Directory+'\',[StringComparison]::OrdinalIgnoreCase) }).Count) {
                    throw 'Preserved DHCP configuration, checkpoint or paging storage overlaps a retirement directory.'
                }
            }
        }
        else {
            foreach ($location in $ownerRow.ConfigurationLocations) {
                if ($location -ine $ownerRow.Directory -and -not $location.StartsWith($ownerRow.Directory+'\',[StringComparison]::OrdinalIgnoreCase)) {
                    throw 'A retirement checkpoint configuration is outside its dedicated VM directory.'
                }
            }
        }
        if ($record.Count -eq 1) {
            $adapters=@(Get-VMNetworkAdapter -VM $owner -ErrorAction Stop)
            $record[0].MacAddresses = @($adapters | ForEach-Object { $_.MacAddress } | Sort-Object)
            $record[0].AdapterConnections=@($adapters | Select-Object MacAddress,SwitchName | Sort-Object MacAddress,SwitchName)
        }
        foreach ($driveEntry in $drives) {
            $drive=$driveEntry.Device
            $ownerRow.DiskAttachments += Get-MemLabsControlLabAttachmentInfo -Device $drive -Kind HardDisk -SnapshotId $driveEntry.SnapshotId
            if (-not $drive.Path) { throw 'A VM disk has no verifiable path.' }
            $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $cursor = $drive.Path
            while ($cursor) {
                if (-not $seen.Add($cursor)) { throw 'A VHD parent cycle prevents retirement dependency checks.' }
                Assert-MemLabsControlNoReparsePoint -Path $cursor
                $disk = Get-VHD -Path $cursor -ErrorAction Stop
                $path = [IO.Path]::GetFullPath($disk.Path)
                $ownerRow.VhdEdges += [pscustomobject]@{Path=$path;ParentPath=$(if ($disk.ParentPath) {[IO.Path]::GetFullPath($disk.ParentPath)}else{''})}
                $containing = @($records | Where-Object { $path.StartsWith($_.Directory + '\', [StringComparison]::OrdinalIgnoreCase) })
                if ($record.Count -eq 1) {
                    $qualifiedDisk = $record[0].Qualification -and
                        $path -ieq (Join-Path ([IO.Path]::GetDirectoryName($record[0].Directory)) 'Control.vhdx')
                    if ($containing.Count -eq 0 -and -not $qualifiedDisk) { throw 'A retirement disk/parent is outside the explicitly bounded VM/test storage; shared base media is never deleted.' }
                    if ($containing.Count -gt 0 -and $containing[0].Id -cne $record[0].Id) { throw 'Cross-target disk/parent ownership is unsupported; retirement cleanup cannot depend on VM/GUID ordering.' }
                    $record[0].DiskFiles += $path
                }
                else {
                    $ownerRow.DiskFiles += $path
                    $preservedDiskPaths.Add($path)
                    if ($containing.Count -gt 0) { throw 'Preserved infrastructure depends on a retirement disk or checkpoint parent.' }
                }
                $cursor = $disk.ParentPath
            }
        }
        foreach ($mediaEntry in $media) {
            $attachment=Get-MemLabsControlLabAttachmentInfo -Device $mediaEntry.Device -Kind $mediaEntry.Kind -SnapshotId $mediaEntry.SnapshotId
            $ownerRow.MediaAttachments += $attachment
            if ($record.Count -eq 0 -and $attachment.Path) {
                $mediaPath = $attachment.Path
                if (@($records | Where-Object { $mediaPath.StartsWith($_.Directory + '\', [StringComparison]::OrdinalIgnoreCase) }).Count) {
                    throw 'Preserved infrastructure or a checkpoint references retirement ISO/floppy storage.'
                }
            }
        }
        $ownerRow.DiskAttachments=@($ownerRow.DiskAttachments | Sort-Object SnapshotId,Kind,ControllerType,ControllerNumber,ControllerLocation,Path)
        $ownerRow.MediaAttachments=@($ownerRow.MediaAttachments | Sort-Object SnapshotId,Kind,ControllerType,ControllerNumber,ControllerLocation,Path)
        $ownerRow.VhdEdges=@($ownerRow.VhdEdges | Sort-Object Path,ParentPath -Unique)
        $ownerRow.DiskFiles=@($ownerRow.DiskFiles | Sort-Object -Unique)
    }
    $diskOwners=@{}
    foreach ($record in $records) {
        $record.DiskFiles = @($record.DiskFiles | Sort-Object -Unique)
        if (@($record.DiskFiles | Where-Object { $_ -in $preservedDiskPaths }).Count) { throw 'Preserved infrastructure references an explicitly selected qualification disk.' }
        foreach ($file in $record.DiskFiles) {
            if ($diskOwners.ContainsKey($file) -and $diskOwners[$file] -cne $record.Id) { throw 'Two selected VMs share an external qualification disk; explicit cleanup ownership is not unique.' }
            $diskOwners[$file]=$record.Id
        }
    }
    return [pscustomobject]@{
        Retire=@($records | Sort-Object Id); Preserve=@($appliances); Network=$dc.Network
        OldDomain=$dc.Domain; SwitchId=$switches[0].Id.ToString('D'); SwitchNotes=[string]$switches[0].Notes
        BasePath=[IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($dc.Directory))
    }
}

function Get-MemLabsControlStandaloneConfiguration {
    param([Parameter(Mandatory)][string]$Domain, [Parameter(Mandatory)][string]$Prefix,
        [Parameter(Mandatory)][string]$SiteCode, [Parameter(Mandatory)]$Inventory,
        [ValidateSet('StandalonePki2609','DpStaging2509Http')][string]$DeploymentProfile='StandalonePki2609')

    if ($Domain -cnotmatch '^(?:[a-z][a-z0-9-]{0,62}\.)+[a-z]{2,6}$' -or $Domain.Length -gt 120 -or
        ($Domain -split '\.')[0].Length -gt 15 -or $Prefix -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,6}-$' -or
        $SiteCode -cnotmatch '^[A-Z][A-Z0-9]{2}$' -or $SiteCode -cin @('CON','PRN','AUX','NUL','SMS','ENV') -or
        $Domain -ieq $Inventory.OldDomain) { throw 'The new standalone profile requires a different DNS domain, 2-8 character prefix ending in -, and nonreserved three-character site code.' }
    $configuration = @{
        vmOptions = @{
            domainName=$Domain; domainNetBiosName=($Domain -split '\.')[0].ToUpperInvariant(); prefix=$Prefix
            basePath=$Inventory.BasePath; network=$Inventory.Network; adminName='admin'; locale='en-US'; timeZone=[TimeZoneInfo]::Local.Id
        }
        cmOptions = @{ version='2609'; install=$true; UsePKI=$true; pushClientToDomainMembers=$true; EVALVersion=$false; PrePopulateObjects=$true }
        pkiOptions = @{ EnablePKI=$true; IssuingCAVM='DC1'; UseOfflineRoot=$false; OfflineRootCAVM='' }
        virtualMachines = @(
            @{vmName='DC1';role='DC';operatingSystem='Server 2025';memory='4GB';dynamicMinRam='2GB';virtualProcs=2;tpmEnabled=$true;InstallCA=$true;ForestTrust='NONE'},
            @{vmName='PS1SITE';role='Primary';operatingSystem='Server 2025';memory='12GB';dynamicMinRam='4GB';virtualProcs=4;tpmEnabled=$true
                sqlVersion='SQL Server 2022';sqlInstanceName='MSSQLSERVER';sqlInstanceDir='F:\SQL';sqlPort='1433';cmInstallDir='E:\ConfigMgr'
                additionalDisks=@{E='250GB';F='160GB'};siteCode=$SiteCode;siteName="ConfigMgr 2609 PKI $Domain"
                installDP=$true;installMP=$true;installSUP=$false;installRP=$false;installSSMS=$true},
            @{vmName='W11CLIENT1';role='DomainMember';operatingSystem='Windows 11 25H2';memory='4GB';dynamicMinRam='2GB';virtualProcs=2;tpmEnabled=$true;pushClient=$true}
        )
    }
    if ($DeploymentProfile -ceq 'DpStaging2509Http') {
        $configuration.controlProfile='DpStaging2509Http'
        $configuration.cmOptions.version='2509'
        $configuration.cmOptions.UsePKI=$false
        $configuration.cmOptions.pushClientToDomainMembers=$false
        $configuration.cmOptions.OfflineSCP=$true
        $configuration.pkiOptions.EnablePKI=$false
        $configuration.pkiOptions.IssuingCAVM=''
        $configuration.virtualMachines[0].InstallCA=$false
        $configuration.virtualMachines[1].memory='10GB'
        $configuration.virtualMachines[1].installDP=$true
        $configuration.virtualMachines[1].siteName="ConfigMgr 2509 HTTP DP staging repro $Domain"
        $configuration.virtualMachines=@($configuration.virtualMachines[0],$configuration.virtualMachines[1])
        foreach ($name in @('DPF','DPAUTO','DPG')) {
            $configuration.virtualMachines += @{
                vmName=$name;role='DomainMember';operatingSystem='Server 2025';memory='3GB';dynamicMinRam='2GB'
                virtualProcs=2;tpmEnabled=$true;pushClient=$false;installSSMS=$false;additionalDisks=@{F='2GB';G='8GB'}
            }
        }
    }
    $existing = @(Get-VM -ErrorAction Stop)
    foreach ($vm in $configuration.virtualMachines) {
        $name = $Prefix + $vm.vmName
        $path = Join-Path (Join-Path $Inventory.BasePath $Domain) $name
        Assert-MemLabsControlNoReparsePoint -Path $path
        if (@($existing | Where-Object Name -IEQ $name).Count -or (Test-Path -LiteralPath $path -ErrorAction Stop)) { throw 'A new-domain VM name or directory already exists; replacement cannot rebuild it.' }
    }
    return $configuration
}

function Get-MemLabsControlLabInventoryHash {
    param([Parameter(Mandatory)]$Inventory)

    $stable = [ordered]@{
        retire=$Inventory.Retire
        preserve=@($Inventory.Preserve | Select-Object Id,Name,State,OwnedScopeIds,ConfigurationLocations,DiskFiles,SnapshotIds,DiskAttachments,MediaAttachments,VhdEdges)
        network=$Inventory.Network; oldDomain=$Inventory.OldDomain; switchId=$Inventory.SwitchId; switchNotes=$Inventory.SwitchNotes
        basePath=$Inventory.BasePath
    }
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(($stable|ConvertTo-Json -Depth 12 -Compress))))
}

function Assert-MemLabsControlCmBuildMeasurement {
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Build,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][object]$Version
    )

    if (($Build -isnot [int] -and $Build -isnot [long]) -or $Build -le 0 -or $Build -gt [int]::MaxValue -or
        $Version -isnot [string] -or [string]::IsNullOrWhiteSpace($Version)) {
        throw 'Signed setup measurement requires one positive integer build and one nonempty version string.'
    }
}

function Read-MemLabsControlLabPlan {
    param([Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$PlanId,
        [Parameter(Mandatory)][string]$PackageHash)

    if ($PlanId -eq [guid]::Empty) { throw 'A nonempty prepared lab plan ID is required.' }
    $paths = Get-MemLabsControlPaths -ClientSid $ClientSid
    $root = Join-Path $paths.RuntimeRoot ("Deployments\$($PlanId.ToString('D'))")
    $plan = Read-MemLabsControlPrivateJson -Path (Join-Path $root 'lab-plan.json') -Boundary $paths.RuntimeRoot
    $expires = [datetimeoffset]::MinValue
    $validExpiry = if ($plan.ExpiresUtc -is [datetimeoffset] -or $plan.ExpiresUtc -is [datetime]) {
        $expires = [datetimeoffset]$plan.ExpiresUtc
        $true
    }
    else { [datetimeoffset]::TryParse([string]$plan.ExpiresUtc, [ref]$expires) }
    if ($plan.SchemaVersion -ne 1 -or $plan.PlanId -cne $PlanId.ToString('D') -or $plan.PackageHash -cne $PackageHash -or
        $plan.Profile -cnotin @('StandalonePki2609','DpStaging2509Http') -or
        -not $validExpiry -or $expires -le [datetimeoffset]::UtcNow -or
        (Test-Path -LiteralPath (Join-Path $root 'replacement-started.json') -ErrorAction Stop)) {
        throw 'The private lab plan is expired, consumed, from another package, or invalid. Never replay replacement; inspect its operation first.'
    }
    Assert-MemLabsControlCmBuildMeasurement -Build $plan.ExpectedCmBuild -Version $plan.ExpectedCmSetupVersion
    $definition = Get-MemLabsControlLabProfileDefinition -DeploymentProfile $plan.Profile
    if ($definition.ExpectedBaselineBuild -gt 0 -and $plan.ExpectedCmBuild -ne $definition.ExpectedBaselineBuild) {
        throw 'The prepared lab media build does not match the approved profile; no teardown was authorized.'
    }
    $configuration = Join-Path $root 'vmbuild\config\control-lab.json'
    Assert-MemLabsControlProtectedPath -Path $configuration -Boundary $paths.RuntimeRoot
    if ((Get-FileHash -LiteralPath $configuration -Algorithm SHA256 -ErrorAction Stop).Hash -cne $plan.ConfigurationHash) {
        throw 'The prepared lab configuration changed; no teardown was authorized.'
    }
    return $plan
}

function Test-MemLabsControlPreservedLabVms {
    param([Parameter(Mandatory)][object[]]$Baseline, [Parameter(Mandatory)][datetimeoffset]$ObservedUtc)

    $current = @(Get-VM -ErrorAction Stop)
    $elapsed = ([datetimeoffset]::UtcNow - $ObservedUtc).TotalSeconds
    foreach ($old in $Baseline) {
        $matchesById = @($current | Where-Object { $_.Id.ToString('D') -ceq [string]$old.Id })
        if ($matchesById.Count -ne 1 -or $matchesById[0].Name -cne $old.Name -or "$($matchesById[0].State)" -cne $old.State -or
            ($old.State -ceq 'Running' -and $matchesById[0].Uptime.TotalSeconds -lt ($old.UptimeSeconds + $elapsed - 5))) { return $false }
    }
    return $true
}

function Assert-MemLabsControlPreparedLabFiles {
    param([Parameter(Mandatory)][string]$PackagePath, [Parameter(Mandatory)][string]$JobRoot,
        [ValidateSet('StandalonePki2609','DpStaging2509Http')][string]$DeploymentProfile='StandalonePki2609')

    $manifest = Read-MemLabsControlPrivateJson -Path (Join-Path $PackagePath 'deployment\source-manifest.json') -Boundary $PackagePath -MaximumBytes 2MB
    if ($manifest.files.Count -lt 10 -or $manifest.files.Count -gt 4096) { throw 'Prepared lab source inventory is not bounded and complete.' }
    foreach ($file in $manifest.files) {
        if ($file.Name -cnotmatch '^vmbuild/[A-Za-z0-9._ /()-]+$' -or ($file.Name -split '/') -contains '..') { throw 'Prepared lab source path is invalid.' }
        $source = Join-Path $JobRoot $file.Name.Replace('/','\')
        Assert-MemLabsControlProtectedPath -Path $source -Boundary $JobRoot
        if ((Get-FileHash -LiteralPath $source -Algorithm SHA256 -ErrorAction Stop).Hash -cne $file.Hash) {
            throw 'Prepared lab executable source changed; no teardown was authorized.'
        }
    }
    $definition=Get-MemLabsControlLabProfileDefinition -DeploymentProfile $DeploymentProfile
    $required = @('azureFiles/os/SERVER-2025.vhdx',$definition.SetupInput,
        'azureFiles/iso/SQL-2022/enu_sql_server_2022_enterprise_edition_x64_dvd_aa36de9e.iso','azureFiles/_fileList_develop.json')
    if ($DeploymentProfile -ceq 'StandalonePki2609') { $required+='azureFiles/os/win11-25h2.vhdx' }
    foreach ($name in $required) {
        if (@($manifest.inputs | Where-Object Name -CEQ $name).Count -ne 1) { throw "Required approved lab media is unavailable: '$name'." }
    }
    $catalog = Read-MemLabsControlPrivateJson -Path (Join-Path $JobRoot 'vmbuild\azureFiles\_fileList_develop.json') -Boundary $JobRoot -MaximumBytes 2MB
    $critical = @(
        foreach ($osId in $definition.OsIds) { @($catalog.OS | Where-Object id -CEQ $osId) }
        @($catalog.ISO | Where-Object id -CEQ 'SQL Server 2022')
        @($catalog.CMVersions | Where-Object { $definition.Release -cin $_.versions -and $_.baselineVersion -ceq $definition.Release })
    )
    if ($critical.Count -ne ($definition.OsIds.Count+2) -or @($critical | Where-Object { $_.filename -isnot [string] -or $_.md5 -cnotmatch '^[A-Fa-f0-9]{32}$' }).Count) {
        throw 'The approved develop catalog does not identify every exact OS/SQL/ConfigMgr profile input unambiguously.'
    }
    foreach ($file in @(Get-MemLabsControlWorkspaceInputs -Manifest $manifest -DeploymentProfile $DeploymentProfile)) {
        Assert-MemLabsControlInputDescriptor -InputFile $file
        $path = Join-Path $JobRoot ('vmbuild\' + $file.Name.Replace('/','\'))
        Assert-MemLabsControlProtectedPath -Path $path -Boundary $JobRoot
        $stream = [IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read,1MB,[IO.FileOptions]::SequentialScan)
        try {
            if ($stream.Length -ne $file.Length -or (Get-FileHash -InputStream $stream -Algorithm SHA256 -ErrorAction Stop).Hash -cne $file.Hash) {
                throw 'Prepared lab media changed; no existing VM may be removed.'
            }
            $catalogEntry = @($critical | Where-Object { ('azureFiles/' + $_.filename.Replace('\','/')) -ceq $file.Name })
            if ($catalogEntry.Count -gt 1) { throw 'Critical lab media has ambiguous catalog identity.' }
            if ($catalogEntry.Count -eq 1) {
                $stream.Position = 0
                if ((Get-FileHash -InputStream $stream -Algorithm MD5 -ErrorAction Stop).Hash -ine $catalogEntry[0].md5) {
                    throw 'Critical lab media does not match the approved exact-release catalog; no teardown was authorized.'
                }
            }
        }
        finally { $stream.Dispose() }
    }
    foreach ($entry in $critical) {
        if (('azureFiles/' + $entry.filename.Replace('\','/')) -cnotin $required) { throw 'The exact-release catalog points outside the fixed approved profile media.' }
    }
}

function Invoke-MemLabsControlLabValidation {
    param([Parameter(Mandatory)][string]$VmBuildRoot, [Parameter(Mandatory)][string]$ConfigurationPath,
        [Parameter(Mandatory)][AllowEmptyCollection()][guid[]]$RetiringVmIds)

    $shell = [PowerShell]::Create()
    try {
        $null = $shell.AddScript({
            param($ControlVmBuild, $ControlConfiguration, $ControlRetirementIds)
            $ErrorActionPreference = 'Stop'
            Set-Location -LiteralPath $ControlVmBuild
            $env:MEMLABS_AUTOMATION = '1'
            $null = . (Join-Path $ControlVmBuild 'Common.ps1') -DevBranch -SkipHostPreparation -SkipMaintenanceRefresh `
                -SkipVmCacheRefresh -SkipEnvironmentDetection -DisableInitContextCache
            if ($global:init_failed) { throw 'Private preflight initialization failed.' }
            $liveRecords = @(Get-List -Type VM -FailOnError)
            $projected = @($liveRecords | Where-Object { [string]$_.vmID -notin @($ControlRetirementIds | ForEach-Object { $_.ToString('D') }) })
            $projection = @{VMs=@();RetiringVmIds=@($ControlRetirementIds)}
            if ($projected.Count -gt 0) { $projection.VMs=@($projected | ConvertTo-Json -Depth 20 | ConvertFrom-Json -ErrorAction Stop) }
            if ($Common -is [Collections.IDictionary]) { $Common['ReadOnlyValidationInventory']=$projection }
            else { $Common | Add-Member -NotePropertyName ReadOnlyValidationInventory -NotePropertyValue $projection -Force }
            $candidate = Get-Content -LiteralPath $ControlConfiguration -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $validation = Test-Configuration -InputObject $candidate -Final -RequireDeploymentTargets
            if (-not $validation -or -not $validation.Valid -or -not $validation.DeployConfig) {
                throw ("The complete replacement configuration failed repository validation: " + [string]$validation.Message)
            }
            [pscustomobject]@{
                Valid=$true; Failures=$validation.Failures; Problems=$validation.Problems
                ProjectedAvailableMemoryGB=(Get-AvailableMemoryGB -ExcludeVMs $validation.DeployConfig.virtualMachines.vmName)
            }
        }).AddArgument($VmBuildRoot).AddArgument($ConfigurationPath).AddArgument($RetiringVmIds)
        $output = @($shell.Invoke())
        if ($shell.HadErrors -or $output.Count -ne 1 -or $output[0].Valid -ne $true) {
            $messages = @($shell.Streams.Error | ForEach-Object { $_.Exception.Message }) -join '; '
            throw "Private full-configuration preflight did not pass. $messages"
        }
        return $output[0]
    }
    finally { $shell.Dispose() }
}

function Get-MemLabsControlApprovedCmBuild {
    param([Parameter(Mandatory)][string]$ImagePath)

    $image = Get-DiskImage -ImagePath $ImagePath -ErrorAction Stop
    if ($image.Attached) { throw 'The private setup ISO is already mounted; preflight will not take over another mount.' }
    $mounted = $false
    $inspectionFailure = $null
    try {
        $image = Mount-DiskImage -ImagePath $ImagePath -StorageType ISO -Access ReadOnly -PassThru -ErrorAction Stop
        $mounted = $true
        $volumes = @($image | Get-Volume -ErrorAction Stop | Where-Object DriveLetter)
        if ($volumes.Count -ne 1) { throw 'The approved ConfigMgr ISO did not expose one readable volume.' }
        $setup = "$($volumes[0].DriveLetter):\SMSSETUP\BIN\X64\setup.exe"
        $signature = Get-AuthenticodeSignature -LiteralPath $setup -ErrorAction Stop
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
            throw 'The approved ConfigMgr setup executable is not validly Microsoft-signed.'
        }
        $version = (Get-Item -LiteralPath $setup -ErrorAction Stop).VersionInfo
        if ($version.FileMajorPart -ne 5 -or $version.FileBuildPart -le 0) { throw 'The approved ConfigMgr setup build could not be measured.' }
        return [pscustomobject]@{ Build=[int]$version.FileBuildPart; Version=$version.FileVersion }
    }
    catch { $inspectionFailure=$_; throw }
    finally {
        if ($mounted) {
            try { $null = Dismount-DiskImage -ImagePath $ImagePath -ErrorAction Stop }
            catch {
                if ($inspectionFailure) {
                    throw [InvalidOperationException]::new(
                        "$($inspectionFailure.Exception.Message) The private ISO mount also failed to release: $($_.Exception.Message)",
                        $inspectionFailure.Exception)
                }
                throw
            }
        }
    }
}

function Invoke-MemLabsControlVerifiedDomainCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][guid]$VmId,
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$Domain,
        [Parameter(Mandatory)][string]$DomainNetBiosName,
        [Parameter(Mandatory)][pscredential]$Credential,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList=@(),
        [ValidateRange(1,1200)][int]$TimeoutSeconds=120
    )

    if ($Credential.UserName -ine "vmbuildadmin@$Domain" -or $DomainNetBiosName -ieq $VmName) {
        throw 'Independent lab observation requires the explicit domain UPN, not local or ambiguous credentials.'
    }
    $payload=@{
        Computer=$VmName;Domain=$Domain;Principal="$DomainNetBiosName\vmbuildadmin"
        ScriptText=$ScriptBlock.ToString();Arguments=$ArgumentList
    }
    $job=$null;$failure=$null;$result=$null
    $cleanupErrors=[Collections.Generic.List[string]]::new()
    try {
        $job=Invoke-Command -VMId $VmId -Credential $Credential -ArgumentList @($payload) -AsJob -ErrorAction Stop -ScriptBlock {
            param($Payload)
            $ErrorActionPreference='Stop'
            $identity=[Security.Principal.WindowsIdentity]::GetCurrent()
            try {$principal=$identity.Name} finally {$identity.Dispose()}
            $system=Get-CimInstance Win32_ComputerSystem -OperationTimeoutSec 20 -ErrorAction Stop
            $authority=if ($principal -match '^([^\\]+)\\') {$Matches[1]} else {''}
            $verified=$principal -ieq $Payload.Principal -and $env:COMPUTERNAME -ieq $Payload.Computer -and $system.Name -ieq $Payload.Computer -and
                $authority -and $authority -ine $env:COMPUTERNAME -and $system.PartOfDomain -and $system.Domain -ieq $Payload.Domain
            if (-not $verified) {
                [pscustomobject]@{DomainIdentityVerified=$false;Results=@()}
                return
            }
            $work=[scriptblock]::Create($Payload.ScriptText)
            $workArguments=@($Payload.Arguments)
            [pscustomobject]@{DomainIdentityVerified=$true;Results=@(& $work @workArguments)}
        }
        if (-not (Wait-Job -Job $job -Timeout $TimeoutSeconds -ErrorAction Stop)) { throw "Independent domain guest command timed out after $TimeoutSeconds seconds." }
        $envelopes=@(Receive-Job -Job $job -ErrorAction Stop)
        if ($job.State -cne 'Completed' -or $envelopes.Count -ne 1 -or $null -eq $envelopes[0]) {
            throw 'Independent domain guest observation did not return one identity-bound result.'
        }
        if ($envelopes[0].DomainIdentityVerified -isnot [bool] -or $envelopes[0].DomainIdentityVerified -ne $true) {
            $identityError=[InvalidOperationException]::new('PowerShell Direct did not authenticate the expected domain principal; provider visibility is unverified.')
            $identityError.Data['FailureReason']='GuestIdentityUnverified'
            $identityError.Data['SafeMessage']=$identityError.Message
            $identityError.Data['Remediation']='Use the approved domain UPN and verify the actual guest principal. Do not grant permissions, accept empty provider rows, or rebuild the lab.'
            throw $identityError
        }
        $values=@($envelopes[0].Results)
        if ($values.Count -ne 1 -or $null -eq $values[0]) { throw 'Independent domain guest observation returned an invalid result count.' }
        $result=$values[0]
    }
    catch {$failure=$_}
    finally {
        if ($job) {
            Remove-MemLabsControlRemoteJob -Job $job -CleanupErrors $cleanupErrors
        }
    }
    if ($failure) {
        if ($cleanupErrors.Count) {$failure.Exception.Data['ObservationCleanupErrors']=$cleanupErrors.ToArray()}
        throw $failure
    }
    if ($cleanupErrors.Count) { throw 'Independent guest observation cleanup failed; no verified result was published.' }
    return $result
}

function Get-MemLabsControlDpHostDiskBindings {
    param([Parameter(Mandatory)]$VM,[Parameter(Mandatory)][string]$BasePath,[Parameter(Mandatory)][string]$Domain)

    $directory=[IO.Path]::GetFullPath((Join-Path (Join-Path $BasePath $Domain) $VM.Name)).TrimEnd('\')+'\'
    Assert-MemLabsControlNoReparsePoint -Path $directory
    $attachments=@(Get-VMHardDiskDrive -VM $VM -ErrorAction Stop)
    if ($attachments.Count -ne 3) { throw 'A DP fixture must retain exactly its OS disk and two dedicated data VHDX attachments.' }
    $bindings=@(foreach($attachment in $attachments){
        if ([string]$attachment.ControllerType -cne 'SCSI' -or -not $attachment.Path) {
            throw 'A DP fixture attachment is not a virtual SCSI VHDX disk.'
        }
        $path=[IO.Path]::GetFullPath($attachment.Path)
        if (-not $path.StartsWith($directory,[StringComparison]::OrdinalIgnoreCase)) { throw 'A DP fixture disk is outside its original private VM directory.' }
        Assert-MemLabsControlNoReparsePoint -Path $path
        $vhd=Get-VHD -Path $path -ErrorAction Stop
        if ($vhd.Size -notin @(2GB,8GB)) { continue }
        $diskId=[guid]::Empty
        if (-not [guid]::TryParse([string]$vhd.DiskIdentifier,[ref]$diskId) -or $diskId -eq [guid]::Empty -or
            [string]$vhd.VhdFormat -cne 'VHDX') { throw 'A DP fixture data attachment has no proven VHDX identity.' }
        $expectedSize=$vhd.Size
        $edges=[Collections.Generic.List[object]]::new()
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $node=$vhd;$nodePath=$path
        while($node){
            Assert-MemLabsControlNoReparsePoint -Path $nodePath
            if (-not $nodePath.StartsWith($directory,[StringComparison]::OrdinalIgnoreCase) -or
                -not $seen.Add($nodePath) -or $node.Size -ne $expectedSize -or [string]$node.VhdFormat -cne 'VHDX') {
                throw 'A DP fixture data disk parent graph escaped its private bounded VHDX identity.'
            }
            $parent=if($node.ParentPath){[IO.Path]::GetFullPath($node.ParentPath)}else{''}
            $edges.Add([pscustomobject]@{path=$nodePath;parent=$parent})
            if(-not $parent){break}
            if(-not $parent.StartsWith($directory,[StringComparison]::OrdinalIgnoreCase)){throw 'A DP fixture data parent is outside its original private VM directory.'}
            $nodePath=$parent
            $node=Get-VHD -Path $nodePath -ErrorAction Stop
        }
        [pscustomobject]@{
            letter=$(if($expectedSize -eq 2GB){'F'}else{'G'});path=$path;diskIdentifier=$diskId.ToString('D')
            sizeBytes=$expectedSize;controllerType='SCSI';controllerNumber=$attachment.ControllerNumber
            controllerLocation=$attachment.ControllerLocation;vhdEdges=@($edges.ToArray())
        }
    })
    if ($bindings.Count -ne 2 -or @($bindings|Where-Object letter -CEQ 'F').Count -ne 1 -or
        @($bindings|Where-Object letter -CEQ 'G').Count -ne 1 -or @($bindings.diskIdentifier|Sort-Object -Unique).Count -ne 2) {
        throw 'A DP fixture does not retain one distinct private 2GiB F: and 8GiB G: host data VHDX.'
    }
    return @($bindings|Sort-Object letter)
}

function Get-MemLabsControlDpFixtureVerification {
    param([Parameter(Mandatory)]$Plan,[Parameter(Mandatory)][string]$RuntimeRoot,[Parameter(Mandatory)][guid]$OperationId,
        [pscredential]$VerificationCredential)

    Assert-MemLabsControlCmBuildMeasurement -Build $Plan.ExpectedCmBuild -Version $Plan.ExpectedCmSetupVersion
    if ($Plan.Profile -cne 'DpStaging2509Http' -or $Plan.ExpectedCmBuild -ne 9141) { throw 'DP fixture verification requires the approved 9141-family HTTP profile.' }
    $prefix=[string]$Plan.Configuration.vmOptions.prefix
    $domain=[string]$Plan.Configuration.vmOptions.domainName
    $netbios=[string]$Plan.Configuration.vmOptions.domainNetBiosName
    $siteCode=[string]$Plan.Configuration.virtualMachines[1].siteCode
    $observed=@{}
    foreach ($definition in $Plan.Configuration.virtualMachines) {
        $name=$prefix+$definition.vmName
        $matchesByName=@(Get-VM -ErrorAction Stop | Where-Object Name -CEQ $name)
        if ($matchesByName.Count -ne 1 -or $matchesByName[0].State -ne 'Running') { throw 'Every DP fixture lab VM must be uniquely Running.' }
        try { $note=$matchesByName[0].Notes|ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { throw 'DP fixture completion metadata is unreadable.' }
        if ($note.domain -ine $domain -or $note.role -cne $definition.role -or $note.inProgress -or $note.success -ne $true -or $note.lastPhaseComplete -lt 11) {
            throw 'The DP fixture lab did not complete MemLabs Phase 11.'
        }
        $observed[$definition.vmName]=$matchesByName[0]
    }
    foreach ($name in @('DPF','DPAUTO','DPG')) {
        $fullName=$prefix+$name
        $receiptPath=Join-Path $RuntimeRoot ("Deployments\$($OperationId.ToString('D'))\Ownership\$fullName.json")
        $receipt=Read-MemLabsControlPrivateJson -Path $receiptPath -Boundary $RuntimeRoot
        if ($receipt.SchemaVersion -ne 1 -or $receipt.OperationId -cne $OperationId.ToString('D') -or
            $receipt.Name -cne $fullName -or $receipt.Domain -ine $domain -or
            $receipt.VmId -cne $observed[$name].Id.ToString('D') -or $receipt.ConfigurationHash -cne $Plan.ConfigurationHash -or
            $receipt.ApprovalMode -cne 'CreatedUnderLease' -or $receipt.InitialTargetAbsent -ne $true) {
            throw 'The DP fixture creation receipt does not prove the exact newly created VM identity under the deployment lease.'
        }
    }
    $hostBindings=@{}
    foreach($name in @('DPF','DPAUTO','DPG')){
        $hostBindings[$name]=@(Get-MemLabsControlDpHostDiskBindings -VM $observed[$name] -BasePath $Plan.Inventory.BasePath -Domain $domain)
    }
    $secure=$null
    if ($VerificationCredential) {$credential=$VerificationCredential}
    else {
        $secret=(Read-MemLabsControlPrivateText -Path (Join-Path $RuntimeRoot 'Secrets\vmbuildadmin.txt') -Boundary $RuntimeRoot -MaximumBytes 4096).Trim()
        if (-not $secret) { throw 'The approved credential required for fixture verification is unavailable.' }
        $secure=[Security.SecureString]::new()
        foreach ($character in $secret.ToCharArray()) { $secure.AppendChar($character) }
        $secure.MakeReadOnly()
        $credential=[pscredential]::new("vmbuildadmin@$domain",$secure)
        $secret=''
    }
    try {
        $site=@(Invoke-MemLabsControlVerifiedDomainCommand -VmId $observed.PS1SITE.Id -VmName $observed.PS1SITE.Name `
            -Domain $domain -DomainNetBiosName $netbios -Credential $credential -ArgumentList @($siteCode) -ScriptBlock {
            param($ExpectedSite)
            $ErrorActionPreference='Stop'
            $ns="root\SMS\site_$ExpectedSite"
            $rows=@(Get-CimInstance -Namespace $ns -ClassName SMS_Site -Filter "SiteCode='$ExpectedSite'" -ErrorAction Stop)
            if ($rows.Count -ne 1) { throw 'The expected site is not uniquely visible to the verified domain principal; provider observation is unverified.' }
            foreach ($field in @('Version','BuildNumber','Type','Status','Mode')) {
                if ($null -eq $rows[0].$field -or $rows[0].$field -is [array]) { throw 'The visible primary site has missing or nonscalar verification fields.' }
            }
            [version]$version=$null
            if (-not [version]::TryParse([string]$rows[0].Version,[ref]$version) -or $version.Major -ne 5 -or $version.Minor -ne 0 -or
                $version.Build -ne 9141 -or [int]$rows[0].BuildNumber -ne 9141) {
                throw 'The active primary site does not match the measured customer-aligned 2509/9141 media.'
            }
            if ([int]$rows[0].Type -ne 2 -or [int]$rows[0].Status -ne 1 -or [int]$rows[0].Mode -ne 0) {
                throw 'The visible site is not a primary in Active status and Normal mode.'
            }
            $roles=@(Get-CimInstance -Namespace $ns -ClassName SMS_SCI_SysResUse -Filter "SiteCode='$ExpectedSite' AND (RoleName='SMS Management Point' OR RoleName='SMS Distribution Point')" -ErrorAction Stop)
            if (@($roles|Where-Object RoleName -CEQ 'SMS Management Point').Count -ne 1 -or
                @($roles|Where-Object RoleName -CEQ 'SMS Distribution Point').Count -ne 1) {
                throw 'The fresh repro primary must have its normal MP/local DP and no remote DP roles before controlled fixture installation.'
            }
            foreach ($role in $roles) {
                if (([string]$role.NetworkOSPath).Trim('\').Split('\')[0].Split('.')[0] -ine $env:COMPUTERNAME) {
                    throw 'A remote DP role was installed before the fixture baseline was certified.'
                }
                $loaded=Get-CimInstance -InputObject $role -ErrorAction Stop
                $ssl=@($loaded.Props|Where-Object PropertyName -CEQ 'SslState')
                if ($ssl.Count -ne 1 -or $null -eq $ssl[0].Value -or (([int]$ssl[0].Value)-band1)-ne0) { throw 'The repro MP/local DP must use the requested HTTP role configuration.' }
            }
            $install=(Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\SMS\Setup' -ErrorAction Stop).'Installation Directory'
            $binaries=@(foreach($name in @('pkgxfermgr.dll','distmgr.dll')){
                $file=Get-Item -LiteralPath (Join-Path $install ('bin\x64\'+$name)) -ErrorAction Stop
                [pscustomobject]@{name=$name;fileVersion=$file.VersionInfo.FileVersion;productVersion=$file.VersionInfo.ProductVersion}
            })
            [pscustomobject]@{siteCode=$ExpectedSite;version=$rows[0].Version;build=[int]$rows[0].BuildNumber;binaries=$binaries;transport='HTTP';primaryDpInstalled=$true;remoteDpRolesInstalled=0}
        })
        if ($site.Count -ne 1 -or $site[0].build -ne 9141) { throw 'The repro primary build could not be independently measured.' }
        $fixtures=@(foreach($baseName in @('DPF','DPAUTO','DPG')){
            $vm=$observed[$baseName]
            $guest=@(Invoke-MemLabsControlVerifiedDomainCommand -VmId $vm.Id -VmName $vm.Name `
                -Domain $domain -DomainNetBiosName $netbios -Credential $credential -ArgumentList @($domain) -ScriptBlock {
                param($ExpectedDomain)
                $ErrorActionPreference='Stop'
                $system=Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
                if (-not $system.PartOfDomain -or $system.Domain -ine $ExpectedDomain) { throw 'A disposable DP fixture is not joined to the exact new domain.' }
                if (@(Get-SmbShare -ErrorAction Stop | Where-Object Name -CEQ 'SMS_DP$').Count) { throw 'A fixture already has DP staging; initial placement is no longer a clean experiment.' }
                $osDisk=(Get-Partition -DriveLetter C -ErrorAction Stop).DiskNumber
                $volumes=@(foreach($letter in @('F','G')){
                    $volume=Get-Volume -DriveLetter $letter -ErrorAction Stop
                    $partition=Get-Partition -DriveLetter $letter -ErrorAction Stop
                    $disk=Get-Disk -Number $partition.DiskNumber -ErrorAction Stop
                    $expected=if ($letter -ceq 'F') { 2GB } else { 8GB }
                    if ($volume.FileSystem -cne 'NTFS' -or -not $volume.UniqueId -or -not $disk.UniqueId -or
                        $disk.IsBoot -or $disk.IsSystem -or $disk.Number -eq $osDisk -or $disk.Size -ne $expected -or "$($disk.BusType)" -cnotin @('SCSI','SAS')) {
                        throw ("A DP test volume is not the exact dedicated non-OS SCSI/NTFS fixture disk. Computer={0}; Letter={1}; FileSystem={2}; DiskSizeBytes={3}; BusType={4}; IsBoot={5}; IsSystem={6}; IsOsDisk={7}; VolumeIdentityPresent={8}; DiskIdentityPresent={9}" -f
                            $system.Name,$letter,$volume.FileSystem,$disk.Size,$disk.BusType,$disk.IsBoot,$disk.IsSystem,($disk.Number -eq $osDisk),[bool]$volume.UniqueId,[bool]$disk.UniqueId)
                    }
                    [pscustomobject]@{
                        letter=$letter;volumeUniqueId=$volume.UniqueId;diskUniqueId=$disk.UniqueId;serialNumber=$disk.SerialNumber
                        diskNumber=$disk.Number;diskSizeBytes=$disk.Size;volumeSizeBytes=$volume.Size;freeBytes=$volume.SizeRemaining
                        fileSystem=$volume.FileSystem;label=$volume.FileSystemLabel;osDiskNumber=$osDisk;busType=[string]$disk.BusType
                    }
                })
                if ($volumes.Count -ne 2 -or $volumes[0].diskNumber -eq $volumes[1].diskNumber -or
                    $volumes[0].diskUniqueId -ceq $volumes[1].diskUniqueId -or $volumes[0].volumeUniqueId -ceq $volumes[1].volumeUniqueId) {
                    throw 'F: and G: must be distinct dedicated disks and volumes.'
                }
                [pscustomobject]@{computer=$system.Name;domain=$system.Domain;dpRoleAbsent=$true;volumes=$volumes}
            })
            if ($guest.Count -ne 1 -or -not $guest[0].dpRoleAbsent) { throw 'A clean DP fixture identity could not be measured.' }
            $afterBindings=@(Get-MemLabsControlDpHostDiskBindings -VM $vm -BasePath $Plan.Inventory.BasePath -Domain $domain)
            if (($afterBindings|ConvertTo-Json -Depth 10 -Compress) -cne ($hostBindings[$baseName]|ConvertTo-Json -Depth 10 -Compress)) {
                throw 'A DP fixture host data-disk binding changed while guest volume identity was observed.'
            }
            [pscustomobject]@{vmId=$vm.Id.ToString('D');name=$vm.Name;guest=$guest[0];hostDisks=$afterBindings}
        })
        return [pscustomobject]@{
            profile='DpStaging2509Http';configMgrRelease='2509';reportedDpVersion='5.00.9141.1000'
            customerParentBuildAndHotfixesVerified=$false;site=$site[0];fixtures=$fixtures;fullPhase11Verified=$true
            primaryDpInstalled=$true;remoteDpRolesInstalled=$false;diskPressureApplied=$false;reproductionProved=$false;guestDomainIdentityVerified=$true
            vms=@($observed.Values|Select-Object Id,Name)
        }
    }
    finally { if ($secure) {$secure.Dispose()} }
}

function Get-MemLabsControlLabVerification {
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][string]$RuntimeRoot,[guid]$OperationId=[guid]::Empty)

    if ($Plan.Profile -ceq 'DpStaging2509Http') {
        if ($OperationId -eq [guid]::Empty) { throw 'DP fixture verification requires its exact creation operation.' }
        return (Get-MemLabsControlDpFixtureVerification -Plan $Plan -RuntimeRoot $RuntimeRoot -OperationId $OperationId)
    }
    $prefix = [string]$Plan.Configuration.vmOptions.prefix
    $domain = [string]$Plan.Configuration.vmOptions.domainName
    $netbios = [string]$Plan.Configuration.vmOptions.domainNetBiosName
    $siteCode = [string]$Plan.Configuration.virtualMachines[1].siteCode
    $vms = @{}
    foreach ($definition in $Plan.Configuration.virtualMachines) {
        $name = $prefix + $definition.vmName
        $vm = @(Get-VM -ErrorAction Stop | Where-Object Name -CEQ $name)
        if ($vm.Count -ne 1 -or "$($vm[0].State)" -cne 'Running') { throw 'Every new-profile VM must be uniquely Running for final verification.' }
        try { $note=$vm[0].Notes|ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { throw 'New-profile VM completion metadata is unreadable.' }
        if ($note.domain -ine $domain -or $note.role -cne $definition.role -or $note.inProgress -or $note.success -ne $true -or $note.lastPhaseComplete -lt 11) {
            throw 'Not every new-profile VM completed verified MemLabs Phase 11.'
        }
        $vms[$definition.role]=$vm[0]
    }
    $secret = (Read-MemLabsControlPrivateText -Path (Join-Path $RuntimeRoot 'Secrets\vmbuildadmin.txt') -Boundary $RuntimeRoot -MaximumBytes 4096).Trim()
    if (-not $secret) { throw 'The approved credential required for independent guest verification is unavailable.' }
    $secure = [Security.SecureString]::new()
    foreach ($character in $secret.ToCharArray()) { $secure.AppendChar($character) }
    $secure.MakeReadOnly()
    $credential = [pscredential]::new("vmbuildadmin@$domain", $secure)
    $secret = ''
    try {
        $ca = @(Invoke-MemLabsControlVerifiedDomainCommand -VmId $vms.DC.Id -VmName $vms.DC.Name `
            -Domain $domain -DomainNetBiosName $netbios -Credential $credential -ScriptBlock {
            $ErrorActionPreference='Stop'
            $service=Get-Service -Name CertSvc -ErrorAction Stop
            $active=(Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration' -ErrorAction Stop).Active
            $hashes=@((Get-ItemProperty -LiteralPath ("HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration\"+$active) -ErrorAction Stop).CACertHash)
            $certs=@(Get-ChildItem Cert:\LocalMachine\My -ErrorAction Stop | Where-Object {$_.Thumbprint -in $hashes -and $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date)})
            if ($service.Status -ne 'Running' -or $certs.Count -ne 1) { throw 'The expected enterprise CA service/certificate is not uniquely ready.' }
            [pscustomobject]@{computer=$env:COMPUTERNAME;caName=$active;thumbprint=$certs[0].Thumbprint;serviceRunning=$true}
        })
        if ($ca.Count -ne 1 -or -not $ca[0].serviceRunning) { throw 'Enterprise CA verification did not return one measured result.' }
        $site = @(Invoke-MemLabsControlVerifiedDomainCommand -VmId $vms.Primary.Id -VmName $vms.Primary.Name `
            -Domain $domain -DomainNetBiosName $netbios -Credential $credential `
            -ArgumentList @($siteCode,[int]$Plan.ExpectedCmBuild,$domain,[string]$ca[0].thumbprint) -ScriptBlock {
                param($ExpectedSite,$ExpectedBuild,$ExpectedDomain,$ExpectedRoot)
                $ErrorActionPreference='Stop'
                $namespace="root\SMS\site_$ExpectedSite"
                $sites=@(Get-CimInstance -Namespace $namespace -ClassName SMS_Site -Filter "SiteCode='$ExpectedSite'" -ErrorAction Stop)
                if ($sites.Count -ne 1) { throw 'The expected site is not uniquely visible to the verified domain principal; provider observation is unverified.' }
                foreach ($field in @('Version','BuildNumber','Type','Status','Mode')) {
                    if ($null -eq $sites[0].$field -or $sites[0].$field -is [array]) { throw 'The visible primary site has missing or nonscalar verification fields.' }
                }
                [version]$installed=$null
                if ($sites.Count -ne 1 -or -not [version]::TryParse([string]$sites[0].Version,[ref]$installed) -or
                    [int]$sites[0].BuildNumber -ne $ExpectedBuild -or $installed.Build -ne $ExpectedBuild -or
                    [int]$sites[0].Type -ne 2 -or [int]$sites[0].Status -ne 1 -or [int]$sites[0].Mode -ne 0) {
                    throw 'The installed active primary site does not match the measured, approved ConfigMgr 2609 media build.'
                }
                $roles=@(Get-CimInstance -Namespace $namespace -ClassName SMS_SCI_SysResUse -Filter "SiteCode='$ExpectedSite' AND (RoleName='SMS Management Point' OR RoleName='SMS Distribution Point')" -ErrorAction Stop |
                    Where-Object {([string]$_.NetworkOSPath).Trim('\').Split('\')[0].Split('.')[0] -ieq $env:COMPUTERNAME})
                foreach($roleName in @('SMS Management Point','SMS Distribution Point')){
                    $role=@($roles|Where-Object RoleName -CEQ $roleName)
                    if($role.Count -ne 1){throw 'The expected local MP/DP role is not unique.'}
                    $loadedRole=Get-CimInstance -InputObject $role[0] -ErrorAction Stop
                    $ssl=@($loadedRole.Props|Where-Object PropertyName -CEQ 'SslState')
                    if($ssl.Count -ne 1 -or (([int]$ssl[0].Value)-band1)-ne1){throw 'The MP/DP HTTPS role flag is not enabled.'}
                }
                Import-Module WebAdministration -ErrorAction Stop
                $bindings=@(Get-WebBinding -Name 'Default Web Site' -Protocol https -ErrorAction Stop)
                $validCerts=@(foreach($binding in $bindings){
                    $thumb=[string]$binding.certificateHash
                    if($binding.certificateHash -is [byte[]]){$thumb=([BitConverter]::ToString($binding.certificateHash)).Replace('-','')}
                    $store=[string]$binding.certificateStoreName
                    if(-not $thumb -or $store -notmatch '^[A-Za-z0-9]+$'){continue}
                    $cert=Get-Item -LiteralPath "Cert:\LocalMachine\$store\$thumb" -ErrorAction Stop
                    if(-not $cert.HasPrivateKey -or $cert.NotBefore -gt (Get-Date) -or $cert.NotAfter -le (Get-Date) -or
                        '1.3.6.1.5.5.7.3.1' -notin @($cert.Extensions | Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] } | ForEach-Object { $_.EnhancedKeyUsages.Value }) -or
                        "$env:COMPUTERNAME.$ExpectedDomain" -inotmatch ('^(?:'+(@($cert.DnsNameList|ForEach-Object{[regex]::Escape($_.Unicode)})-join'|')+')$')){continue}
                    $chain=[Security.Cryptography.X509Certificates.X509Chain]::new()
                    try{
                        $chain.ChainPolicy.RevocationMode=[Security.Cryptography.X509Certificates.X509RevocationMode]::Online
                        $chain.ChainPolicy.UrlRetrievalTimeout=[timespan]::FromSeconds(30)
                        if($chain.Build($cert) -and $chain.ChainElements[-1].Certificate.Thumbprint -ieq $ExpectedRoot){$cert.Thumbprint}
                    }finally{$chain.Dispose()}
                })
                if($validCerts.Count -ne 1){throw 'The actual IIS HTTPS binding has no unique valid, trusted enterprise-CA server certificate.'}
                foreach($location in @('Default Web Site/SMS_MP','Default Web Site/SMS_DP_SMSPKG$')){
                    $flags=Get-WebConfigurationProperty -PSPath 'MACHINE/WEBROOT/APPHOST' -Location $location -Filter 'system.webServer/security/access' -Name sslFlags -ErrorAction Stop
                    if(([string]$flags.Value -split ',\s*') -notcontains 'Ssl'){throw 'The deployed MP/DP IIS path does not require SSL.'}
                }
                [pscustomobject]@{siteCode=$ExpectedSite;version=$sites[0].Version;build=[int]$sites[0].BuildNumber;mpAndDpHttps=$true;iisCertificateThumbprint=$validCerts[0];certificateChainAndRevocationVerified=$true}
            })
        if($site.Count -ne 1 -or -not $site[0].mpAndDpHttps){throw 'Independent primary/HTTPS verification did not return one measured result.'}
        $client=@(Invoke-MemLabsControlVerifiedDomainCommand -VmId $vms.DomainMember.Id -VmName $vms.DomainMember.Name `
            -Domain $domain -DomainNetBiosName $netbios -Credential $credential `
            -ArgumentList @($siteCode,$domain,[string]$ca[0].thumbprint) -ScriptBlock {
                param($ExpectedSite,$ExpectedDomain,$ExpectedRoot)
                $ErrorActionPreference='Stop'
                $system=Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
                $assigned=Invoke-CimMethod -Namespace root\ccm -ClassName SMS_Client -MethodName GetAssignedSite -ErrorAction Stop
                $mode=@(Get-CimInstance -Namespace root\ccm -ClassName CCM_ClientSiteMode -ErrorAction Stop)
                if(-not $system.PartOfDomain -or $system.Domain -ine $ExpectedDomain -or $assigned.ReturnValue -ne 0 -or
                    $assigned.sSiteCode -cne $ExpectedSite -or $mode.Count -ne 1 -or [int]$mode[0].CertKeyType -ne 2){
                    throw 'The client is not domain-joined, assigned to the expected site and registered for issued-certificate PKI.'
                }
                $certs=@(Get-ChildItem Cert:\LocalMachine\My -ErrorAction Stop|Where-Object{
                    $_.HasPrivateKey -and $_.NotBefore -le (Get-Date) -and $_.NotAfter -gt (Get-Date) -and
                    '1.3.6.1.5.5.7.3.2' -in @($_.Extensions | Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] } | ForEach-Object { $_.EnhancedKeyUsages.Value })
                })
                $trusted=@(foreach($cert in $certs){
                    $chain=[Security.Cryptography.X509Certificates.X509Chain]::new()
                    try{if($chain.Build($cert) -and $chain.ChainElements[-1].Certificate.Thumbprint -ieq $ExpectedRoot){$cert.Thumbprint}}
                    finally{$chain.Dispose()}
                })
                if($trusted.Count -lt 1){throw 'The client has no usable issued client-authentication certificate chaining to this lab CA.'}
                [pscustomobject]@{computer=$system.Name;domain=$system.Domain;assignedSite=$assigned.sSiteCode;certKeyType=[int]$mode[0].CertKeyType;assignedAndRegisteredForPki=$true;pkiAuthenticationObserved='NotMeasured'}
            })
        if($client.Count -ne 1 -or -not $client[0].assignedAndRegisteredForPki){throw 'Independent client PKI registration verification did not return one measured result.'}
        return [pscustomobject]@{
            vms=@($vms.Values|Select-Object Id,Name);ca=$ca[0];site=$site[0];client=$client[0]
            configMgrRelease='2609';approvedMediaBuild=[int]$Plan.ExpectedCmBuild;fullPhase11Verified=$true
        }
    }
    finally { $secure.Dispose() }
}

function Get-MemLabsControlRetainedDpLabPlan {
    param([Parameter(Mandatory)][string]$ClientSid,[Parameter(Mandatory)][guid]$SourceOperationId)

    if ($SourceOperationId -eq [guid]::Empty) { throw 'Existing-lab verification requires an exact creation operation ID.' }
    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $sourceRoot=Join-Path $paths.RuntimeRoot ("Deployments\$($SourceOperationId.ToString('D'))")
    $progress=Read-MemLabsControlPrivateJson -Path (Join-Path $sourceRoot 'progress.json') -Boundary $paths.RuntimeRoot
    $planId=[guid]::Empty
    if (-not $progress.Contains('sourceOperationId') -or $progress.sourceOperationId -isnot [string] -or
        -not [guid]::TryParseExact($progress.sourceOperationId,'D',[ref]$planId) -or $planId -eq [guid]::Empty) {
        throw 'The private source operation does not identify a prepared lab creation.'
    }
    $preparedRoot=Join-Path $paths.RuntimeRoot ("Deployments\$($planId.ToString('D'))")
    $plan=Read-MemLabsControlPrivateJson -Path (Join-Path $preparedRoot 'lab-plan.json') -Boundary $paths.RuntimeRoot
    $started=Read-MemLabsControlPrivateJson -Path (Join-Path $preparedRoot 'replacement-started.json') -Boundary $paths.RuntimeRoot
    if ($plan.SchemaVersion -ne 1 -or $plan.Profile -cne 'DpStaging2509Http' -or
        $plan.PlanId -cne $planId.ToString('D') -or $started.planId -cne $planId.ToString('D') -or
        $started.operationId -cne $SourceOperationId.ToString('D') -or
        $plan.PackageHash -isnot [string] -or $plan.PackageHash -cnotmatch '^[a-f0-9]{64}$' -or
        $plan.ConfigurationHash -isnot [string] -or $plan.ConfigurationHash -cnotmatch '^[A-Fa-f0-9]{64}$') {
        throw 'The private creation/plan binding does not authorize read-only DP-lab verification.'
    }
    Assert-MemLabsControlCmBuildMeasurement -Build $plan.ExpectedCmBuild -Version $plan.ExpectedCmSetupVersion
    if ($plan.ExpectedCmBuild -ne 9141) { throw 'Existing DP-lab verification requires the approved 9141 build family.' }
    Assert-MemLabsControlPackage -Path (Join-Path $paths.InstallRoot ("Packages\"+$plan.PackageHash)) -Hash $plan.PackageHash
    $configuration=Join-Path $preparedRoot 'vmbuild\config\control-lab.json'
    Assert-MemLabsControlProtectedPath -Path $configuration -Boundary $paths.RuntimeRoot
    if ((Get-FileHash -LiteralPath $configuration -Algorithm SHA256 -ErrorAction Stop).Hash -cne $plan.ConfigurationHash) {
        throw 'The original private lab configuration changed; existing-lab verification was refused.'
    }
    if (-not (Test-MemLabsControlRedactionInventory -RuntimeRoot $paths.RuntimeRoot -JobRoot $preparedRoot)) {
        throw 'The historical approved lab inputs are not intact; current rotated credentials are not a substitute.'
    }
    $config=Read-MemLabsControlPrivateJson -Path $configuration -Boundary $paths.RuntimeRoot
    if ($config.controlProfile -cne 'DpStaging2509Http' -or $config.cmOptions.version -cne '2509' -or
        $config.cmOptions.UsePKI -ne $false -or @($config.virtualMachines).Count -ne 5) {
        throw 'The historical configuration is not the fixed HTTP DP fixture profile.'
    }
    $plan.Configuration=$config
    return [pscustomobject]@{
        Plan=$plan;SourceRoot=$sourceRoot;PreparedRoot=$preparedRoot;RuntimeRoot=$paths.RuntimeRoot
        CredentialPath=(Join-Path $preparedRoot 'vmbuild\cache\vmbuildadmin.txt')
    }
}

function Invoke-MemLabsControlLabReverification {
    param([Parameter(Mandatory)][string]$ClientSid,[Parameter(Mandatory)][guid]$RequestId,
        [Parameter(Mandatory)][guid]$SourceOperationId,[Parameter(Mandatory)][string]$PackagePath)

    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $root=Join-Path $paths.RuntimeRoot ("Deployments\$($RequestId.ToString('D'))")
    $secure=$null
    $verificationContext=@{PrimaryFailure=$null}
    $ownsRoot=$false
    try {
        if (Test-Path -LiteralPath $root -ErrorAction Stop) { throw 'The verification operation directory already exists.' }
        New-MemLabsControlPrivateDirectory -Path $root
        $ownsRoot=$true
        Write-MemLabsControlJson -Path (Join-Path $root 'progress.json') -Value @{
            stage='Validating private existing-lab ownership';phase=0;updatedUtc=[datetime]::UtcNow.ToString('o')
        }
        $retained=Get-MemLabsControlRetainedDpLabPlan -ClientSid $ClientSid -SourceOperationId $SourceOperationId
        $plan=$retained.Plan
        $domain=[string]$plan.Configuration.vmOptions.domainName
        Write-MemLabsControlJson -Path (Join-Path $root 'progress.json') -Value @{
            stage='Read-only verification of the retained DP lab';domain=$domain;phase=11
            sourceOperationId=$plan.PlanId;creationOperationId=$SourceOperationId.ToString('D');updatedUtc=[datetime]::UtcNow.ToString('o')
        }
        $secret=(Read-MemLabsControlPrivateText -Path $retained.CredentialPath -Boundary $paths.RuntimeRoot -MaximumBytes 4096).Trim()
        if (-not $secret) { throw 'The historical lab credential is unavailable.' }
        $secure=[Security.SecureString]::new()
        foreach ($character in $secret.ToCharArray()) {$secure.AppendChar($character)}
        $secure.MakeReadOnly()
        $secret=''
        $credential=[pscredential]::new("vmbuildadmin@$domain",$secure)
        $targets=@($plan.Configuration.virtualMachines|ForEach-Object{$plan.Configuration.vmOptions.prefix+$_.vmName})
        $observationClock=[Diagnostics.Stopwatch]::StartNew()
        $observed=& (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') -Mode Observe `
            -Intent 'Read-only re-verification of exact retained MCP DP fixtures and active HTTP site; no redeployment or permission changes' `
            -Target $targets -Operation {
                try {
                    Get-MemLabsControlDpFixtureVerification -Plan $plan -RuntimeRoot $paths.RuntimeRoot `
                        -OperationId $SourceOperationId -VerificationCredential $credential
                }
                catch {$verificationContext.PrimaryFailure=$_;throw}
            } -IncludeOperationOutput
        if ($observed.Output.Count -ne 1 -or -not $observed.Output[0].fullPhase11Verified -or
            -not $observed.Output[0].guestDomainIdentityVerified) { throw 'Existing-lab verification did not return one measured result.' }
        $verification=$observed.Output[0]
        if (@($verification.vms).Count -ne 5 -or @($observed.Before).Count -ne 5 -or @($observed.After).Count -ne 5 -or
            @($verification.vms.Id|Sort-Object -Unique).Count -ne 5) { throw 'Existing-lab observations did not retain five exact VM identities.' }
        foreach ($expected in $verification.vms) {
            $initial=@($observed.Before|Where-Object Name -CEQ $expected.Name)
            $final=@($observed.After|Where-Object Name -CEQ $expected.Name)
            if ($initial.Count -ne 1 -or $final.Count -ne 1 -or $initial[0].Exists -ne $true -or $final[0].Exists -ne $true -or
                $initial[0].Id -cne ([guid]$expected.Id).ToString('D') -or $final[0].Id -cne ([guid]$expected.Id).ToString('D') -or
                $initial[0].State -cne 'Running' -or $final[0].State -cne 'Running' -or
                $final[0].UptimeSeconds -lt ($initial[0].UptimeSeconds+$observationClock.Elapsed.TotalSeconds-5)) {
                throw 'A retained lab VM identity, Running state or uptime changed during observation; no verification was published.'
            }
        }
        if (-not (Test-MemLabsControlPreservedLabVms -Baseline @($plan.Inventory.Preserve) -ObservedUtc ([datetimeoffset]$plan.ObservedUtc))) {
            throw 'The preserved DHCP identity, state or uptime no longer matches the original lab creation.'
        }
        Write-MemLabsControlJson -Path (Join-Path $root 'dp-fixtures.json') -Value @{
            schemaVersion=1;operationId=$SourceOperationId.ToString('D');verificationOperationId=$RequestId.ToString('D')
            planId=$plan.PlanId;profile=$plan.Profile;configurationHash=$plan.ConfigurationHash;domain=$domain
            fixtures=$verification.fixtures;site=$verification.site
            vms=@($verification.vms|ForEach-Object {
                @{vmId=([guid]$_.Id).ToString('D');name=$_.Name}
            })
        }
        Write-MemLabsControlJson -Path (Join-Path $root 'progress.json') -Value @{
            stage='Existing lab independently verified; no VM changes';domain=$domain;phase=11
            sourceOperationId=$plan.PlanId;creationOperationId=$SourceOperationId.ToString('D');updatedUtc=[datetime]::UtcNow.ToString('o')
        }
        return [pscustomobject]@{
            success=$true;operationId=$RequestId.ToString('D');sourceOperationId=$SourceOperationId.ToString('D')
            profile=$plan.Profile;domain=$domain;completedPhase=11;verification=$verification
            vmChangesPerformed=$false;permissionChangesPerformed=$false;originalOperationUnchanged=$true
            journalOperationId=$observed.OperationId
        }
    }
    catch {
        $reported=$_
        $primary=if($verificationContext.PrimaryFailure){$verificationContext.PrimaryFailure}else{$reported}
        $code=[string]$primary.Exception.Data['FailureReason']
        $safe=if($code -ceq 'GuestIdentityUnverified') {
            'PowerShell Direct did not authenticate the expected domain principal; provider visibility is unverified.'
        }else{''}
        $logs=Join-Path $root 'vmbuild\logs'
        if ($ownsRoot -and (Test-Path -LiteralPath $root -PathType Container -ErrorAction Stop)) {
            $null=[IO.Directory]::CreateDirectory($logs)
            $line=@{
                t=[datetime]::UtcNow.ToString('o');lvl='ERROR';comp='ControlLabVerification';msg=$primary.Exception.Message
                observationCleanupErrors=@($primary.Exception.Data['ObservationCleanupErrors'])
            }|ConvertTo-Json -Compress
            [IO.File]::AppendAllText((Join-Path $logs 'VMBuild.control.jsonl'),$line+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
        }
        return [pscustomobject]@{
            success=$false;operationId=$RequestId.ToString('D');sourceOperationId=$SourceOperationId.ToString('D')
            code=$(if($code -ceq 'GuestIdentityUnverified'){$code}else{'LabVerificationFailed'})
            error=$(if($safe){$safe}else{'Existing-lab observation was not verified. Query this operation diagnostics; do not rebuild or replay replacement.'})
            vmChangesPerformed=$false;permissionChangesPerformed=$false;originalOperationUnchanged=$true
            journalOperationId=$reported.Exception.Data['OperationId'];journalPath=$reported.Exception.Data['JournalPath']
        }
    }
    finally {if ($secure) {$secure.Dispose()}}
}

function Invoke-MemLabsControlLabWorkflow {
    param([Parameter(Mandatory)][ValidateSet('PrepareLab','ReplaceLab')][string]$Mode,
        [Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$RequestId,
        [Parameter(Mandatory)][string]$PackageHash, [Parameter(Mandatory)][string]$PackagePath,
        [guid[]]$RetireVmIds, [string]$Domain, [string]$Prefix, [string]$SiteCode, [guid]$PlanId = [guid]::Empty,
        [ValidateSet('StandalonePki2609','DpStaging2509Http')][string]$DeploymentProfile='StandalonePki2609')

    $labPaths = Get-MemLabsControlPaths -ClientSid $ClientSid
    $labRoot = Join-Path $labPaths.RuntimeRoot ('Deployments\' + $RequestId.ToString('D'))
    $labProcess = $null
    $labContext = @{
        Stage='Preflight'; Retired=@(); TeardownVerified=$false; Plan=$null
        TeardownStep=''; FailureMessage=''; FailureTarget=''; SecondaryFailures=@(); MediaUnmounted=$false
    }
    try {
        New-MemLabsControlPrivateDirectory -Path (Join-Path $labPaths.RuntimeRoot 'Deployments')
        if (Test-Path -LiteralPath $labRoot -ErrorAction Stop) { throw 'The operation directory already exists; this mutation will not be replayed.' }
        New-MemLabsControlPrivateDirectory -Path $labRoot
        Write-MemLabsControlJson -Path (Join-Path $labRoot 'progress.json') -Value @{
            domain=$Domain;vmName=$DeploymentProfile;phase=0;stage='Preparing guarded lab replacement';updatedUtc=[datetime]::UtcNow.ToString('o')
        }
        $labPackageReceipt = Read-MemLabsControlPrivateJson -Path (Join-Path $PackagePath 'package.json') -Boundary $PackagePath
        Assert-MemLabsControlDeploymentSource -PackagePath $PackagePath -ExpectedHash $labPackageReceipt.deploymentHash
        $labSettings = Read-MemLabsControlPrivateJson -Path (Join-Path $labPaths.RuntimeRoot 'host.json') -Boundary $labPaths.RuntimeRoot
        if ($Mode -eq 'PrepareLab') {
            $labDefinition=Get-MemLabsControlLabProfileDefinition -DeploymentProfile $DeploymentProfile
            $labObserved = [datetimeoffset]::UtcNow
            $labInventory = Get-MemLabsControlLabInventory -RetireVmIds $RetireVmIds -RepositoryRoot $labSettings.repositoryRoot
            $labConfiguration = Get-MemLabsControlStandaloneConfiguration -Domain $Domain -Prefix $Prefix -SiteCode $SiteCode -Inventory $labInventory -DeploymentProfile $DeploymentProfile
            $labVmBuild = New-MemLabsControlDeploymentWorkspace -ClientSid $ClientSid -JobRoot $labRoot -PackagePath $PackagePath -DeploymentProfile $DeploymentProfile
            $labConfigPath = Join-Path $labVmBuild 'config\control-lab.json'
            Write-MemLabsControlJson -Path $labConfigPath -Value $labConfiguration
            Assert-MemLabsControlPreparedLabFiles -PackagePath $PackagePath -JobRoot $labRoot -DeploymentProfile $DeploymentProfile
            $labValidation = Invoke-MemLabsControlLabValidation -VmBuildRoot $labVmBuild -ConfigurationPath $labConfigPath -RetiringVmIds $RetireVmIds
            $labIso = Join-Path $labVmBuild $labDefinition.SetupInput.Replace('/','\')
            $labBuildState = @{ Value=$null; Unmounted=$false }
            $labMediaOperation = {
                $labContext.TeardownStep='MediaInspection'
                $labContext.FailureTarget=''
                try {
                $measurements = @(Get-MemLabsControlApprovedCmBuild -ImagePath $labIso)
                if ($measurements.Count -ne 1 -or $null -eq $measurements[0]) {
                    throw 'Signed setup inspection must return exactly one build/version measurement.'
                }
                Assert-MemLabsControlCmBuildMeasurement -Build $measurements[0].Build -Version $measurements[0].Version
                $labBuildState.Value = $measurements[0]
                $labBuildState.Unmounted = -not (Get-DiskImage -ImagePath $labIso -ErrorAction Stop).Attached
                }
                catch { $labContext.FailureMessage=$_.Exception.Message; throw }
            }
            $labMediaPostcondition = {
                $labContext.TeardownStep='MediaPostcondition'
                $labContext.FailureTarget=''
                try {
                    Assert-MemLabsControlCmBuildMeasurement -Build $labBuildState.Value.Build -Version $labBuildState.Value.Version
                    $mediaValid=[bool]$labBuildState.Unmounted
                    if (-not $mediaValid) { $labContext.FailureMessage='The approved setup build or private ISO unmount postcondition was not verified.' }
                    return $mediaValid
                }
                catch { $labContext.FailureMessage=$_.Exception.Message; throw }
            }
            $null = & (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') -Mode Mutate `
                -Intent "Read the signed setup build from the approved ConfigMgr $($labDefinition.Release) ISO and verify its private mount is released" `
                -TargetType HostResource -Target @('MemLabs:ControlLabPreflight') -SessionId ("mcp-" + $RequestId.ToString('D')) `
                -Operation $labMediaOperation -Postcondition $labMediaPostcondition `
                -FailureDiagnostics { [pscustomobject]@{ privateMountReleased=(-not (Get-DiskImage -ImagePath $labIso -ErrorAction Stop).Attached) } }
            $labContext.TeardownStep=''
            if ($labDefinition.ExpectedBaselineBuild -gt 0 -and $labBuildState.Value.Build -ne $labDefinition.ExpectedBaselineBuild) {
                throw 'The signed baseline media does not match the requested reported DP build family; no substitution or teardown is permitted.'
            }
            if (-not (Test-MemLabsControlPreservedLabVms -Baseline $labInventory.Preserve -ObservedUtc $labObserved)) { throw 'Shared DHCP identity/state/uptime changed during preflight.' }
            $labPlan = @{
                SchemaVersion=1;Profile=$DeploymentProfile;PlanId=$RequestId.ToString('D');PackageHash=$PackageHash
                ExpiresUtc=[datetimeoffset]::UtcNow.AddHours(2).ToString('o');ObservedUtc=$labObserved.ToString('o')
                Inventory=$labInventory;InventoryHash=(Get-MemLabsControlLabInventoryHash -Inventory $labInventory)
                Configuration=$labConfiguration;ConfigurationHash=(Get-FileHash -LiteralPath $labConfigPath -Algorithm SHA256 -ErrorAction Stop).Hash
                ExpectedCmBuild=$labBuildState.Value.Build;ExpectedCmSetupVersion=$labBuildState.Value.Version
                ValidationPassed=$labValidation.Valid;ProjectedAvailableMemoryGB=$labValidation.ProjectedAvailableMemoryGB
            }
            Write-MemLabsControlJson -Path (Join-Path $labRoot 'lab-plan.json') -Value $labPlan
            Write-MemLabsControlJson -Path (Join-Path $labRoot 'progress.json') -Value @{
                domain=$Domain;vmName=$labDefinition.Label;phase=0;stage='Replacement preflight passed; no VMs stopped or deleted';updatedUtc=[datetime]::UtcNow.ToString('o')
            }
            return [pscustomobject]@{
                success=$true;operationId=$RequestId.ToString('D');planId=$RequestId.ToString('D');expiresUtc=$labPlan.ExpiresUtc
                retiredVms=@($labInventory.Retire | Select-Object Id,Name,Directory,DiskFiles);preservedVms=@($labInventory.Preserve | Select-Object Id,Name)
                newDomain=$Domain;prefix=$Prefix;siteCode=$SiteCode;network=$labInventory.Network;expectedCmBuild=$labPlan.ExpectedCmBuild
                newVms=@($labConfiguration.virtualMachines | ForEach-Object { $Prefix + $_.vmName })
                vmChangesPerformed=$false;fullConfigurationValidated=$true
                profile=$DeploymentProfile;release=$labDefinition.Release;usePki=$labDefinition.UsePki
                requiredStartupMemoryGB=$labDefinition.StartupMemoryGB;projectedAvailableMemoryGB=$labPlan.ProjectedAvailableMemoryGB
                expectedLoss='Every listed VM, its private virtual disks/checkpoints and dedicated configuration directory; no backup retained'
                recovery='Fresh deployment from the approved private profile/media, not restoration of the deleted VMs'
            }
        }

        $labPlan = Read-MemLabsControlLabPlan -ClientSid $ClientSid -PlanId $PlanId -PackageHash $PackageHash
        $labDefinition=Get-MemLabsControlLabProfileDefinition -DeploymentProfile $labPlan.Profile
        $labContext.Plan = $labPlan
        $labPreparedRoot = Join-Path $labPaths.RuntimeRoot ('Deployments\' + $PlanId.ToString('D'))
        $labVmBuild = Join-Path $labPreparedRoot 'vmbuild'
        $labConfigPath = Join-Path $labVmBuild 'config\control-lab.json'
        $labDomain = $labPlan.Configuration.vmOptions.domainName
        Assert-MemLabsControlPreparedLabFiles -PackagePath $PackagePath -JobRoot $labPreparedRoot -DeploymentProfile $labPlan.Profile
        if (-not (Test-MemLabsControlRedactionInventory -RuntimeRoot $labPaths.RuntimeRoot -JobRoot $labPreparedRoot)) { throw 'Prepared historical input inventory changed; no teardown was authorized.' }
        $labContext.Stage = 'Teardown'
        Write-MemLabsControlJson -Path (Join-Path $labRoot 'progress.json') -Value @{
            domain=$labDomain;vmName=$labDefinition.Label;phase=0;stage='Verifying exact teardown plan';sourceOperationId=$PlanId.ToString('D');updatedUtc=[datetime]::UtcNow.ToString('o')
        }
        $labRetirement = {
            try {
            $labContext.TeardownStep='BoundaryValidation'
            Assert-MemLabsControlPreparedLabFiles -PackagePath $PackagePath -JobRoot $labPreparedRoot -DeploymentProfile $labPlan.Profile
            if (-not (Test-MemLabsControlRedactionInventory -RuntimeRoot $labPaths.RuntimeRoot -JobRoot $labPreparedRoot)) {
                throw 'Prepared secret inventory changed at lease entry; no plan consumption or teardown was authorized.'
            }
            $null = Invoke-MemLabsControlLabValidation -VmBuildRoot $labVmBuild -ConfigurationPath $labConfigPath `
                -RetiringVmIds @($labPlan.Inventory.Retire.Id | ForEach-Object { [guid]$_ })
            $labCurrent = Get-MemLabsControlLabInventory -RetireVmIds @($labPlan.Inventory.Retire.Id | ForEach-Object { [guid]$_ }) -RepositoryRoot $labSettings.repositoryRoot
            if ((Get-MemLabsControlLabInventoryHash -Inventory $labCurrent) -cne $labPlan.InventoryHash -or
                -not (Test-MemLabsControlPreservedLabVms -Baseline @($labPlan.Inventory.Preserve) -ObservedUtc ([datetimeoffset]$labPlan.ObservedUtc))) {
                throw 'The exact VM/storage/dependency or shared-DHCP plan changed; no teardown was authorized.'
            }
            $null = Read-MemLabsControlLabPlan -ClientSid $ClientSid -PlanId $PlanId -PackageHash $PackageHash
            $null = Get-MemLabsControlStandaloneConfiguration -Domain $labDomain -Prefix $labPlan.Configuration.vmOptions.prefix `
                -SiteCode $labPlan.Configuration.virtualMachines[1].siteCode -Inventory $labPlan.Inventory -DeploymentProfile $labPlan.Profile
            Write-MemLabsControlJson -Path (Join-Path $labPreparedRoot 'replacement-started.json') -Value @{
                planId=$PlanId.ToString('D');operationId=$RequestId.ToString('D');startedUtc=[datetime]::UtcNow.ToString('o')
            }
            $labContext.TeardownStep='GracefulShutdown'
            foreach ($labTarget in @($labCurrent.Retire | Sort-Object @{e={if ($_.Role -ceq 'DC') { 1 } else { 0 }}},Name)) {
                $labContext.FailureTarget=$labTarget.Id
                $labVm = Get-VM -Id ([guid]$labTarget.Id) -ErrorAction Stop
                if ("$($labVm.State)" -ceq 'Off') { continue }
                if ("$($labVm.State)" -cne 'Running') { throw 'Every retirement target must be Running or Off; replacement never force-powers off.' }
                $labStopJob = Stop-VM -VM $labVm -AsJob -Confirm:$false -ErrorAction Stop
                $labStopFailure=$null
                $labCleanupFailures=[Collections.Generic.List[string]]::new()
                try {
                    if (-not (Wait-Job -Job $labStopJob -Timeout 180 -ErrorAction Stop)) { throw 'Graceful shutdown timed out; no VM deletion was started.' }
                    $null = Receive-Job -Job $labStopJob -ErrorAction Stop
                    if ($labStopJob.State -cne 'Completed' -or (Get-VM -Id ([guid]$labTarget.Id) -ErrorAction Stop).State -ne 'Off') { throw 'Graceful shutdown did not verify Off; no VM deletion was started.' }
                }
                catch { $labStopFailure=$_ }
                finally {
                    Remove-MemLabsControlRemoteJob -Job $labStopJob -CleanupErrors $labCleanupFailures
                }
                if ($labCleanupFailures.Count -gt 0) { $labContext.SecondaryFailures += $labCleanupFailures.ToArray() }
                if ($labStopFailure) { $labContext.FailureMessage=$labStopFailure.Exception.Message; throw $labStopFailure }
                if ($labCleanupFailures.Count -gt 0) { throw ('Shutdown job cleanup failed: ' + ($labCleanupFailures -join '; ')) }
            }
            $labContext.TeardownStep='DependencyRevalidation'
            $labContext.FailureTarget=''
            $labRechecked = Get-MemLabsControlLabInventory -RetireVmIds @($labCurrent.Retire.Id | ForEach-Object { [guid]$_ }) -RepositoryRoot $labSettings.repositoryRoot
            if ((Get-MemLabsControlLabInventoryHash -Inventory $labRechecked) -cne $labPlan.InventoryHash) { throw 'Retirement storage identity changed during graceful shutdown; deletion was refused.' }
            foreach ($labTarget in $labRechecked.Retire) {
                if ((Get-VM -Id ([guid]$labTarget.Id) -ErrorAction Stop).State -ne 'Off') { throw 'Every target must be independently Off before the first detach or deletion.' }
            }
            $labContext.TeardownStep='DiskDetach'
            foreach ($labTarget in $labRechecked.Retire) {
                $labContext.FailureTarget=$labTarget.Id
                $labVm = Get-VM -Id ([guid]$labTarget.Id) -ErrorAction Stop
                if ($labVm.Name -cne $labTarget.Name -or $labVm.State -ne 'Off') { throw 'The approved Off retirement identity changed.' }
                foreach ($labDrive in @(Get-VMHardDiskDrive -VM $labVm -ErrorAction Stop)) { Remove-VMHardDiskDrive -VMHardDiskDrive $labDrive -ErrorAction Stop }
            }
            $labContext.TeardownStep='Unregistration'
            foreach ($labTarget in @($labRechecked.Retire | Sort-Object @{e={if ($_.Role -ceq 'DC') { 1 } else { 0 }}},Name)) {
                $labContext.FailureTarget=$labTarget.Id
                Remove-VM -VM (Get-VM -Id ([guid]$labTarget.Id) -ErrorAction Stop) -Force -ErrorAction Stop
                $labContext.Retired += $labTarget.Id
            }
            if (@(Get-VM -ErrorAction Stop | Where-Object { $_.Id.ToString('D') -in $labPlan.Inventory.Retire.Id }).Count) { throw 'Not every approved VM is absent; storage deletion was not started.' }
            $labContext.TeardownStep='PrivateStorageRemoval'
            foreach ($labTarget in $labRechecked.Retire) {
                $labContext.FailureTarget=$labTarget.Id
                Assert-MemLabsControlNoReparsePoint -Path $labTarget.Directory
                foreach ($labDisk in $labTarget.DiskFiles) {
                    if (-not $labDisk.StartsWith($labTarget.Directory + '\',[StringComparison]::OrdinalIgnoreCase)) {
                        Assert-MemLabsControlNoReparsePoint -Path $labDisk
                        Remove-Item -LiteralPath $labDisk -Force -ErrorAction Stop
                    }
                }
                Remove-Item -LiteralPath $labTarget.Directory -Recurse -Force -ErrorAction Stop
            }
            $labContext.TeardownStep='NetworkStamp'
            $labContext.FailureTarget=''
            $labSwitch = Get-VMSwitch -Id ([guid]$labPlan.Inventory.SwitchId) -ErrorAction Stop
            if ($labSwitch.Name -cne $labPlan.Inventory.Network) { throw 'The reused switch identity changed.' }
            Set-VMSwitch -VMSwitch $labSwitch -Notes $labDomain -ErrorAction Stop
            }
            catch { if (-not $labContext.FailureMessage) { $labContext.FailureMessage=$_.Exception.Message }; throw }
        }
        $labRetiredPostcondition = {
            $labContext.TeardownStep='TeardownPostcondition'
            $labContext.FailureTarget=''
            try {
            $labLive = @(Get-VM -ErrorAction Stop)
            $labValid = $labLive.Count -eq $labPlan.Inventory.Preserve.Count -and
                (Test-MemLabsControlPreservedLabVms -Baseline @($labPlan.Inventory.Preserve) -ObservedUtc ([datetimeoffset]$labPlan.ObservedUtc))
            foreach ($labTarget in $labPlan.Inventory.Retire) {
                if ((Test-Path -LiteralPath $labTarget.Directory -ErrorAction Stop) -or
                    @($labTarget.DiskFiles | Where-Object { Test-Path -LiteralPath $_ -ErrorAction Stop }).Count) { $labValid=$false }
            }
            if ((Get-VMSwitch -Id ([guid]$labPlan.Inventory.SwitchId) -ErrorAction Stop).Notes -cne $labDomain) { $labValid=$false }
            $labContext.TeardownVerified = [bool]$labValid
            if (-not $labValid) { $labContext.FailureMessage='Retirement absence, preserved DHCP continuity or reused-network ownership postcondition failed.' }
            return [bool]$labValid
            }
            catch { $labContext.FailureMessage=$_.Exception.Message; throw }
        }
        $labTeardown = & (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') -Mode Destructive `
            -Intent "MCP replace complete domain $($labPlan.Inventory.OldDomain) with $labDomain; retire only exact confirmed plan targets" `
            -TargetType HostResource -Target @($labPlan.Inventory.Retire.Id | ForEach-Object { "VM:$_" }) -SessionId ("mcp-" + $RequestId.ToString('D')) `
            -AcknowledgeDestructive -ExpectedLoss 'All explicitly listed VM registrations, private virtual disks, checkpoints and dedicated VM directories; no guest backup retained' `
            -RecoveryPath 'Provision the approved new domain from retained private media/configuration; old guest contents cannot be restored by MCP; partial failures require inspection, never automatic deletion replay' `
            -Operation $labRetirement -Postcondition $labRetiredPostcondition -FailureDiagnostics {
                [pscustomobject]@{
                    removedIds=@($labContext.Retired);teardownVerified=$labContext.TeardownVerified
                    step=$labContext.TeardownStep;targetId=$labContext.FailureTarget;failure=$labContext.FailureMessage
                    secondaryFailures=@($labContext.SecondaryFailures)
                    vms=@(Get-VM -ErrorAction Stop | Select-Object Id,Name,State)
                }
            }
        $labContext.Stage = 'Provisioning'
        $labContext.TeardownStep=''
        $labContext.FailureTarget=''
        $labInfo = [Diagnostics.ProcessStartInfo]::new($labPaths.PowerShell)
        $labInfo.UseShellExecute=$false; $labInfo.CreateNoWindow=$true; $labInfo.WorkingDirectory=$labVmBuild
        $labInfo.RedirectStandardOutput=$true; $labInfo.RedirectStandardError=$true
        foreach ($argument in @('-NoLogo','-NoProfile','-NonInteractive','-File',(Join-Path $labVmBuild 'tools\Invoke-MemLabsMonitoredDeployment.ps1'),
                '-Configuration',$labConfigPath,'-Automation','-AutomationProfile',$labPlan.Profile,'-RequireNewVMs','-KeepFailedVMs','-NoSnapshot',
                '-PollSeconds','10','-MaxHours','4','-NoProgressMinutes','45')) { $labInfo.ArgumentList.Add($argument) }
        if ($labPlan.Profile -ceq 'DpStaging2509Http') {
            $ownershipDirectory=Join-Path $labRoot 'Ownership'
            New-MemLabsControlPrivateDirectory -Path $ownershipDirectory
            foreach ($argument in @('-OwnershipReceiptDirectory',$ownershipDirectory,'-McpOperationId',$RequestId.ToString('D'))) { $labInfo.ArgumentList.Add($argument) }
        }
        $labProcess = [Diagnostics.Process]::Start($labInfo)
        $labOutStream = [IO.File]::Create((Join-Path $labPreparedRoot 'deployment.stdout.log'))
        $labErrStream = [IO.File]::Create((Join-Path $labPreparedRoot 'deployment.stderr.log'))
        try {
            $labCopyOut = $labProcess.StandardOutput.BaseStream.CopyToAsync($labOutStream)
            $labCopyErr = $labProcess.StandardError.BaseStream.CopyToAsync($labErrStream)
            $labPhase = 0
            while (-not $labProcess.WaitForExit(1000)) {
                $labDomainLog = Join-Path $labVmBuild ("logs\VMBuild.$labDomain.jsonl")
                if (Test-Path -LiteralPath $labDomainLog) {
                    foreach ($line in Get-Content -LiteralPath $labDomainLog -Tail 100 -ErrorAction Stop) {
                        try { $labRecord=$line|ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { continue }
                        if ($labRecord.msg -match '^Phase (?<Number>\d+) - ') { $labPhase=[int]$Matches.Number }
                    }
                }
                Write-MemLabsControlJson -Path (Join-Path $labRoot 'progress.json') -Value @{
                    domain=$labDomain;vmName=$labDefinition.Label;phase=$labPhase;stage='Provisioning approved new lab domain'
                    sourceOperationId=$PlanId.ToString('D');updatedUtc=[datetime]::UtcNow.ToString('o')
                }
            }
            $null = $labCopyOut.GetAwaiter().GetResult()
            $null = $labCopyErr.GetAwaiter().GetResult()
        }
        finally { $labOutStream.Dispose();$labErrStream.Dispose() }
        if ($labProcess.ExitCode -ne 0) { throw "New-domain provisioning failed with exit code $($labProcess.ExitCode); old VMs remain deleted and new VMs are retained." }
        $labContext.Stage = 'FinalVerification'
        $labVerification = Get-MemLabsControlLabVerification -Plan $labPlan -RuntimeRoot $labPaths.RuntimeRoot -OperationId $RequestId
        if ($labPlan.Profile -ceq 'DpStaging2509Http') {
            Write-MemLabsControlJson -Path (Join-Path $labRoot 'dp-fixtures.json') -Value @{
                schemaVersion=1;operationId=$RequestId.ToString('D');planId=$PlanId.ToString('D');profile=$labPlan.Profile
                configurationHash=$labPlan.ConfigurationHash;domain=$labDomain;siteCode=$labPlan.Configuration.virtualMachines[1].siteCode
                fixtures=$labVerification.fixtures;site=$labVerification.site
            }
        }
        if (-not (Test-MemLabsControlPreservedLabVms -Baseline @($labPlan.Inventory.Preserve) -ObservedUtc ([datetimeoffset]$labPlan.ObservedUtc))) {
            throw 'Shared DHCP identity, state or uptime changed during provisioning.'
        }
        Write-MemLabsControlJson -Path (Join-Path $labRoot 'progress.json') -Value @{
            domain=$labDomain;vmName=$labDefinition.Label;phase=11;stage='Completed and verified'
            sourceOperationId=$PlanId.ToString('D');updatedUtc=[datetime]::UtcNow.ToString('o')
        }
        return [pscustomobject]@{
            success=$true;operationId=$RequestId.ToString('D');planId=$PlanId.ToString('D');domain=$labDomain;completedPhase=11
            retiredVmIds=@($labContext.Retired);teardownVerified=$true;dhcpPreserved=$true
            journalOperationId=$labTeardown.OperationId;verification=$labVerification
        }
    }
    catch {
        $labCoordinationMessage=[string]$_.Exception.Data['SafeMessage']
        $labCoordinationCode=[string]$_.Exception.Data['FailureReason']
        if (Test-Path -LiteralPath $labRoot -PathType Container -ErrorAction Stop) {
            $labLogs = Join-Path $labRoot 'vmbuild\logs'
            $null = [IO.Directory]::CreateDirectory($labLogs)
            $labPrivateError = if ($labContext.FailureMessage) { $labContext.FailureMessage }
                elseif ($labCoordinationMessage) { $labCoordinationMessage } else { $_.Exception.Message }
            $line = @{
                t=[datetime]::UtcNow.ToString('o');lvl='ERROR';comp='ControlLab'
                msg="Stage=$($labContext.Stage); Step=$($labContext.TeardownStep); Target=$($labContext.FailureTarget); $labPrivateError; Secondary errors: $($labContext.SecondaryFailures -join '; ')"
            }|ConvertTo-Json -Compress
            [IO.File]::AppendAllText((Join-Path $labLogs 'VMBuild.control.jsonl'),$line+[Environment]::NewLine,[Text.UTF8Encoding]::new($false))
        }
        return [pscustomobject]@{
            success=$false;operationId=$RequestId.ToString('D');code=$(if ($labCoordinationCode) {$labCoordinationCode}else{'LabWorkflowFailed'});stage=$labContext.Stage
            failureStep=$labContext.TeardownStep;targetVmId=$labContext.FailureTarget
            error=$(if ($labCoordinationMessage) {$labCoordinationMessage}else{"Guarded lab workflow failed during $($labContext.Stage). Query this exact operation and diagnostics before recovery; never replay teardown."})
            conflictingProcessIds=@($_.Exception.Data['ConflictingProcessIds'] | Where-Object {$null -ne $_})
            planId=$(if ($PlanId -ne [guid]::Empty) { $PlanId.ToString('D') } else { $RequestId.ToString('D') })
            removedVmIds=@($labContext.Retired);teardownVerified=$labContext.TeardownVerified
            journalOperationId=$_.Exception.Data['OperationId'];journalPath=$_.Exception.Data['JournalPath']
            remediation='The old guests are not restored automatically. Inspect retained new VMs, exact private plan and redacted diagnostics before any further operation.'
        }
    }
    finally { if ($labProcess) { if (-not $labProcess.HasExited) { $labProcess.WaitForExit() };$labProcess.Dispose() } }
}

function Get-MemLabsControlPkiStorageHash {
    param([Parameter(Mandatory)]$VM)

    $records=[Collections.Generic.List[string]]::new()
    $records.Add('notes|'+[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes([string]$VM.Notes))))
    $snapshots=@(Get-VMSnapshot -VM $VM -ErrorAction Stop)
    if ($snapshots.Count -gt 128) {throw 'PKI preservation exceeds its checkpoint inventory bound.'}
    $objects=@([pscustomobject]@{Object=$VM;SnapshotId='';Arguments=@{VM=$VM}})
    foreach($snapshot in $snapshots) {
        $id=[guid]::Empty
        if (-not [guid]::TryParse([string]$snapshot.Id,[ref]$id) -or $id -eq [guid]::Empty) {throw 'Checkpoint identity is unavailable for preservation.'}
        $objects+=[pscustomobject]@{Object=$snapshot;SnapshotId=$id.ToString('D');Arguments=@{VMSnapshot=$snapshot}}
    }
    foreach($entry in $objects) {
        $locations=@(Get-MemLabsControlLabStorageLocations -Object $entry.Object -IncludeFieldNames)
        if ($locations.Count -eq 0) {throw 'VM/checkpoint storage cannot be measured for preservation.'}
        foreach($location in $locations) {$records.Add('config|'+$entry.SnapshotId+'|'+$location.Field+'|'+$location.Path.ToUpperInvariant())}
        $arguments=$entry.Arguments
        $drives=@(Get-VMHardDiskDrive @arguments -ErrorAction Stop)
        if ($drives.Count -gt 128) {throw 'PKI preservation exceeds its disk inventory bound.'}
        foreach($drive in $drives) {
            $attachment=Get-MemLabsControlLabAttachmentInfo -Device $drive -Kind Disk -SnapshotId $entry.SnapshotId
            $records.Add('disk|'+($attachment | ConvertTo-Json -Compress))
            $cursor=[string]$drive.Path
            if (-not $cursor) {throw 'An unmeasured disk cannot be certified preserved.'}
            $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            while($cursor) {
                if (-not $seen.Add($cursor) -or $seen.Count -gt 128) {throw 'A VHD parent cycle or excessive chain prevents preservation verification.'}
                Assert-MemLabsControlNoReparsePoint -Path $cursor
                $disk=Get-VHD -Path $cursor -ErrorAction Stop
                $size=$disk.PSObject.Properties['Size']
                if (-not $disk.Path -or -not $disk.DiskIdentifier -or -not $size -or
                    ($size.Value -isnot [uint64] -and $size.Value -isnot [long] -and $size.Value -isnot [int]) -or $size.Value -le 0) {
                    throw 'A VHD identity or virtual capacity cannot be measured for preservation.'
                }
                $records.Add('vhd|'+$entry.SnapshotId+'|'+([IO.Path]::GetFullPath($disk.Path)).ToUpperInvariant()+'|'+
                    ([string]$disk.ParentPath).ToUpperInvariant()+'|'+[string]$disk.DiskIdentifier+'|'+[string]$size.Value)
                $cursor=[string]$disk.ParentPath
            }
        }
        $media=@(Get-VMDvdDrive @arguments -ErrorAction Stop | ForEach-Object {
            Get-MemLabsControlLabAttachmentInfo -Device $_ -Kind DVD -SnapshotId $entry.SnapshotId
        })
        if ($VM.Generation -eq 1) {
            $media+=@(Get-VMFloppyDiskDrive @arguments -ErrorAction Stop | ForEach-Object {
                Get-MemLabsControlLabAttachmentInfo -Device $_ -Kind Floppy -SnapshotId $entry.SnapshotId
            })
        }
        foreach($device in $media) {$records.Add('media|'+($device | ConvertTo-Json -Compress))}
        foreach($adapter in @(Get-VMNetworkAdapter @arguments -ErrorAction Stop)) {
            if (-not $adapter.Id -or -not $adapter.MacAddress) {throw 'A VM/checkpoint adapter identity is unavailable for preservation.'}
            $records.Add('nic|'+$entry.SnapshotId+'|'+[string]$adapter.Id+'|'+[string]$adapter.MacAddress+'|'+[string]$adapter.SwitchName)
        }
    }
    $description=($records | Sort-Object -CaseSensitive) -join "`n"
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($description)))
}

function Test-MemLabsControlPkiPreservedVms {
    param([Parameter(Mandatory)][object[]]$Baseline,[Parameter(Mandatory)][datetimeoffset]$ObservedUtc)

    if (-not (Test-MemLabsControlPreservedLabVms -Baseline $Baseline -ObservedUtc $ObservedUtc)) {return $false}
    foreach($old in $Baseline) {
        $vm=Get-VM -Id ([guid]$old.Id) -ErrorAction Stop
        if ([IO.Path]::GetFullPath($vm.Path).TrimEnd('\') -ine [IO.Path]::GetFullPath($old.Path).TrimEnd('\') -or
            (Get-MemLabsControlPkiStorageHash -VM $vm) -cne $old.StorageHash) {return $false}
    }
    return $true
}

function Assert-MemLabsControlPkiProof {
    param([Parameter(Mandatory)]$Report,[Parameter(Mandatory)][int]$KeyLength,[switch]$CaOnly)

    if ($Report -is [Collections.IList] -or $Report -is [string] -or
        ($Report.caKeyLength -isnot [int] -and $Report.caKeyLength -isnot [long]) -or
        $Report.caKeyLength -ne $KeyLength -or $Report.caThumbprint -isnot [string] -or
        $Report.caThumbprint -cnotmatch '^[A-Fa-f0-9]{40}$') {throw 'PKI proof has an invalid scalar CA key size or certificate thumbprint.'}
    if ($CaOnly) {return}
    if ($Report.templates -isnot [Collections.IList] -or $Report.templates.Count -ne 3) {throw 'PKI proof must contain three template objects.'}
    $remaining=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach($name in @('ConfigMgrClientCertificate','ConfigMgrWebServerCertificate','ConfigMgrClientDistributionPointCertificate')) {$null=$remaining.Add($name)}
    foreach($row in $Report.templates) {
        if ($null -eq $row -or $row -is [Collections.IList] -or $row -is [string] -or
            $row.name -isnot [string] -or -not $remaining.Remove($row.name) -or
            ($row.minimumKeyLength -isnot [int] -and $row.minimumKeyLength -isnot [long]) -or
            $row.minimumKeyLength -ne $KeyLength) {throw 'PKI proof contains a duplicate, unrelated or malformed template/key size.'}
    }
    if ($remaining.Count) {throw 'PKI proof omitted an expected template.'}
}

function Get-MemLabsControlActivePkiCaProof {
    param([ValidateSet(3072,4096)][int]$ExpectedKeyLength,[string]$TemplateListString)

    $ErrorActionPreference='Stop'
    if ((Get-Service CertSvc -ErrorAction Stop).Status -ne 'Running') {throw 'The configured CA service is not Running.'}
    $registry='HKLM:\SYSTEM\CurrentControlSet\Services\CertSvc\Configuration'
    $caName=(Get-ItemProperty $registry -Name Active -ErrorAction Stop).Active
    if ([string]::IsNullOrWhiteSpace($caName)) {throw 'The active CA registry identity is missing.'}
    $hashes=@((Get-ItemProperty (Join-Path $registry $caName) -Name CACertHash -ErrorAction Stop).CACertHash |
        ForEach-Object {([string]$_ -replace '\s','').ToUpperInvariant()})
    $path=Join-Path ([IO.Path]::GetTempPath()) ('MemLabs-PkiCa-'+[guid]::NewGuid().ToString('N')+'.cer')
    $cert=$null
    try {
        $prior=$ErrorActionPreference
        try {
            $ErrorActionPreference='Continue'
            $null=@(& certutil.exe '-config' "$env:COMPUTERNAME\$caName" '-ca.cert' $path 2>&1)
            $exitCode=$LASTEXITCODE
        }
        finally {$ErrorActionPreference=$prior}
        if ($exitCode -ne 0) {throw "The configured CA certificate query failed with native exit $exitCode."}
        $cert=[Security.Cryptography.X509Certificates.X509Certificate2]::new($path)
        $constraints=@($cert.Extensions | Where-Object {$_.Oid.Value -eq '2.5.29.19'})
        if ($cert.Thumbprint.ToUpperInvariant() -notin $hashes -or $cert.NotBefore -gt (Get-Date) -or $cert.NotAfter -le (Get-Date) -or
            $cert.PublicKey.Oid.Value -ne '1.2.840.113549.1.1.1' -or $cert.PublicKey.Key.KeySize -ne $ExpectedKeyLength -or
            $constraints.Count -ne 1 -or -not ([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($constraints[0],$constraints[0].Critical)).CertificateAuthority) {
            throw 'The actual configured CA certificate does not prove a valid CA identity and the selected fresh RSA key length.'
        }
        $rows=@()
        if ($TemplateListString) {
            $configDN=([ADSI]'LDAP://RootDSE').configurationNamingContext
            $rows=@(foreach($name in ($TemplateListString -split '\|')) {
                $entry=[ADSI]"LDAP://CN=$name,CN=Certificate Templates,CN=Public Key Services,CN=Services,$configDN"
                $entry.RefreshCache(@('msPKI-Minimal-Key-Size'))
                $size=[int]$entry.Properties['msPKI-Minimal-Key-Size'].Value
                if ($size -ne $ExpectedKeyLength) {throw "Real template '$name' key size did not match $ExpectedKeyLength."}
                [pscustomobject]@{name=$name;minimumKeyLength=$size}
            })
        }
        [pscustomobject]@{caKeyLength=$cert.PublicKey.Key.KeySize;caThumbprint=$cert.Thumbprint;templates=$rows}
    }
    finally {
        if ($cert) {$cert.Dispose()}
        if (Test-Path -LiteralPath $path) {[IO.File]::Delete($path)}
    }
}

function Get-MemLabsControlPkiCreatedVms {
    param([Parameter(Mandatory)]$Plan,[Parameter(Mandatory)][string]$ClientSid,
        [Parameter(Mandatory)][guid]$RequestId,[Parameter(Mandatory)][string]$ConfigurationPath)

    $paths=Get-MemLabsControlPaths -ClientSid $ClientSid
    $job=Join-Path $paths.RuntimeRoot ('Deployments\'+$RequestId.ToString('D'))
    $expected=Join-Path $job ('vmbuild\config\mcp-'+$RequestId.ToString('N')+'.json')
    if ([IO.Path]::GetFullPath($ConfigurationPath) -ine [IO.Path]::GetFullPath($expected)) {throw 'PKI creation proof is not bound to this private configuration path.'}
    Assert-MemLabsControlProtectedPath -Path $ConfigurationPath -Boundary $paths.RuntimeRoot
    $hash=(Get-FileHash -LiteralPath $ConfigurationPath -Algorithm SHA256 -ErrorAction Stop).Hash
    $seen=[Collections.Generic.HashSet[guid]]::new()
    foreach($target in $Plan.Configuration.virtualMachines) {
        $name=$Plan.Configuration.vmOptions.prefix+$target.vmName
        $record=Read-MemLabsControlPrivateJson -Path (Join-Path $job ("Ownership\$name.json")) -Boundary $paths.RuntimeRoot
        $id=[guid]::Empty
        $directory=Join-Path $Plan.TargetPath $name
        if ($record.SchemaVersion -ne 1 -or $record.Profile -cne 'PkiRsaTest' -or $record.OperationId -cne $RequestId.ToString('D') -or
            $record.ConfigurationHash -cne $hash -or $record.Name -cne $name -or $record.Domain -cne $Plan.Domain -or
            $record.Role -cne $target.role -or $record.Network -cne $Plan.Network -or $record.KeyLength -ne $Plan.KeyLength -or
            $record.ApprovalMode -cne 'CreatedUnderLease' -or $record.InitialTargetAbsent -isnot [bool] -or -not $record.InitialTargetAbsent -or
            -not [guid]::TryParseExact([string]$record.VmId,'D',[ref]$id) -or $id -eq [guid]::Empty -or -not $seen.Add($id) -or
            [IO.Path]::GetFullPath($record.Path).TrimEnd('\') -ine [IO.Path]::GetFullPath($directory).TrimEnd('\')) {
            throw 'The private PKI creation receipt does not authorize this exact operation, configuration and VM.'
        }
        $vm=Get-VM -Id $id -ErrorAction Stop
        $note=$vm.Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $adapters=@(Get-VMNetworkAdapter -VM $vm -ErrorAction Stop)
        if ($vm.Name -cne $name -or [IO.Path]::GetFullPath($vm.Path).TrimEnd('\') -ine [IO.Path]::GetFullPath($directory).TrimEnd('\') -or
            "$($vm.State)" -cne 'Running' -or $note.domain -ine $Plan.Domain -or $note.role -cne $target.role -or
            $note.success -isnot [bool] -or -not $note.success -or $note.inProgress -isnot [bool] -or $note.inProgress -or
            ($note.lastPhaseComplete -isnot [int] -and $note.lastPhaseComplete -isnot [long]) -or $note.lastPhaseComplete -lt 11 -or
            $adapters.Count -ne 1 -or $adapters[0].SwitchName -cne $Plan.Network) {
            throw 'A lease-created PKI VM changed identity, storage, network or verified provisioning state.'
        }
        [pscustomobject]@{vmId=$id.ToString('D');name=$name;role=$target.role;path=$directory}
    }
}

function Get-MemLabsControlPkiTestDomainPlan {
    param([Parameter(Mandatory)][string]$Domain, [Parameter(Mandatory)][string]$Prefix,
        [Parameter(Mandatory)][string]$Network, [Parameter(Mandatory)][int]$KeyLength)

    Assert-MemLabsControlArguments -Method deploy_pki_test_domain -Arguments @{
        domain=$Domain;prefix=$Prefix;network=$Network;keyLength=$KeyLength;confirm=$true
    }
    $all=@(Get-VM -ErrorAction Stop)
    if ($all.Count -gt 128) { throw 'PKI test preflight exceeds its bounded VM inventory.' }
    $rows=@(foreach($vm in $all) {
        if ([string]::IsNullOrWhiteSpace($vm.Notes)) { throw 'Every existing VM must have readable MemLabs metadata before a new PKI test domain is created.' }
        try { $note=$vm.Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
        catch { throw 'Existing VM metadata is invalid; no test domain was authorized.' }
        if ($note -isnot [Collections.IDictionary]) { throw 'Existing VM metadata must be an object.' }
        if ($note.domain -ieq $Domain) { throw 'The requested PKI test domain already exists.' }
        $infrastructure=$note.Contains('infrastructureType') -and $note.infrastructureType -ceq 'MemLabsDhcpAppliance'
        if (-not $infrastructure -and "$($vm.State)" -cne 'Off') { throw 'Stop existing lab VMs before creating an isolated PKI test domain; preflight never stops them.' }
        [pscustomobject]@{VM=$vm;Note=$note;Infrastructure=$infrastructure}
    })
    $owners=@($rows | Where-Object {$_.Infrastructure -and $Network -in @($_.Note.ownedScopeIds)})
    if ($owners.Count -ne 1 -or "$($owners[0].VM.State)" -cne 'Running') {
        throw 'The unused PKI network must already belong to exactly one Running DHCP appliance; no appliance creation or repair is permitted.'
    }
    $switches=@(Get-VMSwitch -Name $Network -ErrorAction Stop)
    if ($switches.Count -ne 1 -or "$($switches[0].SwitchType)" -cne 'Internal' -or
        -not [string]::IsNullOrWhiteSpace($switches[0].Notes)) {
        throw 'A PKI test domain requires one exact, prepared, unclaimed internal switch.'
    }
    foreach($row in $rows) {
        $adapters=@(Get-VMNetworkAdapter -VM $row.VM -ErrorAction Stop | Where-Object SwitchName -CEQ $Network)
        if ($row.Infrastructure) {
            if ($row.VM.Id -eq $owners[0].VM.Id -and $adapters.Count -ne 1) { throw 'The DHCP appliance must already have exactly one adapter on the prepared PKI network.' }
            if ($row.VM.Id -ne $owners[0].VM.Id -and $adapters.Count) { throw 'Another DHCP appliance is attached to the PKI network.' }
        }
        elseif ($adapters.Count) { throw 'The requested PKI network is still attached to an existing lab VM, even if it is Off.' }
    }
    $nats=@(Get-NetNat -Name $Network -ErrorAction Stop)
    if ($nats.Count -ne 1 -or "$($nats[0].InternalIPInterfaceAddressPrefix)" -cne "$Network/24") {
        throw 'The prepared PKI NAT must already match its exact /24 network.'
    }
    $gateway=$Network -replace '\.0$','.200'
    $addresses=@(Get-NetIPAddress -AddressFamily IPv4 -IPAddress $gateway -ErrorAction Stop |
        Where-Object InterfaceAlias -CEQ "vEthernet ($Network)")
    if ($addresses.Count -ne 1 -or $addresses[0].PrefixLength -ne 24) { throw 'The prepared PKI host gateway was not independently measured.' }
    $interfaces=@(Get-NetIPInterface -AddressFamily IPv4 -InterfaceIndex $addresses[0].InterfaceIndex -ErrorAction Stop)
    if ($interfaces.Count -ne 1 -or "$($interfaces[0].Forwarding)" -cne 'Enabled') { throw 'The prepared PKI gateway must already have forwarding enabled.' }

    $roots=@(foreach($row in $rows | Where-Object {$_.Note.role -ceq 'DC'}) {
        $parent=[IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($row.VM.Path).TrimEnd('\'))
        if ([IO.Path]::GetFileName($parent) -ine $row.Note.domain) { throw 'Existing DC storage does not prove a dedicated MemLabs root.' }
        [IO.Path]::GetDirectoryName($parent)
    })
    $roots=@($roots | Sort-Object -Unique)
    if ($roots.Count -ne 1) { throw 'PKI test preflight requires one unambiguous existing MemLabs VM storage root.' }
    $basePath=$roots[0]
    Assert-MemLabsControlNoReparsePoint -Path $basePath
    $targetPath=Join-Path $basePath $Domain
    Assert-MemLabsControlNoReparsePoint -Path $targetPath
    if (Test-Path -LiteralPath $targetPath -ErrorAction Stop) { throw 'The new PKI domain directory already exists; no files will be replaced.' }
    $configuration=@{
        controlProfile='PkiRsaTest'
        vmOptions=@{domainName=$Domain;domainNetBiosName=($Domain -split '\.')[0].ToUpperInvariant();prefix=$Prefix
            basePath=$basePath;network=$Network;adminName='admin';locale='en-US';timeZone=[TimeZoneInfo]::Local.Id}
        pkiOptions=@{EnablePKI=$true;IssuingCAVM='DC1';UseOfflineRoot=$false;OfflineRootCAVM='';KeyLength=$KeyLength}
        virtualMachines=@(
            @{vmName='DC1';role='DC';operatingSystem='Server 2025';memory='4GB';dynamicMinRam='2GB';virtualProcs=2;tpmEnabled=$true;InstallCA=$true;ForestTrust='NONE';hidden=$false},
            @{vmName='MEMBER1';role='DomainMember';operatingSystem='Server 2025';memory='4GB';dynamicMinRam='2GB';virtualProcs=2;tpmEnabled=$true;pushClient=$false;installSSMS=$false;hidden=$false}
        )
    }
    foreach($vm in $configuration.virtualMachines) {
        $name=$Prefix+$vm.vmName
        if (@($all | Where-Object Name -IEQ $name).Count -or (Test-Path -LiteralPath (Join-Path $targetPath $name))) {
            throw 'A PKI test VM name or directory already exists; rebuilding is not supported.'
        }
    }
    $observedUtc=[datetimeoffset]::UtcNow
    $preserved=@($all | Select-Object Id,Name,Path,@{n='State';e={"$($_.State)"}},@{n='UptimeSeconds';e={$_.Uptime.TotalSeconds}})
    for($index=0;$index -lt $all.Count;$index++) {
        $preserved[$index] | Add-Member -NotePropertyName StorageHash -NotePropertyValue (Get-MemLabsControlPkiStorageHash -VM $all[$index])
    }
    return [pscustomobject]@{
        Name=($Prefix+'DC1');Domain=$Domain;Network=$Network;KeyLength=$KeyLength;TargetPath=$targetPath
        Configuration=$configuration;SwitchId=$switches[0].Id;DhcpId=$owners[0].VM.Id;ObservedUtc=$observedUtc
        PreservedVms=$preserved
    }
}

function Set-MemLabsControlPkiTestNetwork {
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][string]$PackagePath, [Parameter(Mandatory)][guid]$RequestId)

    $context=@{Claimed=$false}
    $getPlan=${function:Get-MemLabsControlPkiTestDomainPlan}
    $preserved=${function:Test-MemLabsControlPkiPreservedVms}
    $operation={
        $current=& $getPlan -Domain $Plan.Domain -Prefix $Plan.Configuration.vmOptions.prefix -Network $Plan.Network -KeyLength $Plan.KeyLength
        if ($current.SwitchId -ne $Plan.SwitchId -or $current.DhcpId -ne $Plan.DhcpId -or
            $current.TargetPath -ine $Plan.TargetPath -or
            -not (& $preserved -Baseline $Plan.PreservedVms -ObservedUtc $Plan.ObservedUtc)) {
            throw 'The prepared PKI network or preserved VM identities changed before the lease; no network was claimed.'
        }
        $switch=Get-VMSwitch -Id $Plan.SwitchId -ErrorAction Stop
        Set-VMSwitch -VMSwitch $switch -Notes $Plan.Domain -ErrorAction Stop
        $context.Claimed=$true
    }.GetNewClosure()
    $postcondition={
        $switch=Get-VMSwitch -Id $Plan.SwitchId -ErrorAction Stop
        return ($switch.Name -ceq $Plan.Network -and $switch.Notes -ceq $Plan.Domain -and
            (& $preserved -Baseline $Plan.PreservedVms -ObservedUtc $Plan.ObservedUtc))
    }.GetNewClosure()
    $diagnostics={ [pscustomobject]@{network=$Plan.Network;claimed=$context.Claimed} }.GetNewClosure()
    $null=& (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') -Mode Mutate `
        -Intent "Claim unused prepared network $($Plan.Network) for new PKI test domain $($Plan.Domain)" `
        -TargetType HostResource -Target @("Switch:$($Plan.SwitchId)") -SessionId ('mcp-'+$RequestId.ToString('D')) `
        -Operation $operation -Postcondition $postcondition -FailureDiagnostics $diagnostics
}

function Complete-MemLabsControlPkiTestDomain {
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][string]$VmBuildRoot,
        [Parameter(Mandatory)][string]$ConfigurationPath, [Parameter(Mandatory)][string]$PackagePath,
        [Parameter(Mandatory)][guid]$RequestId,[Parameter(Mandatory)][string]$ClientSid)

    $context=@{Report=$null;Vms=@()}
    $preserved=${function:Test-MemLabsControlPkiPreservedVms}
    $created=${function:Get-MemLabsControlPkiCreatedVms}
    $validate=${function:Assert-MemLabsControlPkiProof}
    $caWork=${function:Get-MemLabsControlActivePkiCaProof}.ToString()
    $validateWork=$validate.ToString()
    $operation={
        if (-not (& $preserved -Baseline $Plan.PreservedVms -ObservedUtc $Plan.ObservedUtc)) {
            throw 'Existing VM storage/checkpoints changed before PKI verification; no guest mutations were attempted.'
        }
        $context.Vms=@(& $created -Plan $Plan -ClientSid $ClientSid -RequestId $RequestId -ConfigurationPath $ConfigurationPath)
        if ($context.Vms.Count -ne 2) {throw 'Both lease-created PKI VM identities must be proven before guest mutations.'}
        $shell=[PowerShell]::Create()
        try {
            $null=$shell.AddScript({
                param($Root,$ConfigPath,$CaWork,$ValidateWork)
                $ErrorActionPreference='Stop'
                Set-Location -LiteralPath $Root
                $null=. (Join-Path $Root 'Common.ps1') -DevBranch -SkipHostPreparation -SkipMaintenanceRefresh `
                    -SkipVmCacheRefresh -SkipEnvironmentDetection -DisableInitContextCache
                if ($global:init_failed) { throw 'Private PKI template preparation initialization failed.' }
                $config=Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -ErrorAction Stop
                foreach($vm in $config.virtualMachines) {$vm.vmName=$config.vmOptions.prefix+$vm.vmName}
                $ca=@($config.virtualMachines | Where-Object role -EQ 'DC')[0].vmName
                $member=@($config.virtualMachines | Where-Object role -EQ 'DomainMember')[0].vmName
                $templates=@('ConfigMgrClientCertificate','ConfigMgrWebServerCertificate','ConfigMgrClientDistributionPointCertificate')
                function Invoke-PkiCaReadback {
                    param([string]$TemplateListString)
                    $probe=Invoke-VmCommand -VmName $ca -VmDomainName $config.vmOptions.domainName -AsJob -TimeoutSeconds 120 `
                        -DisplayName 'Verify configured PKI CA and template key sizes' -ScriptBlock ([scriptblock]::Create($CaWork)) `
                        -ArgumentList $config.pkiOptions.KeyLength,$TemplateListString
                    if ($null -eq $probe -or $probe -is [Collections.IList] -or $probe.ScriptBlockFailed -isnot [bool] -or $probe.ScriptBlockFailed -or
                        $probe.CommandResult -isnot [bool] -or -not $probe.CommandResult) {throw 'The CA readback transport did not report one typed successful result.'}
                    $values=@($probe.ScriptBlockOutput)
                    if ($values.Count -ne 1 -or $null -eq $values[0]) {throw 'CA readback must return one proof object.'}
                    return $values[0]
                }
                $first=Invoke-PkiCaReadback
                & ([scriptblock]::Create($ValidateWork)) -Report $first -KeyLength $config.pkiOptions.KeyLength -CaOnly
                if (-not (Install-PKICertificateTemplates -CAVMName $ca -DomainName $config.vmOptions.domainName `
                    -DeployConfig $config -LogPrefix 'PkiRsaTest' -TemplateNames $templates -EnrollmentComputerNames @($member))) {
                    throw 'PKI test template publication or enrollment permissions did not verify.'
                }
                $last=Invoke-PkiCaReadback -TemplateListString ($templates -join '|')
                & ([scriptblock]::Create($ValidateWork)) -Report $last -KeyLength $config.pkiOptions.KeyLength
                $last
            }).AddArgument($VmBuildRoot).AddArgument($ConfigurationPath).AddArgument($caWork).AddArgument($validateWork)
            $output=@($shell.Invoke())
            if ($shell.HadErrors -or $output.Count -ne 1) {
                $messages=@($shell.Streams.Error | ForEach-Object {$_.Exception.Message}) -join '; '
                throw "PKI test CA/template verification failed. $messages"
            }
            & $validate -Report $output[0] -KeyLength $Plan.KeyLength
            $context.Report=$output[0]
        }
        finally {$shell.Dispose()}
    }.GetNewClosure()
    $postcondition={
        & $validate -Report $context.Report -KeyLength $Plan.KeyLength
        $proof=@(& $created -Plan $Plan -ClientSid $ClientSid -RequestId $RequestId -ConfigurationPath $ConfigurationPath)
        if ($proof.Count -ne 2) {return $false}
        return (& $preserved -Baseline $Plan.PreservedVms -ObservedUtc $Plan.ObservedUtc)
    }.GetNewClosure()
    $diagnostics={ [pscustomobject]@{domain=$Plan.Domain;keyLength=$Plan.KeyLength;templatesReadBack=($null -ne $context.Report)} }.GetNewClosure()
    $result=& (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') -Mode Mutate `
        -Intent "Prepare and verify RSA $($Plan.KeyLength) templates in new PKI test domain $($Plan.Domain)" `
        -TargetType HostResource -Target @("Domain:$($Plan.Domain)") -SessionId ('mcp-'+$RequestId.ToString('D')) `
        -Operation $operation -Postcondition $postcondition -FailureDiagnostics $diagnostics
    return [pscustomobject]@{caKeyLength=$context.Report.caKeyLength;caThumbprint=$context.Report.caThumbprint
        templates=@($context.Report.templates);vms=@($context.Vms);journalOperationId=$result.OperationId;certificateIssuanceVerified=$false}
}

function Get-MemLabsControlDomainMemberPlan {
    param([Parameter(Mandatory)][string]$Domain, [Parameter(Mandatory)][string]$Name,
        [string]$ClientSid, [guid]$ResumeOperationId = [guid]::Empty)

    if ($Domain -cnotmatch '^[a-zA-Z0-9](?:[a-zA-Z0-9.-]{0,251}[a-zA-Z0-9])?$' -or $Domain -notlike '*.*' -or
        $Name -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,14}$' -or $Name.EndsWith('-')) {
        throw 'A DNS domain and a new 1-15 character Windows computer name are required.'
    }
    $vms = @(Get-VM -ErrorAction Stop)
    $domainVms = @($vms | ForEach-Object {
            if (-not $_.Notes -or -not $_.Notes.TrimStart().StartsWith('{')) { return }
            $vmName = $_.Name
            try { $note = $_.Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
            catch { throw "Cannot safely read domain metadata for VM '$vmName'." }
            if ($note.domain -ieq $Domain) { [pscustomobject]@{ VM = $_; Note = $note } }
        })
    $controllers = @($domainVms | Where-Object { $_.Note.role -eq 'DC' })
    if ($controllers.Count -ne 1 -or "$($controllers[0].VM.State)" -ne 'Running') { throw 'Deployment requires exactly one running MemLabs primary DC in the existing domain.' }
    $dc = $controllers[0]
    $prefix = [string]$dc.Note.prefix
    if ($prefix -cnotmatch '^[A-Za-z0-9-]{0,15}$') { throw 'The existing domain prefix is invalid.' }
    $fullName = $prefix + $Name
    $matching = @($vms | Where-Object Name -ieq $fullName)
    $resumeVmId = [guid]::Empty
    if ($fullName -cnotmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$' -or
        ($ResumeOperationId -eq [guid]::Empty -and $matching.Count -gt 0)) {
        throw "The requested full VM name '$fullName' is invalid, too long or already exists. Existing VMs will not be rebuilt."
    }
    if ($ResumeOperationId -ne [guid]::Empty) {
        if (-not $ClientSid) { throw 'Resumption requires the authenticated control owner.' }
        $resumeVmId = Get-MemLabsControlOwnedDeploymentVmId -ClientSid $ClientSid -OperationId $ResumeOperationId -ExpectedName $fullName -Domain $Domain
        $retained = @($domainVms | Where-Object { $_.VM.Id -eq $resumeVmId })
        if ($matching.Count -ne 1 -or $matching[0].Id -ne $resumeVmId -or $retained.Count -ne 1 -or
            $retained[0].Note.role -ne 'DomainMember' -or $retained[0].Note.operatingSystem -ne 'Server 2025' -or
            $retained[0].Note.inProgress -eq $true -or [int]$retained[0].Note.lastPhaseComplete -lt 1) {
            throw 'The retained VM identity, role, or deployment state changed; no resumption was started.'
        }
    }

    $domainPath = Split-Path -Parent $dc.VM.Path
    if ([IO.Path]::GetFileName($domainPath) -ine $dc.Note.domain) { throw 'Existing domain storage cannot be resolved from its DC configuration.' }
    $targetPath = Join-Path $domainPath $fullName
    if ($resumeVmId -ne [guid]::Empty -and [IO.Path]::GetFullPath($matching[0].Path).TrimEnd('\') -ine $targetPath) {
        throw 'The retained VM storage no longer matches the original domain-member profile.'
    }
    $network = [string]$dc.Note.network
    $null = Get-VMSwitch -Name $network -ErrorAction Stop
    $vmOptions = @{
        prefix = $prefix; basePath = Split-Path -Parent $domainPath; domainName = $dc.Note.domain
        domainNetBiosName = $dc.Note.domainNetBiosName; adminName = $dc.Note.adminName
        network = $network; timeZone = [TimeZoneInfo]::Local.Id; locale = 'en-US'
    }
    $configuration = @{
        vmOptions = $vmOptions
        virtualMachines = @(@{
                vmName = $Name; role = 'DomainMember'; operatingSystem = 'Server 2025'
                memory = '4GB'; dynamicMinRam = '2GB'; virtualProcs = 2; tpmEnabled = $true
            })
    }
    $sites = @($domainVms | Where-Object { $_.Note.role -in @('CAS', 'Primary') -and $_.Note.Contains('cmOptions') })
    if ($sites.Count -gt 0) { $configuration.cmOptions = $sites[0].Note.cmOptions }
    return [pscustomobject]@{
        Name = $fullName
        Domain = $dc.Note.domain
        TargetPath = $targetPath
        ResumeVmId = $resumeVmId
        Configuration = $configuration
        PreservedVms = @($vms | Where-Object Id -ne $resumeVmId | Select-Object Id, Name, @{ Name = 'State'; Expression = { "$($_.State)" } },
            @{ Name = 'UptimeSeconds'; Expression = { if ($_.PSObject.Properties.Name -contains 'Uptime') { [long]$_.Uptime.TotalSeconds } else { 0L } } })
    }
}

    function Read-MemLabsControlPrivateText {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Boundary,
            [ValidateRange(1, 2097152)][int]$MaximumBytes = 65536)

        Assert-MemLabsControlProtectedPath -Path $Path -Boundary $Boundary
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
            ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            if ($stream.Length -gt $MaximumBytes) { throw 'Private control metadata exceeds its read limit.' }
            $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false, $true), $true, 4096, $true)
            try { return $reader.ReadToEnd() }
            finally { $reader.Dispose() }
        }
        finally { $stream.Dispose() }
    }

    function Read-MemLabsControlPrivateJson {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Boundary,
            [ValidateRange(1, 2097152)][int]$MaximumBytes = 65536)

        $text = Read-MemLabsControlPrivateText @PSBoundParameters
        try { $value = $text | ConvertFrom-Json -AsHashtable -Depth 20 -ErrorAction Stop }
        catch { throw 'Private control metadata is not valid JSON; its contents were withheld.' }
        if ($value -isnot [Collections.IDictionary]) { throw 'Private control metadata must be a JSON object.' }
        return $value
    }

    function Assert-MemLabsControlDeletionDirectory {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Domain)

        if (-not [IO.Path]::IsPathFullyQualified($Path) -or [IO.Path]::GetFileName($Path.TrimEnd('\')) -ine $Name -or
            [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($Path.TrimEnd('\'))) -ine $Domain) {
            throw 'Deletion requires the original dedicated domain/VM directory, not a storage root or arbitrary path.'
        }
        Assert-MemLabsControlNoReparsePoint -Path $Path
        $directory = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (-not $directory.PSIsContainer) { throw 'The approved VM storage is not a directory.' }
        $children = @(Get-ChildItem -LiteralPath $directory.FullName -Recurse -Force -ErrorAction Stop | Select-Object -First 10001)
        if ($children.Count -gt 10000 -or @($children | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) {
            throw 'VM storage contains a reparse point or exceeds the bounded deletion inventory; no deletion was authorized.'
        }
    }

    function Get-MemLabsControlDeletionPlan {
        param([Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$VmId,
            [Parameter(Mandatory)][guid]$CreationOperationId)

        if ($VmId -eq [guid]::Empty -or $CreationOperationId -eq [guid]::Empty) { throw 'Deletion requires exact nonempty VM and original creation operation IDs.' }
        $paths = Get-MemLabsControlPaths -ClientSid $ClientSid
        $ownershipPath = Join-Path $paths.RuntimeRoot ("Deployments\$($CreationOperationId.ToString('D'))\ownership.json")
        $receipt = Read-MemLabsControlPrivateJson -Path $ownershipPath -Boundary $paths.RuntimeRoot
        if ($receipt.Name -isnot [string] -or $receipt.Name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$' -or
            $receipt.Domain -isnot [string] -or $receipt.Domain -cnotmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,251}[A-Za-z0-9]$' -or
            $receipt.Domain -notlike '*.*') { throw 'The private ownership receipt has an invalid VM/domain identity.' }
        $identity = @{
            ClientSid = $ClientSid; OperationId = $CreationOperationId
            ExpectedName = $receipt.Name; Domain = $receipt.Domain; AllowCompleted = $true
        }
        if ((Get-MemLabsControlOwnedDeploymentVmId @identity) -ne $VmId) { throw 'The creation receipt belongs to a different VM ID; deletion was refused.' }
        $context = Get-MemLabsControlRetainedDeploymentContext @identity
        $targetPath = [IO.Path]::GetFullPath($context.TargetPath).TrimEnd('\')
        Assert-MemLabsControlDeletionDirectory -Path $targetPath -Name $receipt.Name -Domain $receipt.Domain
        $vm = Get-VM -Id $VmId -ErrorAction Stop
        if ($vm.Name -cne $receipt.Name -or "$($vm.State)" -ne 'Off') {
            throw 'Deletion requires the exact original VM name and Off state. Confirm a graceful memlabs_stop_vm operation first; deletion never forces power off.'
        }
        try { $note = $vm.Notes | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
        catch { throw 'The target VM has unreadable MemLabs role metadata; deletion was refused.' }
        if ($note -isnot [Collections.IDictionary] -or $note.role -cne 'DomainMember' -or $note.domain -ine $receipt.Domain -or
            $note.operatingSystem -cne 'Server 2025' -or ($note.Contains('inProgress') -and $note.inProgress)) {
            throw 'Deletion refuses changed roles, domain controllers, infrastructure and in-progress VMs.'
        }
        foreach ($location in @($vm.Path, $vm.CheckpointFileLocation, $vm.SmartPagingFilePath)) {
            if (-not $location -or [IO.Path]::GetFullPath($location).TrimEnd('\') -ine $targetPath) { throw 'The original VM storage locations changed; deletion was refused.' }
        }
        $all = @(Get-VM -ErrorAction Stop)
        if (@($all | Where-Object Id -EQ $VmId).Count -ne 1) { throw 'VM inventory did not independently confirm the exact deletion target.' }
        $prefix = $targetPath + '\'
        foreach ($owner in $all) {
            $locations = @(Get-MemLabsControlLabStorageLocations -Object $owner)
            $snapshots = @(Get-VMSnapshot -VM $owner -ErrorAction Stop)
            foreach ($snapshot in $snapshots) {
                $snapshotLocations = @(Get-MemLabsControlLabStorageLocations -Object $snapshot)
                if ($snapshotLocations.Count -eq 0) {
                    throw 'Checkpoint configuration storage could not be verified; deletion was refused.'
                }
                $locations += $snapshotLocations
            }
            foreach ($location in $locations) {
                $inside = $location -ieq $targetPath -or $location.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
                if ($owner.Id -ne $VmId) {
                    if ($inside) {
                        throw 'Another VM uses the target storage directory.'
                    }
                }
                elseif (-not $inside) {
                    throw 'Target VM or checkpoint configuration storage is outside its dedicated directory.'
                }
            }
            $drives = @(Get-VMHardDiskDrive -VM $owner -ErrorAction Stop)
            $media = @(Get-VMDvdDrive -VM $owner -ErrorAction Stop)
            if ($owner.Generation -eq 1) { $media += @(Get-VMFloppyDiskDrive -VM $owner -ErrorAction Stop) }
            foreach ($snapshot in $snapshots) {
                $drives += @(Get-VMHardDiskDrive -VMSnapshot $snapshot -ErrorAction Stop)
                $media += @(Get-VMDvdDrive -VMSnapshot $snapshot -ErrorAction Stop)
                if ($owner.Generation -eq 1) { $media += @(Get-VMFloppyDiskDrive -VMSnapshot $snapshot -ErrorAction Stop) }
            }
            foreach ($attachment in $media) {
                if (-not $attachment.Path) { continue }
                Assert-MemLabsControlNoReparsePoint -Path $attachment.Path
                if ($owner.Id -ne $VmId -and [IO.Path]::GetFullPath($attachment.Path).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Another VM or checkpoint references ISO/floppy media in the target directory.'
                }
            }
            foreach ($drive in $drives) {
                $cursor = $drive.Path
                if (-not $cursor) { throw 'An attached disk has no verifiable path; deletion was refused.' }
                $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                while ($cursor) {
                    if (-not $seen.Add($cursor)) { throw 'A VHD parent cycle prevents exclusive storage verification.' }
                    Assert-MemLabsControlNoReparsePoint -Path $cursor
                    $disk = Get-VHD -Path $cursor -ErrorAction Stop
                    $inside = [IO.Path]::GetFullPath($disk.Path).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
                    if (($owner.Id -eq $VmId) -ne $inside) { throw 'A target disk is external or shared by another VM/checkpoint parent chain.' }
                    $cursor = $disk.ParentPath
                }
            }
        }
        return [pscustomobject]@{
            VM = $vm; Name = $receipt.Name; Domain = $receipt.Domain; TargetPath = $targetPath
            PreservedVms = @($all | Where-Object Id -NE $VmId | Select-Object Id, Name,
                @{n='State'; e={"$($_.State)"}}, @{n='UptimeSeconds'; e={$_.Uptime.TotalSeconds}})
        }
    }

    function Invoke-MemLabsControlDeleteVm {
        param([Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$VmId,
            [Parameter(Mandatory)][guid]$CreationOperationId, [Parameter(Mandatory)][guid]$RequestId,
            [Parameter(Mandatory)][string]$PackagePath)

        $deleteContext = @{
            Plan = $null; Clock = [Diagnostics.Stopwatch]::new(); Failure = ''
            VmRemoved = $false; StorageRemoved = $false; PostconditionMeasured = $false; PostconditionPassed = $false
        }
        $deleteJob = ''
        try {
            if ($RequestId -eq [guid]::Empty) { throw 'Deletion requires a nonempty request ID.' }
            $deletePaths = Get-MemLabsControlPaths -ClientSid $ClientSid
            $deleteJobs = Join-Path $deletePaths.RuntimeRoot 'Operations'
            New-MemLabsControlPrivateDirectory -Path $deleteJobs
            $deleteJob = Join-Path $deleteJobs $RequestId.ToString('D')
            if (Test-Path -LiteralPath $deleteJob) { $deleteJob = ''; throw 'The deletion request ID already exists. Query diagnostics instead of replaying it.' }
            New-MemLabsControlPrivateDirectory -Path $deleteJob
            Write-MemLabsControlJson -Path (Join-Path $deleteJob 'request.json') -Value @{
                schemaVersion = 1; operationId = $RequestId.ToString('D'); action = 'delete_vm'
                vmId = $VmId.ToString('D'); creationOperationId = $CreationOperationId.ToString('D')
            }
            $deleteContext.Plan = Get-MemLabsControlDeletionPlan -ClientSid $ClientSid -VmId $VmId -CreationOperationId $CreationOperationId
            $deleteOperation = {
                try {
                    # Authorization, storage and all disk references are checked again while leased.
                    $deleteContext.Plan = Get-MemLabsControlDeletionPlan -ClientSid $ClientSid -VmId $VmId -CreationOperationId $CreationOperationId
                    $deleteContext.Clock.Restart()
                    foreach ($deleteDrive in @(Get-VMHardDiskDrive -VM $deleteContext.Plan.VM -ErrorAction Stop)) {
                        Remove-VMHardDiskDrive -VMHardDiskDrive $deleteDrive -ErrorAction Stop
                    }
                    Remove-VM -VM $deleteContext.Plan.VM -Force -ErrorAction Stop
                    $deleteContext.VmRemoved = $true
                    if (@(Get-VM -ErrorAction Stop | Where-Object { $_.Id -eq $VmId -or $_.Name -ieq $deleteContext.Plan.Name }).Count) {
                        throw 'The VM is not independently absent; storage was not deleted.'
                    }
                    Assert-MemLabsControlDeletionDirectory -Path $deleteContext.Plan.TargetPath -Name $deleteContext.Plan.Name -Domain $deleteContext.Plan.Domain
                    Remove-Item -LiteralPath $deleteContext.Plan.TargetPath -Recurse -Force -ErrorAction Stop
                    $deleteContext.StorageRemoved = $true
                }
                catch { $deleteContext.Failure = $_.Exception.Message; throw }
            }
            $deletePostcondition = {
                $deleteCurrent = @(Get-VM -ErrorAction Stop)
                $deleteValid = $deleteCurrent.Count -eq $deleteContext.Plan.PreservedVms.Count -and
                    -not (Test-Path -LiteralPath $deleteContext.Plan.TargetPath -ErrorAction Stop)
                foreach ($deleteOld in $deleteContext.Plan.PreservedVms) {
                    $deleteObserved = @($deleteCurrent | Where-Object Id -EQ $deleteOld.Id)
                    if ($deleteObserved.Count -ne 1 -or $deleteObserved[0].Name -cne $deleteOld.Name -or
                        "$($deleteObserved[0].State)" -cne $deleteOld.State -or
                        ($deleteOld.State -ceq 'Running' -and $deleteObserved[0].Uptime.TotalSeconds -lt
                            ($deleteOld.UptimeSeconds + $deleteContext.Clock.Elapsed.TotalSeconds - 5))) { $deleteValid = $false }
                }
                $deleteContext.PostconditionMeasured = $true
                $deleteContext.PostconditionPassed = [bool]$deleteValid
                return [bool]$deleteValid
            }
            $deleteDiagnostics = {
                $deleteRemaining = @(Get-VM -ErrorAction Stop)
                $deleteContext.VmRemoved = @($deleteRemaining | Where-Object Id -EQ $VmId).Count -eq 0
                $deleteContext.StorageRemoved = -not (Test-Path -LiteralPath $deleteContext.Plan.TargetPath -ErrorAction Stop)
                [pscustomobject]@{
                    vmRemoved = $deleteContext.VmRemoved; failure = $deleteContext.Failure
                    targetDirectoryPresent = Test-Path -LiteralPath $deleteContext.Plan.TargetPath -ErrorAction Stop
                    vms = @($deleteRemaining | Select-Object Id, Name, State)
                }
            }
            $deleteResult = & (Join-Path $PackagePath 'Invoke-MemLabsLiveOperation.ps1') -Mode Destructive `
                -Intent "MCP permanent deletion of $($deleteContext.Plan.Name), exact VM $VmId" `
                -TargetType HostResource -Target @("VM:$($VmId.ToString('D'))") -SessionId ("mcp-" + $RequestId.ToString('D')) `
                -AcknowledgeDestructive -ExpectedLoss "VM $VmId and all private disks/checkpoints in '$($deleteContext.Plan.TargetPath)'; no backup retained" `
                -RecoveryPath 'Deleted contents cannot be restored by MCP; provision a new domain member or restore a separately maintained backup through administrator-controlled recovery' `
                -Operation $deleteOperation -Postcondition $deletePostcondition -FailureDiagnostics $deleteDiagnostics
            $deleteCompletion = [pscustomobject]@{
                success = $true; operationId = $RequestId.ToString('D'); vmId = $VmId.ToString('D')
                name = $deleteContext.Plan.Name; state = 'Deleted'; disksDeleted = $true; existingVmsPreserved = $true
                vmRemoved = $true; mutationSucceeded = $true; mutationError = ''; resultRetained = $false
                postconditionMeasured = $deleteContext.PostconditionMeasured; coordinationSucceeded = $true; coordinationError = ''
                retentionError = ''; code = ''; error = ''; remediation = ''
                creationOperationId = $CreationOperationId.ToString('D'); postconditionPassed = $deleteResult.PostconditionPassed
                journalOperationId = $deleteResult.OperationId; journalPath = $deleteResult.JournalPath
            }
        }
        catch {
            $deleteFailure = Get-MemLabsControlFailure -Exception $_.Exception -Phase VmDeletion
            $deleteError = if ($deleteContext.Failure) { $deleteContext.Failure } else { $deleteFailure.message }
            $physicalVerified = $deleteContext.PostconditionMeasured -and $deleteContext.PostconditionPassed
            $deleteCompletion = [pscustomobject]@{
                success = $false; operationId = $RequestId.ToString('D'); vmId = $VmId.ToString('D')
                code = $(if ($physicalVerified) { 'CoordinationFinalizationFailed' } else { 'DeletionFailed' })
                vmRemoved = $deleteContext.VmRemoved; disksDeleted = $deleteContext.StorageRemoved
                mutationSucceeded = [bool]$physicalVerified; mutationError = $(if ($physicalVerified) { $deleteContext.Failure } else { $deleteError })
                postconditionMeasured = $deleteContext.PostconditionMeasured; postconditionPassed = $deleteContext.PostconditionPassed
                coordinationSucceeded = $false; coordinationError = $deleteFailure.message
                resultRetained = $false; retentionError = ''
                error = $deleteError
                remediation = 'Read memlabs_get_diagnostics and inventory before another mutation. Partial deletion is not rolled back; never force a retry or delete shared storage.'
                journalOperationId = $_.Exception.Data['OperationId']; journalPath = $_.Exception.Data['JournalPath']
            }
        }
        if ($deleteJob) {
            $deleteCompletion.resultRetained = $true
            try {
                Write-MemLabsControlJson -Path (Join-Path $deleteJob 'result.json') -Value @{
                    schemaVersion = 1; operationId = $RequestId.ToString('D'); result = $deleteCompletion
                }
            }
            catch {
                $deleteCompletion.success = $false
                $deleteCompletion.resultRetained = $false
                $deleteCompletion.code = 'ResultRetentionFailed'
                $deleteCompletion.retentionError = 'The private final result could not be saved; retain this response and its journal correlation before worker exit.'
                $deleteCompletion.error = if ($deleteCompletion.mutationSucceeded) {
                    'VM and exclusive storage removal was verified, but result retention failed. Deletion was not rolled back; do not replay it.'
                }
                else { 'Deletion failed and its final result could not be retained. Inspect mutationError, vmRemoved and the journal correlation before recovery.' }
                $deleteCompletion.remediation = 'Keep this response, query inventory and do not replay an uncertain deletion. Retained diagnostics may contain only the original request after worker restart.'
            }
        }
        return $deleteCompletion
    }

    function Get-MemLabsControlDiagnosticRedactors {
        param([Parameter(Mandatory)][string]$PackagePath)

        $sourceRoot = Join-Path $PackagePath 'deployment\vmbuild'
        $manifest = Read-MemLabsControlPrivateJson -Path (Join-Path $PackagePath 'deployment\source-manifest.json') -Boundary $PackagePath -MaximumBytes 2MB
        $definitions = [Collections.Generic.List[string]]::new()
        foreach ($source in @(
                @{ Name = 'Common.ps1'; Functions = @('Protect-MemLabsLogText', 'Get-JsonLogEscaped') },
                @{ Name = 'common/Common.Maintenance.ps1'; Functions = @('Protect-VMFixDiagnosticText') }
            )) {
            $entry = @($manifest.files | Where-Object Name -CEQ ('vmbuild/' + $source.Name))
            $path = Join-Path $sourceRoot $source.Name.Replace('/', '\')
            Assert-MemLabsControlProtectedPath -Path $path -Boundary $PackagePath
            if ($entry.Count -ne 1 -or (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $entry[0].Hash) {
                throw 'The approved shared diagnostic redaction source failed integrity verification; no log text was returned.'
            }
            $tokens = $null; $errors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            if ($errors.Count) { throw 'The approved shared diagnostic redaction source cannot be parsed.' }
            foreach ($name in $source.Functions) {
                $redactorDefinitions = @($ast.FindAll({
                            param($node)
                            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name
                        }, $true))
                if ($redactorDefinitions.Count -ne 1) { throw 'An approved shared diagnostic redactor is missing or ambiguous.' }
                $definitions.Add($redactorDefinitions[0].Extent.Text)
            }
        }
        return [scriptblock]::Create(($definitions -join "`n"))
    }

    function Read-MemLabsControlDiagnosticTail {
        param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Boundary)

        Assert-MemLabsControlProtectedPath -Path $Path -Boundary $Boundary
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
            ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $count = [int][math]::Min(64KB, $stream.Length)
            $truncated = $stream.Length -gt $count
            $null = $stream.Seek(-$count, [IO.SeekOrigin]::End)
            $bytes = [byte[]]::new($count)
            $stream.ReadExactly($bytes, 0, $count)
        }
        finally { $stream.Dispose() }
        $offset = 0
        if ($truncated) {
            $newline = [Array]::IndexOf($bytes, [byte]10)
            $offset = if ($newline -ge 0) { $newline + 1 } else { $count }
        }
        elseif ($count -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            $offset = 3
        }
        $end = [Array]::LastIndexOf($bytes, [byte]10) + 1
        if ($end -lt $count) { $truncated = $true }
        if ($end -lt $offset) { $end = $offset }
        try { $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes, $offset, $end - $offset) }
        catch [Text.DecoderFallbackException] {
            throw 'A complete structured diagnostic record has invalid UTF-8; raw bytes were withheld.'
        }
        return [pscustomobject]@{ Lines = @($text -split '\r?\n' | Where-Object { $_ }); BytesRead = $count; Truncated = $truncated }
    }

    function Get-MemLabsControlRedactionInputs {
        param([Parameter(Mandatory)][string]$RuntimeRoot, [Parameter(Mandatory)][string]$JobRoot)

        $job = [IO.Path]::GetFullPath($JobRoot).TrimEnd('\')
        $jobId = [guid]::Empty
        if (-not [guid]::TryParseExact([IO.Path]::GetFileName($job), 'D', [ref]$jobId) -or $jobId -eq [guid]::Empty -or
            $job -ine (Join-Path $RuntimeRoot ('Deployments\' + $jobId.ToString('D')))) {
            throw 'Redaction inputs require one exact private deployment job.'
        }
        Assert-MemLabsControlProtectedPath -Path $job -Boundary $RuntimeRoot
        $files = [Collections.Generic.List[object]]::new()
        $credential = Join-Path $job 'vmbuild\cache\vmbuildadmin.txt'
        if (Test-Path -LiteralPath $credential -PathType Leaf -ErrorAction Stop) {
            $files.Add([pscustomobject]@{ Name='vmbuild/cache/vmbuildadmin.txt'; Path=$credential; Maximum=4096 })
        }
        $config = Join-Path $job 'vmbuild\config'
        if (Test-Path -LiteralPath $config -PathType Container -ErrorAction Stop) {
            Assert-MemLabsControlProtectedPath -Path $config -Boundary $RuntimeRoot
            $configs = @(Get-ChildItem -LiteralPath $config -Filter '_storageConfig*.json' -File -ErrorAction Stop |
                Where-Object Name -Match '^_storageConfig[0-9]{4}(?:\.[0-9]+)?\.json$' | Select-Object -First 9)
            if ($configs.Count -gt 8) { throw 'Too many private storage configurations for bounded redaction inventory.' }
            foreach ($file in $configs) { $files.Add([pscustomobject]@{ Name='vmbuild/config/' + $file.Name; Path=$file.FullName; Maximum=64KB }) }
        }
        foreach ($file in $files) {
            Assert-MemLabsControlProtectedPath -Path $file.Path -Boundary $RuntimeRoot
            $stream = [IO.File]::Open($file.Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            try {
                if ($stream.Length -gt $file.Maximum) { throw 'A private redaction input exceeds its bounded size.' }
                [pscustomobject]@{ Name=$file.Name; Length=$stream.Length; Hash=(Get-FileHash -InputStream $stream -Algorithm SHA256 -ErrorAction Stop).Hash }
            }
            finally { $stream.Dispose() }
        }
    }

    function Write-MemLabsControlRedactionInventory {
        param([Parameter(Mandatory)][string]$RuntimeRoot, [Parameter(Mandatory)][string]$JobRoot)

        $path = Join-Path $JobRoot 'redaction-inputs.json'
        if (Test-Path -LiteralPath $path -ErrorAction Stop) { throw 'Historical redaction inventory is already sealed; it cannot be regenerated from a changed or incomplete job.' }
        $inputs = @(Get-MemLabsControlRedactionInputs @PSBoundParameters)
        if ($inputs.Count -lt 2 -or @($inputs | Where-Object Name -CEQ 'vmbuild/cache/vmbuildadmin.txt').Count -ne 1) {
            throw 'Historical redaction inventory requires the copied guest credential and storage configuration inputs.'
        }
        Write-MemLabsControlJson -Path $path -Value @{
            schemaVersion=1; operationId=[IO.Path]::GetFileName($JobRoot.TrimEnd('\')); files=$inputs
        }
    }

    function Test-MemLabsControlRedactionInventory {
        param([Parameter(Mandatory)][string]$RuntimeRoot, [Parameter(Mandatory)][string]$JobRoot)

        $path = Join-Path $JobRoot 'redaction-inputs.json'
        if (-not (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop)) { return $false }
        $inventory = Read-MemLabsControlPrivateJson -Path $path -Boundary $RuntimeRoot
        if ($inventory.schemaVersion -ne 1 -or $inventory.operationId -cne [IO.Path]::GetFileName($JobRoot.TrimEnd('\')) -or
            $inventory.files -isnot [array] -or $inventory.files.Count -lt 2 -or $inventory.files.Count -gt 9) { return $false }
        $current = @(Get-MemLabsControlRedactionInputs @PSBoundParameters)
        if ($current.Count -ne $inventory.files.Count) { return $false }
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $inventory.files) {
            if ($entry.Name -isnot [string] -or -not $names.Add($entry.Name) -or
                $entry.Name -notmatch '^vmbuild/(?:cache/vmbuildadmin\.txt|config/_storageConfig[0-9]{4}(?:\.[0-9]+)?\.json)$' -or
                $entry.Hash -isnot [string] -or $entry.Hash -cnotmatch '^[A-F0-9]{64}$') { return $false }
            $actual = @($current | Where-Object Name -IEQ $entry.Name)
            if ($actual.Count -ne 1 -or $actual[0].Length -ne $entry.Length -or $actual[0].Hash -cne $entry.Hash) { return $false }
        }
        return $names.Contains('vmbuild/cache/vmbuildadmin.txt')
    }

    function Get-MemLabsControlDiagnosticSecrets {
        param([Parameter(Mandatory)][string]$RuntimeRoot, [string]$JobRoot = '')

        $values = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        function Add-ControlRedactionValue {
            param($Value, [bool]$Sensitive = $false)
            if ($Value -is [Collections.IDictionary]) {
                foreach ($key in $Value.Keys) {
                    Add-ControlRedactionValue -Value $Value[$key] -Sensitive ($Sensitive -or $key -match '(?i)password|pwd|token|key|secret|signature|sas|productid|syscenterid|connection|string|url|uri')
                }
            }
            elseif ($Value -is [array]) { foreach ($item in $Value) { Add-ControlRedactionValue -Value $item -Sensitive $Sensitive } }
            elseif ($Sensitive -and $Value -is [string] -and -not [string]::IsNullOrWhiteSpace($Value)) {
                if ($Value.Length -gt 8192 -or $values.Count -ge 256) { throw 'Private diagnostic redaction material exceeds its bounded size; no text was returned.' }
                $null = $values.Add($Value)
                $null = $values.Add([regex]::Replace($Value, '%[0-9A-Fa-f]{2}', { param($match) $match.Value.ToUpperInvariant() }))
                foreach ($match in [regex]::Matches($Value, '(?i)(?:^|[?&])(?:sig|token|key|access_token)=([^&\s]+)')) {
                    $null = $values.Add($match.Groups[1].Value)
                    $null = $values.Add([regex]::Replace($match.Groups[1].Value, '%[0-9A-Fa-f]{2}', { param($part) $part.Value.ToUpperInvariant() }))
                    $null = $values.Add([Uri]::UnescapeDataString($match.Groups[1].Value))
                }
                if ($values.Count -gt 256) { throw 'Private diagnostic redaction material exceeds its bounded size; no text was returned.' }
            }
        }
        if (-not $JobRoot -or -not (Test-MemLabsControlRedactionInventory -RuntimeRoot $RuntimeRoot -JobRoot $JobRoot)) {
            return [pscustomobject]@{ Values=@(); HistoricalMaterialAvailable=$false; State='UnprovenInventory' }
        }
        $historicalCredential = $false; $historicalStorage = $false
        $roots = @([pscustomobject]@{ Credential = Join-Path $JobRoot 'vmbuild\cache\vmbuildadmin.txt'; Config = Join-Path $JobRoot 'vmbuild\config'; Historical = $true })
        foreach ($root in $roots) {
            if (Test-Path -LiteralPath $root.Credential -PathType Leaf -ErrorAction Stop) {
                $password = (Read-MemLabsControlPrivateText -Path $root.Credential -Boundary $RuntimeRoot -MaximumBytes 4096).Trim()
                Add-ControlRedactionValue -Value $password -Sensitive $true
                if ($root.Historical) { $historicalCredential = -not [string]::IsNullOrWhiteSpace($password) }
            }
            if (Test-Path -LiteralPath $root.Config -PathType Container -ErrorAction Stop) {
                Assert-MemLabsControlProtectedPath -Path $root.Config -Boundary $RuntimeRoot
                $configs = @(Get-ChildItem -LiteralPath $root.Config -Filter '_storageConfig*.json' -File -ErrorAction Stop |
                    Where-Object Name -Match '^_storageConfig[0-9]{4}(?:\.[0-9]+)?\.json$' | Select-Object -First 9)
                if ($configs.Count -gt 8) { throw 'Too many private storage configurations for bounded diagnostic redaction.' }
                $usableStorage = $configs.Count -gt 0
                foreach ($file in $configs) {
                    $storage = Read-MemLabsControlPrivateJson -Path $file.FullName -Boundary $RuntimeRoot
                    Add-ControlRedactionValue -Value $storage
                    $tokenKeys = @($storage.Keys | Where-Object { $_ -ieq 'storageToken' })
                    $storageToken = if ($tokenKeys.Count -eq 1) { $storage[$tokenKeys[0]] } else { $null }
                    if ($storageToken -isnot [string] -or $storageToken -notmatch '(?i)(?:^|[?&])sig=[^&\s]+') { $usableStorage = $false }
                }
                if ($root.Historical) { $historicalStorage = $usableStorage }
            }
        }
        return [pscustomobject]@{
            Values = @($values); HistoricalMaterialAvailable = $historicalCredential -and $historicalStorage
            State = $(if ($historicalCredential -and $historicalStorage) { 'Verified' } else { 'UnusableInputs' })
        }
    }

    function Get-MemLabsControlOperationDiagnostics {
        param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][guid]$OperationId, [ValidateRange(1, 20)][int]$Limit = 10)

        $paths = Get-MemLabsControlPaths -ClientSid $State.ClientSid
        $id = $OperationId.ToString('D')
        $jobRoot = Join-Path $paths.RuntimeRoot ('Deployments\' + $id)
        $redactionJobRoot = $jobRoot
        $operationRoot = Join-Path $paths.RuntimeRoot ('Operations\' + $id)
        $progress = $null; $completion = $null; $stateName = 'RetainedDiagnostics'
        $known = $false; $missingFinalResult = $false; $unpublishedMetadata = $false; $labLogSource = $false
        if ($State.History.Contains($id)) {
            $known = $true; $stateName = $State.History[$id].state; $completion = $State.History[$id].result
        }
        if ($null -ne $State.Active -and $State.Active.Id -eq $id) { $known = $true; $stateName = 'Running' }
        if (Test-Path -LiteralPath $operationRoot -PathType Container -ErrorAction Stop) {
            Assert-MemLabsControlProtectedPath -Path $operationRoot -Boundary $paths.RuntimeRoot
            $requestPath = Join-Path $operationRoot 'request.json'
            if (-not (Test-Path -LiteralPath $requestPath -PathType Leaf -ErrorAction Stop)) {
                if (-not $known) { throw 'No authenticated in-memory operation or complete private deletion metadata is available.' }
                $unpublishedMetadata = $true
            }
            else {
                $request = Read-MemLabsControlPrivateJson -Path $requestPath -Boundary $paths.RuntimeRoot
                if ($request.schemaVersion -ne 1 -or $request.operationId -cne $id -or $request.action -cne 'delete_vm') { throw 'The private deletion diagnostic identity is invalid.' }
                $creationId = [guid]::Empty
                if ($request.creationOperationId -isnot [string] -or -not [guid]::TryParseExact($request.creationOperationId, 'D', [ref]$creationId) -or
                    $creationId -eq [guid]::Empty) { throw 'The private deletion redaction identity is invalid.' }
                $redactionJobRoot = Join-Path $paths.RuntimeRoot ('Deployments\' + $creationId.ToString('D'))
                $known = $true
                $resultPath = Join-Path $operationRoot 'result.json'
                if (Test-Path -LiteralPath $resultPath -PathType Leaf -ErrorAction Stop) {
                    $saved = Read-MemLabsControlPrivateJson -Path $resultPath -Boundary $paths.RuntimeRoot
                    if ($saved.schemaVersion -ne 1 -or $saved.operationId -cne $id -or $saved.result.success -isnot [bool]) { throw 'The private deletion result is invalid.' }
                    $completion = $saved.result; $stateName = if ($saved.result.success) { 'Succeeded' } else { 'Failed' }
                }
                elseif ($stateName -ne 'Running') { $missingFinalResult = $true }
            }
        }
        $progressPath = Join-Path $jobRoot 'progress.json'
        if (Test-Path -LiteralPath $progressPath -PathType Leaf -ErrorAction Stop) {
            $progress = Read-MemLabsControlPrivateJson -Path $progressPath -Boundary $paths.RuntimeRoot
            if ($progress.Contains('sourceOperationId')) {
                $sourceId = [guid]::Empty
                if ($progress.sourceOperationId -isnot [string] -or -not [guid]::TryParseExact($progress.sourceOperationId,'D',[ref]$sourceId) -or
                    $sourceId -eq [guid]::Empty -or $sourceId -eq $OperationId) { throw 'The private lab diagnostic source identity is invalid.' }
                $redactionJobRoot = Join-Path $paths.RuntimeRoot ('Deployments\' + $sourceId.ToString('D'))
                $sourcePlan = Read-MemLabsControlPrivateJson -Path (Join-Path $redactionJobRoot 'lab-plan.json') -Boundary $paths.RuntimeRoot
                if ($sourcePlan.SchemaVersion -ne 1 -or $sourcePlan.PlanId -cne $sourceId.ToString('D') -or $sourcePlan.Profile -cnotin @('StandalonePki2609','DpStaging2509Http')) {
                    throw 'The private lab diagnostic source does not identify a prepared profile.'
                }
                $labLogSource = $true
            }
            $known = $true
        }
        if (-not $known) { throw 'No diagnostic operation is retained for this authenticated account and exact operation ID.' }
        if ($stateName -cnotin @('Running', 'Succeeded', 'Failed', 'RetainedDiagnostics')) { throw 'The retained diagnostic state is invalid.' }
        . (Get-MemLabsControlDiagnosticRedactors -PackagePath $State.PackagePath)
        $redaction = Get-MemLabsControlDiagnosticSecrets -RuntimeRoot $paths.RuntimeRoot -JobRoot $redactionJobRoot
        $allowPrivateText = $redaction.HistoricalMaterialAvailable
        $redactionCredentials = @(
            foreach ($value in $redaction.Values) {
                $secure = [Security.SecureString]::new()
                foreach ($character in $value.ToCharArray()) { $secure.AppendChar($character) }
                $secure.MakeReadOnly()
                [pscredential]::new('redaction-only', $secure)
            }
        )
        $textBounds = @{ Truncated = $false; Withheld = $false }
        function ConvertTo-ControlDiagnosticText {
            param([AllowEmptyString()][string]$Text)
            if (-not $allowPrivateText) {
                $textBounds.Withheld = $true
                return '[Diagnostic text withheld: historical redaction material is unavailable or unusable]'
            }
            $sensitivePattern = '(?i)password|passwd|credential|storage.?config|account.?key|sharedaccesssignature|client.?secret|authorization|bearer|productid|syscenterid|encodedcommand|commandline|-----BEGIN'
            if ($Text -match $sensitivePattern -or
                $Text.TrimStart().StartsWith('{')) { return '[Sensitive diagnostic omitted]' }
            for ($pass = 0; $pass -lt 2; $pass++) {
                foreach ($credential in $redactionCredentials) {
                    Set-Variable -Name Common -Value @{ LocalAdmin = $credential } -Scope Local
                    $Text = Protect-MemLabsLogText -Text $Text
                }
                if ($pass -eq 0) {
                    # Normalize URI spellings, including escaped unreserved characters, not token letter case.
                    $Text = [regex]::Replace($Text, '%[0-9A-Fa-f]{2}', { param($match) $match.Value.ToUpperInvariant() })
                    $Text = [Uri]::UnescapeDataString($Text)
                    if ($Text -match $sensitivePattern -or $Text.TrimStart().StartsWith('{')) { return '[Sensitive diagnostic omitted]' }
                }
            }
            $Text = $Text -replace '(?i)https?://\S+', '[URL OMITTED]' -replace '[\x00-\x1f\x7f]', ' '
            $safe = Protect-VMFixDiagnosticText -Text $Text -MaximumLength ([int]::MaxValue)
            if ($safe.Length -le 480) { return $safe }
            $textBounds.Truncated = $true
            $cut = 480 - ' [truncated]'.Length
            if ([char]::IsHighSurrogate($safe[$cut - 1]) -and [char]::IsLowSurrogate($safe[$cut])) { $cut-- }
            return $safe.Substring(0, $cut) + ' [truncated]'
        }
        try {
            $outcome = [ordered]@{}
            if ($null -ne $completion) {
                foreach ($field in @('vmRemoved', 'mutationSucceeded', 'postconditionMeasured', 'postconditionPassed', 'coordinationSucceeded', 'resultRetained', 'disksDeleted', 'existingVmsPreserved')) {
                    $property = if ($completion -is [Collections.IDictionary]) {
                        if ($completion.Contains($field)) { [pscustomobject]@{ Value = $completion[$field] } }
                    }
                    else { $completion.PSObject.Properties[$field] }
                    if ($null -ne $property) {
                        if ($property.Value -isnot [bool]) { throw 'A retained diagnostic outcome flag is invalid.' }
                        $outcome[$field] = $property.Value
                    }
                }
                $codeProperty = if ($completion -is [Collections.IDictionary]) {
                    if ($completion.Contains('code')) { [pscustomobject]@{ Value = $completion.code } }
                }
                else { $completion.PSObject.Properties['code'] }
                if ($null -ne $codeProperty -and $codeProperty.Value) {
                    $outcome.code = if ($codeProperty.Value -cin @('DeletionFailed', 'ResultRetentionFailed', 'CoordinationFinalizationFailed')) { $codeProperty.Value } else { 'OtherFailure' }
                }
            }
            $summary = if ($missingFinalResult -and $null -eq $completion) {
                'No final deletion result was retained. Verify inventory and journal correlation before any recovery; do not replay deletion.'
            }
            elseif ($stateName -eq 'Running') { 'The operation is running; final diagnostics are not available yet.' }
            else { 'No failure message was recorded.' }
            if ($null -ne $completion) {
                $errorProperty = if ($completion -is [Collections.IDictionary]) { $completion.Contains('error') } else { $null -ne $completion.PSObject.Properties['error'] }
                if ($errorProperty -and $completion.error) { $summary = ConvertTo-ControlDiagnosticText -Text ([string]$completion.error) }
                elseif ($completion.success) { $summary = 'The operation completed and its postcondition was verified.' }
            }
            elseif ($null -ne $progress) { $summary = ConvertTo-ControlDiagnosticText -Text ([string]$progress.stage) }
            $events = [Collections.Generic.List[object]]::new()
            $notices = [Collections.Generic.List[string]]::new()
            if ($unpublishedMetadata) { $notices.Add('Private deletion request metadata has not been published; only the current in-memory operation record is available.') }
            if ($null -ne $completion) {
                $hasRetentionError = if ($completion -is [Collections.IDictionary]) { $completion.Contains('retentionError') } else { $null -ne $completion.PSObject.Properties['retentionError'] }
                if ($hasRetentionError -and $completion.retentionError) { $notices.Add((ConvertTo-ControlDiagnosticText -Text $completion.retentionError)) }
            }
            $bytesRead = 0; $truncated = $false; $sensitive = 0
            $diagnosticJobRoots = @($jobRoot)
            if ($labLogSource) { $diagnosticJobRoots += $redactionJobRoot }
            $logRoots = @($diagnosticJobRoots | Sort-Object -Unique | ForEach-Object {Join-Path $_ 'vmbuild\logs'} |
                Where-Object {Test-Path -LiteralPath $_ -PathType Container -ErrorAction Stop})
            if ($logRoots.Count -gt 0) {
                foreach ($logRoot in $logRoots) { Assert-MemLabsControlProtectedPath -Path $logRoot -Boundary $paths.RuntimeRoot }
                $logs = @(foreach ($logRoot in $logRoots) {
                    Get-ChildItem -LiteralPath $logRoot -Filter 'VMBuild*.jsonl' -File -ErrorAction Stop |
                        Where-Object Name -CMatch '^VMBuild(?:\..*)?\.jsonl$'
                }) |
                    Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 3
                $logs = @($logs)
                if ($logs.Count -gt 2) { $truncated = $true; $notices.Add('Only the newest two structured logs were selected.'); $logs = @($logs | Select-Object -First 2) }
                if ($logs.Count -gt 0 -and -not $redaction.HistoricalMaterialAvailable) {
                    $notices.Add('Historical credential/storage redaction material is unavailable or unusable; structured log messages were withheld.')
                    $logs = @()
                }
                foreach ($file in $logs) {
                    $tail = Read-MemLabsControlDiagnosticTail -Path $file.FullName -Boundary $paths.RuntimeRoot
                    $bytesRead += $tail.BytesRead; $truncated = $truncated -or $tail.Truncated
                    foreach ($line in $tail.Lines) {
                        try { $record = $line | ConvertFrom-Json -AsHashtable -Depth 12 -ErrorAction Stop }
                        catch { throw 'A complete structured diagnostic log record is malformed; raw text was withheld.' }
                        if ($record -isnot [Collections.IDictionary] -or $record.msg -isnot [string] -or $record.msg.Length -gt 16KB) {
                            $truncated = $true; continue
                        }
                        if ($record.lvl -cnotin @('WARN', 'ERROR') -and
                            ($record.lvl -cne 'INFO' -or $record.msg -notmatch '(?i)\bfailed\b|\bexception\b|\berror\b|\bexit[= ]+[1-9]\d*')) { continue }
                        $component = if ($record.comp -is [string] -and $record.comp -cmatch '^[A-Za-z][A-Za-z0-9._-]{0,79}$') { $record.comp } else { 'Other' }
                        $timestamp = [datetimeoffset]::MinValue
                        if ($record.t -is [datetimeoffset] -or $record.t -is [datetime]) { $timestamp = [datetimeoffset]$record.t }
                        elseif ($record.t -isnot [string] -or -not [datetimeoffset]::TryParse($record.t, [ref]$timestamp)) {
                            throw 'A structured diagnostic timestamp is invalid; raw text was withheld.'
                        }
                        $events.Add([pscustomobject]@{ timeUtc = $timestamp.ToUniversalTime().ToString('o'); level = $record.lvl; component = $component; message = $record.msg })
                    }
                }
            }
            if ($events.Count -gt $Limit) { $truncated = $true }
            $selected = @($events | Sort-Object timeUtc | Select-Object -Last $Limit)
            foreach ($diagnosticEvent in $selected) {
                $diagnosticEvent.message = ConvertTo-ControlDiagnosticText -Text $diagnosticEvent.message
                if ($diagnosticEvent.message -eq '[Sensitive diagnostic omitted]') { $sensitive++ }
            }
            if ($textBounds.Truncated) { $truncated = $true }
            if ($textBounds.Withheld) { $notices.Add('Historical redaction material is unavailable or unusable; private summary/notice text was withheld as well as log messages.') }
            if ($truncated) { $notices.Add('The byte, record or message limit was reached; an incomplete final log line may also have been omitted.') }
            return [pscustomobject]@{
                operationId = $id; state = $stateName; summary = $summary; outcome = [pscustomobject]$outcome
                phase = $(if ($null -ne $progress -and $progress.phase -is [long] -and $progress.phase -ge 0 -and $progress.phase -le 11) { $progress.phase } else { $null })
                events = $selected
                bytesRead = $bytesRead; maximumLogBytes = 128KB; truncated = $truncated; sensitiveEventsOmitted = $sensitive
                notices = @($notices); rawLogsReturned = $false; redactionState = $redaction.State
            }
        }
        finally { foreach ($credential in $redactionCredentials) { $credential.Password.Dispose() } }
    }
