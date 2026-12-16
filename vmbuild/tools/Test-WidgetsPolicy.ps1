<#
.SYNOPSIS
    Tests protected Widgets policy handling without modifying the host.
#>
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }

function Assert {
    param([bool]$Condition, [string]$Name)
    if (-not $Condition) { throw "FAIL: $Name" }
    Write-Host "PASS: $Name"
}

function Test-Path {
    [CmdletBinding()]
    param([string]$LiteralPath)
    if ($script:FailureStage -eq 'Probe') { throw $script:Failure }
    return $script:KeyExists
}
function New-Item {
    [CmdletBinding()]
    param([string]$Path, [switch]$Force)
    $script:Creates++
    if ($script:FailureStage -eq 'Create') { throw $script:Failure }
}
function New-ItemProperty {
    [CmdletBinding()]
    param([string]$Path, [string]$Name, [string]$PropertyType, [int]$Value, [switch]$Force)
    $script:Writes.Add($Name)
    if ($Name -eq $script:FailureName -and $script:FailureStage -eq 'Write') { throw $script:Failure }
    Assert ($PropertyType -eq 'DWord') 'policy remains a DWORD'
    if ($Name -eq 'AllowNewsAndInterests') { Assert ($Value -eq 0) 'Widgets disable value is unchanged' }
}
function Get-Service { param([string]$Name, $ErrorAction) }
function Get-ItemProperty {
    param([string]$Path, $ErrorAction)
    [pscustomobject]@{ DisableWindowsConsumerFeatures = 1; EnableFirstLogonAnimation = 0 }
}
function Update-Log { param([string]$Text) $script:Logs.Add($Text) }

$sources = @(
    'common\Common.ScriptBlocks.ps1'
    'baseimagestaging\filesToInject\staging\Customize-WindowsSettings.ps1'
)
foreach ($source in $sources) {
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath $source), [ref]$tokens, [ref]$parseErrors)
    Assert (@($parseErrors).Count -eq 0) "$source parses"
    $nodes = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.TryStatementAst] -and
        $node.Body.Statements.Count -gt 0 -and
        $node.Body.Statements[0].Extent.Text.StartsWith('$widgetsPolicyPath =')
    }, $true))
    Assert ($nodes.Count -eq 1) "$source has one isolated Widgets policy handler"
    $handler = [scriptblock]::Create($nodes[0].Extent.Text)

    foreach ($case in @('Existing', 'Missing', 'DeniedWrite', 'SecurityWrite', 'DeniedCreate', 'DeniedProbe', 'Unexpected')) {
        $script:KeyExists = $case -ne 'Missing' -and $case -ne 'DeniedCreate'
        $script:Creates = 0
        $script:Writes = [Collections.Generic.List[string]]::new()
        $script:Logs = [Collections.Generic.List[string]]::new()
        $script:FailureName = 'AllowNewsAndInterests'
        $script:FailureStage = switch ($case) {
            'DeniedCreate' { 'Create' }
            'DeniedProbe' { 'Probe' }
            { $_ -in @('DeniedWrite', 'SecurityWrite', 'Unexpected') } { 'Write' }
            default { '' }
        }
        $script:Failure = if ($case -eq 'SecurityWrite') { [Security.SecurityException]::new('protected') }
            elseif ($case -eq 'Unexpected') { [IO.IOException]::new('unexpected I/O failure') }
            else { [UnauthorizedAccessException]::new('access denied') }
        $warnings = @()
        $thrown = $false
        try { . $handler } catch { $thrown = $true }
        Assert ($thrown -eq ($case -eq 'Unexpected')) "$source / $case preserves failure classification"
        $diagnostics = @($warnings) + @($script:Logs)
        if ($case -like '*Write' -or $case -in @('DeniedCreate', 'DeniedProbe')) {
            Assert (($diagnostics -join ';') -like '*Blocked by Windows:*AllowNewsAndInterests*') "$source / $case reports the blocked setting"
        }
        if ($case -eq 'Existing') { Assert ($script:Creates -eq 0 -and $script:Writes.Count -eq 1) "$source avoids recreating an existing policy key" }
        if ($case -eq 'Missing') { Assert ($script:Creates -eq 1 -and $script:Writes.Count -eq 1) "$source creates a missing policy key" }
    }
}

$machinePath = Join-Path $RootPath 'baseimagestaging\filesToInject\staging\Set-MemLabsMachineSettings.ps1'
if ([IO.File]::Exists($machinePath)) {
    $machine = [scriptblock]::Create([IO.File]::ReadAllText($machinePath))
    foreach ($case in @('Success', 'DeniedWrite', 'SecurityWrite', 'DeniedCreate', 'Unexpected', 'RequiredDenied')) {
        $script:KeyExists = $case -ne 'DeniedCreate'
        $script:Creates = 0
        $script:Writes = [Collections.Generic.List[string]]::new()
        $script:FailureName = if ($case -eq 'RequiredDenied') { 'AllowTelemetry' } else { 'AllowNewsAndInterests' }
        $script:FailureStage = if ($case -eq 'Success') { '' } elseif ($case -eq 'DeniedCreate') { 'Create' } else { 'Write' }
        $script:Failure = if ($case -eq 'SecurityWrite') { [Security.SecurityException]::new('protected') }
            elseif ($case -eq 'Unexpected') { [IO.IOException]::new('unexpected I/O failure') }
            else { [UnauthorizedAccessException]::new('access denied') }
        # Only the Widgets key is absent in the denied-creation scenario.
        function Test-Path {
            [CmdletBinding()]
            param([string]$LiteralPath)
            return $script:KeyExists -or $LiteralPath -ne 'HKLM:\SOFTWARE\Policies\Microsoft\Dsh'
        }
        $warningRecords = @()
        $result = & $machine -WarningVariable warningRecords -WarningAction SilentlyContinue
        $optionalDenied = $case -in @('DeniedWrite', 'SecurityWrite', 'DeniedCreate')
        Assert ($result.Success -eq ($optionalDenied -or $case -eq 'Success')) "shared machine / $case success is accurate"
        Assert (@($result.Blocked).Count -eq [int]$optionalDenied) "shared machine / $case blocked evidence is accurate"
        if ($optionalDenied) {
            Assert (@($result.Errors).Count -eq 0 -and $warningRecords.Count -eq 1) "shared machine / $case warns instead of failing"
            Assert ($result.Message -like '*Blocked by Windows:*AllowNewsAndInterests*') "shared machine / $case does not claim full application"
        }
        Assert ($script:Writes.Contains('TurnOffWindowsCopilot')) "shared machine / $case continues later settings"
    }
}

Write-Host 'All Widgets policy regression checks passed.'
