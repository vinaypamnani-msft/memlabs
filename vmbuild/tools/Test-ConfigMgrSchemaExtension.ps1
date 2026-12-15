#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$modulePath = Join-Path $root 'DSC\TemplateHelpDSC\TemplateHelpDSC.psm1'
$moduleSource = [IO.File]::ReadAllText($modulePath)
$tokens = $null; $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseInput($moduleSource, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "Schema module parse errors: $($errors -join '; ')" }
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
$helper = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Get-MemLabsConfigMgrSchemaState'
        }, $true))
Assert-True ($helper.Count -eq 1) 'Expected one shared exact-schema verifier.'
. ([scriptblock]::Create($helper[0].Extent.Text))
$resource = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.TypeDefinitionAst] -and $node.Name -eq 'WaitForExtendSchemaFile'
    }, $true)
Assert-True ($null -ne $resource) 'Schema DSC resource is missing.'
$methodBodies = @{}
foreach ($methodName in @('Test', 'Set')) {
    $method = @($resource.Members | Where-Object Name -eq $methodName)[0]
    $text = $method.Body.Extent.Text
    $methodBodies[$methodName] = $text.Substring(1, $text.Length - 2)
}
$attributes = @('MS-SMS-Site-Code', 'mS-SMS-Assignment-Site-Code', 'MS-SMS-Site-Boundaries',
    'MS-SMS-Roaming-Boundaries', 'MS-SMS-Default-MP', 'mS-SMS-Device-Management-Point',
    'MS-SMS-MP-Name', 'MS-SMS-MP-Address', 'mS-SMS-Health-State', 'mS-SMS-Source-Forest',
    'MS-SMS-Ranged-IP-Low', 'MS-SMS-Ranged-IP-High', 'mS-SMS-Version', 'mS-SMS-Capabilities')
$classes = @('MS-SMS-Management-Point', 'MS-SMS-Server-Locator-Point', 'MS-SMS-Site', 'MS-SMS-Roaming-Boundary-Range')
$completeObjects = @(
    $attributes | ForEach-Object { [pscustomobject]@{ Name = $_; ObjectClass = 'attributeSchema' } }
    $classes | ForEach-Object { [pscustomobject]@{ Name = $_; ObjectClass = 'classSchema' } }
)

function Invoke-SchemaFixture {
    param([Parameter(Mandatory)][string]$Scenario, [ValidateSet('Test', 'Set')][string]$Method = 'Test',
        [string]$NativeExecutable)

    & {
        $fixtureState = @{
            Objects = @(); NativeCalls = 0; LogExists = $false; PathReads = 0; PreferenceAfterNative = $null
            Messages = [Collections.Generic.List[string]]::new()
        }
        if ($Scenario -eq 'Complete') { $fixtureState.Objects = $completeObjects }
        if ($Scenario -eq 'Lookalikes') {
            $fixtureState.Objects = @(1..18 | ForEach-Object {
                    [pscustomobject]@{ Name = "MS-SMS-UnrelatedFixture-$_"; ObjectClass = 'attributeSchema' }
                })
        }
        if ($Scenario -eq 'WrongClass') {
            $fixtureState.Objects = @($completeObjects | ForEach-Object {
                    [pscustomobject]@{
                        Name = $_.Name
                        ObjectClass = if ($_.Name -eq 'mS-SMS-Capabilities') { 'classSchema' } else { $_.ObjectClass }
                    }
                })
        }
        $this = [pscustomobject]@{ MachineName = 'SCHEMA-SOURCE'; ExtFolder = 'CMCB'; AdminCreds = $null }
        function Write-Status {
            param($Message)
            $fixtureState.Messages.Add("$Message")
            if ($Message -like 'extadsch.exe exited with code*') {
                $fixtureState.PreferenceAfterNative = $ErrorActionPreference
            }
        }
        function Import-Module {
            [CmdletBinding()]
            param($Name)
            Assert-True ($Name -eq 'ActiveDirectory') 'Unexpected module import in schema fixture.'
        }
        function Get-ADRootDSE {
            [CmdletBinding()]
            param()
            [pscustomobject]@{ schemaNamingContext = 'CN=Schema,CN=Configuration,DC=fixture,DC=test' }
        }
        function Get-ADObject {
            [CmdletBinding()]
            param($SearchBase, $Filter)
            if ($Scenario -eq 'QueryDenied') { throw 'Fixture directory query denied.' }
            if ($Scenario -eq 'NativeSuccess' -and
                ($fixtureState.Messages -join '; ') -match 'exited with code 0;') { return $completeObjects }
            return $fixtureState.Objects
        }
        function Get-ADDomainController {
            [CmdletBinding()]
            param($Filter)
            [pscustomobject]@{ Name = 'DC1' }
        }
        function Get-ADForest {
            [CmdletBinding()]
            param()
            [pscustomobject]@{ RootDomain = 'fixture.test'; SchemaMaster = 'dc.fixture.test' }
        }
        function Get-ADDomain {
            [CmdletBinding()]
            param($Identity)
            [pscustomobject]@{ DomainSID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3' } }
        }
        function Test-Connection {
            [CmdletBinding()]
            param($ComputerName, $Count, [switch]$Quiet)
            return $true
        }
        function Test-Path {
            param($Path)
            if ($Path -eq 'C:\ExtADSch.log') { return $fixtureState.LogExists }
            if ($Path -like '\\SCHEMA-SOURCE\CMCB*') {
                $fixtureState.PathReads++
                return $Scenario -ne 'SourceLost' -or $fixtureState.PathReads -eq 1
            }
            throw "Unexpected schema filesystem probe: $Path"
        }
        function Get-Content {
            param($Path, [switch]$Raw)
            Assert-True ($Path -eq 'C:\ExtADSch.log') 'Unexpected schema log read.'
            if ($Scenario -eq 'MisleadingLog') { return 'Successfully extended the Active Directory schema' }
            return 'Failed to extend schema. Error code = fixture.'
        }
        function Rename-Item {
            param($Path, $NewName, [switch]$Force, $ErrorAction)
            $fixtureState.LogExists = $false
        }
        function Start-Sleep { param($Seconds) }
        function Invoke-FixtureExtadsch {
            $fixtureState.NativeCalls++
            $fixtureState.LogExists = $true
            if ($Scenario -eq 'Extend') {
                $fixtureState.Objects = $completeObjects
                $global:LASTEXITCODE = 0
            }
            else {
                Write-Error 'Fixture native stderr must not bypass controlled verification/retry.'
                $global:LASTEXITCODE = 5
            }
        }
        function New-SmbMapping { throw 'The fixture must never create a live SMB mapping.' }
        function Start-Job { throw 'The one-DC fixture must never run live replication.' }

        $text = $methodBodies[$Method]
        if ($Method -eq 'Set') {
            Assert-True ($text.Contains('& $extExe 2>&1')) 'Expected native-tool dependency adapter.'
            $nativeInvocation = if ($NativeExecutable) { '& $NativeExecutable 2>&1' } else { 'Invoke-FixtureExtadsch 2>&1' }
            $text = $text.Replace('& $extExe 2>&1', $nativeInvocation)
            $text = $text.Replace('[System.Net.Dns]::GetHostEntry("").HostName', "'dc.fixture.test'")
        }
        $savedExitCode = $global:LASTEXITCODE
        try {
            $output = & ([scriptblock]::Create($text))
            [pscustomobject]@{ Output = $output; Error = $null; State = $fixtureState }
        }
        catch { [pscustomobject]@{ Output = $null; Error = $_.Exception.Message; State = $fixtureState } }
        finally { $global:LASTEXITCODE = $savedExitCode }
    }
}

$case = Invoke-SchemaFixture -Scenario Complete
Assert-True ($case.Output -eq $true -and -not $case.Error -and $case.State.NativeCalls -eq 0) `
    'A complete exact schema did not remain an idempotent read-only success.'
foreach ($scenario in @('Empty', 'Lookalikes', 'WrongClass', 'QueryDenied')) {
    $case = Invoke-SchemaFixture -Scenario $scenario
    Assert-True ($case.Output -eq $false -and $case.State.NativeCalls -eq 0) `
        "$scenario was accepted as an extended schema."
}
$case = Invoke-SchemaFixture -Scenario Complete -Method Set
Assert-True (-not $case.Error -and $case.State.NativeCalls -eq 0) 'Complete schema was unnecessarily modified.'
$case = Invoke-SchemaFixture -Scenario Extend -Method Set
Assert-True (-not $case.Error -and $case.State.NativeCalls -eq 1 -and
    ($case.State.Messages -join '; ') -match 'independently verified') `
    'Schema extension did not require independent exact directory readback.'
foreach ($scenario in @('MisleadingLog', 'Failure')) {
    $case = Invoke-SchemaFixture -Scenario $scenario -Method Set
    Assert-True ($case.Error -match 'schema extension incomplete' -and
        $case.Error -match 'mS-SMS-Capabilities' -and $case.State.NativeCalls -eq 3 -and
        ($case.State.Messages -join '; ') -notmatch 'Done Extending Schema') `
        "$scenario was reported complete or native stderr bypassed controlled verification."
}
$case = Invoke-SchemaFixture -Scenario QueryDenied -Method Set
Assert-True ($case.Error -match 'query denied' -and $case.State.NativeCalls -eq 0) `
    'Unknown directory state allowed a schema modification or success.'
$case = Invoke-SchemaFixture -Scenario SourceLost -Method Set
Assert-True ($case.Error -match 'disappeared' -and $case.State.NativeCalls -eq 0) `
    'A source disappearing between the media wait and execution was reported complete.'

$nativeRoot = Join-Path ([IO.Path]::GetTempPath()) "memlabs-schema-native-$([guid]::NewGuid().ToString('N'))"
try {
    $null = New-Item -ItemType Directory -Path $nativeRoot
    $compiler = "`$ErrorActionPreference = 'Stop'`n"
    foreach ($exitCode in @(0, 5)) {
        $executablePath = (Join-Path $nativeRoot "OwnedSchema$exitCode.exe").Replace("'", "''")
        $compiler += "Add-Type -OutputType ConsoleApplication -OutputAssembly '$executablePath' -TypeDefinition 'public static class OwnedSchema$exitCode { public static int Main() { System.Console.Error.WriteLine(`"owned schema fixture stderr`"); return $exitCode; } }'`n"
    }
    $encodedCompiler = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($compiler))
    & (Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe') `
        -NoLogo -NoProfile -NonInteractive -EncodedCommand $encodedCompiler
    Assert-True ($LASTEXITCODE -eq 0) 'Could not compile the owned schema-tool fixtures.'
    $case = Invoke-SchemaFixture -Scenario NativeSuccess -Method Set `
        -NativeExecutable (Join-Path $nativeRoot 'OwnedSchema0.exe')
    Assert-True (-not $case.Error -and $case.State.PreferenceAfterNative -eq 'Stop' -and
        ($case.State.Messages -join '; ') -match 'independently verified') `
        'Actual native stderr bypassed successful readback or leaked the error preference.'
    $case = Invoke-SchemaFixture -Scenario NativeFailure -Method Set `
        -NativeExecutable (Join-Path $nativeRoot 'OwnedSchema5.exe')
    Assert-True ($case.Error -match 'schema extension incomplete' -and $case.State.PreferenceAfterNative -eq 'Stop' -and
        @($case.State.Messages | Where-Object { $_ -match 'exited with code 5;' }).Count -eq 3 -and
        ($case.State.Messages -join '; ') -match 'owned schema fixture stderr') `
        'Actual native failure skipped the three controlled attempts or lost its exit code/stderr.'
}
finally {
    if (Test-Path -LiteralPath $nativeRoot) { Remove-Item -LiteralPath $nativeRoot -Recurse -Force }
}

$phase = [IO.File]::ReadAllText((Join-Path $root 'DSC\phases\Phase8.ps1'))
$dcNode = [regex]::Match($phase,
    '(?ms)^    Node \$AllNodes\.Where\{ \$_\.Role -eq ''DC'' \}\.NodeName\r?\n    \{(?<Body>.*?)^    \}')
Assert-True $dcNode.Success 'DC schema configuration node was not found.'
$dcSource = $dcNode.Groups['Body'].Value
$selectionStart = $dcSource.IndexOf('$dcDomain =')
$selectionEnd = $dcSource.IndexOf('            WriteStatus WaitExtSchema')
Assert-True ($selectionStart -ge 0 -and $selectionEnd -gt $selectionStart) 'Schema source selection was not found.'
$selection = $dcSource.Substring($selectionStart, $selectionEnd - $selectionStart) +
    "`n[pscustomobject]@{ Parent = `$parentName; Media = `$CM }`n}"
function Invoke-SchemaSelectionFixture {
    param([Parameter(Mandatory)][object[]]$VirtualMachines, [string]$LegacySource)
    & {
        $deployConfig = [pscustomobject]@{
            parameters = [pscustomobject]@{ domainName = 'fixture.test' }
            cmOptions = [pscustomobject]@{ version = 'current-branch' }
            virtualMachines = $VirtualMachines
        }
        $ThisVM = [pscustomobject]@{ Domain = 'fixture.test' }
        $CSName = $LegacySource; $PSName = $null
        & ([scriptblock]::Create($selection))
    }
}
$hiddenCas = [pscustomobject]@{ Role = 'CAS'; vmName = 'CAS1'; hidden = $true }
$case = Invoke-SchemaSelectionFixture -VirtualMachines @($hiddenCas)
Assert-True ($case.Parent -eq 'CAS1' -and $case.Media -eq 'CMCB') 'Restore-hidden top-level CAS was skipped.'
$preview = [pscustomobject]@{
    Role = 'Primary'; vmName = 'TP1'; hidden = $true
    cmOptions = [pscustomobject]@{ version = 'tech-preview' }
}
$foreign = [pscustomobject]@{
    Role = 'Primary'; vmName = 'FOREIGN'; domain = 'other.test'
    cmOptions = [pscustomobject]@{ version = 'tech-preview' }
}
$child = [pscustomobject]@{ Role = 'Primary'; vmName = 'CHILD'; parentSiteCode = 'CS1' }
$case = Invoke-SchemaSelectionFixture -VirtualMachines @($hiddenCas, $foreign, $child, $preview)
Assert-True ($case.Parent -eq 'TP1' -and $case.Media -eq 'CMTP') `
    'Schema selection lost same-domain/top-level scope or newest-media preference.'
$case = Invoke-SchemaSelectionFixture -VirtualMachines @($foreign, $child)
Assert-True ($null -eq $case) 'A foreign or child hierarchy was selected as the schema source.'
$case = Invoke-SchemaSelectionFixture -VirtualMachines @($foreign, $child) -LegacySource LEGACY
Assert-True ($case.Parent -eq 'LEGACY' -and $case.Media -eq 'CMCB') 'Legacy schema-source metadata lost its fallback.'
Assert-True ($dcSource -match '(?s)WaitForExtendSchemaFile WaitForExtendSchemaFile.+?\$nextDepend\s*=\s*"\[WaitForExtendSchemaFile\]WaitForExtendSchemaFile".+?WriteStatus Complete\s*\{\s*DependsOn\s*=\s*\$nextDepend') `
    'DC completion can bypass the schema-extension result.'

. (Join-Path $root 'common\Common.Prereqs.ps1')
$artifactState = Get-MemLabsDscArtifactState -DscRoot (Join-Path $root 'DSC')
Assert-True $artifactState.Current "The deployable schema module/receipt is stale: $($artifactState.Reason)"

if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $fixtureRoot = Join-Path ([IO.Path]::GetTempPath()) "memlabs-schema-mof-$([guid]::NewGuid().ToString('N'))"
    $moduleRoot = Join-Path $fixtureRoot 'Modules'
    $oldModulePath = $env:PSModulePath
    try {
        $fixtureModule = Join-Path $moduleRoot 'TemplateHelpDSC'
        $null = New-Item -ItemType Directory -Path $fixtureModule -Force
        $ensureEnum = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.TypeDefinitionAst] -and $node.Name -eq 'Ensure'
            }, $true)
        $writeStatus = $ast.Find({
                param($node)
                $node -is [Management.Automation.Language.TypeDefinitionAst] -and $node.Name -eq 'WriteStatus'
            }, $true)
        $fixtureSource = @($ensureEnum.Extent.Text, $helper[0].Extent.Text,
            $writeStatus.Extent.Text, $resource.Extent.Text) -join "`r`n"
        $fixtureSource | Set-Content -LiteralPath (Join-Path $fixtureModule 'TemplateHelpDSC.psm1') -Encoding UTF8
        "@{ RootModule = 'TemplateHelpDSC.psm1'; ModuleVersion = '1.0'; DscResourcesToExport = @('WriteStatus', 'WaitForExtendSchemaFile') }" |
            Set-Content -LiteralPath (Join-Path $fixtureModule 'TemplateHelpDSC.psd1') -Encoding UTF8
        $env:PSModulePath = "$moduleRoot;$(Join-Path $PSHOME 'Modules')"
        $configurationTemplate = @'
configuration MemLabsSchemaGateFixture {
    param($deployConfig, $ThisVM, [pscredential]$DomainCreds)
    Import-DscResource -ModuleName PSDesiredStateConfiguration -Name Script
    Import-DscResource -ModuleName TemplateHelpDSC -Name WriteStatus, WaitForExtendSchemaFile
    Node localhost {
        Script Prerequisites {
            GetScript = { @{ Result = 'fixture' } }
            TestScript = { $true }
            SetScript = {}
        }
        $nextDepend = '[Script]Prerequisites'
        $CSName = $null; $PSName = $null
__DC_TAIL__
    }
}
'@
        . ([scriptblock]::Create($configurationTemplate.Replace('__DC_TAIL__', $dcSource.Substring($selectionStart))))
        $credential = [pscredential]::new('operator@fixture.test',
            (ConvertTo-SecureString 'fixture-only-not-a-real-password' -AsPlainText -Force))
        $cd = @{ AllNodes = @(@{
                    NodeName = 'localhost'; PSDscAllowPlainTextPassword = $true; PSDscAllowDomainUser = $true
                }) }
        foreach ($label in @('HiddenRestore', 'NoTopLevel')) {
            $config = [pscustomobject]@{
                parameters = [pscustomobject]@{ domainName = 'fixture.test' }
                cmOptions = [pscustomobject]@{ version = 'current-branch' }
                virtualMachines = if ($label -eq 'HiddenRestore') { @($hiddenCas) } else { @($child) }
            }
            $mofPath = Join-Path $fixtureRoot $label
            $null = MemLabsSchemaGateFixture -deployConfig $config -ThisVM ([pscustomobject]@{ Domain = 'fixture.test' }) `
                -DomainCreds $credential -ConfigurationData $cd -OutputPath $mofPath
            $mof = [IO.File]::ReadAllText((Join-Path $mofPath 'localhost.mof'))
            $completeBlocks = @($mof -split '(?m)^instance of ' |
                Where-Object { $_ -match 'ResourceID\s*=\s*"\[WriteStatus\]Complete"' })
            $expectedDependency = if ($label -eq 'HiddenRestore') {
                '[WaitForExtendSchemaFile]WaitForExtendSchemaFile'
            }
            else { '[Script]Prerequisites' }
            Assert-True ($completeBlocks.Count -eq 1 -and $completeBlocks[0] -match
                ('DependsOn\s*=\s*\{\s*"' + [regex]::Escape($expectedDependency) + '"\s*\}')) `
                "$label compiled a DC completion path that bypasses or incorrectly requires schema extension."
        }
    }
    finally {
        $env:PSModulePath = $oldModulePath
        if (Test-Path -LiteralPath $fixtureRoot) { Remove-Item -LiteralPath $fixtureRoot -Recurse -Force }
    }
}

Write-Host 'PASS -- hidden restores select schema media; exact attribute/class readback rejects false success, native failures retain bounded retries, and the matching guest module/DC completion dependency is verified.'
