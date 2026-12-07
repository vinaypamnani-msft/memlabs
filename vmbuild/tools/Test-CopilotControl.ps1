#requires -Version 7.4
[CmdletBinding()]
param(
    [string]$RootPath = (Split-Path -Parent $PSScriptRoot),
    [switch]$PipeWorker,
    [string]$PipeName,
    [string]$PipeOwnerSid
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$controlRoot = Join-Path $RootPath 'control'
. (Join-Path $controlRoot 'Common.Control.ps1')
. (Join-Path $controlRoot 'Common.ControlDeployment.ps1')
Initialize-MemLabsControlTransport

if ($PipeWorker) {
    $sid = if ($PipeOwnerSid) { $PipeOwnerSid } else { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
    $listener = [MemLabs.Control.Listener]::new($PipeName, $sid)
    try {
        $self = Get-Process -Id $PID -ErrorAction Stop
        [Console]::Out.WriteLine((@{ pid = $PID; started = $self.StartTime.ToUniversalTime().ToFileTimeUtc().ToString() } | ConvertTo-Json -Compress))
        [Console]::Out.Flush()
        $deadline = [datetime]::UtcNow.AddSeconds(15)
        while (-not $listener.Ready -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 10 }
        if (-not $listener.Ready) { throw 'The test pipe did not receive a connection.' }
        $request = $listener.ReadRequest()
        $listener.Respond('{"echo":' + ($request | ConvertTo-Json -Compress) + '}')
    }
    finally { $listener.Dispose() }
    exit 0
}

$script:Assertions = 0
function Assert-Control {
    param([bool]$Condition, [string]$Message)
    $script:Assertions++
    if (-not $Condition) { throw "FAIL: $Message" }
    [Console]::WriteLine("PASS: $Message")
}
function Assert-ControlThrows {
    param([scriptblock]$Action, [string]$Pattern, [string]$Message)
    $caught = $null
    try { & $Action | Out-Null }
    catch { $caught = $_ }
    Assert-Control -Condition ($null -ne $caught -and $caught.Exception.Message -match $Pattern) -Message $Message
}
function New-TestProcessInfo {
    param([string]$Script)
    $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Script)) { $info.ArgumentList.Add($argument) }
    return $info
}
function New-ControlAdapterFixture {
    param([string]$Directory, [string]$TracePath)

    $null = [IO.Directory]::CreateDirectory($Directory)
    $sourcePath = Join-Path $controlRoot 'Invoke-ControlMcp.ps1'
    $text = [IO.File]::ReadAllText($sourcePath)
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw 'The adapter fixture source did not parse.' }
    $bindings = @{
        adapterLog = $TracePath
        adapterMutexName = 'Local\MemLabs-Control-Test-' + [IO.Path]::GetFileName($Directory)
    }
    $edits = @(foreach ($name in $bindings.Keys) {
        $assignments = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
                $node.Left.VariablePath.UserPath -eq $name
        }, $true))
        if ($assignments.Count -ne 1) { throw "Expected one adapter fixture binding for $name." }
        [pscustomobject]@{
            Offset = $assignments[0].Extent.StartOffset
            Length = $assignments[0].Extent.Text.Length
            Text = '$' + $name + " = '" + $bindings[$name].Replace("'", "''") + "'"
        }
    })
    foreach ($edit in $edits | Sort-Object Offset -Descending) {
        $text = $text.Remove($edit.Offset, $edit.Length).Insert($edit.Offset, $edit.Text)
    }
    $adapterPath = Join-Path $Directory 'Invoke-ControlMcp.ps1'
    [IO.File]::WriteAllText($adapterPath, $text, [Text.UTF8Encoding]::new($false))
    $commonText = [IO.File]::ReadAllText((Join-Path $controlRoot 'Common.Control.ps1'))
    $commonText += "`nfunction Get-MemLabsControlRuntime { throw 'Protocol fixtures must not contact a protected worker.' }`n"
    [IO.File]::WriteAllText((Join-Path $Directory 'Common.Control.ps1'), $commonText, [Text.UTF8Encoding]::new($false))
    Microsoft.PowerShell.Management\Copy-Item -LiteralPath (Join-Path $controlRoot 'ControlTransport.cs') -Destination $Directory -ErrorAction Stop
    return $adapterPath
}
function Import-ControlTestFunction {
    param([string]$Path, [string]$Name)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw $errors[0] }
    $node = $ast.Find({
            param($candidate)
            $candidate -is [Management.Automation.Language.FunctionDefinitionAst] -and $candidate.Name -eq $Name
        }, $true)
    if ($null -eq $node) { throw "Required test function not found: $Name" }
    return [scriptblock]::Create($node.Extent.Text)
}

$fixture = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-control-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $fixture -ItemType Directory -ErrorAction Stop
try {
    $id = [guid]::NewGuid().ToString('D')
    foreach ($method in @('status', 'shutdown')) {
        Assert-MemLabsControlArguments -Method $method -Arguments @{}
    }
    Assert-MemLabsControlArguments -Method inventory -Arguments @{ limit = 100; offset = 0 }
    Assert-MemLabsControlArguments -Method start_vm -Arguments @{ vmId = $id }
    Assert-MemLabsControlArguments -Method stop_vm -Arguments @{ vmId = $id; confirm = $true }
    Assert-MemLabsControlArguments -Method operation -Arguments @{ operationId = $id }
    Assert-MemLabsControlArguments -Method delete_vm -Arguments @{ vmId = $id; creationOperationId = $id; confirm = $true }
    Assert-MemLabsControlArguments -Method diagnostics -Arguments @{ operationId = $id; limit = 20 }
    Assert-MemLabsControlArguments -Method prepare_lab_replacement -Arguments @{retireVmIds=@($id);domain='cm2609.lab';prefix='CM-';siteCode='P01'}
    Assert-MemLabsControlArguments -Method prepare_lab_replacement -Arguments @{retireVmIds=@($id);domain='dpstaging.lab';prefix='DP-';siteCode='P01';profile='DpStaging2509Http'}
    Assert-MemLabsControlArguments -Method replace_lab -Arguments @{planId=$id;confirm=$true}
    Assert-MemLabsControlArguments -Method verify_lab -Arguments @{sourceOperationId=$id}
    Assert-MemLabsControlArguments -Method deploy_domain_member -Arguments @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true }
    Assert-MemLabsControlArguments -Method deploy_domain_member -Arguments @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true; resumeOperationId = $id }
    Assert-Control -Condition $true -Message 'The fixed valid request shapes are accepted'
    & {
        $tokens = $null; $parseErrors = $null
        $runnerAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $controlRoot 'Invoke-ControlDeployment.ps1'), [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw $parseErrors[0] }
        $drains = @($runnerAst.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left.Extent.Text -eq '$null' -and
                    $node.Right.Extent.Text -cmatch '^\$copy(?:Output|Error)\.GetAwaiter\(\)\.GetResult\(\)$'
                }, $true))
        Assert-Control -Condition ($drains.Count -eq 2) -Message 'The shipped deployment runner consumes both asynchronous drain results explicitly'
        $drain = [scriptblock]::Create((@($drains | ForEach-Object { $_.Extent.Text }) -join "`n"))
        $outputSource = [IO.MemoryStream]::new([byte[]](1..100))
        $errorSource = [IO.MemoryStream]::new([byte[]](1..50))
        $outputTarget = [IO.MemoryStream]::new(); $errorTarget = [IO.MemoryStream]::new()
        try {
            $copyOutput = $outputSource.CopyToAsync($outputTarget)
            $copyError = $errorSource.CopyToAsync($errorTarget)
            $records = @(& $drain)
            Assert-Control -Condition ($records.Count -eq 0 -and $outputTarget.Length -eq 100 -and $errorTarget.Length -eq 50) `
                -Message 'Real Task<VoidTaskResult> stdout/stderr drains cannot contaminate the one-record completion envelope'
            $copyError = [Threading.Tasks.Task]::FromException([IO.IOException]::new('Synthetic drain failure'))
            Assert-ControlThrows -Action { & $drain } -Pattern 'Synthetic drain failure' `
                -Message 'Consuming async drain output never suppresses a real drain failure'
        }
        finally { $outputSource.Dispose(); $errorSource.Dispose(); $outputTarget.Dispose(); $errorTarget.Dispose() }
    }
    foreach ($case in @(
            @{ Method = 'run'; Arguments = @{ script = 'Get-Process' }; Pattern = 'Unsupported' },
            @{ Method = 'STATUS'; Arguments = @{}; Pattern = 'Unsupported' },
            @{ Method = 'start_vm'; Arguments = @{ vmId = '*' }; Pattern = 'GUID' },
            @{ Method = 'start_vm'; Arguments = @{ vmId = [guid]::Empty.ToString('D') }; Pattern = 'GUID' },
            @{ Method = 'start_vm'; Arguments = @{ vmId = $id; script = 'anything' }; Pattern = 'Unexpected' },
            @{ Method = 'stop_vm'; Arguments = @{ vmId = $id; confirm = $false }; Pattern = 'confirm=true' },
            @{ Method = 'stop_vm'; Arguments = @{ vmId = $id; confirm = 'true' }; Pattern = 'confirm=true' },
            @{ Method = 'stop_vm'; Arguments = @{ vmId = $id; confirm = $true; force = $true }; Pattern = 'Unexpected' },
            @{ Method = 'delete_vm'; Arguments = @{ vmId = $id; creationOperationId = $id; confirm = $false }; Pattern = 'confirm=true' },
            @{ Method = 'delete_vm'; Arguments = @{ vmId = $id; creationOperationId = '*'; confirm = $true }; Pattern = 'GUID' },
            @{ Method = 'delete_vm'; Arguments = @{ vmId = $id; creationOperationId = $id; confirm = $true; path = 'C:\' }; Pattern = 'Unexpected' },
            @{ Method = 'delete_vm'; Arguments = @{ vmId = $id; confirm = $true }; Pattern = 'Missing' },
            @{ Method = 'diagnostics'; Arguments = @{ operationId = $id; path = 'C:\' }; Pattern = 'Unexpected' },
            @{ Method = 'diagnostics'; Arguments = @{ operationId = $id; limit = 21 }; Pattern = 'integer from' },
            @{ Method = 'diagnostics'; Arguments = @{ operationId = $id; limit = '2' }; Pattern = 'integer from' },
            @{Method='prepare_lab_replacement';Arguments=@{retireVmIds=@($id,$id);domain='cm2609.lab';prefix='CM-';siteCode='P01'};Pattern='unique'}
            @{Method='prepare_lab_replacement';Arguments=@{retireVmIds=@('*');domain='cm2609.lab';prefix='CM-';siteCode='P01'};Pattern='GUID'}
            @{Method='prepare_lab_replacement';Arguments=@{retireVmIds=@($id);domain='..\outside';prefix='CM-';siteCode='P01'};Pattern='DNS domain'}
            @{Method='prepare_lab_replacement';Arguments=@{retireVmIds=@($id);domain='cm2609.lab';prefix='CM-';siteCode='CON'};Pattern='nonreserved'}
            @{Method='replace_lab';Arguments=@{planId=$id;confirm=$false};Pattern='confirm=true'}
            @{Method='replace_lab';Arguments=@{planId=$id;confirm=$true;path='C:\'};Pattern='Unexpected'}
            @{Method='prepare_lab_replacement';Arguments=@{retireVmIds=@($id);domain='dpstaging.lab';prefix='DP-';siteCode='P01';profile='run-arbitrary-config'};Pattern='Unsupported'}
            @{ Method = 'inventory'; Arguments = @{ limit = 101 }; Pattern = 'range' },
            @{ Method = 'inventory'; Arguments = @{ offset = -1 }; Pattern = 'range' },
            @{ Method = 'inventory'; Arguments = @{ limit = '10' }; Pattern = 'integer' },
            @{ Method = 'deploy_domain_member'; Arguments = @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $false }; Pattern = 'confirm=true' },
            @{ Method = 'deploy_domain_member'; Arguments = @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = 'true' }; Pattern = 'confirm=true' },
            @{ Method = 'deploy_domain_member'; Arguments = @{ domain = '..\host'; computerName = 'MCPTEST1'; confirm = $true }; Pattern = 'DNS domain' },
            @{ Method = 'deploy_domain_member'; Arguments = @{ domain = 'fixture.test'; computerName = '..\VM'; confirm = $true }; Pattern = 'computer name' },
            @{ Method = 'deploy_domain_member'; Arguments = @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true; script = 'anything' }; Pattern = 'Unexpected' }
            @{ Method = 'deploy_domain_member'; Arguments = @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true; resumeOperationId = '*' }; Pattern = 'resumeOperationId' }
        )) {
        Assert-ControlThrows -Action { Assert-MemLabsControlArguments -Method $case.Method -Arguments $case.Arguments } `
            -Pattern $case.Pattern -Message "Rejected unsafe $($case.Method) parameters: $($case.Arguments.Keys -join ',')"
    }

    $self = Get-Process -Id $PID -ErrorAction Stop
    $currentIdentity = @{ pid = $PID; startFileTime = $self.StartTime.ToUniversalTime().ToFileTimeUtc().ToString() }
    Assert-Control -Condition (Test-MemLabsControlWorkerAlive -Runtime $currentIdentity) -Message 'Worker liveness matches both the current PID and its creation time'
    Assert-Control -Condition (-not (Test-MemLabsControlWorkerAlive -Runtime @{ pid = $PID; startFileTime = '1' })) -Message 'A reused PID does not keep a stale worker record alive'
    Assert-Control -Condition (-not (Test-MemLabsControlWorkerAlive -Runtime @{ pid = [int]::MaxValue; startFileTime = '1' })) -Message 'A proven absent worker is recoverable without deleting protected state'
    Assert-ControlThrows -Action { Test-MemLabsControlWorkerAlive -Runtime @{ pid = 'not-a-pid'; startFileTime = '1' } } `
        -Pattern 'invalid process identity' -Message 'Invalid worker metadata is not silently treated as a stopped process'
    $cancelled = Get-MemLabsControlFailure -Exception ([InvalidOperationException]::new('Outer fixture', [ComponentModel.Win32Exception]::new(1223)))
    Assert-Control -Condition ($cancelled.code -eq 'ElevationCancelled' -and -not $cancelled.automaticRetry -and
        $cancelled.message -like '*no new control worker*' -and $cancelled.remediation -like '*Back*stopped*') `
        -Message 'Canceled elevation is explained clearly and never triggers an automatic retry'
    $requestFailure = Get-MemLabsControlFailure -Exception ([InvalidOperationException]::new('Synthetic rejected request')) -Phase Request
    Assert-Control -Condition ($requestFailure.code -eq 'RequestFailed' -and
        $requestFailure.remediation -like '*memlabs_get_diagnostics*' -and $requestFailure.remediation -notlike '*saved startup result*') `
        -Message 'Request failures point to operation diagnostics and worker updates, not unrelated startup recovery'

    & {
        $wire = [pscustomobject]@{ Modern = $false; Seen = [Collections.Generic.List[object]]::new() }
        function Get-MemLabsControlPaths { [pscustomobject]@{ PipeName = 'fixture' } }
        function Get-MemLabsControlRuntime {
            $runtime = @{ pid = 123; startFileTime = '1' }
            if ($wire.Modern) { $runtime.protocolFeatures = @('clientType') }
            return $runtime
        }
        function Initialize-MemLabsControlTransport {}
        function Invoke-MemLabsControlPipeExchange {
            param($Paths, $Runtime, [string]$Request, [int]$TimeoutMilliseconds)
            $message = $Request | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            $allowed = @('version', 'id', 'method', 'arguments')
            if ($wire.Modern) { $allowed += 'clientType' }
            Assert-MemLabsControlKeys -Object $message -Allowed $allowed -Required @('version', 'id', 'method', 'arguments')
            $wire.Seen.Add($message)
            return (@{ version = 1; id = $message.id; ok = $true; result = @{ state = 'Ready' } } | ConvertTo-Json -Depth 5 -Compress)
        }
        foreach ($client in @('Local', 'MCP')) {
            foreach ($method in @('status', 'shutdown')) {
                $null = Invoke-MemLabsControlRequest -Method $method -ClientType $client
            }
        }
        Assert-Control -Condition ($wire.Seen.Count -eq 4 -and @($wire.Seen | Where-Object { $_.Contains('clientType') }).Count -eq 0) `
            -Message 'Updated Local/MCP clients query and shut down legacy workers with one compatible four-field request, without probing or replay'
        $wire.Modern = $true
        $null = Invoke-MemLabsControlRequest -Method status -ClientType MCP
        Assert-Control -Condition ($wire.Seen.Count -eq 5 -and $wire.Seen[4].clientType -eq 'MCP') `
            -Message 'MCP telemetry is sent only after the protected runtime advertises support'
    }

    & {
        $pipeProbe = [pscustomobject]@{ Calls = 0; Sleeps = 0; Mode = 'timeout-then-ready' }
        function Get-MemLabsControlPaths { [pscustomobject]@{ PipeName = 'fixture' } }
        function Get-MemLabsControlRuntime { @{ pid = 123; startFileTime = '1' } }
        function Initialize-MemLabsControlTransport {}
        function Start-Sleep {
            param([int]$Milliseconds)
            if ($Milliseconds -notin @(100, 200)) { throw 'Unexpected connection retry delay.' }
            $pipeProbe.Sleeps++
        }
        function Invoke-MemLabsControlPipeExchange {
            param($Paths, $Runtime, [string]$Request, [int]$TimeoutMilliseconds)
            if ($Paths.PipeName -ne 'fixture' -or $Runtime.pid -ne 123 -or $TimeoutMilliseconds -ne 5000) { throw 'Unexpected transport fixture arguments.' }
            $pipeProbe.Calls++
            if ($pipeProbe.Mode -eq 'denied') { throw [UnauthorizedAccessException]::new('Synthetic access denied') }
            if ($pipeProbe.Mode -eq 'bad-frame') { throw [IO.InvalidDataException]::new('Synthetic invalid frame') }
            if ($pipeProbe.Mode -eq 'always-timeout' -or $pipeProbe.Calls -lt 3) { throw [TimeoutException]::new('Synthetic pipe readiness delay') }
            $requestObject = $Request | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            return (@{ version = 1; id = $requestObject.id; ok = $true; result = @{ state = 'Ready' } } | ConvertTo-Json -Depth 5 -Compress)
        }
        $ready = Invoke-MemLabsControlRequest -Method status
        Assert-Control -Condition ($ready.state -eq 'Ready' -and $pipeProbe.Calls -eq 3 -and $pipeProbe.Sleeps -eq 2) -Message 'Read-only readiness checks recover from bounded transient pipe failures'
        $pipeProbe.Calls = 0; $pipeProbe.Sleeps = 0
        $null = Invoke-MemLabsControlRequest -Method diagnostics -Arguments @{ operationId = $id }
        Assert-Control -Condition ($pipeProbe.Calls -eq 3 -and $pipeProbe.Sleeps -eq 2) -Message 'Read-only diagnostics uses the same bounded transient connection retry policy'
        foreach ($mode in @('denied', 'bad-frame', 'always-timeout')) {
            $pipeProbe.Mode = $mode; $pipeProbe.Calls = 0; $pipeProbe.Sleeps = 0
            Assert-ControlThrows -Action { Invoke-MemLabsControlRequest -Method status } `
                -Pattern 'Synthetic' -Message "$mode status failure remains visible"
            $expectedCalls = if ($mode -eq 'always-timeout') { 3 } else { 1 }
            Assert-Control -Condition ($pipeProbe.Calls -eq $expectedCalls) -Message "$mode retries remain bounded and never retry permission or integrity failures"
        }
        foreach ($method in @('start_vm', 'stop_vm', 'delete_vm', 'shutdown', 'deploy_domain_member', 'prepare_lab_replacement', 'replace_lab','verify_lab')) {
            $pipeProbe.Mode = 'always-timeout'; $pipeProbe.Calls = 0; $pipeProbe.Sleeps = 0
            $arguments = if ($method -eq 'start_vm') { @{ vmId = $id } } elseif ($method -eq 'stop_vm') { @{ vmId = $id; confirm = $true } }
                elseif ($method -eq 'delete_vm') { @{ vmId = $id; creationOperationId = $id; confirm = $true } }
                elseif ($method -eq 'prepare_lab_replacement') {@{retireVmIds=@($id);domain='cm2609.lab';prefix='CM-';siteCode='P01'}}
                elseif ($method -eq 'replace_lab') {@{planId=$id;confirm=$true}}
                elseif ($method -eq 'verify_lab') {@{sourceOperationId=$id}}
                elseif ($method -eq 'deploy_domain_member') { @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true } } else { @{} }
            Assert-ControlThrows -Action { Invoke-MemLabsControlRequest -Method $method -Arguments $arguments } `
                -Pattern 'Synthetic pipe' -Message "An uncertain $method response is reported instead of replaying the mutation"
            Assert-Control -Condition ($pipeProbe.Calls -eq 1 -and $pipeProbe.Sleeps -eq 0) -Message "$method is never automatically retried"
        }
    }

    $adapterTrace = Join-Path $fixture 'adapter-trace\adapter.jsonl'
    $adapter = New-ControlAdapterFixture -Directory (Join-Path $fixture 'adapter') -TracePath $adapterTrace
    $workspace = Join-Path $fixture 'workspace'
    $vscodeDirectory = Join-Path $workspace '.vscode'
    $null = New-Item -Path $vscodeDirectory -ItemType Directory -ErrorAction Stop
    $vscode = Join-Path $vscodeDirectory 'mcp.json'
    $rootMcp = Join-Path $workspace '.mcp.json'
    $originalCode = @'
{
  // preserve this VS Code comment and input
  "inputs": [{ "id": "test-key", "type": "promptString", "description": "Fixture only" }],
  "servers": {
    "wiremcp": { "type": "stdio", "command": "node", "args": ["C:\\fixture\\wire.js"] }, // trailing comma
  },
}
'@
    $originalRoot = '{"mcpServers":{"wiremcp":{"command":"node","args":["wire.js"]}},"custom":{"keep":true}}'
    [IO.File]::WriteAllText($vscode, $originalCode)
    [IO.File]::WriteAllText($rootMcp, $originalRoot)
    $registration = @(Add-MemLabsControlMcpConfiguration -RepositoryRoot $workspace -AdapterPath $adapter)
    Assert-Control -Condition ($registration.Count -eq 2 -and @($registration | Where-Object Added).Count -eq 2) -Message 'Start registers both VS Code and Copilot configuration shapes'
    $updatedCode = [IO.File]::ReadAllText($vscode)
    $parsedCode = $updatedCode | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $parsedRoot = Get-Content -LiteralPath $rootMcp -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    Assert-Control -Condition ($updatedCode.Contains('// preserve this VS Code comment and input') -and $updatedCode.Contains('// trailing comma')) -Message 'JSONC comments and trailing-comma syntax survive insertion'
    Assert-Control -Condition ($parsedCode.inputs[0].id -eq 'test-key' -and $parsedCode.servers.wiremcp.args[0] -eq 'C:\fixture\wire.js') -Message 'Existing inputs, WireMCP command and arguments are preserved'
    Assert-Control -Condition ($parsedRoot.custom.keep -and $parsedRoot.mcpServers.wiremcp.command -eq 'node') -Message 'Root MCP custom fields and other servers are preserved'
    Assert-Control -Condition ([IO.File]::ReadAllText($vscode + '.memlabs-control.bak') -ceq $originalCode) -Message 'The original editor configuration is backed up exactly'
    $before = @((Get-FileHash -LiteralPath $vscode -Algorithm SHA256).Hash, (Get-FileHash -LiteralPath $rootMcp -Algorithm SHA256).Hash)
    $repeat = @(Add-MemLabsControlMcpConfiguration -RepositoryRoot $workspace -AdapterPath $adapter)
    Assert-Control -Condition (@($repeat | Where-Object Added).Count -eq 0 -and
        (Get-FileHash -LiteralPath $vscode -Algorithm SHA256).Hash -ceq $before[0] -and
        (Get-FileHash -LiteralPath $rootMcp -Algorithm SHA256).Hash -ceq $before[1]) -Message 'Repeated Start leaves identical MCP files byte-for-byte unchanged'
    Assert-ControlThrows -Action { Add-MemLabsControlMcpConfiguration -RepositoryRoot $workspace -AdapterPath 'C:\different\adapter.ps1' } `
        -Pattern 'not overwritten' -Message 'Conflicting MemLabs registrations are not overwritten'
    Assert-Control -Condition ((Get-FileHash -LiteralPath $vscode -Algorithm SHA256).Hash -ceq $before[0]) -Message 'Registration failure preserves the existing editor file'

    foreach ($text in @('{}', '{ /* retained */ "servers": {} }', '{"inputs":[]}', '{"servers":{"one":{"command":"x"},"two":[1,2],},"other":42}')) {
        $merged = [MemLabs.Control.Transport]::AddJsonEntry($text, 'servers', 'memlabs', '{"command":"pwsh"}')
        $parsed = $merged | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        Assert-Control -Condition ($parsed.servers.memlabs.command -eq 'pwsh') -Message 'JSONC insertion handles empty, absent, nested and trailing-comma objects'
    }
    Assert-ControlThrows -Action { [MemLabs.Control.Transport]::AddJsonEntry('{"servers":[]}', 'servers', 'memlabs', '{}') } `
        -Pattern 'must be an object' -Message 'Malformed server-map types are rejected'
    $invalidWorkspace = Join-Path $fixture 'invalid'
    $null = New-Item -Path (Join-Path $invalidWorkspace '.vscode') -ItemType Directory -ErrorAction Stop
    $invalidPath = Join-Path $invalidWorkspace '.vscode\mcp.json'
    [IO.File]::WriteAllText($invalidPath, '{"servers":not-json}')
    Assert-ControlThrows -Action { Add-MemLabsControlMcpConfiguration -RepositoryRoot $invalidWorkspace -AdapterPath $adapter } `
        -Pattern 'JSON|json' -Message 'Malformed existing JSON is reported, not reset'
    Assert-Control -Condition ([IO.File]::ReadAllText($invalidPath) -ceq '{"servers":not-json}') -Message 'Malformed configuration remains untouched'

    $lockedWorkspace = Join-Path $fixture 'locked'
    $null = New-Item -Path (Join-Path $lockedWorkspace '.vscode') -ItemType Directory -ErrorAction Stop
    $lockedPath = Join-Path $lockedWorkspace '.vscode\mcp.json'
    [IO.File]::WriteAllText($lockedPath, $originalCode)
    $competingEditor = [IO.File]::Open($lockedPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        Assert-ControlThrows -Action { Add-MemLabsControlMcpConfiguration -RepositoryRoot $lockedWorkspace -AdapterPath $adapter } `
            -Pattern 'being used|another process|sharing' -Message 'A competing editor writer is rejected instead of losing its configuration'
    }
    finally { $competingEditor.Dispose() }
    Assert-Control -Condition ([IO.File]::ReadAllText($lockedPath) -ceq $originalCode) -Message 'Writer contention leaves the original bytes intact'
    $null = Add-MemLabsControlMcpConfiguration -RepositoryRoot $lockedWorkspace -AdapterPath $adapter
    Assert-Control -Condition ((Get-Content -LiteralPath $lockedPath -Raw | ConvertFrom-Json -AsHashtable).servers.Contains('memlabs')) -Message 'Registration recovers after the competing editor releases its handle'

    & {
        $reuseRoot = Join-Path $fixture 'reuse-worker'
        $null = [IO.Directory]::CreateDirectory($reuseRoot)
        $startPath = Join-Path $reuseRoot 'Start-Control.ps1'
        Copy-Item -LiteralPath (Join-Path $controlRoot 'Start-Control.ps1') -Destination $startPath -ErrorAction Stop
        $probe = @{ Mode = 'Ready'; ReportedHash = ('b' * 64); PackageReads = 0; Starts = 0 }
        [IO.File]::WriteAllText((Join-Path $reuseRoot 'Common.Control.ps1'), @'
function Get-MemLabsControlPaths { [pscustomobject]@{ ClientSid = 'fixture' } }
function Get-MemLabsControlRuntime {
    if ($probe.Mode -cne 'Stopped') { @{ packageHash = ('b' * 64) } }
}
function Invoke-MemLabsControlRequest {
    param([string]$Method)
    if ($Method -cne 'status') { throw 'Worker reuse cannot issue lifecycle mutations.' }
    [pscustomobject]@{ state = $probe.Mode; packageHash = $probe.ReportedHash }
}
function Get-MemLabsControlPackage { $probe.PackageReads++; throw 'Checkout/media fingerprinting must not run.' }
function Start-Process { $probe.Starts++; throw 'No administrator process may be started.' }
function Add-MemLabsControlMcpConfiguration {
    param([string]$RepositoryRoot, [string]$AdapterPath)
    [pscustomobject]@{ Path = $AdapterPath; Added = $false }
}
'@)
        foreach ($state in @('Ready', 'Busy')) {
            $probe.Mode = $state
            $answer = @(& $startPath -NoElevation)
            Assert-Control -Condition ($answer.Count -eq 1 -and $answer[0].state -ceq $state -and
                $answer[0].alreadyRunning -and $answer[0].packageHash -ceq ('b' * 64)) `
                -Message "$state reuses the actual installed worker without requiring checkout equality or new elevation"
        }
        $probe.Mode = 'Stopped'
        Assert-ControlThrows -Action { & $startPath -NoElevation } -Pattern 'NoElevation forbids' `
            -Message 'A stopped worker fails explicitly before code/media hashing or administrator startup in no-elevation mode'
        $probe.Mode = 'Ready'; $probe.ReportedHash = ('a' * 64)
        Assert-ControlThrows -Action { & $startPath -NoElevation } -Pattern 'previously verified worker changed' `
            -Message 'A worker identity change cannot trigger an automatic replacement or elevation attempt'
        Assert-Control -Condition ($probe.PackageReads -eq 0 -and $probe.Starts -eq 0) `
            -Message 'All existing-worker and no-elevation failure paths execute zero source/media preparations and zero process starts'
    }

    $packageSource = Join-Path $fixture 'package-source'
    $packageVmBuild = Join-Path $packageSource 'vmbuild'
    $packageControl = Join-Path $packageVmBuild 'control'
    $null = [IO.Directory]::CreateDirectory($packageControl)
    Get-ChildItem -LiteralPath $controlRoot -File -ErrorAction Stop | Copy-Item -Destination $packageControl -ErrorAction Stop
    foreach ($relative in @('New-Lab.ps1', 'Common.ps1', 'version.json', 'DSC\DSC.zip', 'genconfig.ps1',
            'common\Common.Colors.ps1', 'common\Common.StorageToken.ps1', 'tools\Invoke-MemLabsLiveOperation.ps1',
            'tools\Invoke-MemLabsMonitoredDeployment.ps1', 'tools\Invoke-MemLabsDeploymentChild.ps1')) {
        $target = Join-Path $packageVmBuild $relative
        $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $target))
        Copy-Item -LiteralPath (Join-Path $RootPath $relative) -Destination $target -ErrorAction Stop
    }
    $git = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Git\cmd\git.exe'
    & $git -C $packageSource init --quiet
    if ($LASTEXITCODE -ne 0) { throw 'Cannot initialize the isolated package-source fixture.' }
    & $git -C $packageSource -c core.autocrlf=false -c core.fsmonitor=false add -- vmbuild
    if ($LASTEXITCODE -ne 0) { throw 'Cannot track the isolated package-source fixture.' }
    $package = & {
        . (Join-Path $packageControl 'Common.Control.ps1')
        Get-MemLabsControlPackage
    }
    $payload = @{
        hash = $package.Hash; files = $package.Files; deploymentHash = $package.Deployment.Hash
        clientSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; attemptId = [guid]::NewGuid().ToString('D')
    }
    $verified = & (Join-Path $controlRoot 'Install-Control.ps1') -Payload ($payload | ConvertTo-Json -Depth 8 -Compress) -VerifyOnly
    Assert-Control -Condition ($verified.verified -and $verified.fileCount -eq 16) -Message 'The bootstrap verifies all approved control files and the deployment identity before installation or script execution'
    & {
        $legacyRoot = Join-Path $fixture 'legacy-install'
        $files = @($package.Files | Where-Object Name -notin @('Common.ControlDeployment.ps1', 'Invoke-ControlDeployment.ps1',
            'Common.ControlDpExperiment.ps1','Invoke-ControlDpExperiment.ps1','Common.ControlGuest.ps1','Invoke-ControlGuest.ps1',
            'Common.ControlCheckpoint.ps1','Invoke-ControlCheckpoint.ps1'))
        $description = @($files | Sort-Object Name | ForEach-Object { "$($_.Name):$($_.Hash)" }) -join "`n"
        $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($description))).ToLowerInvariant()
        $packagePath = Join-Path $legacyRoot "Packages\$hash"
        $null = [IO.Directory]::CreateDirectory($packagePath)
        foreach ($file in $files) { Copy-Item -LiteralPath $file.Path -Destination (Join-Path $packagePath $file.Name) -ErrorAction Stop }
        Write-MemLabsControlJson -Path (Join-Path $packagePath 'package.json') -Value @{
            hash = $hash; files = @($files | ForEach-Object { @{ name = $_.Name; hash = $_.Hash } })
        }
        function Get-MemLabsControlPaths { [pscustomobject]@{ InstallRoot = $legacyRoot } }
        function Assert-MemLabsControlProtectedPath { param([string]$Path, [string]$Boundary) Assert-MemLabsControlNoReparsePoint -Path $Path }
        Assert-MemLabsControlPackage -Path $packagePath -Hash $hash
        Assert-Control -Condition $true -Message 'Valid eight-file legacy packages remain verifiable for graceful status and shutdown during upgrade'
        $futureFile = Join-Path $legacyRoot 'Common.ControlFuture.ps1'
        [IO.File]::WriteAllText($futureFile, "throw 'A client must not execute future privileged code.'")
        $futureFiles = @($files) + @([pscustomobject]@{
            Name = 'Common.ControlFuture.ps1'; Path = $futureFile
            Hash = (Get-FileHash -LiteralPath $futureFile -Algorithm SHA256 -ErrorAction Stop).Hash
        })
        $futureDescription = @($futureFiles | Sort-Object Name | ForEach-Object { "$($_.Name):$($_.Hash)" }) -join "`n"
        $futureHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($futureDescription))).ToLowerInvariant()
        $futurePath = Join-Path $legacyRoot "Packages\$futureHash"
        $null = [IO.Directory]::CreateDirectory($futurePath)
        foreach ($file in $futureFiles) { Copy-Item -LiteralPath $file.Path -Destination (Join-Path $futurePath $file.Name) -ErrorAction Stop }
        $futureReceipt = @{ hash = $futureHash; files = @($futureFiles | ForEach-Object { @{ name = $_.Name; hash = $_.Hash } }) }
        $futureReceiptPath = Join-Path $futurePath 'package.json'
        Write-MemLabsControlJson -Path $futureReceiptPath -Value $futureReceipt
        Assert-ControlThrows -Action { Assert-MemLabsControlPackage -Path $futurePath -Hash $futureHash } `
            -Pattern 'unexpected file set' -Message 'Privileged package entry points still reject files outside their exact release catalog'
        Assert-MemLabsControlPackage -Path $futurePath -Hash $futureHash -AllowCompatibleRelease
        Assert-Control -Condition $true -Message 'A client can verify every approved byte of a newer worker without executing it or requiring another elevation'
        foreach ($invalidName in @('..\outside.ps1', 'common.control.ps1')) {
            $futureReceipt.files[-1].name = $invalidName
            Write-MemLabsControlJson -Path $futureReceiptPath -Value $futureReceipt
            Assert-ControlThrows -Action { Assert-MemLabsControlPackage -Path $futurePath -Hash $futureHash -AllowCompatibleRelease } `
                -Pattern 'invalid file entry|duplicate filenames' -Message 'Compatible release validation rejects escaping paths and case-insensitive duplicate entries'
        }
        $futureReceipt.files[-1].name = 'Common.ControlFuture.ps1'
        Write-MemLabsControlJson -Path $futureReceiptPath -Value $futureReceipt
        [IO.File]::AppendAllText((Join-Path $futurePath 'Common.ControlFuture.ps1'), "`n# changed")
        Assert-ControlThrows -Action { Assert-MemLabsControlPackage -Path $futurePath -Hash $futureHash -AllowCompatibleRelease } `
            -Pattern 'integrity verification failed' -Message 'Forward-compatible client validation still fails on any changed approved file'
        [IO.File]::AppendAllText((Join-Path $packagePath 'Common.Control.ps1'), "`n# changed")
        Assert-ControlThrows -Action { Assert-MemLabsControlPackage -Path $packagePath -Hash $hash } `
            -Pattern 'integrity verification failed' -Message 'Legacy package compatibility does not weaken approved-byte verification'
    }
    $loader = New-MemLabsControlBootstrap -Package $package -ClientSid $payload.clientSid -AttemptId ([guid]$payload.attemptId)
    Assert-Control -Condition ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loader)).Length -le 30000) -Message 'The frozen in-memory UAC bootstrap fits the Windows command-line limit'
    & {
        $longRoot=Join-Path $fixture ('long-approved-source-'+('x'*80))
        $null=[IO.Directory]::CreateDirectory($longRoot)
        $files=@(foreach($file in $package.Files){
            $path=Join-Path $longRoot $file.Name
            [IO.File]::Copy($file.Path,$path)
            [pscustomobject]@{Name=$file.Name;Path=$path;Hash=$file.Hash}
        })
        $longPackage=[pscustomobject]@{Hash=$package.Hash;Files=$files;Deployment=$package.Deployment}
        $longLoader=New-MemLabsControlBootstrap -Package $longPackage -ClientSid $payload.clientSid -AttemptId ([guid]$payload.attemptId)
        Assert-Control -Condition ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($longLoader)).Length -le 30000) `
            -Message 'The actual twelve-file bootstrap also fits the unchanged budget from a long approved source path'
        $archive=@{
            path=(Join-Path $longRoot ('memlabs-control-deployment-'+[guid]::NewGuid().ToString('N')+'.zip'))
            archiveHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('Frozen archive fixture')))
            sourceHash=$package.Deployment.Hash;repositoryRoot=$packageSource
        }
        $withArchive=New-MemLabsControlBootstrap -Package $longPackage -ClientSid $payload.clientSid -AttemptId ([guid]$payload.attemptId) -DeploymentArchive $archive
        Assert-Control -Condition ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($withArchive)).Length -le 30000) `
            -Message 'The long-path bootstrap includes the actual deployment-archive descriptor shape within the same command-line budget'
    }
    & {
        $literal = [regex]::Match($loader, "FromBase64String\('(?<Blob>[A-Za-z0-9+/=]+)'\)")
        if (-not $literal.Success) { throw 'The generated frozen bootstrap did not contain its compressed payload.' }
        $memory = [IO.MemoryStream]::new([Convert]::FromBase64String($literal.Groups['Blob'].Value))
        $compressedStream = [IO.Compression.BrotliStream]::new($memory, [IO.Compression.CompressionMode]::Decompress)
        $reader = [IO.StreamReader]::new($compressedStream, [Text.Encoding]::UTF8)
        try { $frozen = $reader.ReadToEnd() | ConvertFrom-Json -AsHashtable -Depth 15 }
        finally { $reader.Dispose(); $memory.Dispose() }
        $installerAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $controlRoot 'Install-Control.ps1'), [ref]$null, [ref]$null)
        $guard = $installerAst.Find({
                param($node)
                $node -is [Management.Automation.Language.IfStatementAst] -and
                $node.Extent.Text.StartsWith('if (Test-Path -LiteralPath $paths.RuntimeFile)') -and
                $node.Extent.Text.Contains('Test-MemLabsControlWorkerAlive')
            }, $true)
        if (-not $guard) { throw 'The shipped lease-held worker guard was not found.' }
        $probe = @'
param($Helpers, $Guard, [bool]$Exists, $Record)
$ErrorActionPreference = 'Stop'
. ([scriptblock]::Create($Helpers))
function Test-Path { [CmdletBinding()]param([string]$LiteralPath) return $Exists }
function Get-Content { [CmdletBinding()]param([string]$LiteralPath, [switch]$Raw) return $Record }
$paths = [pscustomobject]@{ RuntimeFile = 'C:\fixture\runtime.json' }
& ([scriptblock]::Create($Guard))
'@
        foreach ($case in @('missing', 'stopped', 'ready-absent', 'busy-absent', 'failed-absent', 'reused-pid', 'live-worker', 'malformed')) {
            $record = @{ state = 'Ready'; pid = [int]::MaxValue; startFileTime = '1' }
            switch ($case) {
                'stopped' { $record.state = 'Stopped' }
                'busy-absent' { $record.state = 'Busy' }
                'failed-absent' { $record.state = 'Failed' }
                'reused-pid' { $record.pid = $PID }
                'live-worker' { $record.pid = $PID; $record.startFileTime = $self.StartTime.ToUniversalTime().ToFileTimeUtc().ToString() }
                'malformed' { $record.pid = 'bad-pid' }
            }
            $shell = [PowerShell]::Create()
            try {
                $null = $shell.AddScript($probe).AddArgument($frozen.helpers).AddArgument($guard.Extent.Text).
                    AddArgument($case -ne 'missing').AddArgument(($record | ConvertTo-Json -Compress))
                $caught = $null; $records = @()
                try { $records = @($shell.Invoke()) }
                catch { $caught = $_ }
                $messages = (@($shell.Streams.Error | ForEach-Object { $_.Exception.Message }) + @($caught | Where-Object { $_ } | ForEach-Object { $_.Exception.Message })) -join '; '
                $expected = if ($case -eq 'live-worker') { 'worker is already running' } elseif ($case -eq 'malformed') { 'invalid process identity' } else { '' }
                $passed = if ($expected) { $messages -like "*$expected*" } else { -not $shell.HadErrors -and -not $caught -and $records.Count -eq 0 }
                Assert-Control -Condition ($passed -and $messages -notlike '*not recognized*') `
                    -Message "Generated UAC helper payload handles $case in a fresh runspace without importing the full control script"
            }
            finally { $shell.Dispose() }
        }
    }
    foreach ($targetName in @('Start-Control.ps1', 'Common.Control.ps1', 'Invoke-MemLabsLiveOperation.ps1')) {
        $changed = Join-Path $fixture $targetName
        $sourceEntry = @($package.Files | Where-Object Name -eq $targetName)[0]
        [IO.File]::WriteAllBytes($changed, [IO.File]::ReadAllBytes($sourceEntry.Path))
        $marker = Join-Path $fixture ($targetName + '.executed')
        [IO.File]::AppendAllText($changed, ("`n[IO.File]::WriteAllText('" + $marker.Replace("'", "''") + "','unexpected')"))
        $badFiles = @($package.Files | ForEach-Object {
                [pscustomobject]@{ Name = $_.Name; Hash = $_.Hash; Path = $(if ($_.Name -eq $targetName) { $changed } else { $_.Path }) }
            })
        $badPayload = @{ hash = $package.Hash; files = $badFiles; deploymentHash = $package.Deployment.Hash }
        Assert-ControlThrows -Action {
            & (Join-Path $controlRoot 'Install-Control.ps1') -Payload ($badPayload | ConvertTo-Json -Depth 8 -Compress) -VerifyOnly
        } -Pattern 'Approved source changed' -Message "Changed $targetName is rejected before its marker executes"
        Assert-Control -Condition (-not (Test-Path -LiteralPath $marker)) -Message 'The unapproved script was never executed'
    }

    & {
        $tokens = $null
        $errors = $null
        $installerAst = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $controlRoot 'Install-Control.ps1'), [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) { throw $errors[0] }
        $callbackDefinitions = foreach ($name in @('operation', 'postcondition', 'diagnostics')) {
            $assignment = $installerAst.Find({
                    param($node)
                    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
                    $node.Left.VariablePath.UserPath -eq $name
                }, $true)
            if ($null -eq $assignment) { throw "The shipped installer callback '$name' was not found." }
            [scriptblock]::Create($assignment.Extent.Text)
        }
        function Invoke-UiInstallerScopeFixture {
            param([bool]$FailPublication, [string]$ConcurrentCase = '', [string]$ExistingState = 'Ready')

            $caseRoot = Join-Path $fixture ('ui-installer-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $caseRoot -ItemType Directory -ErrorAction Stop
            $paths = [pscustomobject]@{
                InstallRoot = Join-Path $caseRoot 'installed'
                RuntimeRoot = $caseRoot
                RuntimeFile = Join-Path $caseRoot 'runtime.json'
                PowerShell = 'C:\fixture\pwsh.exe'
            }
            $data = @{ clientSid = 'S-1-5-21-1-2-3-1234'; hash = 'a' * 64; deployment = @{ repositoryRoot = 'C:\fixture' } }
            $fingerprint = $data.hash
            $approved = @{}
            $context = [pscustomobject]@{ PackagePath = Join-Path $paths.InstallRoot 'package'; Broker = $null; Failure = $null }
            $scopeState = [pscustomobject]@{ DirectoryCalls = 0; PackageChecks = 0; WorkerStarts = 0; CredentialWrites = 0 }
            $secretPath = Join-Path $caseRoot 'Secrets\vmbuildadmin.txt'
            $hostPath = Join-Path $caseRoot 'host.json'
            if ($ConcurrentCase) {
                $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $secretPath))
                [IO.File]::WriteAllText($secretPath, 'previously approved fixture credential')
                [IO.File]::WriteAllText($hostPath, '{"repositoryRoot":"C:\\previously-approved"}')
                Write-MemLabsControlJson -Path $paths.RuntimeFile -Value @{
                    pid = $PID; startFileTime = $self.StartTime.ToUniversalTime().ToFileTimeUtc().ToString()
                    state = $ExistingState; packageHash = $(if ($ConcurrentCase -like 'Different*') { 'b' * 64 } else { $fingerprint })
                }
                $beforeSecret = (Get-FileHash -LiteralPath $secretPath -Algorithm SHA256).Hash
                $beforeHost = (Get-FileHash -LiteralPath $hostPath -Algorithm SHA256).Hash
            }
            function New-MemLabsControlProtectedDirectory {
                param([string]$Path)
                if (-not $Path.StartsWith($caseRoot + '\', [StringComparison]::OrdinalIgnoreCase) -and $Path -ne $caseRoot) {
                    throw 'The installer fixture escaped its isolated path.'
                }
                $scopeState.DirectoryCalls++
            }
            function Assert-MemLabsControlPackage {
                param([string]$Path, [string]$Hash)
                if ($Path -ne $context.PackagePath -or $Hash -cne $fingerprint) { throw 'Unexpected publication identity.' }
                $scopeState.PackageChecks++
            }
            function Publish-MemLabsControlPackage {
                param($Paths, $Context, $Approved, $Data)
                if ($Paths.RuntimeFile -ne $paths.RuntimeFile -or $Approved.Count -ne 0) { throw 'Unexpected publication arguments.' }
                Assert-MemLabsControlPackage -Path $Context.PackagePath -Hash $Data.hash
                if ($FailPublication) { throw 'Synthetic locally scoped publication failure' }
            }
            function Publish-MemLabsControlDeploymentSource {
                param($Deployment, [string]$PackagePath)
                if ($Deployment.repositoryRoot -ne 'C:\fixture' -or $PackagePath -ne $context.PackagePath) { throw 'Unexpected deployment publication arguments.' }
            }
            function Save-MemLabsControlHostCredential {
                param([string]$VmBuildRoot, [string]$RuntimeRoot)
                if ($VmBuildRoot -ne 'C:\fixture\vmbuild' -or $RuntimeRoot -ne $caseRoot) { throw 'Unexpected private credential approval arguments.' }
                $scopeState.CredentialWrites++
                if ($ConcurrentCase -like '*Missing') { Remove-Item -LiteralPath $secretPath -Force -ErrorAction Stop }
                elseif ($ConcurrentCase) { [IO.File]::WriteAllText($secretPath, 'unapproved replacement') }
            }
            function Get-AuthenticodeSignature {
                [CmdletBinding()]
                param([string]$LiteralPath)
                if ($LiteralPath -ne $paths.PowerShell) { throw 'Unexpected executable lookup.' }
                [pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Subject = 'O=Microsoft Corporation' } }
            }
            function Start-Process {
                [CmdletBinding()]
                param($FilePath, $ArgumentList, $WorkingDirectory, $RedirectStandardOutput, $RedirectStandardError,
                    $WindowStyle, [switch]$PassThru)
                if ($FilePath -ne $paths.PowerShell -or $WorkingDirectory -ne $context.PackagePath -or -not $PassThru -or
                    $WindowStyle -ne 'Hidden' -or $ArgumentList -notcontains '-ClientSid' -or
                    $RedirectStandardOutput -ne (Join-Path $paths.RuntimeRoot 'worker.stdout.log') -or
                    $RedirectStandardError -ne (Join-Path $paths.RuntimeRoot 'worker.stderr.log')) { throw 'Unexpected worker launch arguments.' }
                $scopeState.WorkerStarts++
                [IO.File]::WriteAllText($paths.RuntimeFile,
                    (@{ pid = 987654; state = 'Ready'; packageHash = $fingerprint } | ConvertTo-Json -Compress))
                $process = [pscustomobject]@{ Id = 987654; HasExited = $false }
                $process | Add-Member -MemberType ScriptMethod -Name Refresh -Value {}
                return $process
            }
            $publish = ${function:Publish-MemLabsControlPackage}
            if ($publish -isnot [scriptblock]) { throw 'The local publication helper was not captured for the shipped callback.' }
            foreach ($definition in $callbackDefinitions) { . $definition }
            $caught = $null
            try { & $operation }
            catch { $caught = $_ }
            if ($ConcurrentCase) {
                Assert-Control -Condition ($null -ne $caught -and $caught.Exception.Message -like '*worker is already running*' -and
                    $scopeState.DirectoryCalls -eq 0 -and $scopeState.PackageChecks -eq 0 -and $scopeState.CredentialWrites -eq 0 -and
                    $scopeState.WorkerStarts -eq 0 -and (Get-FileHash -LiteralPath $secretPath -Algorithm SHA256).Hash -ceq $beforeSecret -and
                    (Get-FileHash -LiteralPath $hostPath -Algorithm SHA256).Hash -ceq $beforeHost) `
                    -Message "A delayed concurrent $ConcurrentCase Start against $ExistingState preserves the active worker's host/credential approval before any writes"
            }
            elseif ($FailPublication) {
                $failure = & $diagnostics
                Assert-Control -Condition ($null -ne $caught -and $failure.failure -eq 'Synthetic locally scoped publication failure' -and
                    $scopeState.WorkerStarts -eq 0) -Message 'Nested elevated-UI callbacks retain the actual publication failure without starting a worker'
            }
            else {
                if ($caught) { throw $caught }
                $observed = @(& $postcondition)
                Assert-Control -Condition ($scopeState.DirectoryCalls -eq 3 -and $scopeState.PackageChecks -eq 1 -and
                    $scopeState.WorkerStarts -eq 1 -and $observed.Count -eq 1 -and $observed[0] -is [bool] -and $observed[0]) `
                    -Message 'Nested elevated-UI installer callbacks can resolve local bootstrap helpers and verify worker readiness'
            }
        }
        Invoke-UiInstallerScopeFixture -FailPublication $false
        Invoke-UiInstallerScopeFixture -FailPublication $true
        foreach ($concurrent in @('SameChanged', 'SameMissing', 'DifferentChanged', 'DifferentMissing')) {
            foreach ($state in @('Ready', 'Busy', 'Starting', 'Stopping', 'Failed')) {
                Invoke-UiInstallerScopeFixture -FailPublication $false -ConcurrentCase $concurrent -ExistingState $state
            }
        }
    }

    & {
        $probe = [pscustomobject]@{ VmReads = 0; JobsStarted = 0; Plans = 0 }
        $statusRoot = Join-Path $fixture 'status-runtime'
        function Get-MemLabsControlPaths { param([string]$ClientSid) [pscustomobject]@{ RuntimeRoot = $statusRoot } }
        $vmFixtureId = [guid]$id
        function Get-VM {
            [CmdletBinding()]
            param([guid]$Id)
            $probe.VmReads++
            $hasId = $PSBoundParameters.ContainsKey('Id')
            @(
                [pscustomobject]@{ Id = $vmFixtureId; Name = 'VM [test]'; State = 'Off'; MemoryAssigned = 0; CPUUsage = 0 },
                [pscustomobject]@{ Id = [guid]::NewGuid(); Name = 'VM [test]'; State = 'Off'; MemoryAssigned = 0; CPUUsage = 0 }
            ) | Where-Object { -not $hasId -or $_.Id -eq $Id }
        }
        function New-MemLabsControlOperationJob {
            param($State, $Method, [guid]$VmId, [guid]$OperationId, [string]$Domain, [string]$ComputerName, [guid]$ResumeOperationId)
            if ($Method -eq 'deploy_domain_member') {
                if ($Domain -ne 'fixture.test' -or $ComputerName -ne 'MCPTEST1') { throw 'Unexpected deployment arguments.' }
            }
            elseif ($VmId -ne [guid]$id -or $Method -notin @('start_vm', 'stop_vm')) { throw 'Unexpected operation arguments.' }
            $probe.JobsStarted++
            [pscustomobject]@{ Id = $OperationId.ToString('D'); Shell = $null; Async = [pscustomobject]@{ IsCompleted = $false } }
        }
        $workerState = [pscustomobject]@{
            Active = $null; Stopping = $false; History = [ordered]@{}
            Runtime = [ordered]@{
                state = 'Ready'; activeOperation = $null; pid = $PID
                startFileTime = $self.StartTime.ToUniversalTime().ToFileTimeUtc().ToString()
                requestCount = 42; deploymentSupported = $false
                lastMcpActivity = @{ method = 'status'; timeUtc = [datetime]::UtcNow.ToString('o'); processId = 12345 }
            }
            ClientSid = $payload.clientSid; PackagePath = $controlRoot; PackageHash = $package.Hash
        }
        $inventory = Invoke-MemLabsControlDispatch -State $workerState -Method inventory -Arguments @{ limit = 1 }
        Assert-Control -Condition ($inventory.items.Count -eq 1 -and $inventory.total -eq 2 -and $inventory.nextOffset -eq 1) -Message 'Inventory paging retains duplicate/bracketed names without treating them as VM identity'
        $accepted = Invoke-MemLabsControlDispatch -State $workerState -Method start_vm -Arguments @{ vmId = $id }
        Assert-Control -Condition ($accepted.state -eq 'Running' -and $probe.JobsStarted -eq 1 -and $workerState.Runtime.state -eq 'Busy') -Message 'Exact-GUID dispatch starts one tracked asynchronous operation'
        $reads = $probe.VmReads
        foreach ($method in @('inventory', 'shutdown', 'start_vm', 'stop_vm', 'delete_vm', 'deploy_domain_member', 'prepare_lab_replacement', 'replace_lab','verify_lab')) {
            $arguments = if ($method -eq 'start_vm') { @{ vmId = $id } } elseif ($method -eq 'stop_vm') { @{ vmId = $id; confirm = $true } }
                elseif ($method -eq 'delete_vm') { @{ vmId = $id; creationOperationId = $id; confirm = $true } }
                elseif ($method -eq 'prepare_lab_replacement') {@{retireVmIds=@($id);domain='cm2609.lab';prefix='CM-';siteCode='P01'}}
                elseif ($method -eq 'replace_lab') {@{planId=$id;confirm=$true}}
                elseif ($method -eq 'verify_lab') {@{sourceOperationId=$id}}
                elseif ($method -eq 'deploy_domain_member') { @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true } } else { @{} }
            Assert-ControlThrows -Action { Invoke-MemLabsControlDispatch -State $workerState -Method $method -Arguments $arguments } `
                -Pattern 'busy' -Message "Busy worker rejects $method without disturbing its active job"
        }
        Assert-Control -Condition ($probe.VmReads -eq $reads -and $probe.JobsStarted -eq 1 -and -not $workerState.Stopping) -Message 'Busy rejections execute no VM commands and do not request shutdown'
        Assert-Control -Condition ((Invoke-MemLabsControlDispatch -State $workerState -Method status).state -eq 'Busy' -and
            (Invoke-MemLabsControlDispatch -State $workerState -Method operation -Arguments @{ operationId = $accepted.operationId }).state -eq 'Running') -Message 'Status and operation results remain responsive while Busy'
        $status = Invoke-MemLabsControlDispatch -State $workerState -Method status
        . (Import-ControlTestFunction -Path (Join-Path $RootPath 'genconfig.ps1') -Name 'Get-CopilotControlStatusPanel')
        $panel = Get-CopilotControlStatusPanel -Status $status
        $rendered = $panel.Values -join "`n"
        Assert-Control -Condition ($status.processId -eq $PID -and $status.uptimeSeconds -ge 0 -and $status.requestCount -eq 42 -and
            $rendered -like '*Worker PID:*' -and $rendered -like '*Last MCP tool request: status*' -and
            $rendered -like "*VM: $id*") -Message 'Actual status values render nonempty host, uptime, MCP activity and active-VM rows'
        foreach ($failure in @('unsuccessful', 'throwing', 'malformed')) {
            $shell = [pscustomobject]@{
                HadErrors = $false; Streams = [pscustomobject]@{ Error = @() }; Disposed = $false
                Failure = $failure; Value = [pscustomobject]@{ success = $false; error = 'Synthetic failed postcondition' }
            }
            $shell | Add-Member -MemberType ScriptMethod -Name EndInvoke -Value {
                param($Handle)
                if ($this.Failure -eq 'throwing') { throw 'Synthetic worker failure' }
                if ($this.Failure -eq 'malformed') { return @('not', 'one-envelope') }
                return $this.Value
            }
            $shell | Add-Member -MemberType ScriptMethod -Name Dispose -Value { $this.Disposed = $true }
            $workerState.Active = [pscustomobject]@{ Id = [guid]::NewGuid().ToString('D'); Shell = $shell; Async = [pscustomobject]@{ IsCompleted = $true } }
            $completion = Complete-MemLabsControlOperation -State $workerState
            Assert-Control -Condition ($completion.state -eq 'Failed' -and -not $completion.result.success -and $shell.Disposed -and
                $null -eq $workerState.Active -and $workerState.Runtime.state -eq 'Ready') -Message "$failure completion remains a failure, releases its runspace, and restores Ready"
        }
        foreach($case in @('caught-failure','caught-success','uncaught-stream','polluted-failure')){
            $realShell=[PowerShell]::Create()
            $body=switch($case){
                'caught-failure' {"try {Write-Error 'handled fixture error' -ErrorAction Stop}catch{};[pscustomobject]@{success=`$false;code='GuestIdentityUnverified';error='Identity observation was not verified';journalOperationId='fixture-correlation'}"}
                'caught-success' {"try {Write-Error 'handled fixture error' -ErrorAction Stop}catch{};[pscustomobject]@{success=`$true}"}
                'uncaught-stream' {"Write-Error 'unhandled fixture error' -ErrorAction Continue;[pscustomobject]@{success=`$false;code='must-not-trust'}"}
                'polluted-failure' {"'unexpected output';[pscustomobject]@{success=`$false;code='must-not-trust'}"}
            }
            $null=$realShell.AddScript($body)
            $realAsync=$realShell.BeginInvoke()
            if(-not $realAsync.AsyncWaitHandle.WaitOne(30000)){throw 'Completion regression did not finish in its bounded interval.'}
            if($case -like 'caught-*'){
                Assert-Control -Condition ($realShell.HadErrors -and $realShell.Streams.Error.Count -eq 0) `
                    -Message 'The regression actually measures sticky HadErrors with an empty live error stream'
            }
            $workerState.Active=[pscustomobject]@{Id=[guid]::NewGuid().ToString('D');Shell=$realShell;Async=$realAsync}
            $realCompletion=Complete-MemLabsControlOperation -State $workerState
            if($case -eq 'caught-failure'){
                Assert-Control -Condition ($realCompletion.state -ceq 'Failed' -and
                    $realCompletion.result.code -ceq 'GuestIdentityUnverified' -and
                    $realCompletion.result.journalOperationId -ceq 'fixture-correlation') `
                    -Message 'A real caught-error runspace preserves its valid structured failed envelope and correlation despite sticky HadErrors'
            }else{
                Assert-Control -Condition ($realCompletion.state -ceq 'Failed' -and
                    $realCompletion.result.error -like '*invalid completion envelope*') `
                    -Message "$case cannot turn caught errors, live error streams or extra output into trusted success/failure data"
            }
            Assert-Control -Condition ($null -eq $workerState.Active -and $workerState.Runtime.state -ceq 'Ready') `
                -Message 'Real completed runspaces release worker ownership after envelope validation'
        }
        $retry = Invoke-MemLabsControlDispatch -State $workerState -Method stop_vm -Arguments @{ vmId = $id; confirm = $true }
        Assert-Control -Condition ($retry.state -eq 'Running' -and $probe.JobsStarted -eq 2) -Message 'A new operation can be accepted after the failed operation is cleaned up'
        $workerState.Active = $null; $workerState.Runtime.state = 'Ready'; $workerState.Runtime.activeOperation = $null
        $workerState.Runtime.lastMcpActivity = $null
        $status = Invoke-MemLabsControlDispatch -State $workerState -Method status
        $status.lastOperation.result.error = "Synthetic 50% failure`nsecond line"
        $rendered = (Get-CopilotControlStatusPanel -Status $status).Values -join '|'
        Assert-Control -Condition ($rendered -like '*no request observed*Ready does not mean Copilot is connected*' -and
            $rendered -like '*Last operation: Failed*' -and $rendered -like '*50 percent  failure second line*' -and
            $rendered -notmatch '[%\r\n]') -Message 'Idle and failed-operation status are explicit, do not claim a connected client, and cannot inject menu formatting'
        Assert-ControlThrows -Action {
            Invoke-MemLabsControlDispatch -State $workerState -Method deploy_domain_member -Arguments @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true }
        } -Pattern 'no approved deployment release' -Message 'An old worker cannot accept a deployment without an approved protected source release'
        function Get-MemLabsControlDomainMemberPlan {
            param([string]$Domain, [string]$Name, [string]$ClientSid, [guid]$ResumeOperationId)
            $probe.Plans++
            [pscustomobject]@{ Name = 'FIX-MCPTEST1'; Domain = $Domain }
        }
        $workerState.Runtime.deploymentSupported = $true
        $deployment = Invoke-MemLabsControlDispatch -State $workerState -Method deploy_domain_member -Arguments @{
            domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $true
        }
        $progressDirectory = Join-Path $statusRoot "Deployments\$($deployment.operationId)"
        $null = [IO.Directory]::CreateDirectory($progressDirectory)
        Write-MemLabsControlJson -Path (Join-Path $progressDirectory 'progress.json') -Value @{
            stage = 'MemLabs provisioning'; phase = 3; vmName = 'FIX-MCPTEST1'; domain = 'fixture.test'
        }
        $status = Invoke-MemLabsControlDispatch -State $workerState -Method status
        $running = Invoke-MemLabsControlDispatch -State $workerState -Method operation -Arguments @{ operationId = $deployment.operationId }
        $rendered = (Get-CopilotControlStatusPanel -Status $status).Values -join '|'
        Assert-Control -Condition ($probe.Plans -eq 1 -and $probe.JobsStarted -eq 3 -and $status.state -eq 'Busy' -and
            $running.progress.phase -eq 3 -and $rendered -like '*VM: FIX-MCPTEST1 | Domain: fixture.test*' -and
            $rendered -like '*Progress: MemLabs provisioning | Phase: 3*') -Message 'A deployment runs asynchronously and the same target/phase progress reaches MCP polling and the UI'
    }

    & {
        . (Import-ControlTestFunction -Path (Join-Path $RootPath 'genconfig.ps1') -Name 'Get-CopilotControlStatusPanel')
        $wireStatus = [pscustomobject]@{ Result = $null }
        function Get-MemLabsControlPaths { [pscustomobject]@{ PipeName = 'status-roundtrip' } }
        function Get-MemLabsControlRuntime { @{ pid = 123; startFileTime = '1'; protocolFeatures = @('clientType') } }
        function Initialize-MemLabsControlTransport {}
        function Invoke-MemLabsControlPipeExchange {
            param($Paths, $Runtime, [string]$Request, [int]$TimeoutMilliseconds)
            $message = $Request | ConvertFrom-Json -AsHashtable
            return (@{ version = 1; id = $message.id; ok = $true; result = $wireStatus.Result } | ConvertTo-Json -Depth 12 -Compress)
        }
        $activityTime = [datetimeoffset]::Parse('2026-11-25T18:17:16+05:30')
        foreach ($case in @('start_vm', 'stop_vm', 'deploy_domain_member', 'failed', 'idle', 'null-result', 'legacy')) {
            $wireStatus.Result = [pscustomobject]@{
                state = 'Busy'; hostName = 'fixture'; processId = 123; version = '1.1.0'; uptimeSeconds = 12; requestCount = 8
                lastMcpActivity = [pscustomobject]@{ timeUtc = $activityTime.ToString('o'); method = 'status'; processId = 456 }
                activeOperation = [pscustomobject]@{ action = $case; operationId = $id; vmId = $id }
                lastOperation = [pscustomobject]@{ state = 'Failed'; operationId = $id; result = [pscustomobject]@{ error = "fixture 50% failure`nsecond line" } }
                progress = $null; deploymentSupported = $true
            }
            if ($case -eq 'deploy_domain_member') {
                $wireStatus.Result.activeOperation = [pscustomobject]@{ action = $case; operationId = $id; vmName = 'FIX-MCPTEST1'; domain = 'fixture.test' }
                $wireStatus.Result.progress = [pscustomobject]@{ stage = 'MemLabs provisioning'; phase = 3 }
            }
            if ($case -in @('failed', 'idle', 'null-result', 'legacy')) {
                $wireStatus.Result.state = 'Ready'; $wireStatus.Result.activeOperation = $null
            }
            if ($case -eq 'idle') { $wireStatus.Result.lastOperation = $null; $wireStatus.Result.lastMcpActivity = $null }
            if ($case -eq 'null-result') { $wireStatus.Result.lastOperation.result = $null }
            if ($case -eq 'legacy') { $wireStatus.Result = [pscustomobject]@{ state = 'Ready'; version = '1.0.0'; activeOperation = $null; deploymentSupported = $false } }
            $decoded = Invoke-MemLabsControlRequest -Method status -ClientType MCP
            $panel = Get-CopilotControlStatusPanel -Status $decoded
            $text = $panel.Values -join '|'
            if ($case -in @('start_vm', 'stop_vm')) {
                Assert-Control -Condition ($decoded.activeOperation -is [Collections.IDictionary] -and $text -like "*VM: $id*") `
                    -Message "Actual request-parser JSON transport retains the $case target row"
            }
            if ($case -eq 'deploy_domain_member') {
                Assert-Control -Condition ($text -like '*VM: FIX-MCPTEST1 | Domain: fixture.test*' -and $text -like '*Progress: MemLabs provisioning | Phase: 3*') `
                    -Message 'Actual JSON transport retains deployment target/domain and phase progress'
            }
            if ($case -in @('start_vm', 'stop_vm', 'deploy_domain_member', 'failed')) {
                Assert-Control -Condition ($text -like '*Last error: fixture 50 percent  failure second line*' -and
                    $text.Contains($activityTime.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss zzz'))) `
                    -Message "Actual JSON transport retains the $case error row and correctly converts typed/offset activity timestamps"
            }
            if ($case -eq 'idle') { Assert-Control -Condition ($text -like '*none (idle)*' -and $text -like '*no request observed*') -Message 'Idle status survives actual JSON transport without claiming a connected MCP client' }
            if ($case -eq 'null-result') { Assert-Control -Condition (-not $panel.Contains('*STATUS7')) -Message 'An explicitly null operation result has no invented error row after JSON transport' }
            if ($case -eq 'legacy') { Assert-Control -Condition ($text -like '*telemetry unavailable*' -and $text -like '*Not enabled*') -Message 'Actual legacy status transport produces a useful compatible panel' }
        }
    }

    & {
        $dc = [pscustomobject]@{
            Id = [guid]::NewGuid(); Name = 'FIX-DC1'; State = 'Running'; Path = 'C:\fixture\vms\fixture.test\FIX-DC1'
            Notes = (@{ domain = 'fixture.test'; role = 'DC'; prefix = 'FIX-'; domainNetBiosName = 'FIXTURE'; adminName = 'admin'; network = '10.20.30.0' } | ConvertTo-Json)
        }
        $oldVm = [pscustomobject]@{ Id = [guid]::NewGuid(); Name = 'FIX-OLD'; State = 'Off'; Path = ''; Notes = '' }
        $vmFixture = @($dc, $oldVm)
        function Get-VM { [CmdletBinding()]param() $vmFixture }
        function Get-VMSwitch {
            [CmdletBinding()]param([string]$Name)
            if ($Name -ne '10.20.30.0') { throw 'Unexpected domain network.' }
            [pscustomobject]@{ Name = $Name }
        }
        $plan = Get-MemLabsControlDomainMemberPlan -Domain 'fixture.test' -Name 'MCPTEST1'
        Assert-Control -Condition ($plan.Name -eq 'FIX-MCPTEST1' -and $plan.Configuration.virtualMachines.Count -eq 1 -and
            $plan.Configuration.virtualMachines[0].role -eq 'DomainMember' -and $plan.PreservedVms.Count -eq 2 -and
            $plan.Configuration.vmOptions.timeZone -eq [TimeZoneInfo]::Local.Id -and -not $plan.Configuration.Contains('cmOptions')) `
            -Message 'New-VM plans preserve existing identities and use domain storage/network/prefix without guessing ConfigMgr or PKI options'
        Assert-ControlThrows -Action { Get-MemLabsControlDomainMemberPlan -Domain 'fixture.test' -Name 'OLD' } `
            -Pattern 'already exists' -Message 'An existing VM is never turned into a rebuild request'
        Assert-ControlThrows -Action { Get-MemLabsControlDomainMemberPlan -Domain 'fixture.test' -Name 'TOOLONGNAME1234' } `
            -Pattern 'too long' -Message 'The full prefixed Windows name must fit the 15-character limit'
        $dc.State = 'Off'
        Assert-ControlThrows -Action { Get-MemLabsControlDomainMemberPlan -Domain 'fixture.test' -Name 'MCPTEST1' } `
            -Pattern 'running MemLabs primary DC' -Message 'Deployment fails before job creation if the existing domain controller is not running'
        $dc.State = 'Running'
        $retainedId = [guid]::NewGuid()
        $retained = [pscustomobject]@{
            Id = $retainedId; Name = 'FIX-MCPTEST1'; State = 'Running'; Path = 'C:\fixture\vms\fixture.test\FIX-MCPTEST1'
            Notes = '{"domain":"fixture.test","role":"DomainMember","operatingSystem":"Server 2025","lastPhaseComplete":2,"inProgress":false}'
        }
        $vmFixture = @($dc, $oldVm, $retained)
        function Get-MemLabsControlOwnedDeploymentVmId {
            param([string]$ClientSid, [guid]$OperationId, [string]$ExpectedName, [string]$Domain)
            if (-not $ClientSid -or $ExpectedName -ne 'FIX-MCPTEST1' -or $Domain -ne 'fixture.test') { throw 'Unexpected ownership lookup.' }
            return $retainedId
        }
        $resumed = Get-MemLabsControlDomainMemberPlan -Domain 'fixture.test' -Name 'MCPTEST1' -ClientSid $payload.clientSid -ResumeOperationId ([guid]$id)
        Assert-Control -Condition ($resumed.ResumeVmId -eq $retainedId -and $resumed.PreservedVms.Count -eq 2 -and
            @($resumed.PreservedVms | Where-Object Id -eq $retainedId).Count -eq 0) `
            -Message 'Owned resumption targets the recorded VM and preserves every other VM rather than treating the target as immutable infrastructure'
        $retained.Id = [guid]::NewGuid()
        Assert-ControlThrows -Action {
            Get-MemLabsControlDomainMemberPlan -Domain 'fixture.test' -Name 'MCPTEST1' -ClientSid $payload.clientSid -ResumeOperationId ([guid]$id)
        } -Pattern 'identity, role, or deployment state changed' -Message 'Replacing a retained VM under the same name cannot authorize resumption'
    }

    & {
        $ownerSid = $payload.clientSid
        $resumeRoot = Join-Path $fixture 'owned-resume'
        $origin = [guid]::NewGuid(); $journalId = [guid]::NewGuid().ToString('N'); $ownedVmId = [guid]::NewGuid()
        $job = Join-Path $resumeRoot ('Deployments\' + $origin.ToString('D'))
        $configPath = Join-Path $job ('vmbuild\config\mcp-' + $origin.ToString('N') + '.json')
        $logs = Join-Path $job 'vmbuild\logs'
        $journal = Join-Path $fixture 'resume-journal\operations.jsonl'
        foreach ($directory in @((Split-Path -Parent $configPath), $logs, (Split-Path -Parent $journal))) { $null = [IO.Directory]::CreateDirectory($directory) }
        $configuration = @{
            vmOptions = @{ domainName = 'fixture.test'; prefix = 'FIX-'; basePath = 'C:\fixture\vms' }
            virtualMachines = @(@{ vmName = 'MCPTEST1'; role = 'DomainMember'; operatingSystem = 'Server 2025' })
        }
        function Get-MemLabsControlPaths {
            param([string]$ClientSid)
            if ($ClientSid -ne $ownerSid) { throw 'Another control owner cannot access this private retained job.' }
            [pscustomobject]@{ RuntimeRoot = $resumeRoot; JournalPath = $journal }
        }
        function Assert-MemLabsControlProtectedPath {
            param([string]$Path, [string]$Boundary)
            if (-not (Test-Path -LiteralPath $Path) -or -not $Path.StartsWith($Boundary + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'No trusted retained path.' }
            Assert-MemLabsControlNoReparsePoint -Path $Path
        }
        foreach ($case in @('valid', 'legacy-empty-progress-target', 'administrator-approved-legacy', 'active-operation', 'wrong-role', 'wrong-domain', 'wrong-config-name',
                'wrong-progress-target', 'wrong-receipt-operation', 'wrong-receipt-name', 'wrong-receipt-domain', 'unproven-creation', 'missing-receipt',
                'invalid-created-id', 'changed-configuration', 'unsupported-approval', 'forged-shared-journal')) {
            $config = $configuration | ConvertTo-Json -Depth 8 | ConvertFrom-Json -AsHashtable
            $progress = @{ domain = 'fixture.test'; vmName = 'FIX-MCPTEST1'; stage = 'Failed; retained for diagnosis' }
            switch ($case) {
                'legacy-empty-progress-target' { $progress.vmName = '' }
                'active-operation' { $progress.stage = 'MemLabs provisioning' }
                'wrong-role' { $config.virtualMachines[0].role = 'DC' }
                'wrong-domain' { $config.vmOptions.domainName = 'other.test' }
                'wrong-config-name' { $config.virtualMachines[0].vmName = 'OTHER' }
                'wrong-progress-target' { $progress.vmName = 'FIX-OTHER' }
            }
            Write-MemLabsControlJson -Path $configPath -Value $config
            Write-MemLabsControlJson -Path (Join-Path $job 'progress.json') -Value $progress
            Write-MemLabsControlJson -Path (Join-Path $logs 'MonitoredDeployment-origin.failure.json') -Value @{ OperationId = $journalId }
            $receipt = @{
                SchemaVersion = 1; OperationId = $origin.ToString('D'); Name = 'FIX-MCPTEST1'; Domain = 'fixture.test'
                VmId = $ownedVmId.ToString('D'); ConfigurationHash = (Get-FileHash -LiteralPath $configPath -Algorithm SHA256).Hash
                ApprovalMode = 'CreatedUnderLease'; InitialTargetAbsent = $true
            }
            switch ($case) {
                'administrator-approved-legacy' { $receipt.ApprovalMode = 'AdministratorApprovedLegacy'; $receipt.Remove('InitialTargetAbsent') }
                'wrong-receipt-operation' { $receipt.OperationId = [guid]::NewGuid().ToString('D') }
                'wrong-receipt-name' { $receipt.Name = 'FIX-OTHER' }
                'wrong-receipt-domain' { $receipt.Domain = 'other.test' }
                'unproven-creation' { $receipt.InitialTargetAbsent = $false }
                'invalid-created-id' { $receipt.VmId = '*' }
                'unsupported-approval' { $receipt.ApprovalMode = 'CallerAsserted' }
            }
            $receiptPath = Join-Path $job 'ownership.json'
            Write-MemLabsControlJson -Path $receiptPath -Value $receipt
            if ($case -eq 'changed-configuration') {
                $config.vmOptions.timeZone = 'UTC'
                Write-MemLabsControlJson -Path $configPath -Value $config
            }
            if ($case -in @('missing-receipt', 'forged-shared-journal')) { Remove-Item -LiteralPath $receiptPath -ErrorAction Stop }
            if ($case -eq 'forged-shared-journal') {
                [IO.File]::WriteAllText($journal, (@{ Event = 'OperationFailed'; OperationId = $journalId
                            Before = @(@{ Name = 'FIX-MCPTEST1'; Exists = $false })
                            After = @(@{ Name = 'FIX-MCPTEST1'; Exists = $true; Id = $ownedVmId.ToString('D') }) } | ConvertTo-Json -Depth 8 -Compress))
            }
            $failure = $null; $actualId = [guid]::Empty
            try { $actualId = Get-MemLabsControlOwnedDeploymentVmId -ClientSid $ownerSid -OperationId $origin -ExpectedName 'FIX-MCPTEST1' -Domain 'fixture.test' }
            catch { $failure = $_ }
            if ($case -in @('valid', 'legacy-empty-progress-target', 'administrator-approved-legacy')) {
                if ($failure) { throw $failure }
                Assert-Control -Condition ($actualId -eq $ownedVmId) -Message "$case retained ownership is proved by its administrator-private receipt and original configuration"
            }
            else { Assert-Control -Condition ($null -ne $failure) -Message "Retained-VM resumption rejects $case rather than broadening authorization" }
        }
        Assert-ControlThrows -Action {
            Get-MemLabsControlOwnedDeploymentVmId -ClientSid 'S-1-5-18' -OperationId $origin -ExpectedName 'FIX-MCPTEST1' -Domain 'fixture.test'
        } -Pattern 'Another control owner' -Message 'A different authenticated owner cannot claim another private deployment'
    }

    & {
        . (Import-ControlTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Write-MemLabsCreatedDeploymentReceipt')
        $receiptRoot = Join-Path $fixture 'private-creation-receipt'
        $null = [IO.Directory]::CreateDirectory($receiptRoot)
        $configurationPath = Join-Path $receiptRoot 'configuration.json'
        [IO.File]::WriteAllText($configurationPath, '{"fixture":"original configuration"}')
        $operationId = [guid]::NewGuid(); $vmId = [guid]::NewGuid(); $started = [datetime]::UtcNow
        $vm = [pscustomobject]@{
            Name = 'FIX-MCPTEST1'; Id = $vmId; CreationTime = $started.AddSeconds(1)
            Notes = '{"domain":"fixture.test","role":"DomainMember","operatingSystem":"Server 2025"}'
        }
        $targets = @($vm)
        function Get-VM { [CmdletBinding()]param() $targets }
        function Write-Log { param([string]$Message, [switch]$LogOnly) }
        $receiptPath = Join-Path $receiptRoot 'ownership.json'
        $output = @(Write-MemLabsCreatedDeploymentReceipt -Path $receiptPath -ConfigurationPath $configurationPath -Name $vm.Name `
            -DomainName 'fixture.test' -OperationId $operationId -StartedUtc $started)
        $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -AsHashtable
        Assert-Control -Condition ($output.Count -eq 0 -and $receipt.VmId -eq $vmId.ToString('D') -and
            $receipt.OperationId -eq $operationId.ToString('D') -and $receipt.ApprovalMode -eq 'CreatedUnderLease' -and
            $receipt.InitialTargetAbsent -eq $true -and $receipt.ConfigurationHash -ceq (Get-FileHash -LiteralPath $configurationPath -Algorithm SHA256).Hash) `
            -Message 'The lease-held creation writer seals exact VM/configuration identity privately without pipeline output'
        Write-MemLabsCreatedDeploymentReceipt -Path $receiptPath -ConfigurationPath $configurationPath -Name $vm.Name `
            -DomainName 'fixture.test' -OperationId $operationId -StartedUtc $started
        $before = (Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash
        $vm.Id = [guid]::NewGuid()
        Assert-ControlThrows -Action {
            Write-MemLabsCreatedDeploymentReceipt -Path $receiptPath -ConfigurationPath $configurationPath -Name $vm.Name `
                -DomainName 'fixture.test' -OperationId $operationId -StartedUtc $started
        } -Pattern 'cannot be reassigned' -Message 'An existing private creation receipt cannot be silently rebound to a replacement VM'
        Assert-Control -Condition ((Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash -ceq $before) `
            -Message 'Rejected creation-receipt reassignment preserves the original authority bytes'
        Remove-Item -LiteralPath $receiptPath -ErrorAction Stop
        $vm.Id = $vmId; $vm.CreationTime = $started.AddHours(-1)
        Assert-ControlThrows -Action {
            Write-MemLabsCreatedDeploymentReceipt -Path $receiptPath -ConfigurationPath $configurationPath -Name $vm.Name `
                -DomainName 'fixture.test' -OperationId $operationId -StartedUtc $started
        } -Pattern 'one new VM' -Message 'A VM predating the new-only operation cannot receive a creation receipt'
        $targets = @()
        Write-MemLabsCreatedDeploymentReceipt -Path $receiptPath -ConfigurationPath $configurationPath -Name $vm.Name `
            -DomainName 'fixture.test' -OperationId $operationId -StartedUtc $started
        Assert-Control -Condition (-not (Test-Path -LiteralPath $receiptPath)) -Message 'Failure before VM creation publishes no ownership authority'
    }

    & {
        $releaseRoot = Join-Path $fixture 'release'
        $null = [IO.Directory]::CreateDirectory($releaseRoot)
        $releaseFiles = @(0..9 | ForEach-Object {
                $path = Join-Path $releaseRoot "$_.ps1"
                [IO.File]::WriteAllText($path, "approved source $_")
                [pscustomobject]@{ Name = "vmbuild/source-$_.ps1"; Path = $path; Hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash; Length = (Get-Item -LiteralPath $path).Length }
            })
        function New-ReleaseFixture {
            param([string]$Suffix, [object[]]$Files = $releaseFiles, [object[]]$Inputs = @())
            $hash = Get-MemLabsControlDeploymentFingerprint -Files $Files -Inputs $Inputs
            $source = [pscustomobject]@{ Files = $Files; Inputs = $Inputs; Hash = $hash; RepositoryRoot = $releaseRoot }
            New-MemLabsControlDeploymentArchive -Source $source -Path (Join-Path $releaseRoot "$Suffix.zip")
        }
        function New-MemLabsControlPrivateDirectory { param([string]$Path) $null = [IO.Directory]::CreateDirectory($Path) }
        function Assert-MemLabsControlProtectedPath { param([string]$Path, [string]$Boundary) Assert-MemLabsControlNoReparsePoint -Path $Path }
        function Get-Acl { [CmdletBinding()]param([string]$LiteralPath) [Security.AccessControl.FileSecurity]::new() }
        function Set-Acl { [CmdletBinding()]param([string]$LiteralPath, $AclObject) }
        $archive = New-ReleaseFixture -Suffix 'valid'
        $installed = Join-Path $releaseRoot 'installed'
        $null = [IO.Directory]::CreateDirectory($installed)
        $published = @(Publish-MemLabsControlDeploymentSource -Deployment $archive -PackagePath $installed)
        Assert-MemLabsControlDeploymentSource -PackagePath $installed -ExpectedHash $archive.sourceHash
        Assert-Control -Condition ($published.Count -eq 0 -and
            [IO.File]::ReadAllText((Join-Path $installed 'deployment\vmbuild\source-0.ps1')) -eq 'approved source 0') `
            -Message 'Pinned deployment archives publish exact verified source bytes without polluting operation output'
        [IO.File]::AppendAllText((Join-Path $installed 'deployment\vmbuild\source-0.ps1'), ' changed')
        Assert-ControlThrows -Action { Assert-MemLabsControlDeploymentSource -PackagePath $installed -ExpectedHash $archive.sourceHash } `
            -Pattern 'no longer matches' -Message 'A deployment cannot load altered installed source bytes'
        $badHash = $archive.Clone(); $badHash.archiveHash = '0' * 64
        Assert-ControlThrows -Action { Publish-MemLabsControlDeploymentSource -Deployment $badHash -PackagePath $releaseRoot } `
            -Pattern 'changed after elevation approval' -Message 'Changed source archives are rejected before extraction'
        $unsafeFiles = @($releaseFiles | ForEach-Object { $_ | Select-Object * })
        $unsafeFiles[1].Name = 'vmbuild/../escape.ps1'
        $unsafe = New-ReleaseFixture -Suffix 'unsafe' -Files $unsafeFiles
        Assert-ControlThrows -Action { Publish-MemLabsControlDeploymentSource -Deployment $unsafe -PackagePath $releaseRoot } `
            -Pattern 'Unsafe deployment archive entry' -Message 'Traversal entries are rejected even with a matching approved archive fingerprint'
        Assert-Control -Condition (@(Get-ChildItem -LiteralPath $releaseRoot -Directory -Force | Where-Object Name -like '.deployment-*').Count -eq 0 -and
            -not (Test-Path -LiteralPath (Join-Path $releaseRoot 'escape.ps1'))) -Message 'Failed extraction removes only its private staging directory and publishes no escaped file'
        $mediaDescriptor = @{ Name = 'azureFiles/_fileList.json'; Hash = 'A' * 64; Length = 42 }
        $withMedia = New-ReleaseFixture -Suffix 'with-approved-media' -Inputs @($mediaDescriptor)
        $mediaPackage = Join-Path $releaseRoot 'media-package'
        $null = [IO.Directory]::CreateDirectory($mediaPackage)
        Publish-MemLabsControlDeploymentSource -Deployment $withMedia -PackagePath $mediaPackage
        $manifestPath = Join-Path $mediaPackage 'deployment\source-manifest.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
        Assert-MemLabsControlDeploymentSource -PackagePath $mediaPackage -ExpectedHash $withMedia.sourceHash
        Assert-Control -Condition ($manifest.inputs.Count -eq 1 -and $manifest.inputs[0].Hash -ceq $mediaDescriptor.Hash) `
            -Message 'An approved source release retains and verifies its pinned input manifest'
        $manifest.inputs[0].Hash = 'B' * 64
        Write-MemLabsControlJson -Path $manifestPath -Value $manifest
        Assert-ControlThrows -Action { Assert-MemLabsControlDeploymentSource -PackagePath $mediaPackage -ExpectedHash $withMedia.sourceHash } `
            -Pattern 'release identity is invalid' -Message 'Altering an installed media fingerprint cannot preserve the approved source-release identity'
        [IO.File]::AppendAllText($releaseFiles[0].Path, ' changed')
        Assert-ControlThrows -Action { New-ReleaseFixture -Suffix 'source-race' } -Pattern 'changed before approval' `
            -Message 'A source-file change between enumeration and archive creation is detected'
        Assert-Control -Condition (-not (Test-Path -LiteralPath (Join-Path $releaseRoot 'source-race.zip'))) `
            -Message 'A failed source snapshot removes its owned temporary archive'
    }

    & {
        $inputRoot = Join-Path $fixture 'approved-inputs'
        $targetRoot = Join-Path $fixture 'approved-input-copies'
        foreach ($relative in @('azureFiles\os', 'azureFiles\tools', 'cache', 'config')) { $null = [IO.Directory]::CreateDirectory((Join-Path $inputRoot $relative)) }
        $imageBytes = [byte[]]::new(2MB + 17)
        [Random]::new(42).NextBytes($imageBytes)
        [IO.File]::WriteAllBytes((Join-Path $inputRoot 'azureFiles\os\SERVER-2025.vhdx'), $imageBytes)
        [IO.File]::WriteAllText((Join-Path $inputRoot 'azureFiles\tools\tool.zip'), 'fixture tool')
        [IO.File]::WriteAllText((Join-Path $inputRoot 'azureFiles\_fileList.json'), '{"Tools":[]}')
        [IO.File]::WriteAllText((Join-Path $inputRoot 'azureFiles\os\SERVER-2025.vhdx.MD5'), 'untrusted marker')
        [IO.File]::WriteAllText((Join-Path $inputRoot 'azureFiles\tools\tool.zip.MD5'), 'untrusted marker')
        [IO.File]::WriteAllText((Join-Path $inputRoot 'cache\vmbuildadmin.txt'), 'fixture credential')
        $storageText = '{"storageAccount":"fixture","containerName":"data","storageToken":"fixture-token-not-real"}'
        [IO.File]::WriteAllText((Join-Path $inputRoot 'config\_storageConfig2026.json'), $storageText)
        [IO.File]::WriteAllText((Join-Path $inputRoot 'config\_StorageConfig2026.1.json'), $storageText)
        [IO.File]::WriteAllText((Join-Path $inputRoot 'config\_storageConfigABCD.json'), '{"not":"an approved filename"}')
        $inputs = @(Get-MemLabsControlDeploymentInputs -VmBuildRoot $inputRoot)
        Assert-Control -Condition ($inputs.Count -eq 3 -and @($inputs.Name | Where-Object { $_ -match '(?i)md5|credential|vmbuildadmin|cache/' }).Count -eq 0) `
            -Message 'Approved input inventories hash image/tool/catalog bytes but never cache markers or guest credentials'
        function Assert-MemLabsControlProtectedPath { param([string]$Path, [string]$Boundary) Assert-MemLabsControlNoReparsePoint -Path $Path }
        foreach ($inputFile in $inputs) {
            $copyOutput = @(Copy-MemLabsControlApprovedInput -InputFile $inputFile -SourceRoot $inputRoot -DestinationRoot $targetRoot)
            Assert-Control -Condition ($copyOutput.Count -eq 0 -and
                (Get-FileHash -LiteralPath (Join-Path $targetRoot $inputFile.Name.Replace('/', '\')) -Algorithm SHA256).Hash -ceq $inputFile.Hash) `
                -Message "Private job input '$($inputFile.Name)' matches its approved SHA256, without operation-output pollution"
        }
        $toolInput = @($inputs | Where-Object Name -eq 'azureFiles/tools/tool.zip')[0]
        $writer = [IO.File]::Open($toolInput.Path, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            Assert-ControlThrows -Action {
                Copy-MemLabsControlApprovedInput -InputFile $toolInput -SourceRoot $inputRoot -DestinationRoot (Join-Path $fixture 'contended-inputs')
            } -Pattern 'being used|another process|sharing' -Message 'A competing media writer is rejected before approving or copying uncertain bytes'
        }
        finally { $writer.Dispose() }
        Copy-MemLabsControlApprovedInput -InputFile $toolInput -SourceRoot $inputRoot -DestinationRoot (Join-Path $fixture 'contended-inputs')
        Assert-ControlThrows -Action { Copy-MemLabsControlApprovedInput -InputFile $toolInput -SourceRoot $inputRoot -DestinationRoot $targetRoot } `
            -Pattern 'already exists' -Message 'Input-copy recovery never overwrites an existing private job artifact'
        Assert-Control -Condition ((Get-FileHash -LiteralPath (Join-Path $targetRoot 'azureFiles\tools\tool.zip') -Algorithm SHA256).Hash -ceq $toolInput.Hash) `
            -Message 'A failed repeat copy preserves the previously verified input'
        foreach ($inputFile in $inputs) {
            [IO.File]::AppendAllText($inputFile.Path, ' changed after Start')
            Assert-ControlThrows -Action {
                Copy-MemLabsControlApprovedInput -InputFile $inputFile -SourceRoot $inputRoot -DestinationRoot (Join-Path $fixture 'tampered-input-copies')
            } -Pattern 'changed since control approval' -Message "Post-Start tampering of '$($inputFile.Name)' is rejected before use even when a mutable cache marker exists"
        }
        $marker = @{ Name = 'azureFiles/tools/tool.zip.MD5'; Hash = 'A' * 64; Length = 1 }
        Assert-ControlThrows -Action { Copy-MemLabsControlApprovedInput -InputFile $marker -SourceRoot $inputRoot -DestinationRoot $targetRoot } `
            -Pattern 'cache hash markers' -Message 'A forged media descriptor cannot import a cache hash marker'
        $traversal = @{ Name = 'azureFiles/tools/../../control/helper.ps1'; Hash = 'A' * 64; Length = 1 }
        Assert-ControlThrows -Action { Copy-MemLabsControlApprovedInput -InputFile $traversal -SourceRoot $inputRoot -DestinationRoot $targetRoot } `
            -Pattern 'Invalid approved' -Message 'Approved-media descriptors cannot escape their fixed input roots'
        function New-MemLabsControlPrivateDirectory { param([string]$Path) $null = [IO.Directory]::CreateDirectory($Path) }
        function Get-Acl { [CmdletBinding()]param([string]$LiteralPath) [Security.AccessControl.FileSecurity]::new() }
        function Set-Acl { [CmdletBinding()]param([string]$LiteralPath, $AclObject) }
        $runtimeRoot = Join-Path $fixture 'credential-runtime'
        $approvedCredentialOutput = @(Save-MemLabsControlHostCredential -VmBuildRoot $inputRoot -RuntimeRoot $runtimeRoot)
        [IO.File]::WriteAllText((Join-Path $inputRoot 'cache\vmbuildadmin.txt'), 'changed after Start')
        [IO.File]::WriteAllText((Join-Path $inputRoot 'config\_storageConfig2026.json'), '{"changed":"after Start"}')
        Assert-Control -Condition ($approvedCredentialOutput.Count -eq 0 -and
            [IO.File]::ReadAllText((Join-Path $runtimeRoot 'Secrets\vmbuildadmin.txt')) -ceq 'fixture credential') `
            -Message 'Elevated Start seals the guest credential separately; later checkout edits cannot change the approved job credential'
        Assert-Control -Condition ([IO.File]::ReadAllText((Join-Path $runtimeRoot 'Secrets\config\_storageConfig2026.json')) -ceq $storageText -and
            [IO.File]::ReadAllText((Join-Path $runtimeRoot 'Secrets\config\_StorageConfig2026.1.json')) -ceq $storageText -and
            -not (Test-Path -LiteralPath (Join-Path $runtimeRoot 'Secrets\config\_storageConfigABCD.json'))) `
            -Message 'Storage approval follows the existing case-insensitive year/minor-version filename contract, rejects other names, and never follows later writable changes'
        Remove-Item -LiteralPath (Join-Path $inputRoot 'config\_storageConfig2026.json') -ErrorAction Stop
        Remove-Item -LiteralPath (Join-Path $inputRoot 'config\_StorageConfig2026.1.json') -ErrorAction Stop
        Save-MemLabsControlHostCredential -VmBuildRoot $inputRoot -RuntimeRoot $runtimeRoot
        Assert-Control -Condition (-not (Test-Path -LiteralPath (Join-Path $runtimeRoot 'Secrets\config\_storageConfig2026.json'))) `
            -Message 'A later explicit approval cannot accidentally reuse a removed storage credential from a previous repository'
    }

    & {
        . (Import-ControlTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name 'Save-MemLabsDeploymentFailure')
        $jobRoot = Join-Path $fixture 'structured-deployment-failure'
        $logs = Join-Path $jobRoot 'vmbuild\logs'
        $null = [IO.Directory]::CreateDirectory($logs)
        $failurePath = Join-Path $logs 'MonitoredDeployment-fixture.failure.json'
        Save-MemLabsDeploymentFailure -Path $failurePath -Stage Coordination -ErrorMessage 'Private untrusted exception must not be returned' `
            -FailureReason ActiveProcessConflict -SafeMessage 'Host coordination is blocked by PID 33372.' `
            -Remediation 'Close only the idle MemLabs window; do not terminate an active deployment.' -ConflictingProcessIds @(33372) `
            -OutputPath (Join-Path $logs 'missing-output.txt') -MonitorPath (Join-Path $logs 'monitor.jsonl') -DiagnosticsPath ''
        $failure = Get-MemLabsControlDeploymentFailure -JobRoot $jobRoot -ExitCode 1
        Assert-Control -Condition ($failure.code -eq 'ActiveProcessConflict' -and $failure.message -like '*PID 33372*' -and
            $failure.remediation -like '*idle MemLabs*' -and $failure.conflictingProcessIds.Count -eq 1 -and $failure.conflictingProcessIds[0] -eq 33372 -and
            ($failure | ConvertTo-Json -Depth 5) -notlike '*Private untrusted exception*') `
            -Message 'Safe coordination reason, remediation and blocking PIDs survive the real monitor file boundary without leaking private exceptions'
        [IO.File]::WriteAllText($failurePath, '{"Stage":"Operation","Error":"Private legacy failure"}')
        $legacyFailure = Get-MemLabsControlDeploymentFailure -JobRoot $jobRoot -ExitCode 37
        Assert-Control -Condition ($legacyFailure.code -eq 'DeploymentFailed' -and $legacyFailure.message -like '*exit code 37*' -and
            $legacyFailure.message -notlike '*Private legacy*') -Message 'Legacy failure files remain explicit failures without exposing untrusted raw errors'
        [IO.File]::WriteAllText($failurePath, '{"FailureReason":"ActiveProcessConflict","ConflictingProcessIds":["private-command-line"]}')
        Assert-ControlThrows -Action { Get-MemLabsControlDeploymentFailure -JobRoot $jobRoot -ExitCode 1 } `
            -Pattern 'blocking-process ID' -Message 'Malformed structured blockers cannot become public arbitrary diagnostic text'
    }

    & {
        $tokens = $null; $parseErrors = $null
        $runnerAst = [Management.Automation.Language.Parser]::ParseFile((Join-Path $controlRoot 'Invoke-ControlDeployment.ps1'), [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { throw $parseErrors[0] }
        $preservation = $runnerAst.Find({
                param($node)
                $node -is [Management.Automation.Language.ForEachStatementAst] -and $node.Variable.VariablePath.UserPath -eq 'old'
            }, $true)
        $identity = [guid]::NewGuid()
        foreach ($case in @('continuous-low', 'continuous-high', 'at-tolerance', 'outside-tolerance', 'reboot-lower', 'reboot-higher', 'changed-id', 'changed-name', 'changed-state', 'missing')) {
            $baseline = if ($case -eq 'continuous-high') { 6000 } else { 60 }
            $plan = [pscustomobject]@{ PreservedVms = @([pscustomobject]@{ Id = $identity; Name = 'FIX-OLD'; State = 'Running'; UptimeSeconds = $baseline }) }
            $preservationClock = [pscustomobject]@{ Elapsed = [TimeSpan]::FromSeconds(300) }
            $current = @([pscustomobject]@{ Id = $identity; Name = 'FIX-OLD'; State = 'Running'; Uptime = [TimeSpan]::FromSeconds($baseline + 300) })
            switch ($case) {
                'reboot-lower' { $current[0].Uptime = [TimeSpan]::FromSeconds(30) }
                'reboot-higher' { $current[0].Uptime = [TimeSpan]::FromSeconds(120) }
                'at-tolerance' { $current[0].Uptime = [TimeSpan]::FromSeconds($baseline + 295) }
                'outside-tolerance' { $current[0].Uptime = [TimeSpan]::FromSeconds($baseline + 294.99) }
                'changed-id' { $current[0].Id = [guid]::NewGuid() }
                'changed-name' { $current[0].Name = 'FIX-OTHER' }
                'changed-state' { $current[0].State = 'Off' }
                'missing' { $current = @() }
            }
            $failure = $null
            try { & ([scriptblock]::Create($preservation.Extent.Text)) }
            catch { $failure = $_ }
            Assert-Control -Condition (($null -eq $failure) -eq ($case -like 'continuous-*' -or $case -eq 'at-tolerance')) `
                -Message "Existing-VM preservation measures elapsed uptime continuity and handles $case correctly"
        }
    }

    & {
        . (Import-ControlTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsLiveOperation.ps1') -Name 'Test-LiveOpsConflictingCommandLine')
        . (Import-ControlTestFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsLiveOperation.ps1') -Name 'Get-LiveOpsConflictingProcesses')
        $mockProcesses = @(
            [pscustomobject]@{ ProcessId = $PID; ParentProcessId = 400001; Name = 'pwsh.exe'; CommandLine = '-File Invoke-ControlBroker.ps1'; CreationDate = Get-Date },
            [pscustomobject]@{ ProcessId = 400001; ParentProcessId = 0; Name = 'pwsh.exe'; CommandLine = 'pwsh -NoExit -Command ./New-Lab.ps1'; CreationDate = Get-Date }
        )
        function Get-CimInstance {
            [CmdletBinding()]
            param([string]$ClassName)
            $mockProcesses
        }
        Assert-Control -Condition (@(Get-LiveOpsConflictingProcesses).Count -eq 0) -Message 'A worker launched directly by the persistent idle UI remains coordinated after installation returns'
        $mockProcesses += [pscustomobject]@{ ProcessId = 400002; ParentProcessId = 0; Name = 'pwsh.exe'; CommandLine = 'pwsh -File C:\memlabs\vmbuild\New-Lab.ps1 -Con Standalone'; CreationDate = Get-Date }
        Assert-Control -Condition (@(Get-LiveOpsConflictingProcesses).Count -eq 1) -Message 'A genuinely separate deployment still blocks mutations; no process-check bypass is used'
    }

    & {
        $policy = [pscustomobject]@{ Owner = 'S-1-5-21-1-2-3-1234'; Writer = 'S-1-5-18' }
        function Get-Acl {
            [CmdletBinding()]
            param([string]$LiteralPath)
            if (-not (Test-Path -LiteralPath $LiteralPath)) { throw 'Unexpected ACL fixture path.' }
            $security = [Security.AccessControl.FileSecurity]::new()
            $security.SetOwner([Security.Principal.SecurityIdentifier]::new($policy.Owner))
            $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
                    [Security.Principal.SecurityIdentifier]::new($policy.Writer),
                    [Security.AccessControl.FileSystemRights]::Write, [Security.AccessControl.AccessControlType]::Allow))
            return $security
        }
        Assert-ControlThrows -Action { Assert-MemLabsControlProtectedPath -Path $fixture -Boundary $fixture } `
            -Pattern 'untrusted owner' -Message 'Worker trust rejects an operator-owned installation boundary'
        $policy.Owner = 'S-1-5-32-544'
        $policy.Writer = 'S-1-5-32-545'
        Assert-ControlThrows -Action { Assert-MemLabsControlProtectedPath -Path $fixture -Boundary $fixture } `
            -Pattern 'writable outside' -Message 'Worker trust rejects write access granted to ordinary users'
        $policy.Writer = 'S-1-5-18'
        Assert-MemLabsControlProtectedPath -Path $fixture -Boundary $fixture
        Assert-Control -Condition $true -Message 'Trusted owner and SYSTEM-only write policy is accepted'
    }
    $junction = Join-Path $fixture 'junction'
    $junctionTarget = Join-Path $fixture 'junction-target'
    $null = New-Item -Path $junctionTarget -ItemType Directory -ErrorAction Stop
    $null = New-Item -Path $junction -ItemType Junction -Target $junctionTarget -ErrorAction Stop
    try {
        Assert-ControlThrows -Action { Assert-MemLabsControlNoReparsePoint -Path (Join-Path $junction 'child') } `
            -Pattern 'Reparse points' -Message 'Worker trust rejects a reparse point in an installation ancestor'
    }
    finally { Remove-Item -LiteralPath $junction -Force -ErrorAction Stop }

    & {
        . (Import-ControlTestFunction -Path (Join-Path $controlRoot 'Install-Control.ps1') -Name 'Publish-MemLabsControlPackage')
        $fault = [pscustomobject]@{ At = 1; Seen = 0 }
        function New-MemLabsControlProtectedDirectory { param([string]$Path) $null = New-Item -Path $Path -ItemType Directory -Force -ErrorAction Stop }
        function Assert-MemLabsControlProtectedPath { param([string]$Path, [string]$Boundary) if (-not $Path.StartsWith($Boundary)) { throw 'Fixture escaped its root.' } }
        function Assert-MemLabsControlPackage {
            param([string]$Path, [string]$Hash)
            $receipt = Get-Content -LiteralPath (Join-Path $Path 'package.json') -Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($receipt.hash -cne $Hash -or $receipt.files.Count -ne 16 -or $receipt.deploymentHash -cne $package.Deployment.Hash) { throw 'Invalid fixture receipt.' }
        }
        function Get-Acl { [CmdletBinding()]param([string]$LiteralPath) [Security.AccessControl.FileSecurity]::new() }
        function Set-Acl { [CmdletBinding()]param([string]$LiteralPath, $AclObject) }
        function Get-FileHash {
            [CmdletBinding()]
            param([string]$LiteralPath, [string]$Algorithm)
            $fault.Seen++
            if ($fault.At -gt 0 -and $fault.Seen -eq $fault.At) { throw 'Synthetic interrupted package copy' }
            Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm -ErrorAction Stop
        }
        foreach ($position in @(1, 3)) {
            $installRoot = Join-Path $fixture "package-$position"
            $null = New-Item -Path (Join-Path $installRoot 'Packages') -ItemType Directory -ErrorAction Stop
            $fixturePaths = [pscustomobject]@{ InstallRoot = $installRoot }
            $fixtureContext = [pscustomobject]@{ PackagePath = Join-Path $installRoot "Packages\$($package.Hash)" }
            $approved = @{}
            foreach ($file in $package.Files) { $approved[$file.Name] = [IO.File]::ReadAllBytes($file.Path) }
            $fault.At = $position; $fault.Seen = 0
            Assert-ControlThrows -Action { Publish-MemLabsControlPackage -Paths $fixturePaths -Context $fixtureContext -Approved $approved -Data $payload } `
                -Pattern 'interrupted package copy' -Message "Interrupted copy at file $position is reported"
            Assert-Control -Condition (-not (Test-Path -LiteralPath $fixtureContext.PackagePath) -and
                @(Get-ChildItem -LiteralPath (Join-Path $installRoot 'Packages') -Force).Count -eq 0) -Message 'Failure publishes no incomplete hash directory and removes its staging data'
            $fault.At = 0; $fault.Seen = 0
            Publish-MemLabsControlPackage -Paths $fixturePaths -Context $fixtureContext -Approved $approved -Data $payload
            Assert-Control -Condition (Test-Path -LiteralPath (Join-Path $fixtureContext.PackagePath 'package.json')) -Message 'Retry of the same version succeeds after the copy fault is removed'
        }
    }

    & {
        . (Import-ControlTestFunction -Path (Join-Path $RootPath 'genconfig.ps1') -Name 'Select-ToolsMenu')
        $global:Common = [pscustomobject]@{ Colors = [pscustomobject]@{ GenConfigNonDefault = 'White'; GenConfigNonDefaultNumber = 'White' } }
        $menu = [pscustomobject]@{ Index = 0; Choices = @('m', 's', 'x', '1', '2', 'ESCAPE'); Actions = @(); ToolModes = @() }
        function Get-Menu2 {
            param($MenuName, $Prompt, $AdditionalOptions, [switch]$NoNewLine, [bool]$test, [switch]$return)
            if ($MenuName -ne 'Tools Menu' -or -not $Prompt -or -not $AdditionalOptions.Contains('M') -or -not $AdditionalOptions.Contains('X')) {
                throw 'Expected existing Tools menu and Copilot controls.'
            }
            $choice = $menu.Choices[$menu.Index]
            $menu.Index++
            return $choice
        }
        function Invoke-CopilotControlMenuAction { param([string]$Action) $menu.Actions += $Action }
        function Invoke-ToolDeployment { param([switch]$Optional) $menu.ToolModes += $Optional.IsPresent }
        try {
            Select-ToolsMenu
            Assert-Control -Condition (($menu.Actions -join ',') -eq 'Start,Status,Stop' -and ($menu.ToolModes -join ',') -eq 'False,True') `
                -Message 'Tools M/S/X invoke Start/Status/Stop without changing existing tool deployment actions'
        }
        finally { Remove-Variable -Name Common -Scope Global -ErrorAction Stop }
    }

    foreach ($scenario in @('registration', 'rendering', 'status', 'pre-worker', 'retry', 'diagnostics')) {
        & {
            . (Import-ControlTestFunction -Path (Join-Path $RootPath 'genconfig.ps1') -Name 'Invoke-CopilotControlMenuAction')
            . (Import-ControlTestFunction -Path (Join-Path $RootPath 'genconfig.ps1') -Name 'Show-CopilotControlFailure')
            . (Import-ControlTestFunction -Path (Join-Path $RootPath 'genconfig.ps1') -Name 'Show-CopilotControlSession')
            . (Import-ControlTestFunction -Path (Join-Path $RootPath 'genconfig.ps1') -Name 'Get-CopilotControlStatusPanel')
            $ui = [pscustomobject]@{
                State = 'Stopped'; MenuCalls = 0; StatusCalls = 0; StopCalls = 0; RetryCalls = 0; Acknowledgements = 0
                StartCalls = 0; DiagnosticsCalls = 0
                Messages = [Collections.Generic.List[object]]::new()
            }
            function Invoke-CopilotControlCommand {
                param([string]$Action)
                switch ($Action) {
                    'Start' {
                        $ui.StartCalls++
                        if ($scenario -eq 'pre-worker') { throw 'Synthetic UAC cancellation before worker startup' }
                        if ($scenario -in @('retry', 'diagnostics') -and $ui.StartCalls -eq 1) { throw 'Synthetic coordination conflict; finish the operation and retry' }
                        $ui.State = 'Ready'
                        if ($scenario -eq 'registration') { throw 'Synthetic registration failure after worker startup' }
                        return [pscustomobject]@{ state = 'Ready'; mcpConfiguration = @(); activeOperation = $null }
                    }
                    'Status' {
                        $ui.StatusCalls++
                        if ($scenario -eq 'status' -and $ui.StatusCalls -eq 1) { throw 'Synthetic status connection failure' }
                        return [pscustomobject]@{ state = $ui.State; activeOperation = $null }
                    }
                    'Stop' {
                        $ui.StopCalls++
                        if ($ui.State -eq 'Busy') { throw 'Synthetic Busy operation cannot be interrupted' }
                        $ui.State = 'Stopped'
                        return [pscustomobject]@{ state = 'Stopped'; activeOperation = $null }
                    }
                    'Diagnostics' {
                        $ui.DiagnosticsCalls++
                        return [pscustomobject]@{
                            latestAttempt = [pscustomobject]@{ attemptId = 'fixture'; state = 'Failed'; error = 'Synthetic coordination conflict' }
                            attemptPath = 'C:\fixture\install.json'; runtimePath = 'C:\fixture\runtime.json'
                            workerErrorLog = 'C:\fixture\stderr.log'; journalPath = 'C:\fixture\operations.jsonl'
                        }
                    }
                    default { throw 'Unexpected UI command.' }
                }
            }
            function Write-Log {
                param([string]$Message, [switch]$Failure, [switch]$Warning)
                $ui.Messages.Add([pscustomobject]@{ Message = $Message; Failure = $Failure.IsPresent; Warning = $Warning.IsPresent })
            }
            function Start-Sleep {
                param([int]$Seconds)
                if ($Seconds -ne 1) { throw 'Unexpected interlock retry interval.' }
                $ui.RetryCalls++
            }
            function Read-Host2 {
                param([string]$Prompt, [switch]$HideHelp)
                if ($Prompt -notlike '*Retry*Diagnostics*Back*' -or -not $HideHelp -or
                    @($ui.Messages | Where-Object Failure).Count -eq 0) { throw 'The failure was not displayed before requesting acknowledgement.' }
                $ui.Acknowledgements++
                if ($scenario -eq 'retry' -and $ui.Acknowledgements -eq 1) { return 'r' }
                if ($scenario -eq 'diagnostics') {
                    if ($ui.Acknowledgements -eq 1) { return 'l' }
                    if ($ui.Acknowledgements -eq 2) { return 'r' }
                }
            }
            function Get-Menu2 {
                param($MenuName, $Prompt, $PreOptions, $AdditionalOptions, [switch]$NoNewLine, [bool]$test, [switch]$return)
                if (-not $MenuName -or -not $Prompt -or -not $PreOptions -or -not $PreOptions.Contains('*STATUS0') -or
                    $AdditionalOptions.Contains('1') -or -not $AdditionalOptions.Contains('X')) {
                    throw 'A deployment menu became reachable while control was not stopped.'
                }
                $ui.MenuCalls++
                if ($ui.MenuCalls -gt 6) { throw 'The interlock fixture failed to make progress.' }
                if ($scenario -eq 'rendering' -and $ui.MenuCalls -eq 1) { throw 'Synthetic escaped menu-render failure' }
                if ($scenario -eq 'registration') {
                    if ($ui.MenuCalls -eq 1) { return 'ESCAPE' }
                    if ($ui.MenuCalls -eq 2) { $ui.State = 'Busy'; return 'x' }
                    $ui.State = 'Ready'
                }
                return 'x'
            }
            Invoke-CopilotControlMenuAction -Action Start
            Assert-Control -Condition ($ui.State -eq 'Stopped' -and $ui.StatusCalls -ge 2) -Message "$scenario failure cannot return to deployment menus until a fresh status verifies Stopped"
            if ($scenario -eq 'registration') {
                Assert-Control -Condition ($ui.StopCalls -eq 2 -and @($ui.Messages | Where-Object { $_.Failure -and $_.Message -match 'registration failure|Busy operation' }).Count -eq 2) `
                    -Message 'Registration failure and Busy shutdown refusal stay visible without escaping the control interlock'
                Assert-Control -Condition ($ui.Acknowledgements -eq 2) -Message 'Start and Busy-stop errors each wait for acknowledgement before the UI redraws'
            }
            if ($scenario -eq 'rendering') {
                Assert-Control -Condition ($ui.RetryCalls -eq 1 -and @($ui.Messages | Where-Object { $_.Failure -and $_.Message -like '*Deployment menus remain locked*' }).Count -eq 1) `
                    -Message 'An exception escaping modal rendering retries the lifecycle interlock instead of returning to Tools'
            }
            if ($scenario -eq 'pre-worker') {
                Assert-Control -Condition ($ui.MenuCalls -eq 0 -and $ui.StopCalls -eq 0) -Message 'A pre-worker cancellation returns safely without inventing a running worker'
                Assert-Control -Condition ($ui.Acknowledgements -eq 1) -Message 'A startup failure stays visible until acknowledged even when no worker was created'
            }
            if ($scenario -eq 'retry') {
                Assert-Control -Condition ($ui.StartCalls -eq 2 -and $ui.Acknowledgements -eq 1) -Message 'Explicit Retry rechecks startup without returning to deployment menus'
            }
            if ($scenario -eq 'diagnostics') {
                Assert-Control -Condition ($ui.StartCalls -eq 2 -and $ui.DiagnosticsCalls -eq 1 -and
                    @($ui.Messages | Where-Object { $_.Message -like '*Startup details: C:\fixture\install.json*' }).Count -eq 1) `
                    -Message 'Diagnostics shows the saved attempt location and allows a deliberate retry in the same recovery screen'
            }
        }
    }

    $selfScript = $PSCommandPath
    foreach ($mismatch in @('none', 'pid', 'start-time', 'image')) {
        $pipe = 'MemLabs-Control-Test-' + [guid]::NewGuid().ToString('N')
        $info = New-TestProcessInfo -Script $selfScript
        foreach ($argument in @('-RootPath', $RootPath, '-PipeWorker', '-PipeName', $pipe)) { $info.ArgumentList.Add($argument) }
        $child = [Diagnostics.Process]::Start($info)
        try {
            $ready = $child.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(20)).GetAwaiter().GetResult()
            if (-not $ready) { throw ('Pipe fixture did not start: ' + $child.StandardError.ReadToEnd()) }
            $peer = $ready | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            if ($mismatch -ne 'none') {
                Assert-ControlThrows -Action {
                    $serverId = if ($mismatch -eq 'pid') { [int]$peer.pid + 1 } else { $peer.pid }
                    $started = if ($mismatch -eq 'start-time') { [long]$peer.started + 1 } else { [long]$peer.started }
                    $image = if ($mismatch -eq 'image') { 'C:\not-the-server.exe' } else { (Get-Process -Id $PID).Path }
                    [MemLabs.Control.Transport]::Exchange($pipe, 'test', $serverId, $started, $image, 3000)
                } -Pattern 'protected runtime record|server identity changed' -Message "The client rejects a pipe with a different server $mismatch"
            }
            else {
                $response = [MemLabs.Control.Transport]::Exchange($pipe, 'fixture-request', $peer.pid, [long]$peer.started, (Get-Process -Id $PID).Path, 3000) |
                    ConvertFrom-Json -AsHashtable -ErrorAction Stop
                Assert-Control -Condition ($response.echo -eq 'fixture-request') -Message 'Real SID-authenticated, PID/start-time/image-bound pipe framing round-trips'
            }
            if (-not $child.WaitForExit(10000)) { throw 'The pipe fixture did not exit after its one request.' }
        }
        finally {
            if (-not $child.HasExited) { Stop-Process -Id $child.Id -Force -ErrorAction Stop; $child.WaitForExit() }
            $child.Dispose()
        }
    }
    $pipe = 'MemLabs-Control-Test-' + [guid]::NewGuid().ToString('N')
    $info = New-TestProcessInfo -Script $selfScript
    foreach ($argument in @('-RootPath', $RootPath, '-PipeWorker', '-PipeName', $pipe, '-PipeOwnerSid', 'S-1-5-21-1-2-3-1234')) { $info.ArgumentList.Add($argument) }
    $child = [Diagnostics.Process]::Start($info)
    try {
        $ready = $child.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(20)).GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        Assert-ControlThrows -Action {
            [MemLabs.Control.Transport]::Exchange($pipe, 'test', $ready.pid, [long]$ready.started, (Get-Process -Id $PID).Path, 3000)
        } -Pattern 'denied|authorized|end of|pipe' -Message 'A pipe restricted to another SID does not authorize the current ordinary caller'
    }
    finally {
        if (-not $child.HasExited) { Stop-Process -Id $child.Id -Force -ErrorAction Stop; $child.WaitForExit() }
        $child.Dispose()
    }
    Assert-ControlThrows -Action { [MemLabs.Control.Transport]::ReadLine([IO.StringReader]::new(('x' * 65537) + "`n")) } `
        -Pattern '64 KiB' -Message 'MCP framing bounds oversized input'

    $info = New-TestProcessInfo -Script $adapter
    $client = [Diagnostics.Process]::Start($info)
    try {
        $requests = @(
            @{ jsonrpc = '2.0'; id = 0; method = 'server/discover' },
            @{ jsonrpc = '2.0'; id = 1; method = 'initialize'; params = @{ protocolVersion = '2025-11-25'; capabilities = @{}; clientInfo = @{ name = 'memlabs-test'; version = '1' } } },
            @{ jsonrpc = '2.0'; method = 'notifications/initialized' },
            @{ jsonrpc = '2.0'; id = 2; method = 'tools/list' },
            @{ jsonrpc = '2.0'; id = 3; method = 'tools/call'; params = @{ name = 'memlabs_stop_vm'; arguments = @{ vmId = $id; confirm = $false } } },
            @{ jsonrpc = '2.0'; id = 4; method = 'tools/call'; params = @{ name = 'run_powershell'; arguments = @{} } },
            @{ jsonrpc = '2.0'; id = 6; method = 'tools/call'; params = @{ name = 'memlabs_deploy_domain_member'; arguments = @{ domain = 'fixture.test'; computerName = 'MCPTEST1'; confirm = $false } } },
            @{ jsonrpc = '2.0'; id = 7; method = 'tools/call'; params = @{ name = 'memlabs_delete_vm'; arguments = @{ vmId = $id; creationOperationId = $id; confirm = $false } } },
            @{ jsonrpc = '2.0'; id = 8; method = 'tools/call'; params = @{ name = 'memlabs_get_diagnostics'; arguments = @{ operationId = $id; path = 'C:\' } } },
            @{jsonrpc='2.0';id=9;method='tools/call';params=@{name='memlabs_replace_lab';arguments=@{planId=$id;confirm=$false}}},
            @{jsonrpc='2.0';id=10;method='tools/call';params=@{name='memlabs_prepare_lab_replacement';arguments=@{retireVmIds=@('*');domain='cm2609.lab';prefix='CM-';siteCode='P01'}}},
            @{jsonrpc='2.0';id=11;method='tools/call';params=@{name='memlabs_verify_lab';arguments=@{sourceOperationId=$id;script='arbitrary'}}},
            @{ jsonrpc = '2.0'; id = 5; method = 'ping' }
        )
        foreach ($request in $requests) { $client.StandardInput.WriteLine(($request | ConvertTo-Json -Depth 8 -Compress)) }
        $client.StandardInput.Close()
        $stdout = $client.StandardOutput.ReadToEndAsync()
        $stderr = $client.StandardError.ReadToEndAsync()
        if (-not $client.WaitForExit(30000)) { throw 'The MCP adapter did not exit after stdin EOF.' }
        $lines = @($stdout.GetAwaiter().GetResult() -split '\r?\n' | Where-Object { $_ })
        $responses = @($lines | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable -ErrorAction Stop })
        $null = $stderr.GetAwaiter().GetResult()
        Assert-Control -Condition ($client.ExitCode -eq 0 -and $responses.Count -eq 12) -Message 'MCP stdout contains exactly one response per request and notifications produce no response'
        Assert-Control -Condition ($responses[0].id -eq 0 -and $responses[0].error.code -eq -32601 -and
            $responses[1].id -eq 1 -and $responses[1].result.protocolVersion -eq '2025-11-25') `
            -Message 'An unsupported discovery probe produces only one error, so the real client can fall back to initialize'
        $tools = $responses[2].result.tools
        $deploymentTool = @($tools | Where-Object name -eq 'memlabs_deploy_domain_member')
        $deleteTool = @($tools | Where-Object name -eq 'memlabs_delete_vm')
        $diagnosticTool = @($tools | Where-Object name -eq 'memlabs_get_diagnostics')
        $replaceTool=@($tools|Where-Object name -CEQ 'memlabs_replace_lab')
        $prepareTool=@($tools|Where-Object name -CEQ 'memlabs_prepare_lab_replacement')
        $verifyTool=@($tools|Where-Object name -CEQ 'memlabs_verify_lab')
        $experimentTool=@($tools|Where-Object name -CEQ 'memlabs_dp_staging_experiment')
        $guestTool=@($tools|Where-Object name -CEQ 'memlabs_run_vm_command')
        Assert-Control -Condition ($tools.Count -eq 15 -and @($tools|Where-Object name -eq 'memlabs_deploy_pki_test_domain').Count -eq 1 -and @($tools|Where-Object name -eq 'memlabs_vm_checkpoint_set').Count -eq 1 -and $replaceTool.Count -eq 1 -and $prepareTool.Count -eq 1 -and
            $guestTool.Count -eq 1 -and -not $guestTool[0].inputSchema.additionalProperties -and
            $guestTool[0].inputSchema.properties.confirm.const -and
            @($guestTool[0].inputSchema.properties.mode.enum).Count -eq 2 -and
            $guestTool[0].inputSchema.required -contains 'postcondition' -and
            $guestTool[0].inputSchema.required -contains 'vmId' -and
            $experimentTool.Count -eq 1 -and $experimentTool[0].annotations.destructiveHint -and
            -not $experimentTool[0].inputSchema.additionalProperties -and $experimentTool[0].inputSchema.properties.confirm.const -and
            $verifyTool.Count -eq 1 -and $verifyTool[0].annotations.readOnlyHint -and -not $verifyTool[0].annotations.destructiveHint -and
            -not $verifyTool[0].inputSchema.additionalProperties -and $verifyTool[0].inputSchema.required[0] -ceq 'sourceOperationId' -and
            $replaceTool[0].annotations.destructiveHint -and $replaceTool[0].inputSchema.properties.confirm.const -and
            $deploymentTool.Count -eq 1 -and $deleteTool.Count -eq 1 -and
            $diagnosticTool.Count -eq 1 -and $diagnosticTool[0].annotations.readOnlyHint -and $deleteTool[0].annotations.destructiveHint -and
            $deleteTool[0].inputSchema.properties.confirm.const -and -not $deleteTool[0].inputSchema.additionalProperties -and
            @($tools.name | Where-Object { $_ -match 'script|shell' }).Count -eq 0 -and
            -not $deploymentTool[0].inputSchema.additionalProperties -and $deploymentTool[0].inputSchema.properties.confirm.const) `
            -Message 'Fixed host tools and the explicitly confirmed VM-scoped guest command have closed request contracts'
        Assert-Control -Condition ($responses[3].error.code -eq -32602 -and $responses[4].error.code -eq -32602 -and
            $responses[5].error.code -eq -32602 -and $responses[6].error.code -eq -32602 -and $responses[7].error.code -eq -32602 -and
            $responses[8].error.code -eq -32602 -and $responses[9].error.code -eq -32602 -and $responses[10].error.code -eq -32602) `
            -Message 'Unconfirmed mutations, arbitrary-shell tools and arbitrary diagnostic paths are rejected before reaching the broker'
        Assert-Control -Condition ($responses[11].id -eq 5 -and $responses[11].Contains('result')) -Message 'The adapter remains responsive after rejected tool requests'
    }
    finally {
        if (-not $client.HasExited) { Stop-Process -Id $client.Id -Force -ErrorAction Stop; $client.WaitForExit() }
        $client.Dispose()
    }
    $parallelClients = [Collections.Generic.List[object]]::new()
    try {
        for ($index=0; $index -lt 4; $index++) {
            $parallelProcess = [Diagnostics.Process]::Start((New-TestProcessInfo -Script $adapter))
            $parallelClients.Add([pscustomobject]@{
                    Process = $parallelProcess
                    Output = $parallelProcess.StandardOutput.ReadToEndAsync()
                    Error = $parallelProcess.StandardError.ReadToEndAsync()
                })
        }
        foreach ($parallelClient in $parallelClients) {
            $requests = @(
                @{ jsonrpc='2.0'; id=1; method='initialize'; params=@{protocolVersion='2025-11-25';capabilities=@{};clientInfo=@{name='parallel-control-test';version='1'}} },
                @{ jsonrpc='2.0'; id=2; method='tools/list' }
                foreach ($requestNumber in 3..10) { @{jsonrpc='2.0';id=$requestNumber;method='ping'} }
            )
            foreach ($request in $requests) { $parallelClient.Process.StandardInput.WriteLine(($request|ConvertTo-Json -Depth 8 -Compress)) }
            $parallelClient.Process.StandardInput.Close()
        }
        foreach ($parallelClient in $parallelClients) {
            if (-not $parallelClient.Process.WaitForExit(30000)) { throw 'A concurrent MCP protocol-only client failed to exit.' }
            $responses = @($parallelClient.Output.GetAwaiter().GetResult() -split '\r?\n' | Where-Object { $_ } |
                ForEach-Object { $_ | ConvertFrom-Json -AsHashtable -ErrorAction Stop })
            $traceErrors = $parallelClient.Error.GetAwaiter().GetResult()
            Assert-Control -Condition ($parallelClient.Process.ExitCode -eq 0 -and $responses.Count -eq 10 -and
                $responses[1].result.tools.Count -eq 15) -Message 'A concurrent protocol-only MCP client retains all response frames and fifteen closed-schema tools'
            Assert-Control -Condition ([string]::IsNullOrWhiteSpace($traceErrors)) -Message 'Concurrent MCP clients serialize adapter traces without sharing errors or protocol stderr'
        }
    }
    finally {
        foreach ($parallelClient in $parallelClients) {
            if (-not $parallelClient.Process.HasExited) { Stop-Process -Id $parallelClient.Process.Id -Force -ErrorAction Stop; $parallelClient.Process.WaitForExit() }
            $parallelClient.Process.Dispose()
        }
    }
    $traceRecords = @([IO.File]::ReadAllLines($adapterTrace) | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable -ErrorAction Stop })
    Assert-Control -Condition ($traceRecords.Count -gt 40 -and @($traceRecords.pid | Sort-Object -Unique).Count -eq 5) `
        -Message 'The real adapter trace writer records every concurrent client only in the isolated scratch sink'
    $traceBlocker = Join-Path $fixture 'trace-blocker'
    [IO.File]::WriteAllText($traceBlocker, 'fixture file, not a directory')
    $failureAdapter = New-ControlAdapterFixture -Directory (Join-Path $fixture 'adapter-failed-trace') -TracePath (Join-Path $traceBlocker 'adapter.jsonl')
    $traceClient = [Diagnostics.Process]::Start((New-TestProcessInfo -Script $failureAdapter))
    try {
        $traceClient.StandardInput.WriteLine('{"jsonrpc":"2.0","id":1,"method":"ping"}')
        $traceClient.StandardInput.Close()
        $output = $traceClient.StandardOutput.ReadToEndAsync()
        $errorOutput = $traceClient.StandardError.ReadToEndAsync()
        if (-not $traceClient.WaitForExit(30000)) { throw 'The trace-failure adapter did not exit after stdin EOF.' }
        $responses = @($output.GetAwaiter().GetResult() -split '\r?\n' | Where-Object { $_ } |
            ForEach-Object { $_ | ConvertFrom-Json -AsHashtable -ErrorAction Stop })
        Assert-Control -Condition ($traceClient.ExitCode -eq 0 -and $responses.Count -eq 1 -and $responses[0].id -eq 1 -and
            $responses[0].Contains('result') -and $errorOutput.GetAwaiter().GetResult() -match 'diagnostics could not be written') `
            -Message 'Trace failures stay explicit on stderr without corrupting protocol responses or EOF shutdown'
    }
    finally {
        if (-not $traceClient.HasExited) { Stop-Process -Id $traceClient.Id -Force -ErrorAction Stop; $traceClient.WaitForExit() }
        $traceClient.Dispose()
    }
    Assert-ControlThrows -Action {
        & (Join-Path $controlRoot 'Invoke-ControlOperation.ps1') -Action start_vm -VmId $id -RequestId $id -ClientSid 'S-1-5-18' -PackageHash ('0' * 64)
    } -Pattern 'protected, versioned installation' -Message 'Direct operation execution from a writable checkout is refused'
    Assert-ControlThrows -Action {
        & (Join-Path $controlRoot 'Invoke-ControlOperation.ps1') -Action delete_vm -VmId $id -RequestId $id `
            -ClientSid 'S-1-5-18' -PackageHash ('0' * 64) -CreationOperationId $id
    } -Pattern 'protected, versioned installation' -Message 'The deletion entrypoint also refuses writable-checkout execution before any VM command'

    [Console]::WriteLine("PASS: Test-CopilotControl ($script:Assertions assertions; no live VM changes)")
}
finally {
    Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction Stop
}
