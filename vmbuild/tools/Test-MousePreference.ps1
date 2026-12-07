#requires -Version 5.1
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$script:Assertions = 0
$script:Failures = [Collections.Generic.List[string]]::new()
$script:Messages = [Collections.Generic.List[string]]::new()
$script:Acknowledgements = 0
$script:VisibleAtAcknowledgement = $false

function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:Assertions++
    if (-not $Condition) { $script:Failures.Add($Message) }
}

function Get-TestAst {
    param([string]$Path)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "$Path has parse errors: $($errors -join '; ')" }
    $ast
}

function Write-Log {
    param($Message, [switch]$Warning)
    if ($Warning) { $script:Messages.Add($Message) }
}

function Read-Host2 {
    param($Prompt, [switch]$HideHelp)
    $script:Acknowledgements++
    $script:VisibleAtAcknowledgement = $script:Messages.Count -gt 0
}

$commonAst = Get-TestAst (Join-Path $RootPath 'Common.ps1')
$preferencePath = $commonAst.Find({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -eq '$mousePrefFile'
    }, $true)
$preferenceLoad = $commonAst.Find({
        param($node)
        $node -is [Management.Automation.Language.IfStatementAst] -and
        $node.Clauses[0].Item1.Extent.Text -eq 'Test-Path $mousePrefFile'
    }, $true)
if (-not $preferencePath -or -not $preferenceLoad) { throw 'Missing mouse preference loader.' }
$loadPreference = [scriptblock]::Create(
    'param([string]$startupCachePath) $mouseEnabled = $true; ' +
    $preferencePath.Extent.Text + "`n" + $preferenceLoad.Extent.Text + "`n" + '$mouseEnabled')
$cleanupNodes = @($commonAst.FindAll({
            param($node)
            $node -is [Management.Automation.Language.TryStatementAst] -and
            $node.Body.Statements.Count -eq 1 -and
            $node.Body.Statements[0] -is [Management.Automation.Language.IfStatementAst] -and
            $node.Body.Statements[0].Clauses[0].Item1.Extent.Text -eq '$global:common.CachePath'
        }, $true))
if ($cleanupNodes.Count -ne 1) { throw 'Expected one startup cache-cleanup boundary.' }
$cleanup = [scriptblock]::Create($cleanupNodes[0].Extent.Text)

$generatorAst = Get-TestAst (Join-Path $RootPath 'genconfig.ps1')
$configMenu = $generatorAst.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Select-ConfigMenu'
    }, $true)
if (-not $configMenu) { throw 'Missing Select-ConfigMenu.' }
$toggleClauses = @(
    foreach ($switch in $configMenu.Body.FindAll({
                param($node)
                $node -is [Management.Automation.Language.SwitchStatementAst]
            }, $true)) {
        foreach ($clause in $switch.Clauses) {
            if ($clause.Item1.Extent.Text -eq '"m"') { $clause.Item2 }
        }
    }
)
if ($toggleClauses.Count -ne 1) { throw 'Expected one main-menu mouse toggle.' }
$toggle = [scriptblock]::Create(($toggleClauses[0].Statements | ForEach-Object { $_.Extent.Text }) -join "`n")

$scratch = Join-Path ([IO.Path]::GetTempPath()) ('memlabs-mouse-preference-' + [guid]::NewGuid().ToString('N'))
$originalCommon = Get-Variable -Name Common -Scope Global -ErrorAction SilentlyContinue
$originalCommonValue = if ($originalCommon) { $originalCommon.Value } else { $null }
try {
    New-Item -ItemType Directory -Path $scratch | Out-Null
    $global:Common = [pscustomobject]@{ CachePath = $scratch; MouseEnabled = $true }
    Assert-True (& $loadPreference $scratch) 'An absent preference changed the enabled default.'
    & $toggle
    Assert-True (-not $global:Common.MouseEnabled) 'The menu toggle did not disable mouse support.'
    $preferenceFile = Join-Path $scratch 'mouse-preference.json'
    Assert-True (-not (Get-Content -LiteralPath $preferenceFile -Raw | ConvertFrom-Json).MouseEnabled) 'The disabled preference was not saved.'
    Assert-True ($script:Acknowledgements -eq 0) 'A successful save unexpectedly blocked on acknowledgement.'
    (Get-Item -LiteralPath $preferenceFile).LastWriteTime = (Get-Date).AddDays(-30)
    $expiredFile = Join-Path $scratch 'expired.json'
    $freshFile = Join-Path $scratch 'fresh.json'
    '{}' | Set-Content -LiteralPath $expiredFile
    '{}' | Set-Content -LiteralPath $freshFile
    (Get-Item -LiteralPath $expiredFile).LastWriteTime = (Get-Date).AddDays(-3)
    & $cleanup
    Assert-True (Test-Path -LiteralPath $preferenceFile) 'Startup expired the saved mouse preference.'
    Assert-True (-not (Test-Path -LiteralPath $expiredFile)) 'Normal stale JSON caches stopped expiring.'
    Assert-True (Test-Path -LiteralPath $freshFile) 'Startup deleted a fresh JSON cache.'
    Assert-True (-not (& $loadPreference $scratch)) 'Restarting after cleanup re-enabled mouse support.'
    & $cleanup
    Assert-True (-not (& $loadPreference $scratch)) 'A second startup lost the disabled preference.'

    $global:Common.CachePath = Join-Path $scratch 'missing-directory'
    $script:Messages.Clear()
    & $toggle
    Assert-True ($script:Messages.Count -gt 0) 'A preference save failure was hidden from the user.'
    Assert-True ($script:Acknowledgements -eq 1 -and $script:VisibleAtAcknowledgement) 'The save warning was not visible at the acknowledgement boundary.'
    $global:Common.CachePath = $scratch

    '{"MouseEnabled":false}' | Set-Content -LiteralPath $preferenceFile
    $global:Common.MouseEnabled = $false
    $savedBytes = [IO.File]::ReadAllText($preferenceFile)
    $script:Messages.Clear()
    $script:VisibleAtAcknowledgement = $false
    $lock = [IO.File]::Open($preferenceFile, 'Open', 'ReadWrite', 'None')
    try { & $toggle }
    finally { $lock.Dispose() }
    Assert-True ($script:Messages.Count -gt 0 -and $script:Acknowledgements -eq 2 -and
        $script:VisibleAtAcknowledgement) 'A locked-file save did not retain its warning until acknowledgement.'
    Assert-True ([IO.File]::ReadAllText($preferenceFile) -ceq $savedBytes) 'A failed save destroyed the prior preference.'
    $script:Messages.Clear()
    & $toggle
    Assert-True ($script:Messages.Count -eq 0 -and $script:Acknowledgements -eq 2 -and
        (& $loadPreference $scratch) -eq $global:Common.MouseEnabled) 'Saving did not recover after the file was unlocked.'

    $script:Messages.Clear()
    $lock = [IO.File]::Open($preferenceFile, 'Open', 'ReadWrite', 'None')
    try { $null = & $loadPreference $scratch }
    finally { $lock.Dispose() }
    Assert-True ($script:Messages.Count -gt 0) 'A locked-file read silently reset mouse support.'
    $script:Messages.Clear()
    Assert-True ((& $loadPreference $scratch) -eq $global:Common.MouseEnabled -and
        $script:Messages.Count -eq 0) 'Preference reads did not recover after unlocking.'

    foreach ($invalid in 'not json', '{}', 'null', '[]', '{"MouseEnabled":"false"}',
        '{"MouseEnabled":0}', '{"MouseEnabled":null}') {
        $invalid | Set-Content -LiteralPath $preferenceFile
        $script:Messages.Clear()
        $null = & $loadPreference $scratch
        Assert-True ($script:Messages.Count -gt 0) "Invalid preference '$invalid' silently reset mouse support."
    }
}
finally {
    if ($originalCommon) { $global:Common = $originalCommonValue }
    else { Remove-Variable -Name Common -Scope Global -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force }
}

if ($script:Failures.Count) { throw ($script:Failures -join "`n") }
Write-Host "PASS -- $script:Assertions persistent mouse-preference assertions."
