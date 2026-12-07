#requires -Version 5.1
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }

function Import-TestFunction {
    param([string]$Path, [string]$Name)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "$Path has parse errors: $($errors -join '; ')" }
    $definitions = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    if ($definitions.Count -ne 1) { throw "Expected one $Name definition, found $($definitions.Count)." }
    [scriptblock]::Create($definitions[0].Extent.Text)
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

. (Import-TestFunction -Path (Join-Path $RootPath 'common\Common.HyperV.ps1') -Name 'Start-VM2')
. (Import-TestFunction -Path (Join-Path $RootPath 'common\Common.DownloadCache.ps1') -Name 'Dismount-MissingMemlabsTransientIsosFromVm')

$script:IsoRoot = 'C:\fixture\azureFiles'
function Reset-Fixture {
    $script:VM = [pscustomobject]@{
        Name = 'MEMLABS-STARTUP-' + [guid]::NewGuid().ToString('N')
        State = 'Off'
    }
    $script:Drives = @()
    $script:ExistingPaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $script:Ejected = [System.Collections.Generic.List[string]]::new()
    $script:Logs = [System.Collections.Generic.List[string]]::new()
    $script:Mode = 'Ready'
    $script:StartCalls = 0
    $script:DvdQueries = 0
    $script:StrayMountSweeps = 0
}

function New-FixtureDrive {
    param([string]$Path, [int]$Location = 3)
    [pscustomobject]@{ Path = $Path; ControllerNumber = 0; ControllerLocation = $Location }
}

function Get-VM2 {
    param($Name, [switch]$Fallback)
    if ($Name -ne $script:VM.Name) { throw 'Fixture accessed an unrelated VM.' }
    $script:VM
}

function Get-MemlabsCacheIsoDir { $script:IsoRoot }

function Get-VMDvdDrive {
    [CmdletBinding()]
    param($VMName)
    if ($VMName -ne $script:VM.Name) { throw 'Fixture inspected an unrelated VM.' }
    $script:DvdQueries++
    if ($script:Mode -eq 'QueryFailure') { throw 'fixture DVD inspection denied' }
    $script:Drives
}

function Get-Item {
    [CmdletBinding()]
    param($LiteralPath)
    if ($script:Mode -eq 'ReadFailure') { throw [System.UnauthorizedAccessException]::new('fixture ISO inspection denied') }
    if (-not $script:ExistingPaths.Contains($LiteralPath)) {
        throw [System.Management.Automation.ItemNotFoundException]::new("fixture ISO not found: $LiteralPath")
    }
    [pscustomobject]@{ FullName = $LiteralPath }
}

function Set-VMDvdDrive {
    [CmdletBinding()]
    param($VMName, $ControllerNumber, $ControllerLocation, $Path)
    if ($VMName -ne $script:VM.Name -or $null -ne $Path) { throw 'Recovery must only eject media from the selected VM.' }
    if ($script:Mode -eq 'EjectFailure') { throw "fixture eject denied`r`nAdditional Hyper-V detail" }
    $drive = @($script:Drives | Where-Object {
            $_.ControllerNumber -eq $ControllerNumber -and $_.ControllerLocation -eq $ControllerLocation
        })
    if ($drive.Count -ne 1) { throw 'Recovery selected an ambiguous DVD drive.' }
    $script:Ejected.Add($drive[0].Path)
    $drive[0].Path = $null
}

function Start-VM {
    [CmdletBinding()]
    param($VM)
    $script:StartCalls++
    $missing = @($script:Drives | Where-Object { $_.Path -and -not $script:ExistingPaths.Contains($_.Path) })
    if ($missing.Count) {
        Write-Error "Attachment '$($missing[0].Path)' could not be found (0x80070002)."
        return
    }
    $VM.State = 'Running'
}

function Clear-StrayVhdMounts {
    param($VMName)
    $script:StrayMountSweeps++
    0
}

function Write-Log {
    param($Message, [switch]$Warning, [switch]$LogOnly)
    $script:Logs.Add("$Message")
}

function Write-Exception { param($ExceptionInfo) throw $ExceptionInfo }
function Write-Progress2 { param($Activity, $Status, [switch]$Force, [switch]$Completed) }
function Start-Sleep { param($Seconds) throw 'A startup fixture must not wait or retry.' }

function Invoke-Startup {
    $result = @(Start-VM2 -Name $script:VM.Name -Passthru -RetryCount 0 -RetrySeconds 0)
    Assert-True ($result.Count -eq 1 -and $result[0] -is [bool]) 'Startup must return exactly one Boolean result.'
    $result[0]
}

foreach ($prefix in @('cache', 'dsc', 'tools')) {
    Reset-Fixture
    $missingPath = "$script:IsoRoot\$prefix-47c93fdc8930.iso"
    $installerPath = "$script:IsoRoot\CM-Current.iso"
    $script:Drives = @((New-FixtureDrive $missingPath), (New-FixtureDrive $installerPath 4))
    $null = $script:ExistingPaths.Add($installerPath)
    Assert-True (Invoke-Startup) "A missing generated $prefix ISO prevented VM startup."
    Assert-True ($script:Ejected.Count -eq 1 -and $script:Ejected[0] -eq $missingPath -and
        $script:Drives[1].Path -eq $installerPath -and $script:StartCalls -eq 1 -and
        $script:StrayMountSweeps -eq 0) 'Recovery must eject only missing transient media before the first start attempt.'
    Assert-True (($script:Logs -join '; ') -like "*ejected missing transient ISO*$missingPath*") `
        'Recovery must report the exact missing attachment it ejected.'
}

Reset-Fixture
$cachePath = "$script:IsoRoot\cache-302eabc008ba.iso"
$script:Drives = @((New-FixtureDrive $cachePath), (New-FixtureDrive $null 4))
$null = $script:ExistingPaths.Add($cachePath)
Assert-True ((Invoke-Startup) -and $script:Ejected.Count -eq 0 -and $script:Drives[0].Path -eq $cachePath) `
    'A valid current cache ISO or an empty DVD drive was changed.'

foreach ($unmanagedPath in @(
        "$script:IsoRoot\SQL-Server.iso",
        "$script:IsoRoot\cache-manual.iso",
        'C:\other\cache-47c93fdc8930.iso',
        'C:\fixture\azureFiles-other\cache-47c93fdc8930.iso'
    )) {
    Reset-Fixture
    $script:Drives = @((New-FixtureDrive $unmanagedPath))
    Assert-True (-not (Invoke-Startup)) 'Missing unmanaged media incorrectly reported successful startup.'
    Assert-True ($script:Ejected.Count -eq 0 -and $script:Drives[0].Path -eq $unmanagedPath) `
        'Recovery must not eject installer, user, or outside-root media.'
}

foreach ($failure in @('QueryFailure', 'ReadFailure', 'EjectFailure')) {
    Reset-Fixture
    $missingPath = "$script:IsoRoot\cache-47c93fdc8930.iso"
    $script:Drives = @((New-FixtureDrive $missingPath))
    $script:Mode = $failure
    Assert-True (-not (Invoke-Startup)) "$failure incorrectly reported successful startup."
    Assert-True ($script:StartCalls -eq 1 -and $script:Ejected.Count -eq 0 -and
        $script:Drives[0].Path -eq $missingPath -and ($script:Logs -join '; ') -match 'fixture.*denied') `
        "$failure was hidden, changed unverified media, or bypassed normal Hyper-V startup."
    Assert-True (@($script:Logs | Where-Object { $_ -match '[\r\n]' }).Count -eq 0) `
        "$failure sent a multiline Hyper-V error to the progress/log renderer."
}

foreach ($failure in @('QueryFailure', 'ReadFailure')) {
    Reset-Fixture
    $cachePath = "$script:IsoRoot\cache-302eabc008ba.iso"
    $script:Drives = @((New-FixtureDrive $cachePath))
    $null = $script:ExistingPaths.Add($cachePath)
    $script:Mode = $failure
    Assert-True ((Invoke-Startup) -and $script:StartCalls -eq 1 -and $script:Ejected.Count -eq 0 -and
        ($script:Logs -join '; ') -match 'fixture.*denied') `
        "$failure must be visible but must not prevent a VM with valid media from starting normally."
}

Reset-Fixture
$script:VM.State = 'Running'
$script:Drives = @((New-FixtureDrive "$script:IsoRoot\cache-47c93fdc8930.iso"))
Assert-True ((Invoke-Startup) -and $script:DvdQueries -eq 0 -and $script:Ejected.Count -eq 0 -and $script:StartCalls -eq 0) `
    'An already-running VM must not have its media inspected or changed by startup recovery.'

Write-Host 'PASS -- missing generated cache/DSC/tools ISOs cannot block startup; valid and unrelated media remain untouched.'
Write-Host 'PASS -- inspection/ejection errors are visible without masking real startup results; running VMs remain unchanged.'
