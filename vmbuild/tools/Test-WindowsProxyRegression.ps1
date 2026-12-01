<#
.SYNOPSIS
    Exercises the shipped Windows proxy writers, reader, bridge and package paths without live changes.
#>
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$script:Assertions = 0
function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ("$Expected" -ne "$Actual") { throw "${Message}: expected '$Expected', got '$Actual'." }
    $script:Assertions++
    Write-Host "PASS $Message"
}
function Get-TestAst {
    param([string]$RelativePath)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath $RelativePath), [ref]$tokens, [ref]$errors)
    $blocking = @($errors | Where-Object { $_.ErrorId -notin @(
                'ModuleNotFoundDuringParse', 'MultipleModuleEntriesFoundDuringParse', 'InvalidInstanceProperty', 'ResourceNotDefined'
            ) })
    if ($blocking.Count) { throw "$RelativePath has parse errors: $($blocking.Message -join '; ')" }
    return $ast
}
function Get-AssignmentBlock {
    param([Management.Automation.Language.Ast]$Ast, [string]$Name, [int]$Index = 0)
    $assignments = @($Ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq $Name
            }, $true) | Sort-Object { $_.Extent.StartOffset })
    if ($assignments.Count -le $Index) { throw "Missing $Name assignment $Index." }
    return (& ([scriptblock]::Create($assignments[$Index].Right.Extent.Text)))
}
function Get-GeneratedTask {
    param([Management.Automation.Language.Ast]$Ast, [string]$Name, [string]$Bypass = '<local>;*.example.test')
    $assignments = @($Ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -eq $Name
            }, $true))
    if ($assignments.Count -ne 1) { throw "Expected one generated $Name task." }
    $strings = @($assignments[0].Right.FindAll({
                param($node)
                $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value.Contains('DefaultConnectionSettings')
            }, $true))
    if ($strings.Count -ne 1) { throw "Expected one $Name script payload." }
    $expression = [scriptblock]::Create('param($hklmProxyServer, $hklmProxyBypass)' + "`n" + $assignments[0].Right.Extent.Text)
    return [scriptblock]::Create((& $expression 'proxy.example:3128' $Bypass))
}
function Get-BlobBypass {
    param([byte[]]$Blob)
    $offset = 16 + [BitConverter]::ToUInt32($Blob, 12)
    $length = [BitConverter]::ToUInt32($Blob, $offset)
    return [Text.Encoding]::ASCII.GetString($Blob, ($offset + 4), $length)
}

$script:OldBlob = $null
$script:WrittenBlob = $null
$script:Enabled = $true
function Test-Path { param($Path, $LiteralPath); $null = $Path, $LiteralPath; return $true }
function New-Item {
    [CmdletBinding()]
    param($Path, $ItemType, [switch]$Force)
    $null = $Path, $ItemType, $Force
    $script:Markers++
}
function Get-ItemProperty {
    [CmdletBinding()]
    param($Path, $Name)
    $null = $Path, $Name
    [pscustomobject]@{
        DefaultConnectionSettings = $script:OldBlob
        ProxyEnable = [int]$script:Enabled
        ProxyServer = 'proxy.example:3128'
        ProxyOverride = '<local>;*.example.test'
    }
}
function Set-ItemProperty {
    [CmdletBinding()]
    param($Path, $Name, $Value, $Type, [switch]$Force)
    $null = $Path, $Type, $Force
    if ($Name -eq 'DefaultConnectionSettings') { $script:WrittenBlob = [byte[]]$Value }
    if ($Name -eq 'ProxyOverride') { $script:WrittenBypass = $Value }
}
function Remove-ItemProperty {
    [CmdletBinding()]
    param($Path, $Name)
    $null = $Path, $Name
}
function Write-Status { param([string]$Status); $script:Statuses.Add($Status) }
$script:Statuses = [Collections.Generic.List[string]]::new()
$script:Markers = 0

$linux = Get-TestAst 'common\Common.Linux.ps1'
$validation = Get-TestAst 'common\Common.Validation.Functional.ps1'
$logon = Get-TestAst 'baseimagestaging\filesToInject\staging\Enable-LogMachine.ps1'
$readProxy = Get-AssignmentBlock -Ast $validation -Name '$proxyFromBlob'
$writers = @(
    @{ Name = 'setup'; Block = (Get-AssignmentBlock -Ast $linux -Name '$writeConnBlob' -Index 0) }
    @{ Name = 'removal'; Block = (Get-AssignmentBlock -Ast $linux -Name '$writeConnBlob' -Index 1) }
)
$counterCases = @(
    @{ Value = [uint32]0; Expected = [uint32]1 },
    @{ Value = [uint32][int]::MaxValue; Expected = [uint32]2147483648 },
    @{ Value = [uint32]2147483648; Expected = [uint32]2147483649 },
    @{ Value = ([uint32]::MaxValue - 1); Expected = [uint32]::MaxValue },
    @{ Value = [uint32]::MaxValue; Expected = [uint32]1 }
)
foreach ($writer in $writers) {
    foreach ($enabled in @($true, $false)) {
        $script:OldBlob = $null
        & $writer.Block 'HKCU:\Software\ProxyFixture' 'proxy.example:3128' '<local>;*.example.test' $enabled
        $blob = $script:WrittenBlob
        $expectedProxy = if ($enabled) { 'proxy.example:3128' } else { '' }
        $expectedFlags = if ($enabled) { 3 } else { 9 }
        Assert-Equal 0x46 ([BitConverter]::ToUInt32($blob, 0)) "$($writer.Name) emits the Windows version DWORD"
        Assert-Equal 1 ([BitConverter]::ToUInt32($blob, 4)) "$($writer.Name) initializes the counter at offset 4"
        Assert-Equal $expectedFlags ([BitConverter]::ToUInt32($blob, 8)) "$($writer.Name) puts flags at offset 8"
        Assert-Equal $expectedProxy.Length ([BitConverter]::ToUInt32($blob, 12)) "$($writer.Name) puts proxy length at offset 12"
        Assert-Equal $expectedProxy ([Text.Encoding]::ASCII.GetString($blob, 16, $expectedProxy.Length)) "$($writer.Name) proxy bytes start at offset 16"
        Assert-Equal $expectedProxy (& $readProxy $blob) "$($writer.Name) agrees with the actual validator"
        $expectedBypass = if ($enabled) { '<local>;*.example.test' } else { '' }
        Assert-Equal $expectedBypass (Get-BlobBypass $blob) "$($writer.Name) preserves bypass only while enabled"
        $script:OldBlob = $blob
        & $writer.Block 'HKCU:\Software\ProxyFixture' 'proxy.example:3128' '<local>;*.example.test' $enabled
        Assert-Equal 2 ([BitConverter]::ToUInt32($script:WrittenBlob, 4)) "$($writer.Name) increments the existing counter, not version"
        foreach ($counter in $counterCases) {
            $script:OldBlob = $blob.Clone()
            [BitConverter]::GetBytes($counter.Value).CopyTo($script:OldBlob, 4)
            & $writer.Block 'HKCU:\Software\ProxyFixture' 'proxy.example:3128' '<local>;*.example.test' $enabled
            Assert-Equal $counter.Expected ([BitConverter]::ToUInt32($script:WrittenBlob, 4)) "$($writer.Name) handles DWORD counter $($counter.Value) while enabled=$enabled"
        }
    }
    $script:OldBlob = [byte[]]::new(64)
    [BitConverter]::GetBytes([uint32]46).CopyTo($script:OldBlob, 0)
    & $writer.Block 'HKCU:\Software\ProxyFixture' 'proxy.example:3128' '<local>;*.example.test' $true
    Assert-Equal 0x46 ([BitConverter]::ToUInt32($script:WrittenBlob, 0)) "$($writer.Name) heals the legacy missing-version blob"
    Assert-Equal 1 ([BitConverter]::ToUInt32($script:WrittenBlob, 4)) "$($writer.Name) does not reuse a malformed counter"
}
foreach ($task in @(
        @{ Name = 'interactive'; Block = (Get-GeneratedTask -Ast $logon -Name '$taskScript') },
        @{ Name = 'machine'; Block = (Get-GeneratedTask -Ast $logon -Name '$machineTaskScript') }
    )) {
    $script:Enabled = $true
    $script:OldBlob = $null
    & $task.Block
    Assert-Equal 0x46 ([BitConverter]::ToUInt32($script:WrittenBlob, 0)) "$($task.Name) logon task emits the Windows version"
    Assert-Equal 1 ([BitConverter]::ToUInt32($script:WrittenBlob, 4)) "$($task.Name) logon task counter uses offset 4"
    Assert-Equal 'proxy.example:3128' (& $readProxy $script:WrittenBlob) "$($task.Name) logon task cannot restore the old malformed layout"
    Assert-Equal '<local>;*.example.test' (Get-BlobBypass $script:WrittenBlob) "$($task.Name) logon task retains the configured bypass bytes"
    $script:OldBlob = $script:WrittenBlob
    & $task.Block
    Assert-Equal 2 ([BitConverter]::ToUInt32($script:WrittenBlob, 4)) "$($task.Name) logon task increments the correct counter"
    $blob = $script:WrittenBlob.Clone()
    foreach ($counter in $counterCases) {
        $script:OldBlob = $blob.Clone()
        [BitConverter]::GetBytes($counter.Value).CopyTo($script:OldBlob, 4)
        & $task.Block
        Assert-Equal $counter.Expected ([BitConverter]::ToUInt32($script:WrittenBlob, 4)) "$($task.Name) logon task handles DWORD counter $($counter.Value)"
    }
}
$script:OldBlob = $null
& $writers[0].Block 'HKLM:\Software\ProxyFixture' 'proxy.example:3128' '<local>;*.example.test' $true
$script:OldBlob = $script:WrittenBlob
& (Get-GeneratedTask -Ast $logon -Name '$machineTaskScript')
Assert-Equal 'proxy.example:3128' (& $readProxy $script:WrittenBlob) 'machine logon preserves the Phase 2 proxy'
Assert-Equal '<local>;*.example.test' (Get-BlobBypass $script:WrittenBlob) 'machine logon preserves the Phase 2 bypass'
Assert-Equal '<local>;*.example.test' $script:WrittenBypass 'machine logon restores the classic bypass setting as well as the blob'
foreach ($bypass in @('', '<local>;*.example.test;192.168.4.*', "quoted'entry;`$1")) {
    & (Get-GeneratedTask -Ast $logon -Name '$machineTaskScript' -Bypass $bypass)
    Assert-Equal $bypass (Get-BlobBypass $script:WrittenBlob) 'actual machine-task generation preserves empty, subnet and quoted bypass entries'
    Assert-Equal $bypass $script:WrittenBypass 'generated machine task restores the captured bypass literally'
}
foreach ($bad in @([byte[]]::new(4), [byte[]]::new(16))) {
    Assert-Equal '' (& $readProxy $bad) 'validator rejects missing/invalid Windows header'
}
$badLength = $script:WrittenBlob.Clone()
[BitConverter]::GetBytes([int]-1).CopyTo($badLength, 12)
Assert-Equal '' (& $readProxy $badLength) 'validator rejects a negative proxy length'
$badLength = $script:WrittenBlob.Clone()
[BitConverter]::GetBytes([int]::MaxValue).CopyTo($badLength, 12)
Assert-Equal '' (& $readProxy $badLength) 'validator rejects a proxy length beyond the payload'

$phase3 = Get-TestAst 'DSC\phases\Phase3.ps1'
$matchesProxy = Get-AssignmentBlock -Ast $phase3 -Name '$proxyMatches'
$oldCulture = [Threading.Thread]::CurrentThread.CurrentCulture
$oldProxy = [Net.WebRequest]::DefaultWebProxy
$oldTls = [Net.ServicePointManager]::SecurityProtocol
$oldVerbose = $global:VerbosePreference
try {
    [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('tr-TR')
    foreach ($case in @(
            @{ Actual = 'http://PROXY.example:3128'; Expected = 'http://proxy.example:3128'; Match = $true },
            @{ Actual = 'http://other.example:3128'; Expected = 'http://proxy.example:3128'; Match = $false },
            @{ Actual = 'https://proxy.example:3128'; Expected = 'http://proxy.example:3128'; Match = $false },
            @{ Actual = 'http://proxy.example:8080'; Expected = 'http://proxy.example:3128'; Match = $false },
            @{ Actual = $null; Expected = 'http://proxy.example:3128'; Match = $false }
        )) {
        Assert-Equal $case.Match (& $matchesProxy $case.Actual $case.Expected) 'Phase 3 matches the exact proxy endpoint independently of culture'
    }
    $module = Get-TestAst 'DSC\TemplateHelpDSC\TemplateHelpDSC.psm1'
    $initializers = @($module.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Initialize-ModuleAddProxy'
            }, $true))
    if ($initializers.Count -ne 1) { throw 'Expected the package proxy initializer.' }
    . ([scriptblock]::Create($initializers[0].Extent.Text))
    foreach ($address in @('proxy.example:3128', 'http://proxy.example:3128', 'https://proxy.example:3128')) {
        $uri = Initialize-ModuleAddProxy -ProxyAddress $address
        $resolved = [Net.WebRequest]::DefaultWebProxy.GetProxy([Uri]'https://external.example/file')
        Assert-Equal $uri.AbsoluteUri $resolved.AbsoluteUri 'package initializer establishes the matching process proxy'
    }
    Assert-Equal $null (Initialize-ModuleAddProxy -ProxyAddress '') 'explicit direct mode does not invent a proxy'
    foreach ($badAddress in @('http://', 'ftp://proxy.example', 'not a valid proxy')) {
        $failed = $false
        try { $null = Initialize-ModuleAddProxy -ProxyAddress $badAddress } catch { $failed = $true }
        Assert-Equal $true $failed 'invalid package proxy fails instead of falling back silently'
    }
    $script:ProxyInitializer = ${function:Initialize-ModuleAddProxy}
    function Initialize-ModuleAddProxy {
        & $script:ProxyInitializer -ProxyAddress 'http://proxy.example:3128'
    }
    $script:NetworkCalls = [Collections.Generic.List[object]]::new()
    $script:InstalledProvider = $false
    $script:InstalledPowerShellGet = $false
    $script:EmptyDiscovery = $false
    $script:FailModuleName = ''
    $script:ModuleFailuresRemaining = 0
    function Get-PackageProvider {
        [CmdletBinding()]
        param($Name, [switch]$ListAvailable)
        $null = $Name, $ListAvailable
        if ($script:InstalledProvider) { return [pscustomobject]@{ Name = 'NuGet' } }
        return $null
    }
    function Find-PackageProvider {
        [CmdletBinding()]
        param($Name, [switch]$Force, [Uri]$Proxy)
        $null = $Force
        $script:NetworkCalls.Add([pscustomobject]@{ Command = 'Find'; Name = $Name; Proxy = $Proxy })
        if ($script:EmptyDiscovery) { return $null }
        [pscustomobject]@{ Name = $Name }
    }
    function Install-PackageProvider {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline)]$InputObject, [switch]$Force, $Scope, [switch]$Confirm, [Uri]$Proxy)
        process {
            $null = $InputObject, $Force, $Scope, $Confirm
            $script:NetworkCalls.Add([pscustomobject]@{ Command = 'Provider'; Name = 'NuGet'; Proxy = $Proxy })
        }
    }
    function Register-PackageSource {
        [CmdletBinding()]
        param($Name, $Location, $ProviderName, [switch]$Force, [switch]$Trusted)
        $null = $Name, $Location, $ProviderName, $Force, $Trusted
    }
    function Get-InstalledModule {
        [CmdletBinding()]
        param($Name)
        if ($Name -eq 'PowerShellGet' -and $script:InstalledPowerShellGet) {
            return [pscustomobject]@{ Name = $Name }
        }
        return $null
    }
    function Install-Module {
        [CmdletBinding()]
        param($Name, $Scope, [switch]$Force, [switch]$Confirm, [switch]$AllowClobber, [switch]$SkipPublisherCheck, [Uri]$Proxy)
        $null = $Scope, $Force, $Confirm
        $script:NetworkCalls.Add([pscustomobject]@{
                Command = 'Module'; Name = $Name; Proxy = $Proxy
                AllowClobber = $AllowClobber.IsPresent; SkipPublisherCheck = $SkipPublisherCheck.IsPresent
            })
        if ($Name -eq $script:FailModuleName -and $script:ModuleFailuresRemaining -ne 0) {
            if ($script:ModuleFailuresRemaining -gt 0) { $script:ModuleFailuresRemaining-- }
            Write-Error 'fixture module install failure'
        }
    }
    function Import-Module {
        [CmdletBinding()]
        param($Name, [switch]$Force)
        $null = $Name, $Force
    }
    function Set-PSRepository {
        [CmdletBinding()]
        param($Name, $InstallationPolicy)
        $null = $Name, $InstallationPolicy
    }
    function Test-ModuleAvailable { param($Name); $null = $Name; return $true }
    function Clear-DnsClientCache {
        [CmdletBinding()]
        param()
    }
    function Start-Sleep { param($Seconds); $null = $Seconds }
    $classes = @($module.FindAll({
                param($node)
                $node -is [Management.Automation.Language.TypeDefinitionAst] -and $node.Name -eq 'ModuleAdd'
            }, $true))
    $setBody = @($classes[0].Members | Where-Object Name -eq 'Set')[0].Body.Extent.Text
    $set = & ([scriptblock]::Create($setBody))
    $resourceFixture = [pscustomobject]@{ CheckModuleName = 'FixtureDsc'; UserScope = 'AllUsers'; Clobber = 'Yes' }
    $resourceFixture | Add-Member -MemberType ScriptMethod -Name SetForTest -Value $set
    $invokeSet = {
        $ErrorActionPreference = 'Continue'
        try { $null = $resourceFixture.SetForTest() }
        catch { throw }
    }
    & $invokeSet
    Assert-Equal 4 $script:NetworkCalls.Count 'provider discovery/install and both module installs use the explicit proxy'
    Assert-Equal 'NuGet,NuGet,PowerShellGet,FixtureDsc' ($script:NetworkCalls.Name -join ',') 'the shipped method uses the intended resource context and package names'
    Assert-Equal 0 @($script:NetworkCalls | Where-Object { -not $_.Proxy -or $_.Proxy.AbsoluteUri -ne 'http://proxy.example:3128/' }).Count 'no package network command loses its proxy'
    $script:InstalledProvider = $true
    $script:FailModuleName = 'PowerShellGet'
    $script:ModuleFailuresRemaining = -1
    $script:NetworkCalls.Clear()
    $script:Markers = 0
    $failed = $false
    try { & $invokeSet } catch { $failed = $true }
    Assert-Equal $true $failed 'PowerShellGet retry failure remains terminal under ambient Continue'
    Assert-Equal 2 $script:NetworkCalls.Count 'PowerShellGet failure reaches both installation attempts'
    Assert-Equal 0 @($script:NetworkCalls | Where-Object { -not $_.Proxy -or $_.Proxy.AbsoluteUri -ne 'http://proxy.example:3128/' }).Count 'PowerShellGet retry retains the explicit proxy'
    Assert-Equal 0 $script:Markers 'failed PowerShellGet retry cannot write a completion marker'
    $script:InstalledPowerShellGet = $true
    $script:FailModuleName = 'FixtureDsc'
    foreach ($clobber in @('Yes', 'No')) {
        $resourceFixture.Clobber = $clobber
        foreach ($failures in @(-1, 1)) {
            $script:ModuleFailuresRemaining = $failures
            $script:NetworkCalls.Clear()
            $script:Markers = 0
            $failed = $false
            try { & $invokeSet } catch { $failed = $true }
            $terminal = $failures -eq -1
            $expectedMarkers = if ($terminal) { 0 } else { 1 }
            Assert-Equal $terminal $failed "target-module retry has the correct outcome for Clobber=$clobber, failures=$failures"
            Assert-Equal 2 $script:NetworkCalls.Count 'target-module installation reaches the retry'
            Assert-Equal 0 @($script:NetworkCalls | Where-Object { $_.Name -ne 'FixtureDsc' -or -not $_.Proxy -or $_.Proxy.AbsoluteUri -ne 'http://proxy.example:3128/' }).Count 'both target-module attempts retain the explicit proxy'
            Assert-Equal 0 @($script:NetworkCalls | Where-Object { $_.AllowClobber -ne ($clobber -eq 'Yes') }).Count 'both target-module attempts preserve the requested clobber behavior'
            Assert-Equal $true $script:NetworkCalls[1].SkipPublisherCheck 'target-module retry reaches its recovery branch'
            Assert-Equal $expectedMarkers $script:Markers 'only successful target-module recovery writes a completion marker'
        }
    }
    $script:InstalledProvider = $false
    $script:EmptyDiscovery = $true
    $script:NetworkCalls.Clear()
    $script:Markers = 0
    $failed = $false
    try { & $invokeSet } catch { $failed = $true }
    Assert-Equal $true $failed 'empty provider discovery is terminal'
    Assert-Equal 1 $script:NetworkCalls.Count 'empty discovery prevents every installation attempt'
    Assert-Equal 'Find' $script:NetworkCalls[0].Command 'empty discovery fails at provider discovery'
    Assert-Equal 0 $script:Markers 'empty provider discovery cannot create a completion marker'
}
finally {
    [Threading.Thread]::CurrentThread.CurrentCulture = $oldCulture
    [Net.WebRequest]::DefaultWebProxy = $oldProxy
    [Net.ServicePointManager]::SecurityProtocol = $oldTls
    $global:VerbosePreference = $oldVerbose
}
Write-Host "PASS -- $script:Assertions Windows proxy regression assertions; registry, tasks, package commands and VMs were mocked."
