function Initialize-MemLabsControlTransport {
    if (-not ('MemLabs.Control.Transport' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'ControlTransport.cs') -ErrorAction Stop
    }
}

function Import-MemLabsControlHyperV {
    $moduleRoot = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\Modules\Hyper-V'
    $module = Get-Module -ListAvailable -Name $moduleRoot -ErrorAction Stop | Sort-Object Version -Descending | Select-Object -First 1
    if ($null -eq $module) { throw 'The Windows Hyper-V PowerShell management module is not installed.' }
    Import-Module -Name $module.Path -ErrorAction Stop
}

function Get-MemLabsControlPaths {
    param([string]$ClientSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)

    $null = [Security.Principal.SecurityIdentifier]::new($ClientSid)
    if ($ClientSid -notmatch '^S-1-(?:\d+-)*\d+$') { throw 'Invalid control owner SID.' }
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($ClientSid))).ToLowerInvariant()
    $install = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'MemLabs\CopilotControl'
    $data = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'MemLabs-CopilotControl'
    $runtime = Join-Path $data $ClientSid
    return [pscustomobject]@{
        InstallRoot = $install
        DataRoot = $data
        RuntimeRoot = $runtime
        RuntimeFile = Join-Path $runtime 'runtime.json'
        PipeName = 'MemLabs-Control-' + $hash.Substring(0, 24)
        PowerShell = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe'
        ClientSid = $ClientSid
    }
}

function Remove-MemLabsControlRemoteJob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Job,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$CleanupErrors
    )

    $terminalStates = @('Completed', 'Failed', 'Stopped')
    if ($Job.State -notin $terminalStates) {
        try { Stop-Job -Job $Job -ErrorAction Stop }
        catch { $CleanupErrors.Add('Stop-Job: ' + $_.Exception.GetType().FullName) }
    }
    try { Remove-Job -Job $Job -Force -ErrorAction Stop }
    catch { $CleanupErrors.Add('Remove-Job: ' + $_.Exception.GetType().FullName) }
    $waitErrorRecorded = $false
    # Callers must retain coordination until cancellation reaches a terminal state.
    while ($Job.State -notin $terminalStates) {
        try { $null = Wait-Job -Job $Job -Timeout 1 -ErrorAction Stop }
        catch {
            if (-not $waitErrorRecorded) {
                $CleanupErrors.Add('Cancellation wait: ' + $_.Exception.GetType().FullName)
                $waitErrorRecorded = $true
            }
            [Threading.Thread]::Sleep(100)
        }
    }
}

function Assert-MemLabsControlNoReparsePoint {
    param([Parameter(Mandatory)][string]$Path)

    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        if (Test-Path -LiteralPath $current -ErrorAction Stop) {
            $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw "Reparse points are not permitted for control files: '$current'." }
        }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ($parent -eq $current) { break }
        $current = $parent
    }
}

function Assert-MemLabsControlProtectedPath {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Boundary)

    Assert-MemLabsControlNoReparsePoint -Path $Path
    $current = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $root = [IO.Path]::GetFullPath($Boundary).TrimEnd('\')
    if ($current -ne $root -and -not $current.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Control path escapes its protected boundary.' }
    $writers = @('S-1-5-18', 'S-1-5-32-544')
    $writeMask = [Security.AccessControl.FileSystemRights]::Write -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    while ($true) {
        $acl = Get-Acl -LiteralPath $current -ErrorAction Stop
        if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $writers) { throw "Control path has an untrusted owner: '$current'." }
        foreach ($rule in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq 'Allow' -and ($rule.FileSystemRights -band $writeMask) -ne 0 -and $rule.IdentityReference.Value -notin $writers) {
                throw "Control path is writable outside Administrators/SYSTEM: '$current'."
            }
        }
        if ($current -eq $root) { break }
        $current = [IO.Path]::GetDirectoryName($current)
    }
}

function New-MemLabsControlProtectedDirectory {
    param([Parameter(Mandatory)][string]$Path)

    Assert-MemLabsControlNoReparsePoint -Path $Path
    if (Test-Path -LiteralPath $Path) {
        Assert-MemLabsControlProtectedPath -Path $Path -Boundary $Path
        return
    }
    $null = New-Item -Path $Path -ItemType Directory -ErrorAction Stop
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($entry in @(
            @{ Sid = 'S-1-5-18'; Rights = 'FullControl' },
            @{ Sid = 'S-1-5-32-544'; Rights = 'FullControl' },
            @{ Sid = 'S-1-5-32-545'; Rights = 'ReadAndExecute' }
        )) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($entry.Sid),
                [Security.AccessControl.FileSystemRights]$entry.Rights,
                [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
                [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    Assert-MemLabsControlProtectedPath -Path $Path -Boundary $Path
}

function Write-MemLabsControlJson {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Value)

    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporary, ($Value | ConvertTo-Json -Depth 20 -Compress), [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($temporary, $Path, $true)
    }
    finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Get-MemLabsControlPackage {
    . (Join-Path $PSScriptRoot 'Common.ControlDeployment.ps1')
    $files = @(
        'Common.Control.ps1', 'Common.ControlDeployment.ps1', 'Common.ControlDpExperiment.ps1', 'Common.ControlGuest.ps1', 'Common.ControlCheckpoint.ps1', 'ControlTransport.cs', 'Install-Control.ps1', 'Invoke-ControlBroker.ps1',
        'Invoke-ControlOperation.ps1', 'Invoke-ControlDeployment.ps1', 'Invoke-ControlDpExperiment.ps1', 'Invoke-ControlGuest.ps1', 'Invoke-ControlCheckpoint.ps1', 'Invoke-ControlMcp.ps1', 'Start-Control.ps1'
    )
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($name in $files) {
        $path = Join-Path $PSScriptRoot $name
        $rows.Add([pscustomobject]@{ Name = $name; Path = $path; Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash })
    }
    $coordinator = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\Invoke-MemLabsLiveOperation.ps1'
    $rows.Add([pscustomobject]@{ Name = 'Invoke-MemLabsLiveOperation.ps1'; Path = $coordinator; Hash = (Get-FileHash -LiteralPath $coordinator -Algorithm SHA256 -ErrorAction Stop).Hash })
    $deployment = Get-MemLabsControlDeploymentSource -VmBuildRoot (Split-Path -Parent $PSScriptRoot)
    $description = (@($rows | Sort-Object Name | ForEach-Object { "$($_.Name):$($_.Hash)" }) + @("deployment:$($deployment.Hash)")) -join "`n"
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($description))).ToLowerInvariant()
    return [pscustomobject]@{ Hash = $hash; Files = $rows.ToArray(); Deployment = $deployment }
}

function Assert-MemLabsControlPackage {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Hash, [switch]$AllowCompatibleRelease)

    if ($Hash -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid package fingerprint.' }
    $paths = Get-MemLabsControlPaths
    $expected = Join-Path $paths.InstallRoot "Packages\$Hash"
    if ([IO.Path]::GetFullPath($Path).TrimEnd('\') -ne $expected) { throw 'The worker must run from its protected, versioned installation.' }
    Assert-MemLabsControlProtectedPath -Path $Path -Boundary (Split-Path -Parent $paths.InstallRoot)
    $receipt = Get-Content -LiteralPath (Join-Path $Path 'package.json') -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($receipt -isnot [Collections.IDictionary] -or $receipt.files -isnot [array]) { throw 'The installed control package has an invalid receipt.' }
    $names = @('Common.Control.ps1', 'ControlTransport.cs', 'Install-Control.ps1', 'Invoke-ControlBroker.ps1',
        'Invoke-ControlOperation.ps1', 'Invoke-ControlMcp.ps1', 'Start-Control.ps1', 'Invoke-MemLabsLiveOperation.ps1')
    if ($receipt.Contains('deploymentHash')) { $names += @('Common.ControlDeployment.ps1', 'Invoke-ControlDeployment.ps1') }
    if (@($receipt.files | Where-Object name -CEQ 'Common.ControlDpExperiment.ps1').Count) {
        if (-not $receipt.Contains('deploymentHash')) { throw 'DP experiments require an approved deployment release.' }
        $names += @('Common.ControlDpExperiment.ps1', 'Invoke-ControlDpExperiment.ps1')
    }
    if (@($receipt.files | Where-Object name -CEQ 'Common.ControlGuest.ps1').Count) {
        if (-not $receipt.Contains('deploymentHash')) { throw 'Guest operations require an approved credential-bearing release.' }
        $names += @('Common.ControlGuest.ps1', 'Invoke-ControlGuest.ps1')
    }
    if (@($receipt.files | Where-Object name -CEQ 'Common.ControlCheckpoint.ps1').Count) {
        if (-not $receipt.Contains('deploymentHash')) {throw 'Checkpoint sets require an approved worker release.'}
        $names += @('Common.ControlCheckpoint.ps1', 'Invoke-ControlCheckpoint.ps1')
    }
    if ($AllowCompatibleRelease) {
        # Clients verify every approved byte without pinning a newer worker to their older file catalog.
        if ($receipt.files.Count -lt $names.Count -or $receipt.files.Count -gt 32) { throw 'The installed control package has an unexpected file set.' }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $receipt.files) {
            if ($entry -isnot [Collections.IDictionary] -or $entry.name -isnot [string] -or
                $entry.name -cnotmatch '^[A-Za-z][A-Za-z0-9._-]{0,80}\.(?:ps1|cs)$' -or
                $entry.hash -isnot [string] -or $entry.hash -cnotmatch '^[A-F0-9]{64}$') {
                throw 'The installed control package has an invalid file entry.'
            }
            if (-not $seen.Add($entry.name)) { throw 'The installed control package has duplicate filenames.' }
        }
        foreach ($name in $names) {
            if ($name -cnotin @($receipt.files.name)) { throw "Control package receipt is missing '$name'." }
        }
        $names = @($receipt.files.name)
    }
    elseif ($receipt.files.Count -ne $names.Count) { throw 'The installed control package has an unexpected file set.' }
    $lines = foreach ($name in $names | Sort-Object) {
        $entry = @($receipt.files | Where-Object name -CEQ $name)
        if ($entry.Count -ne 1) { throw "Control package receipt is missing '$name'." }
        $file = Join-Path $Path $name
        Assert-MemLabsControlProtectedPath -Path $file -Boundary $paths.InstallRoot
        $actual = (Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($actual -cne $entry[0].hash) { throw "Control package integrity verification failed for '$name'." }
        "${name}:$actual"
    }
    if ($receipt.Contains('deploymentHash') -and $receipt.deploymentHash -cnotmatch '^[a-f0-9]{64}$') { throw 'The installed deployment identity is invalid.' }
    $description = @($lines)
    if ($receipt.Contains('deploymentHash')) { $description += "deployment:$($receipt.deploymentHash)" }
    $description = $description -join "`n"
    $actualHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($description))).ToLowerInvariant()
    if ($actualHash -cne $Hash -or $receipt.hash -cne $Hash) { throw 'Control package fingerprint does not match its approved bytes.' }
}

function Assert-MemLabsControlKeys {
    param([Parameter(Mandatory)][Collections.IDictionary]$Object, [string[]]$Allowed = @(), [string[]]$Required = @())

    foreach ($key in $Object.Keys) { if ($key -cnotin $Allowed) { throw "Unexpected control parameter '$key'." } }
    foreach ($key in $Required) { if (-not $Object.Contains($key)) { throw "Missing control parameter '$key'." } }
}

function Assert-MemLabsControlArguments {
    param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][Collections.IDictionary]$Arguments)

    switch -CaseSensitive ($Method) {
        { $_ -cin @('status', 'shutdown') } { Assert-MemLabsControlKeys -Object $Arguments }
        'inventory' {
            Assert-MemLabsControlKeys -Object $Arguments -Allowed @('offset', 'limit')
            foreach ($name in $Arguments.Keys) {
                $value = $Arguments[$name]
                if ($value -isnot [int] -and $value -isnot [long]) { throw "Inventory '$name' must be an integer." }
                if ($value -lt 0 -or ($name -eq 'limit' -and ($value -lt 1 -or $value -gt 100)) -or $value -gt [int]::MaxValue) {
                    throw "Inventory '$name' is outside its permitted range."
                }
            }
        }
        'vm_checkpoint_set' {
            Assert-MemLabsControlKeys -Object $Arguments -Allowed @('action','vmIds','checkpointSetId','confirm','expectedLoss','recoveryPath') -Required @('action','confirm')
            if ($Arguments.action -isnot [string] -or $Arguments.action -cnotin @('Create','Restore','Remove') -or
                $Arguments.confirm -isnot [bool] -or -not $Arguments.confirm) {
                throw 'Checkpoint sets require exact action Create/Restore/Remove and confirm=true.'
            }
            if ($Arguments.action -ceq 'Create') {
                if (-not $Arguments.Contains('vmIds') -or $Arguments.Contains('checkpointSetId') -or
                    $Arguments.vmIds -isnot [array] -or $Arguments.vmIds.Count -lt 1 -or $Arguments.vmIds.Count -gt 16) {
                    throw 'Create requires 1-16 exact VM GUIDs and no existing checkpoint-set identity.'
                }
                $seen=[Collections.Generic.HashSet[guid]]::new()
                foreach ($text in $Arguments.vmIds) {
                    $id=[guid]::Empty
                    if ($text -isnot [string] -or -not [guid]::TryParseExact($text,'D',[ref]$id) -or
                        $id -eq [guid]::Empty -or -not $seen.Add($id)) {throw 'Checkpoint VM GUIDs must be canonical, nonempty and unique.'}
                }
            }
            else {
                $id=[guid]::Empty
                if ($Arguments.Contains('vmIds') -or -not $Arguments.Contains('checkpointSetId') -or
                    $Arguments.checkpointSetId -isnot [string] -or -not [guid]::TryParseExact($Arguments.checkpointSetId,'D',[ref]$id) -or
                    $id -eq [guid]::Empty) {throw 'Restore/Remove require only an exact privately owned checkpointSetId, not VM overrides.'}
                foreach ($field in @('expectedLoss','recoveryPath')) {
                    if (-not $Arguments.Contains($field) -or $Arguments[$field] -isnot [string] -or
                        [string]::IsNullOrWhiteSpace($Arguments[$field]) -or $Arguments[$field].Length -gt 2048) {
                        throw "Checkpoint $($Arguments.action) requires bounded '$field' text."
                    }
                }
            }
        }
        'run_vm_command' {
                Assert-MemLabsControlKeys -Object $Arguments `
                    -Allowed @('vmId','script','postcondition','intent','mode','expectedLoss','recoveryPath','timeoutSeconds','confirm') `
                    -Required @('vmId','script','postcondition','intent','mode','confirm')
                $id = [guid]::Empty
                if ($Arguments.vmId -isnot [string] -or -not [guid]::TryParseExact($Arguments.vmId,'D',[ref]$id) -or $id -eq [guid]::Empty) {
                    throw 'Guest execution requires one exact canonical nonempty VM GUID.'
                }
                foreach ($field in @('script','postcondition','intent')) {
                    $limit = if ($field -ceq 'script') { 32768 } elseif ($field -ceq 'postcondition') { 8192 } else { 512 }
                    if ($Arguments[$field] -isnot [string] -or [string]::IsNullOrWhiteSpace($Arguments[$field]) -or $Arguments[$field].Length -gt $limit) {
                        throw "Guest '$field' is empty, invalid or exceeds $limit characters."
                    }
                }
                if ($Arguments.mode -isnot [string] -or $Arguments.mode -cnotin @('Mutate','Destructive') -or
                    $Arguments.confirm -isnot [bool] -or -not $Arguments.confirm) {
                    throw 'Guest commands require mode Mutate/Destructive and confirm=true; arbitrary scripts are never classified as concurrent observations.'
                }
                foreach ($field in @('expectedLoss','recoveryPath')) {
                    if ($Arguments.Contains($field) -and ($Arguments[$field] -isnot [string] -or
                        [string]::IsNullOrWhiteSpace($Arguments[$field]) -or $Arguments[$field].Length -gt 2048)) {
                        throw "Guest '$field' must be nonempty text of at most 2048 characters."
                    }
                    if ($Arguments.mode -ceq 'Destructive' -and -not $Arguments.Contains($field)) {
                        throw "Destructive guest work requires '$field'."
                    }
                }
                if ($Arguments.Contains('timeoutSeconds') -and (
                    ($Arguments.timeoutSeconds -isnot [int] -and $Arguments.timeoutSeconds -isnot [long]) -or
                    $Arguments.timeoutSeconds -lt 1 -or $Arguments.timeoutSeconds -gt 1200)) {
                    throw 'Guest timeoutSeconds must be an integer from 1 through 1200.'
                }
            }
        'deploy_pki_test_domain' {
            Assert-MemLabsControlKeys -Object $Arguments -Allowed @('domain','prefix','network','keyLength','confirm') `
                -Required @('domain','prefix','network','keyLength','confirm')
            if ($Arguments.domain -isnot [string] -or $Arguments.domain -cnotmatch '^(?:[a-z][a-z0-9-]{0,62}\.)+[a-z]{2,6}$' -or
                $Arguments.domain.Length -gt 120 -or ($Arguments.domain -split '\.')[0].Length -gt 15 -or
                $Arguments.prefix -isnot [string] -or $Arguments.prefix -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,6}-$' -or
                $Arguments.network -isnot [string] -or $Arguments.network -cnotmatch '^10\.(?:[0-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])\.(?:[0-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])\.0$' -or
                ($Arguments.keyLength -isnot [int] -and $Arguments.keyLength -isnot [long]) -or
                $Arguments.keyLength -notin @(3072,4096) -or $Arguments.confirm -isnot [bool] -or -not $Arguments.confirm) {
                throw 'PKI test deployment requires a new DNS domain/prefix, an unused prepared 10.x.x.0 network, RSA 3072/4096, and confirm=true.'
            }
        }
        'deploy_domain_member' {
            Assert-MemLabsControlKeys -Object $Arguments -Allowed @('domain', 'computerName', 'confirm', 'resumeOperationId') -Required @('domain', 'computerName', 'confirm')
            if ($Arguments.domain -isnot [string] -or $Arguments.domain -cnotmatch '^[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$' -or
                $Arguments.domain -notlike '*.*' -or $Arguments.computerName -isnot [string] -or
                $Arguments.computerName -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,14}$' -or $Arguments.computerName.EndsWith('-') -or
                $Arguments.confirm -isnot [bool] -or -not $Arguments.confirm) {
                throw 'Deployment requires an existing DNS domain, a valid new Windows computer name, and confirm=true.'
            }
            if ($Arguments.Contains('resumeOperationId')) {
                $resumeId = [guid]::Empty
                if ($Arguments.resumeOperationId -isnot [string] -or
                    -not [guid]::TryParseExact($Arguments.resumeOperationId, 'D', [ref]$resumeId) -or $resumeId -eq [guid]::Empty) {
                    throw 'resumeOperationId must identify one previous failed MCP deployment in canonical GUID format.'
                }
            }
        }
        'prepare_lab_replacement' {
                Assert-MemLabsControlKeys -Object $Arguments -Allowed @('retireVmIds','domain','prefix','siteCode','profile') -Required @('retireVmIds','domain','prefix','siteCode')
                if ($Arguments.Contains('profile') -and $Arguments.profile -cnotin @('StandalonePki2609','DpStaging2509Http')) { throw 'Unsupported approved lab profile.' }
                if ($Arguments.retireVmIds -isnot [array] -or $Arguments.retireVmIds.Count -lt 1 -or $Arguments.retireVmIds.Count -gt 16) { throw 'retireVmIds must contain 1-16 exact VM GUIDs.' }
                $seen = [Collections.Generic.HashSet[guid]]::new()
                foreach ($value in $Arguments.retireVmIds) {
                    $id = [guid]::Empty
                    if ($value -isnot [string] -or -not [guid]::TryParseExact($value,'D',[ref]$id) -or $id -eq [guid]::Empty -or -not $seen.Add($id)) { throw 'Retirement IDs must be unique canonical nonempty GUIDs.' }
                }
                if ($Arguments.domain -isnot [string] -or $Arguments.domain -cnotmatch '^(?:[a-z][a-z0-9-]{0,62}\.)+[a-z]{2,6}$' -or
                    $Arguments.domain.Length -gt 120 -or ($Arguments.domain -split '\.')[0].Length -gt 15 -or
                    $Arguments.prefix -isnot [string] -or $Arguments.prefix -cnotmatch '^[A-Za-z][A-Za-z0-9-]{0,6}-$' -or
                    $Arguments.siteCode -isnot [string] -or $Arguments.siteCode -cnotmatch '^[A-Z][A-Z0-9]{2}$' -or
                    $Arguments.siteCode -cin @('CON','PRN','AUX','NUL','SMS','ENV')) { throw 'A valid new DNS domain, prefix ending in -, and nonreserved site code are required.' }
            }
            'replace_lab' {
                Assert-MemLabsControlKeys -Object $Arguments -Allowed @('planId','confirm') -Required @('planId','confirm')
                $id = [guid]::Empty
                if ($Arguments.planId -isnot [string] -or -not [guid]::TryParseExact($Arguments.planId,'D',[ref]$id) -or $id -eq [guid]::Empty -or
                    $Arguments.confirm -isnot [bool] -or -not $Arguments.confirm) { throw 'Lab replacement requires an exact prepared plan ID and confirm=true for irreversible VM/disk loss.' }
            }
        'verify_lab' {
            Assert-MemLabsControlKeys -Object $Arguments -Allowed @('sourceOperationId') -Required @('sourceOperationId')
            $id=[guid]::Empty
            if ($Arguments.sourceOperationId -isnot [string] -or -not [guid]::TryParseExact($Arguments.sourceOperationId,'D',[ref]$id) -or $id -eq [guid]::Empty) {
                throw 'Existing-lab verification requires a canonical nonempty sourceOperationId.'
            }
        }
        'dp_staging_experiment' {
            Assert-MemLabsControlKeys -Object $Arguments -Allowed @('referenceOperationId','step','confirm') -Required @('referenceOperationId','step','confirm')
            $id=[guid]::Empty
            if ($Arguments.referenceOperationId -isnot [string] -or
                -not [guid]::TryParseExact($Arguments.referenceOperationId,'D',[ref]$id) -or $id -eq [guid]::Empty -or
                $Arguments.step -isnot [string] -or $Arguments.step -cnotin @(
                    'Prepare','PrepareOwned','BaselineA','BaselineB','BaselineG','PressureA','RecoveryA','PressureB','RecoveryB','PressureG','RecoveryG','MarkerPlacement','Cleanup','Inspect') -or
                $Arguments.confirm -isnot [bool] -or -not $Arguments.confirm) {
                throw 'A DP experiment requires an exact private verification/experiment reference, a fixed step and confirm=true for the 2GiB-per-fixture F-only bound and tracked cleanup.'
            }
        }
        { $_ -cin @('start_vm', 'stop_vm', 'delete_vm', 'operation', 'diagnostics') } {
            $field = if ($Method -cin @('operation', 'diagnostics')) { 'operationId' } else { 'vmId' }
            $allowed = @($field)
            if ($Method -cin @('stop_vm', 'delete_vm')) { $allowed += 'confirm' }
            if ($Method -ceq 'delete_vm') { $allowed += 'creationOperationId' }
            $required = @($allowed)
            if ($Method -ceq 'diagnostics') { $allowed += 'limit' }
            Assert-MemLabsControlKeys -Object $Arguments -Allowed $allowed -Required $required
            $guidFields = @($field)
            if ($Method -ceq 'delete_vm') { $guidFields += 'creationOperationId' }
            foreach ($guidField in $guidFields) {
                $id = [guid]::Empty
                if ($Arguments[$guidField] -isnot [string] -or -not [guid]::TryParseExact($Arguments[$guidField], 'D', [ref]$id) -or $id -eq [guid]::Empty) {
                    throw "'$guidField' must be a non-empty VM/operation GUID in canonical D format."
                }
            }
            if ($Method -eq 'stop_vm' -and ($Arguments.confirm -isnot [bool] -or -not $Arguments.confirm)) { throw 'Graceful stop requires confirm=true.' }
            if ($Method -ceq 'delete_vm' -and ($Arguments.confirm -isnot [bool] -or -not $Arguments.confirm)) { throw 'Permanent VM and private-disk deletion requires confirm=true.' }
            if ($Method -ceq 'diagnostics' -and $Arguments.Contains('limit') -and
                (($Arguments.limit -isnot [int] -and $Arguments.limit -isnot [long]) -or $Arguments.limit -lt 1 -or $Arguments.limit -gt 20)) {
                throw 'Diagnostics limit must be an integer from 1 through 20.'
            }
        }
        default { throw "Unsupported control operation '$Method'." }
    }
}

function New-MemLabsControlOperationJob {
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Method, [guid]$VmId,
        [Parameter(Mandatory)][guid]$OperationId, [string]$Domain, [string]$ComputerName,
        [guid]$ResumeOperationId = [guid]::Empty, [guid]$CreationOperationId = [guid]::Empty,
        [guid[]]$RetireVmIds, [string]$Prefix, [string]$SiteCode, [guid]$PlanId = [guid]::Empty,
        [guid]$SourceOperationId = [guid]::Empty,
        [guid]$ReferenceOperationId = [guid]::Empty, [string]$ExperimentStep,
        [ValidateSet('StandalonePki2609','DpStaging2509Http')][string]$DeploymentProfile='StandalonePki2609',
        [Collections.IDictionary]$GuestRequest,
        [Collections.IDictionary]$CheckpointRequest,
        [string]$Network, [int]$KeyLength)

    $shell = [PowerShell]::Create()
    try {
        if ($Method -ceq 'vm_checkpoint_set') {
            $null=$shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlCheckpoint.ps1')).
                AddParameter('CheckpointRequest',$CheckpointRequest)
        }
        elseif ($Method -ceq 'run_vm_command') {
            $null = $shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlGuest.ps1')).
                AddParameter('VmId',$VmId).AddParameter('GuestRequest',$GuestRequest)
        }
        elseif ($Method -ceq 'dp_staging_experiment') {
            $null=$shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlDpExperiment.ps1')).
                AddParameter('ReferenceOperationId',$ReferenceOperationId).AddParameter('Step',$ExperimentStep)
        }
        elseif ($Method -ceq 'verify_lab') {
            $null=$shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlDeployment.ps1')).
                AddParameter('Mode','VerifyLab').AddParameter('SourceOperationId',$SourceOperationId)
        }
        elseif ($Method -cin @('prepare_lab_replacement','replace_lab')) {
            $null = $shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlDeployment.ps1')).
                AddParameter('Mode', $(if ($Method -ceq 'replace_lab') { 'ReplaceLab' } else { 'PrepareLab' }))
            if ($Method -ceq 'replace_lab') { $null = $shell.AddParameter('PlanId',$PlanId) }
            else { $null = $shell.AddParameter('RetireVmIds',$RetireVmIds).AddParameter('Domain',$Domain).AddParameter('Prefix',$Prefix).AddParameter('SiteCode',$SiteCode).AddParameter('DeploymentProfile',$DeploymentProfile) }
        }
        elseif ($Method -ceq 'deploy_pki_test_domain') {
            $null=$shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlDeployment.ps1')).
                AddParameter('Mode','PkiTestDomain').AddParameter('Domain',$Domain).AddParameter('Prefix',$Prefix).
                AddParameter('Network',$Network).AddParameter('KeyLength',$KeyLength)
        }
        elseif ($Method -ceq 'deploy_domain_member') {
            $null = $shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlDeployment.ps1')).
                AddParameter('Domain', $Domain).AddParameter('ComputerName', $ComputerName)
            if ($ResumeOperationId -ne [guid]::Empty) { $null = $shell.AddParameter('ResumeOperationId', $ResumeOperationId) }
        }
        else {
            $null = $shell.AddCommand((Join-Path $State.PackagePath 'Invoke-ControlOperation.ps1')).
                AddParameter('Action', $Method).AddParameter('VmId', $VmId)
            if ($Method -ceq 'delete_vm') { $null = $shell.AddParameter('CreationOperationId', $CreationOperationId) }
        }
        $null = $shell.AddParameter('RequestId', $OperationId).AddParameter('ClientSid', $State.ClientSid).AddParameter('PackageHash', $State.PackageHash)
        $async = $shell.BeginInvoke()
        return [pscustomobject]@{ Id = $OperationId.ToString('D'); Shell = $shell; Async = $async }
    }
    catch { $shell.Dispose(); throw }
}

function Stop-MemLabsControlWorker {
    param([Parameter(Mandatory)]$State)

    $operation = { $State.Stopping = $true }.GetNewClosure()
    $postcondition = { [bool]($State.Stopping -and $null -eq $State.Active) }.GetNewClosure()
    $diagnostics = { [pscustomobject]@{ stopping = $State.Stopping; busy = $null -ne $State.Active } }.GetNewClosure()
    $result = & (Join-Path $State.PackagePath 'Invoke-MemLabsLiveOperation.ps1') `
        -Mode Mutate -Intent 'Stop the explicitly requested idle Copilot Control worker' `
        -CoordinationScope ControlLifecycle -TargetType HostResource -Target @('MemLabs:CopilotControl', "Owner:$($State.ClientSid)") `
        -Operation $operation -Postcondition $postcondition -FailureDiagnostics $diagnostics
    return [pscustomobject]@{ state = 'Stopping'; journalOperationId = $result.OperationId }
}

function Get-MemLabsControlOperationProgress {
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][guid]$OperationId)

    $paths = Get-MemLabsControlPaths -ClientSid $State.ClientSid
    $progressPath = Join-Path $paths.RuntimeRoot ("Deployments\$($OperationId.ToString('D'))\progress.json")
    if (Test-Path -LiteralPath $progressPath) {
        return (Get-Content -LiteralPath $progressPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop)
    }
    return $null
}

function Invoke-MemLabsControlDispatch {
    param([Parameter(Mandatory)]$State, [Parameter(Mandatory)][string]$Method, [Collections.IDictionary]$Arguments = @{})

    Assert-MemLabsControlArguments -Method $Method -Arguments $Arguments
    switch -CaseSensitive ($Method) {
        'status' {
            $startedUtc = if ($State.Runtime.Contains('startFileTime')) {
                [datetime]::FromFileTimeUtc([long]$State.Runtime.startFileTime)
            }
            else { $null }
            $latest = if ($State.History.Count -gt 0) { $State.History[@($State.History.Keys)[-1]] } else { $null }
            $progress = if ($null -ne $State.Active) { Get-MemLabsControlOperationProgress -State $State -OperationId $State.Active.Id } else { $null }
            return [pscustomobject]@{
                state = $State.Runtime.state; version = '1.8.0'; packageHash = $State.PackageHash
                hostName = [Environment]::MachineName
                processId = $(if ($State.Runtime.Contains('pid')) { $State.Runtime.pid } else { $null })
                startedUtc = $(if ($startedUtc) { $startedUtc.ToString('o') } else { $null })
                uptimeSeconds = $(if ($startedUtc) { [long]([datetime]::UtcNow - $startedUtc).TotalSeconds } else { $null })
                activeOperation = $State.Runtime.activeOperation
                progress = $progress
                lastOperation = $latest
                lastMcpActivity = $(if ($State.Runtime.Contains('lastMcpActivity')) { $State.Runtime.lastMcpActivity } else { $null })
                requestCount = $(if ($State.Runtime.Contains('requestCount')) { $State.Runtime.requestCount } else { 0 })
                capabilities = @('inventory', 'start_vm', 'stop_vm', 'operation', 'deploy_domain_member', 'delete_vm', 'diagnostics', 'prepare_lab_replacement', 'replace_lab', 'verify_lab', 'dp_staging_experiment') +
                    $(if ($State.Runtime.Contains('guestCommandsSupported') -and $State.Runtime.guestCommandsSupported) { @('run_vm_command') } else { @() }) +
                    $(if ($State.Runtime.Contains('checkpointSetsSupported') -and $State.Runtime.checkpointSetsSupported) { @('vm_checkpoint_set') } else { @() }) +
                    $(if ($State.Runtime.Contains('pkiTestDomainSupported') -and $State.Runtime.pkiTestDomainSupported) { @('deploy_pki_test_domain') } else { @() })
                deploymentSupported = $(if ($State.Runtime.Contains('deploymentSupported')) { $State.Runtime.deploymentSupported } else { $false })
            }
        }
        'shutdown' {
            if ($null -ne $State.Active) { throw 'Control is busy; shutdown will not interrupt an active operation.' }
            return (Stop-MemLabsControlWorker -State $State)
        }
        'operation' {
            $operationId = ([guid]$Arguments.operationId).ToString('D')
            if ($null -ne $State.Active -and $State.Active.Id -eq $operationId) {
                $progress = Get-MemLabsControlOperationProgress -State $State -OperationId $operationId
                return [pscustomobject]@{ operationId = $operationId; state = 'Running'; progress = $progress }
            }
            if ($State.History.Contains($operationId)) { return $State.History[$operationId] }
            if ($State.Runtime.Contains('dpExperimentSupported') -and $State.Runtime.dpExperimentSupported) {
                $retained=Get-MemLabsControlRetainedDpOperation -ClientSid $State.ClientSid -OperationId $operationId
                if ($null -ne $retained) { return $retained }
            }
            throw 'Operation is unknown or no longer retained; consult the protected Live Ops journal.'
        }
        'diagnostics' {
            $limit = if ($Arguments.Contains('limit')) { [int]$Arguments.limit } else { 10 }
            return (Get-MemLabsControlOperationDiagnostics -State $State -OperationId $Arguments.operationId -Limit $limit)
        }
        'inventory' {
            if ($null -ne $State.Active) { throw 'Control is busy. Query status or the current operation before listing VMs.' }
            $offset = if ($Arguments.Contains('offset')) { [int]$Arguments.offset } else { 0 }
            $limit = if ($Arguments.Contains('limit')) { [int]$Arguments.limit } else { 50 }
            $vms = @(Get-VM -ErrorAction Stop | Sort-Object Name, Id)
            $page = @($vms | Select-Object -Skip $offset -First $limit | ForEach-Object {
                    [pscustomobject]@{ vmId = $_.Id.ToString('D'); name = $_.Name; state = "$($_.State)"; memoryAssignedBytes = $_.MemoryAssigned; cpuUsage = $_.CPUUsage }
                })
            return [pscustomobject]@{ items = $page; total = $vms.Count; nextOffset = $(if ($offset + $page.Count -lt $vms.Count) { $offset + $page.Count } else { $null }) }
        }
        'vm_checkpoint_set' {
            if ($null -ne $State.Active) {throw 'Control is busy; no checkpoint operation was queued.'}
            if (-not $State.Runtime.Contains('checkpointSetsSupported') -or -not $State.Runtime.checkpointSetsSupported) {
                throw 'Checkpoint sets require an explicit protected-worker upgrade; no elevation fallback was attempted.'
            }
            $operationId=[guid]::NewGuid()
            $State.Active=New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId -CheckpointRequest $Arguments
            $State.Runtime.state='Busy'
            $State.Runtime.activeOperation=[pscustomobject]@{operationId=$operationId.ToString('D');action=$Method;checkpointAction=$Arguments.action}
            return [pscustomobject]@{operationId=$operationId.ToString('D');state='Running'
                checkpointSetId=$(if ($Arguments.action -ceq 'Create') {$operationId.ToString('D')} else {$Arguments.checkpointSetId})}
        }
        'run_vm_command' {
            if ($null -ne $State.Active) { throw 'Control is busy; no additional guest command was queued.' }
            if (-not $State.Runtime.Contains('guestCommandsSupported') -or -not $State.Runtime.guestCommandsSupported) {
                throw 'This worker does not support guest commands. Arrange an explicit protected-worker upgrade; no UAC fallback or worker restart was attempted.'
            }
            $vmId = [guid]$Arguments.vmId
            $vm = Get-VM -Id $vmId -ErrorAction Stop
            if ("$($vm.State)" -ne 'Running') { throw 'Guest PowerShell Direct requires a Running VM; power operations are separate.' }
            $operationId = [guid]::NewGuid()
            $State.Active = New-MemLabsControlOperationJob -State $State -Method $Method -VmId $vmId `
                -OperationId $operationId -GuestRequest $Arguments
            $State.Runtime.state = 'Busy'
            $State.Runtime.activeOperation = [pscustomobject]@{
                operationId=$operationId.ToString('D'); action=$Method; vmId=$vmId.ToString('D'); vmName=$vm.Name
            }
            return [pscustomobject]@{operationId=$operationId.ToString('D'); state='Running'; vmId=$vmId.ToString('D'); vmName=$vm.Name}
        }
        'deploy_pki_test_domain' {
            if ($null -ne $State.Active) { throw 'Control is busy; no PKI deployment was queued.' }
            if (-not $State.Runtime.Contains('pkiTestDomainSupported') -or -not $State.Runtime.pkiTestDomainSupported -or
                -not $State.Runtime.Contains('deploymentSupported') -or -not $State.Runtime.deploymentSupported) {
                throw 'Non-destructive PKI test domains require an explicit protected-worker upgrade; no fallback or replacement was attempted.'
            }
            $operationId=[guid]::NewGuid()
            $State.Active=New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId `
                -Domain $Arguments.domain -Prefix $Arguments.prefix -Network $Arguments.network -KeyLength $Arguments.keyLength
            $State.Runtime.state='Busy'
            $State.Runtime.activeOperation=[pscustomobject]@{
                operationId=$operationId.ToString('D');action=$Method;domain=$Arguments.domain;vmName='Two-VM PKI test domain'
            }
            return [pscustomobject]@{operationId=$operationId.ToString('D');state='Running';domain=$Arguments.domain;keyLength=$Arguments.keyLength}
        }
        'deploy_domain_member' {
            if ($null -ne $State.Active) { throw 'Control is busy; no additional deployment was queued.' }
            if (-not $State.Runtime.Contains('deploymentSupported') -or -not $State.Runtime.deploymentSupported) {
                throw 'The worker has no approved deployment release. Stop it and Start the updated control package before deploying.'
            }
            $resumeId = if ($Arguments.Contains('resumeOperationId')) { [guid]$Arguments.resumeOperationId } else { [guid]::Empty }
            $plan = Get-MemLabsControlDomainMemberPlan -Domain $Arguments.domain -Name $Arguments.computerName `
                -ClientSid $State.ClientSid -ResumeOperationId $resumeId
            $operationId = [guid]::NewGuid()
            $State.Active = New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId `
                -Domain $Arguments.domain -ComputerName $Arguments.computerName -ResumeOperationId $resumeId
            $State.Runtime.state = 'Busy'
            $State.Runtime.activeOperation = [pscustomobject]@{
                operationId = $operationId.ToString('D'); action = $Method; vmName = $plan.Name
                domain = $plan.Domain; startedUtc = [datetime]::UtcNow.ToString('o')
                resumeOperationId = $(if ($resumeId -ne [guid]::Empty) { $resumeId.ToString('D') } else { $null })
            }
            return [pscustomobject]@{ operationId = $operationId.ToString('D'); state = 'Running'; vmName = $plan.Name; domain = $plan.Domain }
        }
        { $_ -cin @('prepare_lab_replacement','replace_lab') } {
            if ($null -ne $State.Active) { throw 'Control is busy; no lab preparation/replacement was queued.' }
            if (-not $State.Runtime.Contains('deploymentSupported') -or -not $State.Runtime.deploymentSupported) { throw 'Start the approved deployment worker before preparing a lab replacement.' }
            $operationId = [guid]::NewGuid()
            if ($Method -ceq 'prepare_lab_replacement') {
                $selectedLabProfile=if ($Arguments.Contains('profile')) { $Arguments.profile } else { 'StandalonePki2609' }
                $State.Active = New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId `
                    -RetireVmIds $Arguments.retireVmIds -Domain $Arguments.domain -Prefix $Arguments.prefix -SiteCode $Arguments.siteCode `
                    -DeploymentProfile $selectedLabProfile
                $domain = $Arguments.domain
            }
            else {
                $prepared = Read-MemLabsControlLabPlan -ClientSid $State.ClientSid -PlanId $Arguments.planId -PackageHash $State.PackageHash
                $selectedLabProfile=$prepared.Profile
                $domain = $prepared.Configuration.vmOptions.domainName
                $State.Active = New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId -PlanId $Arguments.planId
            }
            $State.Runtime.state = 'Busy'
            $State.Runtime.activeOperation = [pscustomobject]@{
                operationId=$operationId.ToString('D');action=$Method;domain=$domain
                vmName=(Get-MemLabsControlLabProfileDefinition -DeploymentProfile $selectedLabProfile).Label;profile=$selectedLabProfile
            }
            return [pscustomobject]@{operationId=$operationId.ToString('D');state='Running';domain=$domain;profile=$selectedLabProfile}
        }
        'verify_lab' {
            if ($null -ne $State.Active) { throw 'Control is busy; no existing-lab verification was queued.' }
            if (-not $State.Runtime.Contains('deploymentSupported') -or -not $State.Runtime.deploymentSupported) { throw 'Start the approved deployment worker before verifying an existing lab.' }
            $retained=Get-MemLabsControlRetainedDpLabPlan -ClientSid $State.ClientSid -SourceOperationId $Arguments.sourceOperationId
            $operationId=[guid]::NewGuid()
            $State.Active=New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId -SourceOperationId $Arguments.sourceOperationId
            $State.Runtime.state='Busy'
            $State.Runtime.activeOperation=[pscustomobject]@{
                operationId=$operationId.ToString('D');action=$Method;sourceOperationId=$Arguments.sourceOperationId
                domain=$retained.Plan.Configuration.vmOptions.domainName;profile=$retained.Plan.Profile;vmName='Read-only retained DP lab verification'
            }
            return [pscustomobject]@{operationId=$operationId.ToString('D');state='Running';sourceOperationId=$Arguments.sourceOperationId;vmChangesPerformed=$false}
        }
        'dp_staging_experiment' {
            if ($null -ne $State.Active) { throw 'Control is busy; no DP experiment step was queued.' }
            if (-not $State.Runtime.Contains('dpExperimentSupported') -or -not $State.Runtime.dpExperimentSupported) {
                throw 'Explicitly start the updated protected worker before requesting a DP experiment.'
            }
            $operationId=[guid]::NewGuid()
            $State.Active=New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId `
                -ReferenceOperationId $Arguments.referenceOperationId -ExperimentStep $Arguments.step
            $State.Runtime.state='Busy'
            $State.Runtime.activeOperation=[pscustomobject]@{
                operationId=$operationId.ToString('D');action=$Method;referenceOperationId=$Arguments.referenceOperationId
                step=$Arguments.step;vmName='Guarded DP staging experiment'
            }
            return [pscustomobject]@{
                operationId=$operationId.ToString('D');state='Running';step=$Arguments.step
                referenceOperationId=$Arguments.referenceOperationId;fillerCapBytesPerFixture=2GB;payloadBytes=512MB
            }
        }
        'delete_vm' {
            if ($null -ne $State.Active) { throw 'Control is busy; no deletion was queued.' }
            $plan = Get-MemLabsControlDeletionPlan -ClientSid $State.ClientSid -VmId $Arguments.vmId -CreationOperationId $Arguments.creationOperationId
            $operationId = [guid]::NewGuid()
            $State.Active = New-MemLabsControlOperationJob -State $State -Method $Method -OperationId $operationId `
                -VmId $Arguments.vmId -CreationOperationId $Arguments.creationOperationId
            $State.Runtime.state = 'Busy'
            $State.Runtime.activeOperation = [pscustomobject]@{
                operationId = $operationId.ToString('D'); action = $Method; vmId = $Arguments.vmId
                vmName = $plan.Name; domain = $plan.Domain; creationOperationId = $Arguments.creationOperationId
            }
            return [pscustomobject]@{ operationId = $operationId.ToString('D'); state = 'Running'; vmName = $plan.Name }
        }
        { $_ -cin @('start_vm', 'stop_vm') } {
            if ($null -ne $State.Active) { throw 'Control is busy; no additional VM operation was queued.' }
            $vmId = [guid]$Arguments.vmId
            $null = Get-VM -Id $vmId -ErrorAction Stop
            $operationId = [guid]::NewGuid()
            $State.Active = New-MemLabsControlOperationJob -State $State -Method $Method -VmId $vmId -OperationId $operationId
            $State.Runtime.state = 'Busy'
            $State.Runtime.activeOperation = [pscustomobject]@{ operationId = $operationId.ToString('D'); action = $Method; vmId = $vmId.ToString('D') }
            return [pscustomobject]@{ operationId = $operationId.ToString('D'); state = 'Running' }
        }
    }
}

function Complete-MemLabsControlOperation {
    param([Parameter(Mandatory)]$State)

    if ($null -eq $State.Active -or -not $State.Active.Async.IsCompleted) { throw 'No completed control operation is available.' }
    $active = $State.Active
    try {
        $output = @($active.Shell.EndInvoke($active.Async))
        $validEnvelope=$output.Count -eq 1 -and $null -ne $output[0] -and $output[0].success -is [bool]
        $reportedFailure=$validEnvelope -and $output[0].success -eq $false -and $active.Shell.Streams.Error.Count -eq 0
        if (-not $validEnvelope -or $active.Shell.Streams.Error.Count -gt 0 -or ($active.Shell.HadErrors -and -not $reportedFailure)) {
            $errorText = @($active.Shell.Streams.Error | ForEach-Object { $_.Exception.Message }) -join '; '
            $types = @($output | ForEach-Object { $_.GetType().FullName }) -join ', '
            throw "Worker returned an invalid completion envelope ($($output.Count) records; types: $types). $errorText"
        }
        $completion = $output[0]
    }
    catch { $completion = [pscustomobject]@{ success = $false; operationId = $active.Id; error = $_.Exception.Message } }
    finally { $active.Shell.Dispose() }
    if ($State.Runtime.Contains('dpExperimentSupported') -and $State.Runtime.dpExperimentSupported -and
        $State.Runtime.activeOperation.action -ceq 'dp_staging_experiment') {
        $completion=Save-MemLabsControlDpTerminalOutcome -ClientSid $State.ClientSid -OperationId $active.Id -Completion $completion
    }
    $State.History[$active.Id] = [pscustomobject]@{
        operationId = $active.Id; state = $(if ($completion.success) { 'Succeeded' } else { 'Failed' }); result = $completion
    }
    while ($State.History.Count -gt 32) { $State.History.Remove(@($State.History.Keys)[0]) }
    $State.Active = $null
    $State.Runtime.activeOperation = $null
    $State.Runtime.state = 'Ready'
    return $State.History[$active.Id]
}

function Test-MemLabsControlWorkerAlive {
    param([Parameter(Mandatory)][Collections.IDictionary]$Runtime)

    $workerId = 0
    $started = 0L
    if (-not [int]::TryParse([string]$Runtime.pid, [ref]$workerId) -or $workerId -le 0 -or
        -not [long]::TryParse([string]$Runtime.startFileTime, [ref]$started) -or $started -le 0) {
        throw 'The protected worker record has an invalid process identity. Choose Diagnostics; it was not treated as stopped.'
    }
    try { $process = [Diagnostics.Process]::GetProcessById($workerId) }
    catch [ArgumentException] { return $false }
    try {
        if ($process.HasExited) { return $false }
        return [bool]($process.StartTime.ToUniversalTime().ToFileTimeUtc() -eq $started)
    }
    finally { $process.Dispose() }
}

function Get-MemLabsControlRuntime {
    param([string]$ClientSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)

    $paths = Get-MemLabsControlPaths -ClientSid $ClientSid
    if (-not (Test-Path -LiteralPath $paths.RuntimeFile)) { return $null }
    Assert-MemLabsControlProtectedPath -Path $paths.RuntimeFile -Boundary $paths.DataRoot
    $runtime = Get-Content -LiteralPath $paths.RuntimeFile -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($runtime.ownerSid -cne $ClientSid -or $runtime.pipeName -cne $paths.PipeName) { throw 'The protected runtime record belongs to a different endpoint.' }
    if ($runtime.state -eq 'Stopped') { return $null }
    if (-not (Test-MemLabsControlWorkerAlive -Runtime $runtime)) { return $null }
    Assert-MemLabsControlPackage -Path $runtime.packagePath -Hash $runtime.packageHash -AllowCompatibleRelease
    return $runtime
}

function Get-MemLabsControlFailure {
    param([Parameter(Mandatory)][Exception]$Exception, [string]$Phase = 'Startup', [string]$DetailsPath = '')

    if ($Exception.Data.Contains('ControlFailure')) { return $Exception.Data['ControlFailure'] }
    $cause = $Exception
    while ($cause.InnerException) { $cause = $cause.InnerException }
    if ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 1223) {
        return @{
            code = 'ElevationCancelled'
            message = 'Windows elevation was canceled; no new control worker was started.'
            remediation = 'Choose Retry only when you are ready to approve the Windows prompt, or choose Back to leave control stopped.'
            phase = 'Elevation'
            detailsPath = ''
            operationId = ''
            conflictingProcessIds = @()
            automaticRetry = $false
        }
    }
    $code = [string]$Exception.Data['FailureReason']
    $message = [string]$Exception.Data['SafeMessage']
    $remediation = [string]$Exception.Data['Remediation']
    if (-not $code) { $code = if ($Phase -ceq 'Request') { 'RequestFailed' } else { 'StartupFailed' } }
    if (-not $message) { $message = $Exception.Message }
    if (-not $remediation) {
        $remediation = if ($Phase -ceq 'Request') {
            'Check worker status, memlabs_get_operation and memlabs_get_diagnostics for the exact accepted operation ID; never replay an uncertain mutation. After client updates, reconnect only the unelevated MCP adapter. Ordinary requests never start, elevate or restart the worker. Installing changed privileged operations is separate explicit administrator maintenance.'
        }
        else { 'Choose Diagnostics for the saved startup result. Correct the reported cause, then choose Retry; Back returns without changing VMs.' }
    }
    return @{
        code = $code
        message = $message
        remediation = $remediation
        phase = $Phase
        detailsPath = $DetailsPath
        operationId = [string]$Exception.Data['OperationId']
        conflictingProcessIds = @($Exception.Data['ConflictingProcessIds'] | Where-Object { $null -ne $_ })
        automaticRetry = $false
    }
}

function Invoke-MemLabsControlPipeExchange {
    param([Parameter(Mandatory)]$Paths, [Parameter(Mandatory)]$Runtime, [Parameter(Mandatory)][string]$Request, [int]$TimeoutMilliseconds)

    return [MemLabs.Control.Transport]::Exchange($Paths.PipeName, $Request, $Runtime.pid, [long]$Runtime.startFileTime, $Paths.PowerShell, $TimeoutMilliseconds)
}

function Invoke-MemLabsControlRequest {
    param([Parameter(Mandatory)][string]$Method, [Collections.IDictionary]$Arguments = @{},
        [ValidateRange(100, 15000)][int]$TimeoutMilliseconds = 5000,
        [ValidateSet('Local', 'MCP')][string]$ClientType = 'Local')

    Assert-MemLabsControlArguments -Method $Method -Arguments $Arguments
    $paths = Get-MemLabsControlPaths
    $runtime = Get-MemLabsControlRuntime
    if ($null -eq $runtime) {
        if ($Method -eq 'status') { return [pscustomobject]@{ state = 'Stopped'; message = 'Start Copilot/MCP Control from MemLabs Tools or Start-Control.ps1.' } }
        throw 'MemLabs Copilot Control is stopped. Start it explicitly; this client never elevates itself.'
    }
    if ($Method -ceq 'run_vm_command' -and (-not $runtime.Contains('guestCommandsSupported') -or -not $runtime.guestCommandsSupported)) {
        throw 'This protected worker requires an explicit upgrade for guest commands. No elevation, restart or direct-command fallback was attempted.'
    }
    if ($Method -ceq 'vm_checkpoint_set' -and (-not $runtime.Contains('checkpointSetsSupported') -or -not $runtime.checkpointSetsSupported)) {
        throw 'Checkpoint sets require an explicit protected-worker upgrade. No UAC or direct-command fallback was attempted.'
    }
    if ($Method -ceq 'deploy_pki_test_domain' -and (-not $runtime.Contains('pkiTestDomainSupported') -or -not $runtime.pkiTestDomainSupported)) {
        throw 'Non-destructive PKI test domains require an explicit protected-worker upgrade. No elevation or replacement fallback was attempted.'
    }
    Initialize-MemLabsControlTransport
    $id = [guid]::NewGuid().ToString('D')
    $envelope = @{ version = 1; id = $id; method = $Method; arguments = $Arguments }
    if ($runtime.Contains('protocolFeatures') -and $runtime.protocolFeatures -ccontains 'clientType') { $envelope.clientType = $ClientType }
    $request = $envelope | ConvertTo-Json -Depth 8 -Compress
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $text = Invoke-MemLabsControlPipeExchange -Paths $paths -Runtime $runtime -Request $request -TimeoutMilliseconds $TimeoutMilliseconds
            break
        }
        catch {
            $cause = $_.Exception
            while ($cause -is [Management.Automation.MethodInvocationException] -and $cause.InnerException) { $cause = $cause.InnerException }
            $transient = $cause -is [TimeoutException] -or $cause -is [IO.EndOfStreamException] -or
                ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -in @(2, 109, 231, 232, 233)) -or
                ($cause -is [IO.IOException] -and $cause -isnot [IO.InvalidDataException] -and ($cause.HResult -band 0xFFFF) -in @(109, 231, 232, 233))
            if ($Method -cnotin @('status', 'inventory', 'operation', 'diagnostics') -or -not $transient -or $attempt -eq 3) { throw }
            Start-Sleep -Milliseconds (100 * $attempt)
        }
    }
    $response = $text | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    if ($response.id -cne $id -or $response.version -ne 1) { throw 'Control response does not match the request.' }
    if ($response.ok -isnot [bool] -or -not $response.ok) {
        $exception = [InvalidOperationException]::new("MemLabs control request failed: $($response.error)")
        if ($response.Contains('failure')) { $exception.Data['ControlFailure'] = $response.failure }
        throw $exception
    }
    return [pscustomobject]$response.result
}

function New-MemLabsControlBootstrap {
    param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)][string]$ClientSid, [Parameter(Mandatory)][guid]$AttemptId,
        [Collections.IDictionary]$DeploymentArchive)

    $common = @($Package.Files | Where-Object Name -eq 'Common.Control.ps1')[0]
    $installer = @($Package.Files | Where-Object Name -eq 'Install-Control.ps1')[0]
    $commonBytes = [IO.File]::ReadAllBytes($common.Path)
    $installerBytes = [IO.File]::ReadAllBytes($installer.Path)
    foreach ($entry in @(
            @{ Bytes = $commonBytes; Hash = $common.Hash },
            @{ Bytes = $installerBytes; Hash = $installer.Hash }
        )) {
        if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($entry.Bytes)) -cne $entry.Hash) {
            throw 'Bootstrap source changed before elevation was requested.'
        }
    }
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput([Text.Encoding]::UTF8.GetString($commonBytes), [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw $errors[0] }
    $helperNames = @(
        'Get-MemLabsControlPaths', 'Assert-MemLabsControlNoReparsePoint', 'Assert-MemLabsControlProtectedPath',
        'New-MemLabsControlProtectedDirectory', 'Write-MemLabsControlJson', 'Assert-MemLabsControlPackage',
        'Test-MemLabsControlWorkerAlive', 'Get-MemLabsControlFailure'
    )
    $helpers = foreach ($name in $helperNames) {
        $node = $ast.Find({
                param($candidate)
                $candidate -is [Management.Automation.Language.FunctionDefinitionAst] -and $candidate.Name -eq $name
            }, $true)
        if ($null -eq $node) { throw "Required bootstrap helper is missing: $name" }
        $node.Extent.Text
    }
    $bundle = @{
        helpers = $helpers -join "`n"
        installer = [Text.Encoding]::UTF8.GetString($installerBytes)
        payload = @{
            clientSid = $ClientSid; hash = $Package.Hash; attemptId = $AttemptId.ToString('D')
            files = @($Package.Files | Select-Object Name, Path, Hash)
            deploymentHash = $Package.Deployment.Hash
            deployment = $DeploymentArchive
        }
    } | ConvertTo-Json -Depth 10 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($bundle)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    $stream = [IO.MemoryStream]::new()
    try {
        $zip = [IO.Compression.BrotliStream]::new($stream, [IO.Compression.CompressionLevel]::SmallestSize, $true)
        try { $zip.Write($bytes, 0, $bytes.Length) }
        finally { $zip.Dispose() }
        $compressed = [Convert]::ToBase64String($stream.ToArray())
    }
    finally { $stream.Dispose() }
    $loader = @'
$ErrorActionPreference = 'Stop'
$oldPath = $env:PATH
$oldModules = $env:PSModulePath
try {
    $system = [Environment]::GetFolderPath('System')
    $env:PATH = $system + ';' + [Environment]::GetFolderPath('Windows')
    $env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules') + ';' +
        [IO.Path]::Combine($system, 'WindowsPowerShell\v1.0\Modules') + ';' +
        [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell\Modules')
    $source = [IO.MemoryStream]::new([Convert]::FromBase64String('__COMPRESSED__'))
    $target = [IO.MemoryStream]::new()
    try {
        $zip = [IO.Compression.BrotliStream]::new($source, [IO.Compression.CompressionMode]::Decompress)
        try { $zip.CopyTo($target) } finally { $zip.Dispose() }
        $bytes = $target.ToArray()
    }
    finally { $source.Dispose(); $target.Dispose() }
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -cne '__HASH__') {
        throw 'The frozen bootstrap payload failed integrity verification.'
    }
    $bundle = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json -AsHashtable -Depth 16 -ErrorAction Stop
    . ([scriptblock]::Create($bundle.helpers))
    $paths = Get-MemLabsControlPaths -ClientSid $bundle.payload.clientSid
    New-MemLabsControlProtectedDirectory -Path $paths.DataRoot
    New-MemLabsControlProtectedDirectory -Path $paths.RuntimeRoot
    $attempt = ([guid]$bundle.payload.attemptId).ToString('D')
    $resultPath = [IO.Path]::Combine($paths.RuntimeRoot, "install-$attempt.json")
    Write-MemLabsControlJson -Path $resultPath -Value @{ attemptId = $attempt; success = $false; state = 'Installing' }
    try {
        & ([scriptblock]::Create($bundle.installer)) -Payload ($bundle.payload | ConvertTo-Json -Depth 10 -Compress)
    }
    catch {
        $failure = Get-MemLabsControlFailure -Exception $_.Exception -DetailsPath $resultPath
        $failure.message = 'Copilot Control could not start: ' + $failure.message
        Write-MemLabsControlJson -Path $resultPath -Value @{
            attemptId = $attempt; success = $false; state = 'Failed'; error = $failure.message; failure = $failure
        }
        throw
    }
}
finally { $env:PATH = $oldPath; $env:PSModulePath = $oldModules }
'@
    $loader=$loader -replace '(?m)^[ \t]+',''
    return $loader.Replace('__COMPRESSED__', $compressed).Replace('__HASH__', $hash)
}

function Add-MemLabsControlMcpConfiguration {
    param([Parameter(Mandatory)][string]$RepositoryRoot, [Parameter(Mandatory)][string]$AdapterPath)

    Initialize-MemLabsControlTransport
    $paths = Get-MemLabsControlPaths
    $entry = [ordered]@{
        type = 'stdio'
        command = $paths.PowerShell
        args = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $AdapterPath)
    }
    $results = @()
    foreach ($configuration in @(
            @{ Path = Join-Path $RepositoryRoot '.vscode\mcp.json'; Map = 'servers' },
            @{ Path = Join-Path $RepositoryRoot '.mcp.json'; Map = 'mcpServers' }
        )) {
        $path = $configuration.Path
        Assert-MemLabsControlNoReparsePoint -Path $path
        $directory = Split-Path -Parent $path
        $null = New-Item -Path $directory -ItemType Directory -Force -ErrorAction Stop
        $exists = Test-Path -LiteralPath $path
        $mode = if ($exists) { [IO.FileMode]::Open } else { [IO.FileMode]::CreateNew }
        $stream = [IO.File]::Open($path, $mode, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $originalBytes = $null
        $writeStarted = $false
        $completed = $false
        try {
            if ($stream.Length -gt 2MB) { throw "MCP configuration exceeds the 2 MiB registration limit: '$path'." }
            $originalBytes = [byte[]]::new($stream.Length)
            $stream.ReadExactly($originalBytes)
            $memory = [IO.MemoryStream]::new($originalBytes)
            $reader = [IO.StreamReader]::new($memory, [Text.UTF8Encoding]::new($false, $true), $true)
            try {
                $original = if ($exists) { $reader.ReadToEnd() } else { '{}' }
                $encoding = $reader.CurrentEncoding
            }
            finally { $reader.Dispose(); $memory.Dispose() }
            $json = $original | ConvertFrom-Json -AsHashtable -Depth 40 -ErrorAction Stop
            if ($json -isnot [Collections.IDictionary]) { throw "MCP configuration is not an object: '$path'." }
            if ($json.Contains($configuration.Map)) {
                $servers = $json[$configuration.Map]
                if ($servers -isnot [Collections.IDictionary]) { throw "MCP server collection is not an object: '$path'." }
                if ($servers.Contains('memlabs')) {
                    $existing = $servers.memlabs
                    if ($existing -isnot [Collections.IDictionary] -or $existing.command -cne $entry.command -or
                        ($existing.args | ConvertTo-Json -Compress) -cne ($entry.args | ConvertTo-Json -Compress) -or $existing.type -cne 'stdio') {
                        throw "An existing 'memlabs' MCP entry differs in '$path'; it was not overwritten. Update it explicitly to the newly installed adapter."
                    }
                    $results += [pscustomobject]@{ Path = $path; Added = $false }
                    $completed = $true
                    continue
                }
            }
            $updated = [MemLabs.Control.Transport]::AddJsonEntry($original, $configuration.Map, 'memlabs', ($entry | ConvertTo-Json -Depth 6 -Compress))
            if ($exists) {
                $backup = $path + '.memlabs-control.bak'
                if (Test-Path -LiteralPath $backup) { $backup = $path + '.memlabs-control-' + [guid]::NewGuid().ToString('N') + '.bak' }
                $security = [IO.FileSystemAclExtensions]::GetAccessControl($stream)
                $backupStream = [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($backup), [IO.FileMode]::CreateNew,
                    [Security.AccessControl.FileSystemRights]::FullControl, [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $security)
                try { $backupStream.Write($originalBytes, 0, $originalBytes.Length); $backupStream.Flush($true) }
                finally { $backupStream.Dispose() }
            }
            $preamble = $encoding.GetPreamble()
            $updatedBytes = $encoding.GetBytes($updated)
            $writeStarted = $true
            $stream.Position = 0
            $stream.SetLength(0)
            $stream.Write($preamble, 0, $preamble.Length)
            $stream.Write($updatedBytes, 0, $updatedBytes.Length)
            $stream.Flush($true)
            $completed = $true
            $results += [pscustomobject]@{ Path = $path; Added = $true }
        }
        catch {
            if ($exists -and $writeStarted) {
                $updateError = $_
                try {
                    $stream.Position = 0
                    $stream.SetLength(0)
                    $stream.Write($originalBytes, 0, $originalBytes.Length)
                    $stream.Flush($true)
                }
                catch { throw [AggregateException]::new("MCP update and restoration both failed for '$path'. Its backup must be restored.", @($updateError.Exception, $_.Exception)) }
            }
            throw
        }
        finally {
            $stream.Dispose()
            if (-not $exists -and -not $completed -and [IO.File]::Exists($path)) { [IO.File]::Delete($path) }
        }
    }
    return $results
}
