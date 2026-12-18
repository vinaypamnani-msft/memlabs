<#
.SYNOPSIS
    Exercises automatic MP/RP failure capture without Hyper-V or guest configuration changes.
#>
#requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'Common', Justification = 'Read by the imported failure-capture functions.')]
[CmdletBinding()]
param([string] $RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
function Assert-True {
    param([bool] $Condition, [string] $Message)
    if (-not $Condition) { throw $Message }
}
function Get-TestAst {
    param([string] $Path)
    $tokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw "$Path parse errors: $($parseErrors -join '; ')" }
    return $ast
}
function Get-TestFunction {
    param($Ast, [string] $Name)
    $nodes = @($Ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    Assert-True ($nodes.Count -eq 1) "Expected one $Name definition."
    [scriptblock]::Create($nodes[0].Extent.Text)
}
$commonAst = Get-TestAst (Join-Path $RootPath 'common\Common.ScriptBlocks.ps1')
$validationAst = Get-TestAst (Join-Path $RootPath 'common\Common.Validation.Functional.ps1')
$mpPath = Join-Path $RootPath 'tools\Get-ManagementPointDiagnostics.ps1'
$mpAst = Get-TestAst $mpPath
$setupDefinition = $commonAst.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Save-CMSetupLogsFromVm'
    }, $true)
$prerequisiteGuards = @($setupDefinition.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text.Contains('$Mode') -and
            $node.Clauses[0].Item1.Extent.Text.Contains('$Phase') -and
            $node.Clauses[0].Item2.Extent.Text.Contains('$prereq = [ordered]@{')
        }, $true))
Assert-True ($prerequisiteGuards.Count -eq 1) 'Expected one prerequisite snapshot guard.'
$prerequisiteGuard = [scriptblock]::Create("param(`$Mode, `$Phase) $($prerequisiteGuards[0].Clauses[0].Item1.Extent.Text)")
Assert-True ((& $prerequisiteGuard Failure 3) -and (& $prerequisiteGuard Failure 8) -and
    -not (& $prerequisiteGuard Success 3) -and -not (& $prerequisiteGuard Failure 7)) 'CBS/DISM failure evidence is not scoped to the feature/setup failure phases.'
$workDir = Join-Path ([IO.Path]::GetTempPath()) "MemLabs-RoleDiagnostics-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $workDir
try {
    & {
        $snapshotLoops = @($setupDefinition.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.ForEachStatementAst] -and
                        $node.Variable.Extent.Text -eq '$snapshotPath' -and
                        $node.Condition.Extent.Text.Contains('SqlAoCanaryFailure.json')
                }, $true))
        Assert-True ($snapshotLoops.Count -eq 1) 'The canary failure snapshot is not in the actual automatic artifact loop.'
        $capture = [scriptblock]::Create($snapshotLoops[0].Extent.Text)
        $snapshotFile = Join-Path $workDir 'SqlAoCanaryFailure.json'
        $snapshotFixture = [pscustomobject]@{ Path = $snapshotFile; RunId = [guid]::NewGuid().ToString() }
        function Get-Item {
            [CmdletBinding()]param($LiteralPath)
            if ($LiteralPath -eq 'C:\staging\DSC\SqlAoCanaryFailure.json') {
                return Microsoft.PowerShell.Management\Get-Item -LiteralPath $snapshotFixture.Path
            }
            throw [Management.Automation.ItemNotFoundException]::new('fixture snapshot absent')
        }
        function Get-Content {
            [CmdletBinding()]param($LiteralPath, [switch]$Raw)
            if ($LiteralPath -eq 'C:\staging\DSC\ScriptWorkflow.expected.runid') { return $snapshotFixture.RunId }
            Microsoft.PowerShell.Management\Get-Content -LiteralPath $LiteralPath -Raw
        }
        function Test-Path {
            [CmdletBinding()]param($LiteralPath, $PathType)
            if ($LiteralPath -eq 'C:\staging\DSC\DRSReadinessFailure.json') { return $false }
            if ($LiteralPath -eq 'C:\staging\DSC\SqlAoCanaryFailure.json') { return $true }
            Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
        }
        $cmArtifacts = [Collections.Generic.List[object]]::new()
        $productLogInventory = [Collections.Generic.List[object]]::new()
        $prefix = '{"RunId":"' + $snapshotFixture.RunId + '","Marker":"'
        $suffix = '"}'
        [IO.File]::WriteAllText($snapshotFile, ($prefix + ('x' * (4MB - $prefix.Length - $suffix.Length)) + $suffix),
            [Text.UTF8Encoding]::new($false))
        & $capture
        Assert-True ($cmArtifacts.Count -eq 1 -and $cmArtifacts[0].Bytes -eq 4MB) 'The exact 4 MiB current-run snapshot was not captured.'
        $cmArtifacts.Clear(); $productLogInventory.Clear()
        [IO.File]::AppendAllText($snapshotFile, ' ')
        & $capture
        Assert-True ($cmArtifacts.Count -eq 0 -and
            ($productLogInventory | Where-Object SourcePath -like '*SqlAoCanaryFailure.json').Error -match 'capture bound') `
            'An oversized canary snapshot bypassed its measurable capture limit.'
        $cmArtifacts.Clear(); $productLogInventory.Clear()
        [IO.File]::WriteAllText($snapshotFile, '{"RunId":"stale"}')
        & $capture
        Assert-True ($cmArtifacts.Count -eq 0 -and
            ($productLogInventory | Where-Object SourcePath -like '*SqlAoCanaryFailure.json').Error -match 'current workflow RunId') `
            'Stale canary evidence was attributed to the current deployment.'

        $materialize = @($setupDefinition.Body.EndBlock.Statements | Where-Object {
                ($_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$sqlEvidenceSinceUtc') -or
                ($_ -is [Management.Automation.Language.IfStatementAst] -and
                    $_.Clauses[0].Item1.Extent.Text.Contains('$cmEvidence') -and
                    $_.Clauses[0].Item1.Extent.Text.Contains("'CmArtifacts'"))
            })
        Assert-True ($materialize.Count -eq 2) 'Cannot locate snapshot materialization and its event-window initialization.'
        $failedUtc = [datetime]::UtcNow.AddHours(-1)
        $cmEvidence = [pscustomobject]@{ CmArtifacts = @([pscustomobject]@{
                    Name = 'SqlAoCanaryFailure.json'; Bytes = 100; TailLines = 0
                    Content = (@{ RunId = $snapshotFixture.RunId; FailedAtUtc = $failedUtc.ToString('o') } | ConvertTo-Json)
                }) }
        function Protect-MemLabsLogText { param($Text) $Text }
        function Write-Log { param($Message, [switch]$Warning, [switch]$OutputStream) }
        $logDir = $workDir; $base = 'snapshot-fixture'; $Phase = 8; $VmName = 'CAS'
        . ([scriptblock]::Create(($materialize.Extent.Text -join "`n")))
        Assert-True ([Math]::Abs(($sqlEvidenceSinceUtc - $failedUtc.AddMinutes(-5)).TotalSeconds) -lt 1 -and
            (Test-Path -LiteralPath (Join-Path $workDir 'snapshot-fixture-SqlAoCanaryFailure.json'))) `
            'Host materialization omitted the snapshot or moved the event window past a delayed failure.'
    }
    & {
        . (Get-TestFunction $mpAst 'Invoke-ManagementPointDiagnosticNative')
        $text = Invoke-ManagementPointDiagnosticNative -FilePath $env:ComSpec -Arguments @('/d', '/c', 'echo success&echo stderr 1>&2&exit /b 0')
        Assert-True ($text -match 'success' -and $text -match 'stderr') 'Native stderr disrupted a successful diagnostic.'
        $caught = $null
        try { Invoke-ManagementPointDiagnosticNative -FilePath $env:ComSpec -Arguments @('/d', '/c', 'echo failure 1>&2&exit /b 7') }
        catch { $caught = $_ }
        Assert-True ($caught -and $caught.Exception.Message -match 'exited 7.*failure') 'Native stderr bypassed exit-code reporting.'
    }

    $windows = Join-Path $workDir 'Windows'
    $configDir = Join-Path $windows 'System32\inetsrv\config'
    $null = New-Item -ItemType Directory -Path $configDir -Force
    '<configuration><system.applicationHost><sites><site name="Default Web Site" id="1"><application path="/" applicationPool="DefaultAppPool"><virtualDirectory path="/SMS_MP" physicalPath="E:\SMS_CCM\SMS_MP" userName="fixture-user" password="DO-NOT-EXPORT" /></application></site><site name="SMSWEB" id="2"><application path="/SMS_MP" applicationPool="MPPool"><virtualDirectory path="/" physicalPath="E:\SMS_CCM\SMS_MP" /></application></site></sites></system.applicationHost></configuration>' |
        Set-Content -LiteralPath (Join-Path $configDir 'applicationHost.config') -Encoding UTF8
    if (-not (Get-PSDrive -Name E -ErrorAction SilentlyContinue)) {
        $null = New-PSDrive -Name E -PSProvider FileSystem -Root $workDir -Scope Script
    }
    $savedWindows = $env:windir
    try {
        $env:windir = $windows
        & {
            $localState = [pscustomobject]@{ ModuleFailure = $false; LogFailure = $false; FullReads = 0; TailReads = 0 }
            function Import-Module {
                param($Name, $ErrorAction)
                if ($localState.ModuleFailure) { throw 'synthetic IIS module failure' }
            }
            function Test-Path {
                param([string]$LiteralPath, [string]$PathType, $ErrorAction)
                if ($LiteralPath -like 'HKLM:\*') { return $true }
                return $LiteralPath -in @('E:\SMS\Logs', 'E:\SMS_CCM\SMS_MP', 'E:\Unreadable\Logs')
            }
            function Get-ItemProperty {
                param([string]$LiteralPath, $ErrorAction)
                if ($LiteralPath -like '*\Setup') { return [pscustomobject]@{ 'Installation Directory' = 'E:\Unreadable' } }
                [pscustomobject]@{ LogDirectory = 'E:\SMS\Logs' }
            }
            function Get-Service {
                param($ErrorAction)
                [pscustomobject]@{ Name = 'W3SVC'; Status = 'Running' }
            }
            function Get-WebApplication { param($Site, $ErrorAction) }
            function Get-WebVirtualDirectory {
                param($Site, $ErrorAction)
                [pscustomobject]@{ Path = '/SMS_MP'; PhysicalPath = 'E:\SMS_CCM\SMS_MP' }
            }
            function Get-WebBinding { param($ErrorAction) }
            function Get-ChildItem {
                param([string]$LiteralPath, [string]$Path, [switch]$File, $ErrorAction)
                if ($Path -eq 'C:\staging\InstallFeatureStatus*.txt') {
                    return [pscustomobject]@{ FullName = 'C:\staging\InstallFeatureStatusFixture8.txt'; LastWriteTimeUtc = [datetime]::UtcNow }
                }
                switch ($LiteralPath) {
                    'IIS:\AppPools' { [pscustomobject]@{ Name = 'MPPool'; State = 'Started' }; break }
                    'Cert:\LocalMachine\My' {
                        [pscustomobject]@{ EnhancedKeyUsageList = @([pscustomobject]@{ ObjectId = '1.3.6.1.5.5.7.3.1' }) }
                        break
                    }
                    'E:\SMS\Logs' {
                        [pscustomobject]@{ Name = 'mpMSI.log'; FullName = 'E:\SMS\Logs\mpMSI.log'; Length = 8MB; LastWriteTimeUtc = [datetime]::UtcNow }
                        [pscustomobject]@{ Name = 'MPSetup.log'; FullName = 'E:\SMS\Logs\MPSetup.log'; Length = (8MB + 1); LastWriteTimeUtc = [datetime]::UtcNow }
                        [pscustomobject]@{ Name = 'rcmctrl.log'; FullName = 'E:\SMS\Logs\rcmctrl.log'; Length = 1024; LastWriteTimeUtc = [datetime]::UtcNow }
                        [pscustomobject]@{ Name = 'rcmctrl.lo_'; FullName = 'E:\SMS\Logs\rcmctrl.lo_'; Length = 1024; LastWriteTimeUtc = [datetime]::UtcNow }
                        break
                    }
                    'E:\Unreadable\Logs' { throw 'synthetic directory failure' }
                    default { throw "Unexpected directory: $LiteralPath" }
                }
            }
            function Get-Content {
                param([string]$LiteralPath, [switch]$Raw, [int]$Tail, [int]$TotalCount, $ErrorAction)
                if ($LiteralPath -like 'E:\SMS\Logs\rcmctrl.*') {
                    Assert-True ($Raw -and -not $PSBoundParameters.ContainsKey('Tail')) 'Small current/rolled replication logs were not captured in full.'
                    return "replication evidence from $LiteralPath"
                }
                switch ($LiteralPath) {
                    'C:\staging\InstallFeatureStatusFixture8.txt' { return @('BITS,BITS-IIS-Ext', 'MemLabsFeatureStateVerified=1') }
                    'E:\SMS\Logs\mpMSI.log' {
                        if ($localState.LogFailure) { throw 'synthetic log failure' }
                        Assert-True ($Raw -and -not $PSBoundParameters.ContainsKey('Tail')) 'The 8 MiB boundary was not retained in full.'
                        $localState.FullReads++
                        return 'MSI: Error 25051. Return value 3.'
                    }
                    'E:\SMS\Logs\MPSetup.log' {
                        Assert-True ($Tail -eq 6000 -and -not $Raw) 'Oversized logs lost the 6000-line bound.'
                        $localState.TailReads++
                        return @('setup', 'exit 1603')
                    }
                    default { return Microsoft.PowerShell.Management\Get-Content -LiteralPath $LiteralPath -Raw -ErrorAction Stop }
                }
            }
            $payload = @(& $mpPath -SiteCode NOM -AsJson)
            Assert-True ($payload.Count -eq 1 -and $payload[0] -is [string]) 'MP collector did not return one JSON document.'
            $document = $payload[0] | ConvertFrom-Json
            $provider = $document.Probes | Where-Object Name -eq 'IisProviderEndpoint'
            $configuration = $document.Probes | Where-Object Name -eq 'IisConfigurationFile'
            Assert-True ($provider.Success -and -not $provider.Data[0].Exists -and $configuration.Success) 'Provider and independent IIS evidence were not retained separately.'
            Assert-True (@($configuration.Data[0].Sites.Applications.VirtualDirectories | Where-Object IsSmsMp).Count -eq 2) 'Virtual-directory/application or custom-site endpoint mapping changed.'
            Assert-True ($payload[0] -notmatch 'DO-NOT-EXPORT|fixture-user') 'IIS configuration credentials were exported.'
            Assert-True ($localState.FullReads -eq 1 -and $localState.TailReads -eq 1 -and $document.Logs.Count -eq 4) 'Non-C: logs or exact capture bounds were lost.'
            Assert-True (@($document.Logs | Where-Object { $_.Path -like '*rcmctrl.*' -and $_.Content -match 'replication evidence' }).Count -eq 2) 'Current and rolled replication log bodies are missing.'
            Assert-True (($document.CollectionErrors -join '; ') -match 'synthetic directory failure') 'An inaccessible directory was hidden or suppressed other available logs.'
            $certificate = $document.Probes | Where-Object Name -eq 'PublicCertificateMetadata'
            Assert-True ($certificate.Data[0].EnhancedKeyUsageOids[0] -eq '1.3.6.1.5.5.7.3.1') 'Single-EKU metadata lost its array shape.'
            $receipt = $document.Probes | Where-Object Name -eq 'FeatureReceipts'
            Assert-True $receipt.Data[0].Verified 'Verified feature receipt evidence is missing.'
            $localState.ModuleFailure = $true
            $localState.LogFailure = $true
            $document = (& $mpPath -AsJson) | ConvertFrom-Json
            Assert-True (($document.CollectionErrors -join '; ') -match 'synthetic IIS module failure' -and ($document.CollectionErrors -join '; ') -match 'synthetic log failure') 'MP probe failures were swallowed.'
            $document = (& $mpPath -SiteServerOnly -AsJson) | ConvertFrom-Json
            Assert-True (@($document.Probes | Where-Object Name -like 'Iis*').Count -eq 0) 'Owning-site log collection incorrectly requires an MP.'
        }
    }
    finally { $env:windir = $savedWindows }

    & {
        $definition = Get-TestFunction $commonAst 'Save-CMRoleFailureDiagnostics'
        $definitionText = $definition.ToString().Replace('(Split-Path -Parent $PSScriptRoot)', "'$($RootPath.Replace("'", "''"))'")
        . ([scriptblock]::Create($definitionText))
        $Common = [pscustomobject]@{ LogPath = (Join-Path $workDir 'VMBuild.log') }
        $transportFixture = [pscustomobject]@{
            Mode = 'Success'; Calls = [Collections.Generic.List[object]]::new()
            Payloads = @{}; Messages = [Collections.Generic.List[string]]::new()
            RawPaths = [Collections.Generic.List[string]]::new()
        }
        $primary = [pscustomobject]@{ vmName = 'PRI'; role = 'Primary'; siteCode = 'NOM'; remoteSQLVM = 'SQL'; installRP = $false }
        $mp = [pscustomobject]@{ vmName = 'MP'; role = 'SiteSystem'; siteCode = 'NOM'; installMP = $true }
        $sql = [pscustomobject]@{ vmName = 'SQL'; role = 'DomainMember'; installRP = $true }
        $secondary = [pscustomobject]@{ vmName = 'SEC'; role = 'Secondary'; siteCode = 'SEC'; parentSiteCode = 'NOM' }
        $other = [pscustomobject]@{ vmName = 'OTHER'; role = 'Primary'; siteCode = 'ALT'; installMP = $true; installRP = $true }
        $config = [pscustomobject]@{ vmOptions = [pscustomobject]@{ domainName = 'example.test' }; virtualMachines = @($primary, $mp, $sql, $secondary, $other) }
        function Write-Log {
            param($Text, [switch]$Warning, [switch]$OutputStream, [switch]$LogOnly)
            $transportFixture.Messages.Add("$Text")
            if ($OutputStream) { [pscustomobject]@{ Text = "$Text"; LogLevel = 2 } }
        }
        function Protect-MemLabsLogText { param($Text) $Text.Replace('fixture-known-secret', '[REDACTED]') }
        . (Get-TestFunction (Get-TestAst (Join-Path $RootPath 'common\Common.Config.ps1')) 'ConvertTo-ConfigDiagnosticJson')
        . (Get-TestFunction (Get-TestAst (Join-Path $RootPath 'common\Common.Maintenance.ps1')) 'Protect-VMFixDiagnosticText')
        $safeConvert = ${function:ConvertTo-ConfigDiagnosticJson}
        function ConvertTo-ConfigDiagnosticJson {
            param($Config, $Depth)
            if ($transportFixture.Mode -eq 'RedactionFailure') { throw 'synthetic redaction failure' }
            & $safeConvert -Config $Config -Depth $Depth
        }
        function Invoke-VmCommand {
            param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, [switch]$AsJob, $TimeoutSeconds,
                $SessionMaxRetries, [switch]$SuppressLog, [switch]$RequireDomainIdentity, [switch]$FailOnRemoteError, $DisplayName)
            Assert-True ($AsJob -and $SessionMaxRetries -eq 1 -and $RequireDomainIdentity -and $FailOnRemoteError -and $VmDomainName -eq 'example.test') 'Automatic capture lost its bounded, domain-authenticated transport.'
            $transportFixture.Calls.Add([pscustomobject]@{ VmName = $VmName; DisplayName = $DisplayName; Arguments = $ArgumentList; ScriptBlock = $ScriptBlock })
            if ($DisplayName -eq 'Remove staged role diagnostic') {
                Assert-True ($TimeoutSeconds -eq 30 -and $ArgumentList[0] -match '^C:\\Windows\\Temp\\MemLabs-RoleDiagnostics-[a-f0-9]{32}\.json$') 'Cleanup did not target only the generated artifact.'
                if ($transportFixture.Mode -eq 'CleanupFailure' -and $VmName -eq 'MP') { throw 'synthetic cleanup failure' }
                return [pscustomobject]@{ CommandResult = $true; ScriptBlockFailed = $false }
            }
            $role = ($DisplayName -split ' ')[1]
            $expectedTimeout = if ($role -eq 'RP') { 600 } elseif ($role -eq 'SqlServer') { 90 } else { 180 }
            Assert-True ($TimeoutSeconds -eq $expectedTimeout -and $ArgumentList[1].AsJson) 'Role capture lost its documented budget or JSON mode.'
            if (($transportFixture.Mode -eq 'TransportFailure' -and $VmName -eq 'MP') -or
                ($transportFixture.Mode -eq 'PeerFailure' -and $VmName -eq 'PRI') -or
                ($transportFixture.Mode -eq 'SqlPeerFailure' -and $VmName -eq 'SQLAO2')) {
                return [pscustomobject]@{ CommandResult = $false; ScriptBlockFailed = $true; TimedOut = $true; ErrorDetails = @('synthetic timeout') }
            }
            $document = [ordered]@{
                ComputerName = $VmName; CollectedAt = [datetime]::UtcNow.ToString('o')
                CollectionErrors = @(); Logs = @(); SiteCode = $ArgumentList[1].SiteCode
            }
            if ($role -eq 'RP') { $document.Endpoints = @() } else { $document.Probes = @() }
            if ($role -eq 'SqlServer') {
                $document.Logs = @([pscustomobject]@{ Content = 'captured SQL failure fixture-known-secret' })
            }
            if ($role -in @('DP', 'SiteServer')) {
                $queryLines = @(foreach ($key in @('sig', 'signature', 'token', 'password', 'passwd', 'secret', 'access_token', 'client_secret')) {
                    foreach ($query in @("${key}=fixture-sas", "${key}=fixture-sas&sp=r", "sp=r&${key}=fixture-sas")) {
                        "2026-12-18 03:08:00 /content $query 200"
                    }
                })
                $document.Logs = @([pscustomobject]@{ Content = $queryLines -join "`r`n" })
            }
            if ($role -eq 'DP') {
                Assert-True (-not $ArgumentList[1].ContainsKey('SiteCode') -and
                    $ArgumentList[0] -match 'Read-DpDiagnosticLog') 'DP capture shipped the wrong collector or unsupported arguments.'
            }
            if ($transportFixture.Mode -eq 'ProbeFailure' -and $VmName -eq 'MP') { $document.CollectionErrors = @('synthetic probe failure') }
            if ($transportFixture.Mode -eq 'IdentityMismatch' -and $VmName -eq 'MP') { $document.ComputerName = 'WRONG' }
            $json = $document | ConvertTo-Json -Depth 5
            if ($transportFixture.Mode -eq 'InvalidJson' -and $VmName -eq 'MP') { $json = '{invalid' }
            $transportFixture.Payloads[$ArgumentList[2]] = $json
            $path = if ($transportFixture.Mode -eq 'InvalidManifest' -and $VmName -eq 'MP') { 'C:\unexpected.json' } else { $ArgumentList[2] }
            [pscustomobject]@{
                CommandResult = $true; ScriptBlockFailed = $false
                ScriptBlockOutput = [pscustomobject]@{ Path = $path; Bytes = [Text.Encoding]::UTF8.GetByteCount($json) }
            }
        }
        function Copy-ItemFromVmBounded {
            param($Path, $Destination, $VMName, $VMDomainName, $TimeoutSeconds)
            Assert-True ($TimeoutSeconds -eq 180 -and $VMDomainName -eq 'example.test') 'Role file transfer lost its bound or domain.'
            if ($transportFixture.Mode -eq 'CopyFailure' -and $VMName -eq 'MP') { return $false }
            if ([IO.Path]::GetFileName($Destination) -like 'MemLabs-DpRaw-*') { $transportFixture.RawPaths.Add($Destination) }
            [IO.File]::WriteAllText($Destination, $transportFixture.Payloads[$Path], [Text.UTF8Encoding]::new($false))
            return $true
        }
        $captureOutput = @(Save-CMRoleFailureDiagnostics -VmName PRI -DomainName example.test -Phase 8 -DeployConfig $config)
        Assert-True ($captureOutput.Count -eq 0) 'Role capture leaked logging objects into the caller return stream.'
        $calls = @($transportFixture.Calls | Where-Object DisplayName -like 'Capture *')
        Assert-True ($calls.Count -eq 5 -and 'OTHER' -notin $calls.VmName) "Phase 8 target capture is incorrect (calls=$($calls.Count)): $($transportFixture.Messages -join ' | ')"
        $rpCall = $calls | Where-Object DisplayName -eq 'Capture RP role diagnostics'
        Assert-True ($rpCall.VmName -eq 'SQL' -and $rpCall.Arguments[1].SiteCode -eq 'NOM') 'Remote SQL-hosted RP ownership was guessed incorrectly.'
        $siteCalls = @($calls | Where-Object DisplayName -eq 'Capture SiteServer role diagnostics')
        Assert-True ($siteCalls.Count -eq 2 -and @($siteCalls | Where-Object { -not $_.Arguments[1].SiteServerOnly }).Count -eq 0) 'Owning-site logs incorrectly require local MPs.'
        $stage = $calls[0].ScriptBlock
        $stagePath = Join-Path $workDir 'stage.json'
        $source = 'param([switch]$AsJson) if (-not $AsJson) { throw "JSON mode required" }; ''{"ComputerName":"fixture","Body":"'' + (''x'' * 65536) + ''"}'''
        $manifest = @(& $stage $source @{ AsJson = $true } $stagePath)
        Assert-True ($manifest.Count -eq 1 -and $manifest[0].Bytes -gt 65536 -and ($manifest | ConvertTo-Json).Length -lt 1024) 'Large guest diagnostic bodies crossed the PSDirect return stream.'

        $reportingAst = Get-TestAst (Join-Path $RootPath 'tools\Get-ReportingDiagnostics.ps1')
        $bootstrap = @($reportingAst.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.IfStatementAst] -and
                    $node.Clauses[0].Item1.Extent.Text -eq "-not (Get-Command Invoke-MemLabsBoundedPowerShell -ErrorAction Ignore)"
                }, $true))
        Assert-True ($bootstrap.Count -eq 1) 'Could not locate the actual local reporting worker bootstrap.'
        $bootstrapSource = "param([switch]`$AsJson,[string]`$SiteCode)`n$($bootstrap[0].Extent.Text)`n" + @'
if (-not (Get-Command Test-RoleBootstrapMarker -ErrorAction Ignore) -or
    -not (Get-Command Invoke-MemLabsBoundedPowerShell -ErrorAction Ignore)) {
    throw 'The inline reporting collector did not inherit its bounded-worker helpers.'
}
'{"ComputerName":"fixture","HelperLoaded":true}'
'@
        $bootstrapPath = Join-Path $workDir 'reporting-bootstrap.json'
        $workerSource = "$($rpCall.Arguments[3])`nfunction Test-RoleBootstrapMarker { }"
        $manifest = @(& $rpCall.ScriptBlock $bootstrapSource $rpCall.Arguments[1] $bootstrapPath $workerSource)
        Assert-True ($manifest.Count -eq 1 -and
            (Get-Content -LiteralPath $bootstrapPath -Raw | ConvertFrom-Json).HelperLoaded -and
            $rpCall.Arguments[3] -match 'function Invoke-MemLabsBoundedPowerShell') 'RP failure capture did not ship and load its real process helpers without PSScriptRoot.'

        foreach ($mode in @('Success', 'TransportFailure', 'CopyFailure', 'InvalidManifest', 'InvalidJson', 'IdentityMismatch', 'ProbeFailure', 'CleanupFailure')) {
            $transportFixture.Mode = $mode
            $transportFixture.Calls.Clear()
            $captureOutput = @(Save-CMRoleFailureDiagnostics -VmName MP -DomainName example.test -Phase 11 -DeployConfig $config -Roles MP)
            Assert-True ($captureOutput.Count -eq 0) "$mode role capture leaked logging objects into the caller return stream."
            $statusFile = Get-ChildItem -LiteralPath $workDir -Filter 'MP-Phase11-*-RoleDiagnostics.json' | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
            $status = Get-Content -LiteralPath $statusFile.FullName -Raw | ConvertFrom-Json
            $expected = if ($mode -eq 'Success') { 'Completed' } else { 'Partial' }
            Assert-True ($status.CaptureStatus -eq $expected -and $status.Targets.Count -eq 2) "$mode did not persist accurate automatic capture status."
            Assert-True (@($status.Targets | Where-Object { $_.Role -eq 'SiteServer' -and $_.CaptureStatus -eq 'Completed' }).Count -eq 1) "$mode prevented independent owning-site evidence."
            if ($mode -eq 'CleanupFailure') {
                $captured = $status.Targets | Where-Object Role -eq 'MP'
                Assert-True ($captured.CaptureStatus -eq 'CompletedWithErrors' -and $captured.CleanupError -match 'synthetic cleanup failure' -and (Test-Path -LiteralPath $captured.HostPath)) 'Cleanup failure discarded successful evidence.'
            }
        }
        $transportFixture.Mode = 'Success'
        $transportFixture.Calls.Clear()
        $captureOutput = @(Save-CMRoleFailureDiagnostics -VmName SQL -DomainName example.test -Phase 7 -DeployConfig $config)
        Assert-True ($captureOutput.Count -eq 0) 'Phase 7 role capture leaked logging objects into the caller return stream.'
        Assert-True (@($transportFixture.Calls | Where-Object DisplayName -eq 'Capture RP role diagnostics').Count -eq 1 -and @($transportFixture.Calls | Where-Object DisplayName -eq 'Capture MP role diagnostics').Count -eq 0) 'Phase 7 capture requests MP checks before role provisioning.'

        $pull = [pscustomobject]@{ vmName = 'PULL'; role = 'SiteSystem'; siteCode = 'NOM'; installDP = $true; enablePullDP = $true; pullDPSourceDP = 'SOURCE' }
        $sourceDp = [pscustomobject]@{ vmName = 'SOURCE'; role = 'SiteSystem'; siteCode = 'ALT'; installDP = $true }
        $dpConfig = [pscustomobject]@{ virtualMachines = @($primary, $other, $sql, $pull, $sourceDp) }
        $transportFixture.Calls.Clear()
        $manifestPaths = @(Save-CMRoleFailureDiagnostics -VmName PRI -DomainName example.test -Phase 8 -DeployConfig $dpConfig -Roles DP -OutputDirectory $workDir -PassThru)
        Assert-True ($manifestPaths.Count -eq 1) 'Standalone capture did not return one manifest.'
        $dpStatus = Get-Content -LiteralPath $manifestPaths[0] -Raw | ConvertFrom-Json
        $dpCalls = @($transportFixture.Calls | Where-Object DisplayName -eq 'Capture DP role diagnostics')
        Assert-True (($dpCalls.VmName -join ',') -eq 'PULL,SOURCE' -and $dpStatus.CaptureStatus -eq 'Completed') 'Phase 8 missed the Pull DP or its explicitly configured cross-site source.'
        Assert-True ($dpCalls[0].Arguments[1].ExpectPullDp -and -not $dpCalls[1].Arguments[1].ExpectPullDp) 'A push source DP was required to have Pull DP transfer logs.'
        foreach ($target in $dpStatus.Targets) {
            $saved = Get-Content -LiteralPath $target.HostPath -Raw
            Assert-True ($saved -notmatch 'fixture-sas' -and $saved -match 'REDACTED') 'Saved DP diagnostics leaked a SAS signature.'
        }
        function Get-List {
            param($Type, $DomainName)
            Assert-True ($DomainName -eq 'example.test') 'Pull source fallback was not domain scoped.'
            $sourceDp
        }
        $fallbackConfig = [pscustomobject]@{ virtualMachines = @($primary, $other, $sql, $pull) }
        $transportFixture.Calls.Clear()
        $null = Save-CMRoleFailureDiagnostics -VmName PRI -DomainName example.test -Phase 8 -DeployConfig $fallbackConfig -Roles DP
        Assert-True (@($transportFixture.Calls | Where-Object { $_.VmName -eq 'SOURCE' -and $_.DisplayName -eq 'Capture DP role diagnostics' }).Count -eq 1) 'Partial configuration lost inventory-discovered Pull source evidence.'
        $transportFixture.Mode = 'RedactionFailure'
        $failureDirectory = Join-Path $workDir 'redaction-failure'
        $null = New-Item -ItemType Directory -Path $failureDirectory
        $manifestPaths = @(Save-CMRoleFailureDiagnostics -VmName PRI -DomainName example.test -Phase 8 -DeployConfig $dpConfig -Roles DP -OutputDirectory $failureDirectory -PassThru)
        $failedStatus = Get-Content -LiteralPath $manifestPaths[0] -Raw | ConvertFrom-Json
        Assert-True ($failedStatus.CaptureStatus -eq 'Partial') 'Redaction failure did not produce explicit partial status.'
        foreach ($target in $failedStatus.Targets) {
            Assert-True ($target.CaptureStatus -eq 'Failed' -and -not (Test-Path -LiteralPath $target.HostPath)) 'Redaction failure published raw DP evidence.'
        }
        Assert-True (@($transportFixture.RawPaths | Where-Object { Test-Path -LiteralPath $_ }).Count -eq 0) 'Raw DP staging files survived failed redaction.'
        $transportFixture.Mode = 'Success'
        $sourceDp | Add-Member NoteProperty domain 'other.test'
        $transportFixture.Calls.Clear()
        $null = Save-CMRoleFailureDiagnostics -VmName PRI -DomainName example.test -Phase 8 -DeployConfig $dpConfig -Roles DP
        Assert-True (@($transportFixture.Calls | Where-Object VmName -eq SOURCE).Count -eq 0) 'Pull DP source collection crossed a domain boundary.'

        $cas = [pscustomobject]@{ vmName = 'CAS'; role = 'CAS'; siteCode = 'HUB' }
        $child = [pscustomobject]@{ vmName = 'PRI'; role = 'Primary'; siteCode = 'NOM'; parentSiteCode = 'HUB' }
        $sibling = [pscustomobject]@{ vmName = 'PRI2'; role = 'Primary'; siteCode = 'TWO'; parentSiteCode = 'HUB' }
        $foreign = [pscustomobject]@{ vmName = 'FOREIGN'; role = 'Primary'; siteCode = 'FOR'; parentSiteCode = 'HUB'; domain = 'other.test' }
        $hierarchy = [pscustomobject]@{
            vmOptions = [pscustomobject]@{ domainName = 'example.test' }
            virtualMachines = @($cas, $child, $sibling, $other, $foreign)
        }
        $transportFixture.Calls.Clear()
        $null = Save-CMRoleFailureDiagnostics -VmName CAS -DomainName example.test -Phase 8 -DeployConfig $hierarchy -Roles @()
        $siteCalls = @($transportFixture.Calls | Where-Object DisplayName -eq 'Capture SiteServer role diagnostics')
        Assert-True (($siteCalls.VmName -join ',') -eq 'CAS,PRI,PRI2' -and
            @($siteCalls | Where-Object { -not $_.Arguments[1].SiteServerOnly }).Count -eq 0) 'CAS failure did not collect both sides independently of MP/RP roles, or crossed the hierarchy/domain boundary.'
        $transportFixture.Calls.Clear()
        $null = Save-CMRoleFailureDiagnostics -VmName PRI -DomainName example.test -Phase 8 -DeployConfig $hierarchy -Roles @()
        $siteCalls = @($transportFixture.Calls | Where-Object DisplayName -eq 'Capture SiteServer role diagnostics')
        Assert-True (($siteCalls.VmName -join ',') -eq 'CAS,PRI') 'A Primary failure did not collect its CAS peer, or collected unrelated sibling sites.'
        $transportFixture.Mode = 'PeerFailure'
        $null = Save-CMRoleFailureDiagnostics -VmName CAS -DomainName example.test -Phase 8 -DeployConfig $hierarchy -Roles @()
        $statusFile = Get-ChildItem -LiteralPath $workDir -Filter 'CAS-Phase8-*-RoleDiagnostics.json' | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        $status = Get-Content -LiteralPath $statusFile.FullName -Raw | ConvertFrom-Json
        Assert-True ($status.CaptureStatus -eq 'Partial' -and
            @($status.Targets | Where-Object { $_.CaptureStatus -eq 'Completed' }).Count -eq 2 -and
            @($status.Targets | Where-Object { $_.VmName -eq 'PRI' -and $_.CaptureStatus -eq 'Failed' }).Count -eq 1) 'A failed peer collection suppressed successful source/sibling evidence or lost its failure status.'

        $transportFixture.Mode = 'Success'
        $cas | Add-Member NoteProperty remoteSQLVM SQLAO1
        $sql1 = [pscustomobject]@{ vmName = 'SQLAO1'; role = 'SQLAO'; OtherNode = 'SQLAO2'; sqlInstanceName = 'MSSQLSERVER' }
        $sql2 = [pscustomobject]@{ vmName = 'SQLAO2'; role = 'SQLAO'; OtherNode = 'SQLAO1'; sqlInstanceName = 'LAB' }
        $unrelatedSql = [pscustomobject]@{ vmName = 'UNRELATEDSQL'; role = 'SQLAO'; OtherNode = 'SQLAO1' }
        $hierarchy.virtualMachines += @($sql1, $sql2, $unrelatedSql)
        $transportFixture.Calls.Clear()
        $sqlSince = [datetime]::UtcNow.AddHours(-1)
        $null = Save-CMRoleFailureDiagnostics -VmName CAS -DomainName example.test -Phase 8 -DeployConfig $hierarchy -Roles @() -SqlEvidenceSinceUtc $sqlSince
        $sqlCalls = @($transportFixture.Calls | Where-Object DisplayName -eq 'Capture SqlServer role diagnostics')
        Assert-True (($sqlCalls.VmName -join ',') -eq 'SQLAO1,SQLAO2' -and
            $sqlCalls[0].Arguments[1].InstanceName -eq 'MSSQLSERVER' -and
            $sqlCalls[1].Arguments[1].InstanceName -eq 'LAB' -and
            @($sqlCalls | Where-Object { $_.Arguments[1].SinceUtc -ne $sqlSince }).Count -eq 0) `
            'SQL evidence crossed instance/hierarchy/time boundaries or missed the configured AG peer.'
        $statusFile = Get-ChildItem -LiteralPath $workDir -Filter 'CAS-Phase8-*-RoleDiagnostics.json' | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        $status = Get-Content -LiteralPath $statusFile.FullName -Raw | ConvertFrom-Json
        foreach ($sqlTarget in @($status.Targets | Where-Object Role -eq SqlServer)) {
            Assert-True ((Get-Content -LiteralPath $sqlTarget.HostPath -Raw) -notmatch 'fixture-known-secret') `
                'SQL evidence bypassed the host known-credential redactor.'
        }
        $transportFixture.Mode = 'SqlPeerFailure'
        $null = Save-CMRoleFailureDiagnostics -VmName CAS -DomainName example.test -Phase 8 -DeployConfig $hierarchy -Roles @()
        $statusFile = Get-ChildItem -LiteralPath $workDir -Filter 'CAS-Phase8-*-RoleDiagnostics.json' | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
        $status = Get-Content -LiteralPath $statusFile.FullName -Raw | ConvertFrom-Json
        Assert-True ($status.CaptureStatus -eq 'Partial' -and
            @($status.Targets | Where-Object { $_.VmName -eq 'SQLAO1' -and $_.CaptureStatus -eq 'Completed' }).Count -eq 1 -and
            @($status.Targets | Where-Object { $_.VmName -eq 'SQLAO2' -and $_.CaptureStatus -eq 'Failed' }).Count -eq 1) `
            'An unavailable SQL peer suppressed the other replica or was reported as clean evidence.'
        $transportFixture.Mode = 'Success'
        $transportFixture.Calls.Clear()
        $sql2 | Add-Member NoteProperty domain 'other.test'
        $null = Save-CMRoleFailureDiagnostics -VmName CAS -DomainName example.test -Phase 8 -DeployConfig $hierarchy -Roles @()
        Assert-True (@($transportFixture.Calls | Where-Object VmName -eq SQLAO2).Count -eq 0 -and
            ($transportFixture.Messages -join '; ') -match "same-domain SQLAO diagnostic target 'SQLAO2'") `
            'Foreign-domain SQL metadata was contacted or excluded without an explicit diagnostic.'
    }

    & {
        . (Get-TestFunction $validationAst 'Test-SiteSystemFunctionality')
        . (Get-TestFunction $validationAst 'Test-ReportingFunctionality')
        . (Get-TestFunction $commonAst 'Save-CMSetupLogsFromVm')
        $Common = [pscustomobject]@{ LogPath = (Join-Path $workDir 'VMBuild.log') }
        $hooks = [pscustomobject]@{
            Passed = $true; Throw = $false; CaptureThrows = $false
            Captures = [Collections.Generic.List[object]]::new()
            Messages = [Collections.Generic.List[string]]::new()
        }
        $item = [pscustomobject]@{ vmName = 'MP'; role = 'SiteSystem'; siteCode = 'NOM'; installMP = $true }
        $config = [pscustomobject]@{ vmOptions = [pscustomobject]@{ domainName = 'example.test' }; virtualMachines = @($item) }
        function Write-Progress2 { param($PercentComplete, $Activity, $Status) }
        function Write-Log {
            param($Text, [switch]$Warning, [switch]$OutputStream, [switch]$LogOnly)
            $hooks.Messages.Add("$Text")
            if ($OutputStream) { [pscustomobject]@{ Text = "$Text"; LogLevel = 2 } }
        }
        function Format-TestResult { param($VMName, $RoleLabel, $Result); return $hooks.Passed }
        function Add-Phase11Output { param($Text,$Level); $hooks.Messages.Add("$Text") }
        function Save-CMRoleFailureDiagnostics {
            param($VmName, $DomainName, $Phase, $DeployConfig, $Roles)
            $hooks.Captures.Add([pscustomobject]@{ VmName = $VmName; Phase = $Phase; Roles = $Roles })
            if ($hooks.CaptureThrows) { throw 'synthetic diagnostic failure' }
        }
        function Invoke-VmCommand {
            param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, $DisplayName, [switch]$SuppressLog, [switch]$AsJob, $TimeoutSeconds, $SessionMaxRetries)
            if ($hooks.Throw) { throw 'synthetic validation transport failure' }
            if ($DisplayName -eq 'Capture ConfigMgr provider state') {
                return [pscustomobject]@{ ScriptBlockFailed = $false; ScriptBlockOutput = '{"ProbeStatus":"Completed"}' }
            }
            $output = [pscustomobject]@{ SetupExists = $false; WrapperExists = $false; DscLogExists = $false; AdkArtifacts = @(); CmArtifacts = @(); UpdateDiagnostics = '{"CaptureStatus":"Completed"}' }
            [pscustomobject]@{ ScriptBlockFailed = $false; ScriptBlockOutput = $output }
        }
        Assert-True (Test-SiteSystemFunctionality -VMName MP -CurrentItem $item -DeployConfig $config) 'Healthy MP validation changed its result.'
        Assert-True ($hooks.Captures.Count -eq 0) 'Healthy MP validation ran failure diagnostics.'
        $hooks.Passed = $false
        Assert-True (-not (Test-SiteSystemFunctionality -VMName MP -CurrentItem $item -DeployConfig $config)) 'Failed MP validation was converted to success.'
        Assert-True ($hooks.Captures.Count -eq 1 -and $hooks.Captures[0].Roles -eq 'MP') 'Failed MP validation did not automatically capture evidence.'
        $hooks.CaptureThrows = $true
        $validationOutput = @(Test-SiteSystemFunctionality -VMName MP -CurrentItem $item -DeployConfig $config)
        Assert-True ($validationOutput.Count -eq 1 -and $validationOutput[0] -is [bool] -and -not $validationOutput[0]) 'Diagnostic capture failure polluted the false MP validation result.'
        Assert-True (@($hooks.Messages | Where-Object { $_ -match 'diagnostic capture failed.*synthetic diagnostic failure' }).Count -gt 0) 'Diagnostic capture failure was not logged.'
        $hooks.Throw = $true
        foreach ($role in @('MP', 'RP')) {
            $caught = $null
            $count = $hooks.Captures.Count
            $validationOutput = [Collections.Generic.List[object]]::new()
            try {
                if ($role -eq 'MP') {
                    Test-SiteSystemFunctionality -VMName MP -CurrentItem $item -DeployConfig $config |
                        ForEach-Object { $validationOutput.Add($_) }
                }
                else {
                    Test-ReportingFunctionality -VMName MP -Domain example.test -CurrentItem $item -DeployConfig $config |
                        ForEach-Object { $validationOutput.Add($_) }
                }
            }
            catch { $caught = $_ }
            Assert-True ($caught -and $caught.Exception.Message -match 'synthetic validation transport failure' -and $hooks.Captures.Count -eq ($count + 1)) "$role transport exceptions bypassed capture or were replaced."
            Assert-True ($validationOutput.Count -eq 0) "$role diagnostic failure polluted the validation-exception return stream."
        }
        $hooks.Throw = $false
        $hooks.CaptureThrows = $false
        foreach ($case in @(@{ Phase = 7; Mode = 'Failure'; Capture = $true }, @{ Phase = 8; Mode = 'Failure'; Capture = $true },
                @{ Phase = 8; Mode = 'Success'; Capture = $false }, @{ Phase = 3; Mode = 'Failure'; Capture = $false })) {
            $count = $hooks.Captures.Count
            Save-CMSetupLogsFromVm -VmName MP -DomainName example.test -Phase $case.Phase -Mode $case.Mode -DeployConfig $config
            $expectedCount = if ($case.Capture) { $count + 1 } else { $count }
            Assert-True ($hooks.Captures.Count -eq $expectedCount) "Main failure hook is incorrect for Phase $($case.Phase), $($case.Mode)."
        }
    }
    Write-Host "PASS -- automatic MP/RP failure capture, independent owning-site logs, bounded file staging, truthful partial status, and unchanged validation outcomes (PowerShell $($PSVersionTable.PSVersion))."
}
finally { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction Stop }
