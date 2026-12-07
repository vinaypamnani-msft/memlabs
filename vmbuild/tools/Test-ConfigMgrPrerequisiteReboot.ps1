#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$phase = [IO.File]::ReadAllText((Join-Path $root 'DSC\phases\Phase8.ps1'))
$gate = [regex]::Match($phase,
    '(?ms)^\s*PendingReboot\s+(\w+)\s*\{(.*?)^\s*\}\s*\$nextDepend\s*=\s*"\[PendingReboot\]\1"')
Assert-True $gate.Success 'CAS/Primary setup has no pending-reboot dependency gate.'
$body = $gate.Groups[2].Value
$name = [regex]::Match($body, "Name\s*=\s*'([^']+)'").Groups[1].Value
$odbc = $phase.LastIndexOf('$nextDepend = "[InstallODBCDriver]ODBCDriverInstall"', $gate.Index)
Assert-True ($name -and $odbc -ge 0 -and $gate.Index -gt $odbc -and
    $body -match 'DependsOn\s*=\s*\$nextDepend' -and
    $body -notmatch 'SkipComponentBasedServicing\s*=\s*\$true') `
    'The reboot gate does not follow prerequisite installation or bypasses CBS reboot requests.'
$following = $phase.Substring($gate.Index + $gate.Length)
Assert-True ($following -match '(?s)^\s*WriteStatus RunScriptWorkflow\s*\{\s*DependsOn\s*=\s*\$nextDepend' -and
    $following -match '(?s)WriteFileOnce CMSvc\s*\{.*?DependsOn\s*=\s*"\[WriteStatus\]RunScriptWorkflow"' -and
    $following -match '(?s)RegisterTaskScheduler RunScriptWorkflow\s*\{.*?DependsOn\s*=\s*"\[WriteFileOnce\]CMSvc"') `
    'The workflow task can start before the reboot gate completes.'

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $root 'DSC\DSC.zip'))
try {
    $entry = $zip.GetEntry('ComputerManagementDsc\DSCResources\DSC_PendingReboot\DSC_PendingReboot.psm1')
    if (-not $entry) { throw 'PendingReboot is not included in the shipped guest modules.' }
    $reader = [IO.StreamReader]::new($entry.Open())
    try { $source = $reader.ReadToEnd() } finally { $reader.Dispose() }
}
finally { $zip.Dispose() }
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw 'Bundled PendingReboot resource has parser errors.' }
foreach ($functionName in @('Test-TargetResource', 'Set-TargetResource')) {
    $definition = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
            }, $true))
    Assert-True ($definition.Count -eq 1) "Cannot import the bundled $functionName implementation."
    . ([scriptblock]::Create($definition[0].Extent.Text))
}
$script:localizedData = @{
    TestingPendingRebootStateMessage = 'Testing {0}'
    SettingPendingRebootStateMessage = 'Setting {0}'
}
$script:Pending = $true
function Get-PendingRebootState {
    [CmdletBinding()]
    param($Name, $SkipComponentBasedServicing, $SkipWindowsUpdate, $SkipPendingFileRename,
        $SkipPendingComputerRename, $SkipCcmClientSDK)
    @{ RebootRequired = $script:Pending -and -not $SkipComponentBasedServicing }
}

$global:DSCMachineStatus = 0
Assert-True (-not (Test-TargetResource -Name $name)) 'Pending CBS servicing was treated as setup-ready.'
Set-TargetResource -Name $name
Assert-True ($global:DSCMachineStatus -eq 1) 'The bundled gate did not request an LCM-owned reboot.'
$script:Pending = $false
$global:DSCMachineStatus = 0
Assert-True (Test-TargetResource -Name $name) 'The gate did not clear after servicing completed.'
Set-TargetResource -Name $name
Assert-True ($global:DSCMachineStatus -eq 0) 'A healthy node was unnecessarily rebooted.'

if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $fixtureRoot = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ("memlabs-reboot-gate-" + [guid]::NewGuid().ToString('N'))))
    $moduleRoot = Join-Path $fixtureRoot 'Modules'
    $oldModulePath = $env:PSModulePath
    try {
        [IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $root 'DSC\DSC.zip'), $moduleRoot)
        $env:PSModulePath = "$moduleRoot;$(Join-Path $PSHOME 'Modules')"
        $configuration = @'
configuration MemLabsRebootGateFixture {
    Import-DscResource -ModuleName PSDesiredStateConfiguration -Name Script
    Import-DscResource -ModuleName ComputerManagementDsc -Name PendingReboot
    Node localhost {
        Script Prerequisites {
            GetScript = { @{ Result = 'fixture' } }
            TestScript = { $true }
            SetScript = {}
        }
        $nextDepend = '[Script]Prerequisites'
        PendingReboot __GATE__ {
__BODY__
        }
    }
}
'@
        $configuration = $configuration.Replace('__GATE__', $gate.Groups[1].Value).Replace('__BODY__', $body)
        . ([scriptblock]::Create($configuration))
        $null = MemLabsRebootGateFixture -OutputPath (Join-Path $fixtureRoot 'Mof')
        $mof = [IO.File]::ReadAllText((Join-Path $fixtureRoot 'Mof\localhost.mof'))
        Assert-True ($mof -match ('ResourceID\s*=\s*"\[PendingReboot\]' + $gate.Groups[1].Value + '"') -and
            $mof -match 'DependsOn\s*=\s*\{\s*"\[Script\]Prerequisites"\s*\}') `
            'The shipped gate did not compile with its prerequisite dependency.'
    }
    finally {
        $env:PSModulePath = $oldModulePath
        if (Test-Path -LiteralPath $fixtureRoot) { Remove-Item -LiteralPath $fixtureRoot -Recurse -Force }
    }
}

Write-Host 'PASS -- setup follows the bundled pending-reboot gate; DSC requests restart only while servicing remains pending.'
