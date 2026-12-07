#requires -Version 7.4
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$script:Assertions = 0
$script:Failures = [Collections.Generic.List[string]]::new()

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
    param($Message, [switch]$Verbose, [switch]$LogOnly)
}

$menuAst = Get-TestAst (Join-Path $RootPath 'common\Common.NewMenu.ps1')
$interop = $menuAst.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Initialize-MenuConsoleInterop'
    }, $true)
if (-not $interop) { throw 'Missing console interop initializer.' }
. ([scriptblock]::Create($interop.Extent.Text))
Initialize-MenuConsoleInterop

$keyStroke = $menuAst.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Get-KeyStroke'
    }, $true)
if (-not $keyStroke) { throw 'Missing Get-KeyStroke.' }
$dispatchNodes = @($keyStroke.Body.FindAll({
            param($node)
            $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$read -gt 0'
        }, $true))
if ($dispatchNodes.Count -ne 1) { throw 'Expected one native input-record dispatcher.' }
# Execute the shipped dispatcher with finite input, without reading or changing the host console.
$dispatch = [scriptblock]::Create(
    'param($Records) $read = 1; foreach ($record in $Records) { $buf = @($record); ' +
    $dispatchNodes[0].Extent.Text + ' }')

function New-MouseRecord {
    param([uint32]$Buttons = 0, [uint32]$Flags = 0)
    [pscustomobject]@{
        EventType = [MemLabsConsole.MouseInput]::MOUSE_EVENT
        MouseEvent = [pscustomobject]@{
            dwMousePosition = [pscustomobject]@{ X = 8; Y = 4 }
            dwButtonState = $Buttons
            dwControlKeyState = [uint32]0
            dwEventFlags = $Flags
        }
    }
}

function Reset-MouseState {
    $script:_lastMouseButtonState = [uint32]0
    $script:_mouseShiftHeld = $false
    $script:_ignoreNextMouseClick = $false
    $script:_lastHoveredIndex = 3
}

$focusLost = [pscustomobject]@{ EventType = 0x0010; FocusEvent = [pscustomobject]@{ bSetFocus = 0 } }
$focusGained = [pscustomobject]@{ EventType = 0x0010; FocusEvent = [pscustomobject]@{ bSetFocus = 1 } }

Reset-MouseState
$result = & $dispatch @((New-MouseRecord -Buttons 1))
Assert-True ($result.IsMouseEvent -and $result.MouseButton -eq 1 -and
    $result.MouseX -eq 8 -and $result.MouseY -eq 4) 'An ordinary focused left click changed.'

foreach ($button in 1, 2) {
    Reset-MouseState
    $result = & $dispatch @($focusLost, $focusGained, (New-MouseRecord -Buttons $button))
    Assert-True ($null -eq $result) "Refocus button $button escaped to menu activation."
    $result = & $dispatch @((New-MouseRecord), (New-MouseRecord -Buttons $button))
    Assert-True ($result.MouseButton -eq $button) "The deliberate click after refocus button $button was lost."

    Reset-MouseState
    $result = & $dispatch @($focusGained, (New-MouseRecord -Buttons $button),
        (New-MouseRecord), (New-MouseRecord -Buttons $button -Flags 2))
    Assert-True ($result.MouseButton -eq $button -and $result.MouseFlags -eq 2) "Refocus button $button swallowed the second press of a double-click."

    foreach ($snapshot in @(
            @{ Buttons = [uint32]0; Flags = 1 },
            @{ Buttons = [uint32]0x00780000; Flags = 4 },
            @{ Buttons = [uint32]4287102976; Flags = 4 },
            @{ Buttons = [uint32]0x00780000; Flags = 8 }
        )) {
        Reset-MouseState
        $result = & $dispatch @($focusGained, (New-MouseRecord -Buttons $button))
        Assert-True ($null -eq $result) "Refocus button $button escaped before the release snapshot."
        $null = & $dispatch @((New-MouseRecord @snapshot))
        $result = & $dispatch @((New-MouseRecord -Buttons $button))
        Assert-True ($result.MouseButton -eq $button) "Snapshot flags $($snapshot.Flags) did not reconcile a missed button-$button release."
    }

    Reset-MouseState
    $null = & $dispatch @((New-MouseRecord -Buttons $button))
    $null = & $dispatch @((New-MouseRecord -Buttons (0x00780000 -bor $button) -Flags 4))
    $result = & $dispatch @((New-MouseRecord -Buttons $button))
    Assert-True ($null -eq $result) "Wheel input invented a release of held button $button."
}

Reset-MouseState
$result = & $dispatch @($focusGained, (New-MouseRecord -Flags 1))
Assert-True ($result.IsMouseEvent -and $result.MouseButton -eq 0) 'Refocus broke hover events.'
$result = & $dispatch @((New-MouseRecord -Flags 1))
Assert-True ($result.MouseButton -eq 0) 'A second hover event changed mouse behavior.'
$result = & $dispatch @((New-MouseRecord -Buttons 1))
Assert-True ($null -eq $result) 'Hovering an already-highlighted row bypassed the refocus click guard.'
$result = & $dispatch @((New-MouseRecord), (New-MouseRecord -Buttons 1))
Assert-True ($result.MouseButton -eq 1) 'Hovering caused more than one refocus click to be swallowed.'

Reset-MouseState
$result = & $dispatch @($focusLost, (New-MouseRecord -Buttons 1))
Assert-True ($null -eq $result) 'Focus loss did not guard a click arriving before focus gain.'
Reset-MouseState
$script:_lastMouseButtonState = [uint32]1
$result = & $dispatch @($focusLost, $focusGained, (New-MouseRecord -Buttons 1))
Assert-True ($null -eq $result) 'A stale held button escaped the refocus guard.'
$result = & $dispatch @((New-MouseRecord), (New-MouseRecord -Buttons 1))
Assert-True ($result.MouseButton -eq 1) 'A stale held button consumed an extra deliberate click.'

Reset-MouseState
$result = & $dispatch @($focusGained, (New-MouseRecord -Buttons 0x00780000 -Flags 4))
Assert-True ($result.MouseButton -eq 3) 'Refocus broke wheel paging.'
$result = & $dispatch @((New-MouseRecord -Buttons 1))
Assert-True ($null -eq $result) 'Wheel input cleared the pending refocus click guard.'

Reset-MouseState
$script:_lastMouseButtonState = [uint32]2
$result = & $dispatch @((New-MouseRecord -Buttons 3))
Assert-True ($result.MouseButton -eq 1) 'A stuck right button changed a left click into Back.'

if ($script:Failures.Count) { throw ($script:Failures -join "`n") }
Write-Host "PASS -- $script:Assertions mouse focus and button-state assertions."
