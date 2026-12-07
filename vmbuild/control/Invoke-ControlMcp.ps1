#requires -Version 7.4
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false, $true)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'Common.Control.ps1')
Initialize-MemLabsControlTransport

$adapterLog = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'MemLabs\CopilotControl\adapter.jsonl'
$adapterMutexName = 'Global\' + (Get-MemLabsControlPaths).PipeName + '-AdapterLog'
function Write-ControlAdapterTrace {
    param([string]$EventName, [string]$Method = '', $RequestId = $null)
    try {
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $adapterLog))
        $safeId = if ($RequestId -is [string]) { '<string>' } else { $RequestId }
        $safeMethod = if ($Method -cmatch '^[A-Za-z0-9._/-]{1,80}$') { $Method } else { '<unknown>' }
        $record = @{ timeUtc = [datetime]::UtcNow.ToString('o'); pid = $PID; event = $EventName; method = $safeMethod; requestId = $safeId }
        $line = ($record | ConvertTo-Json -Compress) + [Environment]::NewLine
        $traceMutex = [Threading.Mutex]::new($false, $adapterMutexName)
        $traceLocked = $false
        try {
            try { $traceLocked = $traceMutex.WaitOne([TimeSpan]::FromSeconds(2)) }
            catch [Threading.AbandonedMutexException] { $traceLocked = $true }
            if (-not $traceLocked) { throw 'Timed out waiting for the account-scoped MCP adapter trace lock.' }
            for ($attempt=1; $attempt -le 3; $attempt++) {
                try {
                    [IO.File]::AppendAllText($adapterLog, $line, [Text.UTF8Encoding]::new($false))
                    break
                }
                catch [IO.IOException] {
                    if ($attempt -eq 3) { throw }
                    [Threading.Thread]::Sleep(10 * $attempt)
                }
            }
        }
        finally {
            try { if ($traceLocked) { $traceMutex.ReleaseMutex() } }
            finally { $traceMutex.Dispose() }
        }
    }
    catch { [Console]::Error.WriteLine("MCP adapter diagnostics could not be written: $($_.Exception.Message)") }
}
Write-ControlAdapterTrace -EventName 'Started'

function Get-ControlMcpTools {
    $emptySchema = @{ type = 'object'; properties = @{}; additionalProperties = $false }
    $vmSchema = @{
        type = 'object'; properties = @{ vmId = @{ type = 'string'; format = 'uuid'; description = 'Exact local VM ID returned by memlabs_list_vms.' } }
        required = @('vmId'); additionalProperties = $false
    }
    @(
        @{
            name = 'memlabs_status'; description = 'Read the explicitly started MemLabs worker status. Never elevates or starts the worker.'
            inputSchema = $emptySchema; annotations = @{ readOnlyHint = $true; openWorldHint = $false }
        },
        @{
            name = 'memlabs_list_vms'; description = 'List local Hyper-V VM IDs and states without exposing guest credentials or VM notes.'
            inputSchema = @{ type = 'object'; properties = @{ offset = @{ type = 'integer'; minimum = 0 }; limit = @{ type = 'integer'; minimum = 1; maximum = 100 } }; additionalProperties = $false }
            annotations = @{ readOnlyHint = $true; openWorldHint = $false }
        },
        @{
            name = 'memlabs_start_vm'; description = 'Start one Off local VM by exact ID. Returns an operation ID; query memlabs_get_operation for the verified result.'
            inputSchema = $vmSchema; annotations = @{ readOnlyHint = $false; destructiveHint = $false; openWorldHint = $false }
        },
        @{
            name = 'memlabs_stop_vm'; description = 'Request a graceful shutdown of one Running VM after user confirmation. Never force-powers off, deletes, or removes a domain.'
            inputSchema = @{
                type = 'object'; properties = @{ vmId = @{ type = 'string'; format = 'uuid' }; confirm = @{ type = 'boolean'; const = $true } }
                required = @('vmId', 'confirm'); additionalProperties = $false
            }
            annotations = @{ readOnlyHint = $false; destructiveHint = $true; openWorldHint = $false }
        },
        @{
            name = 'memlabs_deploy_pki_test_domain'
            description = 'Create a NEW isolated two-VM Server 2025 PKI test domain (DC/enterprise CA plus domain member) with explicit RSA 3072 or 4096. Preserves every existing VM and keeps the shared DHCP appliance running. Requires an unused already-prepared internal 10.x.x.0 switch/scope; no network creation, DHCP rebuild, deletion, replacement or restore. Claims only its blank switch note under the host lease. Poll through Phase11 and real CA/template readback. Existing domains, names, storage and occupied networks are refused; failures retain new artifacts for diagnosis.'
            inputSchema = @{
                type='object';properties=@{
                    domain=@{type='string'}
                    prefix=@{type='string';pattern='^[A-Za-z][A-Za-z0-9-]{0,6}-$'}
                    network=@{type='string';description='Exact unused prepared 10.x.x.0 switch and DHCP scope, for example 10.220.205.0.'}
                    keyLength=@{type='integer';enum=@(3072,4096)}
                    confirm=@{type='boolean';const=$true}
                };required=@('domain','prefix','network','keyLength','confirm');additionalProperties=$false
            }
            annotations=@{readOnlyHint=$false;destructiveHint=$false;openWorldHint=$false}
        },
        @{
            name = 'memlabs_deploy_domain_member'
            description = 'Fully provision one NEW Server 2025 DomainMember in an existing MemLabs domain. Optionally resume only the exact retained VM proven created by a previous failed MCP operation, without rebuilding. Uses 4 GiB startup RAM, 2 CPUs and existing domain infrastructure. Poll for verified Phase 11/domain-join completion.'
            inputSchema = @{
                type = 'object'
                properties = @{
                    domain = @{ type = 'string'; description = 'Existing MemLabs DNS domain, such as adktest.lab.' }
                    computerName = @{ type = 'string'; pattern = '^[A-Za-z][A-Za-z0-9-]{0,14}$'; description = 'New unprefixed Windows computer name.' }
                    confirm = @{ type = 'boolean'; const = $true }
                    resumeOperationId = @{ type = 'string'; format = 'uuid'; description = 'Original failed new-VM MCP operation ID. The private configuration and ownership receipt must prove the exact retained VM identity; resumes from Phase 2 without rebuilding.' }
                }
                required = @('domain', 'computerName', 'confirm'); additionalProperties = $false
            }
            annotations = @{ readOnlyHint = $false; destructiveHint = $false; openWorldHint = $false }
        },
        @{
            name = 'memlabs_delete_vm'
            description = 'Permanently delete one Off MCP-created or administrator-approved Server 2025 domain member, including its exclusive disks and checkpoints. Requires its exact VM ID, original deployment operation ID and explicit confirmation. Refuses running VMs, DCs, infrastructure, shared storage, force-off and arbitrary paths. No backup or AD/DNS/ConfigMgr record cleanup.'
            inputSchema = @{
                type = 'object'
                properties = @{
                    vmId = @{ type = 'string'; format = 'uuid'; description = 'Exact current VM ID from inventory.' }
                    creationOperationId = @{ type = 'string'; format = 'uuid'; description = 'Original NEW-VM deployment operation ID, not a later resume or power operation.' }
                    confirm = @{ type = 'boolean'; const = $true; description = 'Explicit confirmation of permanent VM, private disk and checkpoint data loss.' }
                }
                required = @('vmId', 'creationOperationId', 'confirm'); additionalProperties = $false
            }
            annotations = @{ readOnlyHint = $false; destructiveHint = $true; openWorldHint = $false }
        },
        @{
            name = 'memlabs_get_diagnostics'
            description = 'Read bounded, redacted structured diagnostics for this account''s deployment or deletion operation, including retained private jobs after a worker restart. Never runs guest probes, repairs, arbitrary scripts or arbitrary file reads. Raw logs and credentials are not returned.'
            inputSchema = @{
                type = 'object'
                properties = @{
                    operationId = @{ type = 'string'; format = 'uuid' }
                    limit = @{ type = 'integer'; minimum = 1; maximum = 20; description = 'Maximum recent warning/error records; default 10.' }
                }
                required = @('operationId'); additionalProperties = $false
            }
            annotations = @{ readOnlyHint = $true; openWorldHint = $false }
        },
        @{
            name = 'memlabs_prepare_lab_replacement'
            description = 'Prepare, but DO NOT delete or stop VMs: validate one closed lab profile. Default StandalonePki2609 is DC/enterprise-CA + 2609 Primary/SQL2022/HTTPS MP/DP + Win11 client. DpStaging2509Http is a 9141-build-family HTTP primary/SQL2022 with its normal local DP and three fresh Server2025 remote-DP fixture VMs with dedicated F:2GiB/G:8GiB data disks; remote DP roles/pressure are not installed or run by this preparation. Requires exact IDs of every non-DHCP VM, including the complete retiring domain. Preserves Running DHCP and reuses the domain network. Pins private approved inputs and returns an expiring plan after full preflight and signed ISO-build measurement.'
            inputSchema = @{
                type='object'; properties=@{
                    retireVmIds=@{type='array';minItems=1;maxItems=16;uniqueItems=$true;items=@{type='string';format='uuid'}}
                    domain=@{type='string';description='New DNS domain, different from the retired domain.'}
                    prefix=@{type='string';pattern='^[A-Za-z][A-Za-z0-9-]{0,6}-$'}
                    siteCode=@{type='string';pattern='^[A-Z][A-Z0-9]{2}$'}
                    profile=@{type='string';enum=@('StandalonePki2609','DpStaging2509Http');description='Closed lab configuration; defaults to StandalonePki2609.'}
                }; required=@('retireVmIds','domain','prefix','siteCode');additionalProperties=$false
            }
            annotations=@{readOnlyHint=$false;destructiveHint=$false;openWorldHint=$false}
        },
        @{
            name = 'memlabs_replace_lab'
            description = 'IRREVERSIBLE: execute one prepared, unconsumed lab replacement after explicit confirmation of exact VM/disk/checkpoint loss and fresh-deployment recovery. Rechecks dependencies, inputs, resources and destinations before teardown. Graceful shutdown only, complete old domain removed, DHCP preserved. Teardown and provisioning each own the host lease; partial failures never roll back or replay deletion. Poll through Phase11 and profile-specific live verification. DP fixture profile verifies exact dedicated disks and an uninstalled remote-DP baseline; it does not fill disks or claim a reproduced issue.'
            inputSchema = @{
                type='object';properties=@{planId=@{type='string';format='uuid'};confirm=@{type='boolean';const=$true}}
                required=@('planId','confirm');additionalProperties=$false
            }
            annotations=@{readOnlyHint=$false;destructiveHint=$true;openWorldHint=$false}
        },
        @{
            name='memlabs_verify_lab'
            description='Read-only independent re-verification of an existing privately proven MCP-created DpStaging2509Http lab. Supply its original replacement operation ID, including one whose final observation failed. Checks historical inputs/configuration, exact private fixture receipts, Phase11, actual domain caller identity, active9141-family HTTP site/localMP/DP and dedicated non-OS fixture volumes. Never deploys, stops, deletes, repairs or grants permissions. Original operation history is unchanged; poll the new verification operation.'
            inputSchema=@{
                type='object';properties=@{sourceOperationId=@{type='string';format='uuid'}}
                required=@('sourceOperationId');additionalProperties=$false
            }
            annotations=@{readOnlyHint=$true;destructiveHint=$false;openWorldHint=$false}
        },
        @{
            name='memlabs_dp_staging_experiment'
            description='Execute ONE closed step on a privately verified existing DpStaging2509Http lab; never rebuild. Prepare references fresh verification. PrepareOwned recovers only successfully cleaned incomplete setup without previous payload/filler. MarkerPlacement references a fully cleaned original campaign and makes a one-shot child comparing absent/present owned F exclusion markers on A/B at 768MiB F free, with new512MiB files, fresh recovery and tracked cleanup. Inspect is read-only, including after cleanup. Other steps reference their experimentId. Confirmation bounds exact retained fixtures, <=2GiB aggregate real F-only filler, fixed placement/settings and private-ledger cleanup. No arbitrary scripts/paths/sizes, generated-list edits, share moves, checkpoint/restore or blind replay. All mutations hold the host lease through independent outcomes. Poll exact returned operation IDs.'
            inputSchema=@{
                type='object';properties=@{
                    referenceOperationId=@{type='string';format='uuid';description='Prepare: successful fresh verification operation ID. Other steps: original experimentId, including after a partial failure for Cleanup.'}
                    step=@{type='string';enum=@('Prepare','PrepareOwned','BaselineA','BaselineB','BaselineG','PressureA','RecoveryA','PressureB','RecoveryB','PressureG','RecoveryG','MarkerPlacement','Cleanup','Inspect')}
                    confirm=@{type='boolean';const=$true}
                };required=@('referenceOperationId','step','confirm');additionalProperties=$false
            }
            annotations=@{readOnlyHint=$false;destructiveHint=$true;openWorldHint=$false}
        },
        @{
            name='memlabs_vm_checkpoint_set'
            description='Create, restore or remove a privately owned OFFLINE checkpoint set for 1-16 exact local lab VMs. Create gracefully shuts down all targets, captures them Off, then restores original Running/Off states (DCs start first). Restore discards post-baseline changes and requires explicit loss/recovery; only this account''s worker-created exact set is eligible, never arbitrary existing checkpoints. Remove deletes only the set''s exact checkpoints, not children. All work and postconditions hold the shared host lease. Failures may leave VMs Off/partial checkpoints; inspect exact operation, never force power-off or replay blindly. No per-operation UAC.'
            inputSchema=@{
                type='object';properties=@{
                    action=@{type='string';enum=@('Create','Restore','Remove')}
                    vmIds=@{type='array';minItems=1;maxItems=16;uniqueItems=$true;items=@{type='string';format='uuid'}}
                    checkpointSetId=@{type='string';format='uuid'}
                    confirm=@{type='boolean';const=$true}
                    expectedLoss=@{type='string';minLength=1;maxLength=2048}
                    recoveryPath=@{type='string';minLength=1;maxLength=2048}
                };required=@('action','confirm');additionalProperties=$false
            }
            annotations=@{readOnlyHint=$false;destructiveHint=$true;openWorldHint=$false}
        },
        @{
            name='memlabs_run_vm_command'
            description='Execute PowerShell INSIDE one exact Running dedicated-lab VM through PowerShell Direct. Any agent can use it without elevating VS Code. Supports guest SQL, files, services, DSC and general guest administration; never executes submitted code on the host. Holds the host mutation lease through a separate guest postcondition returning exactly one Boolean true. Use explicit mode/confirmation and destructive loss/recovery. Scripts must complete synchronously; do not detach work or return secrets. Output is bounded text and truncation is explicit. Poll the returned operation ID. Requires an explicitly installed guest-capable worker, never UAC fallback.'
            inputSchema=@{
                type='object';properties=@{
                    vmId=@{type='string';format='uuid'}
                    script=@{type='string';minLength=1;maxLength=32768}
                    postcondition=@{type='string';minLength=1;maxLength=8192}
                    intent=@{type='string';minLength=1;maxLength=512}
                    mode=@{type='string';enum=@('Mutate','Destructive')}
                    expectedLoss=@{type='string';minLength=1;maxLength=2048}
                    recoveryPath=@{type='string';minLength=1;maxLength=2048}
                    timeoutSeconds=@{type='integer';minimum=1;maximum=1200}
                    confirm=@{type='boolean';const=$true}
                };required=@('vmId','script','postcondition','intent','mode','confirm');additionalProperties=$false
            }
            annotations=@{readOnlyHint=$false;destructiveHint=$true;openWorldHint=$false}
        },
        @{
            name = 'memlabs_get_operation'; description = 'Read a running or recently completed VM operation and its independently verified outcome.'
            inputSchema = @{
                type = 'object'; properties = @{ operationId = @{ type = 'string'; format = 'uuid' } }
                required = @('operationId'); additionalProperties = $false
            }
            annotations = @{ readOnlyHint = $true; openWorldHint = $false }
        }
    )
}

$initialized = $false
:mcpRequests while ($true) {
    $id = $null
    $notification = $false
    $errorCode = -32700
    try {
        $line = [MemLabs.Control.Transport]::ReadLine([Console]::In)
        if ($null -eq $line) { break }
        $request = $line | ConvertFrom-Json -AsHashtable -Depth 20 -ErrorAction Stop
        $errorCode = -32600
        if ($request -isnot [Collections.IDictionary] -or $request.jsonrpc -cne '2.0' -or $request.method -isnot [string]) {
            throw 'Expected a JSON-RPC 2.0 request object.'
        }
        $notification = -not $request.Contains('id')
        if (-not $notification) {
            if ($request.id -isnot [string] -and $request.id -isnot [long] -and $request.id -isnot [int]) { throw 'Request ID must be a string or integer.' }
            $id = $request.id
        }
        Write-ControlAdapterTrace -EventName 'Request' -Method $request.method -RequestId $id
        $parameters = if ($request.Contains('params')) { $request.params } else { @{} }
        $errorCode = -32602
        if ($parameters -isnot [Collections.IDictionary]) { throw 'Request parameters must be an object.' }
        $value = $null
        switch -CaseSensitive ($request.method) {
            'initialize' {
                if ($notification) { throw 'Initialization requires a request ID.' }
                Assert-MemLabsControlKeys -Object $parameters -Allowed @('protocolVersion', 'capabilities', 'clientInfo', '_meta') -Required @('protocolVersion', 'capabilities', 'clientInfo')
                if ($parameters.protocolVersion -isnot [string] -or $parameters.capabilities -isnot [Collections.IDictionary] -or
                    $parameters.clientInfo -isnot [Collections.IDictionary]) { throw 'Invalid MCP initialization parameters.' }
                $initialized = $true
                $value = @{
                    protocolVersion = '2025-11-25'
                    capabilities = @{ tools = @{ listChanged = $false } }
                    serverInfo = @{ name = 'memlabs'; version = '1.8.0' }
                    instructions = 'Any agent may operate dedicated lab VMs through this broker; no special agent switch is required. Requests reuse the approved worker and never elevate, start or restart it. Reconnect only the unelevated adapter for client changes; privileged installation/update is separate explicit maintenance. General guest PowerShell runs only inside an exact VM through memlabs_run_vm_command, with lease, confirmation and independent postcondition. Never submit arbitrary elevated host code or detach guest work. Single-VM deletion is Off/proven-domain-member only; whole-lab replacement requires a confirmed exact plan. Preserve DHCP, never bypass a lease or replay an uncertain mutation, and do not return secrets.'
                }
            }
            'notifications/initialized' { }
            'notifications/cancelled' { }
            'ping' { $value = @{} }
            'tools/list' {
                if (-not $initialized) { throw 'Initialize the MCP server first.' }
                $value = @{ tools = @(Get-ControlMcpTools) }
            }
            'tools/call' {
                if (-not $initialized -or $notification) { throw 'Tool calls require initialization and a request ID.' }
                Assert-MemLabsControlKeys -Object $parameters -Allowed @('name', 'arguments', '_meta') -Required @('name')
                $mapping = @{
                    memlabs_status = 'status'; memlabs_list_vms = 'inventory'; memlabs_start_vm = 'start_vm'
                    memlabs_stop_vm = 'stop_vm'; memlabs_get_operation = 'operation'
                    memlabs_deploy_domain_member = 'deploy_domain_member'
                    memlabs_deploy_pki_test_domain = 'deploy_pki_test_domain'
                    memlabs_delete_vm = 'delete_vm'; memlabs_get_diagnostics = 'diagnostics'
                    memlabs_prepare_lab_replacement = 'prepare_lab_replacement'; memlabs_replace_lab = 'replace_lab'; memlabs_verify_lab = 'verify_lab'
                    memlabs_dp_staging_experiment = 'dp_staging_experiment'
                    memlabs_run_vm_command = 'run_vm_command'
                    memlabs_vm_checkpoint_set = 'vm_checkpoint_set'
                }
                if ($parameters.name -isnot [string] -or $parameters.name -cnotin $mapping.Keys) { throw 'Unknown MemLabs tool.' }
                $arguments = if ($parameters.Contains('arguments')) { $parameters.arguments } else { @{} }
                if ($arguments -isnot [Collections.IDictionary]) { throw 'Tool arguments must be an object.' }
                $method = $mapping[$parameters.name]
                Assert-MemLabsControlArguments -Method $method -Arguments $arguments
                try {
                    $result = Invoke-MemLabsControlRequest -Method $method -Arguments $arguments -ClientType MCP
                    $failed = $false
                }
                catch {
                    $result = [pscustomobject]@{ error = $_.Exception.Message }
                    $failed = $true
                    [Console]::Error.WriteLine($_.Exception.Message)
                }
                $value = @{
                    content = @(@{ type = 'text'; text = ($result | ConvertTo-Json -Depth 15 -Compress) })
                    structuredContent = $result
                    isError = $failed
                }
            }
            default {
                if ($notification) { continue mcpRequests }
                [Console]::Out.WriteLine((@{ jsonrpc = '2.0'; id = $id; error = @{ code = -32601; message = 'Method not found.' } } | ConvertTo-Json -Depth 6 -Compress))
                continue mcpRequests
            }
        }
        if (-not $notification) {
            Write-ControlAdapterTrace -EventName 'Response' -Method $request.method -RequestId $id
            [Console]::Out.WriteLine((@{ jsonrpc = '2.0'; id = $id; result = $value } | ConvertTo-Json -Depth 20 -Compress))
        }
    }
    catch {
        Write-ControlAdapterTrace -EventName 'ProtocolError' -RequestId $id
        [Console]::Error.WriteLine($_.Exception.Message)
        if (-not $notification) {
            [Console]::Out.WriteLine((@{ jsonrpc = '2.0'; id = $id; error = @{ code = $errorCode; message = $_.Exception.Message } } | ConvertTo-Json -Depth 6 -Compress))
        }
    }
}
