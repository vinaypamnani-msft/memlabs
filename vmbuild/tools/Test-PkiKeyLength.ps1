#requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'deployConfig', Justification = 'Consumed by executed production AST blocks.')]
[CmdletBinding()]
param([switch]$GuestOnly, [switch]$CompileDsc)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script:Assertions = 0
function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:Assertions++
    if (-not $Condition) { throw $Message }
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern)
    $message = ''
    try { & $Action | Out-Null } catch { $message = $_.Exception.Message }
    Assert-True ($message -match $Pattern) "Expected '$Pattern'; got '$message'."
}
function Read-TestAst {
    param([string]$Path)
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "$Path has parse errors: $($errors -join '; ')" }
    return $ast
}
function Import-TestFunction {
    param($Ast, [string]$Name)
    $definitions = @($Ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))
    if ($definitions.Count -ne 1) { throw "Expected one $Name definition." }
    [scriptblock]::Create($definitions[0].Extent.Text)
}
function Get-TestAssignment {
    param($Ast, [string]$Name)
    $assignments = @($Ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
            $node.Left.VariablePath.UserPath -eq $Name
    }, $true))
    if ($assignments.Count -ne 1) { throw "Expected one assignment to $Name; found $($assignments.Count)." }
    return $assignments[0]
}

if ($CompileDsc) {
    if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'CompileDsc requires Windows PowerShell 5.1.' }
    if (-not (Test-Path -LiteralPath 'C:\temp' -PathType Container)) { throw 'Compile prerequisite C:\temp is absent.' }
    $build = Join-Path $env:TEMP ('memlabs-pki-mof-' + [guid]::NewGuid().ToString('N'))
    $modules = Join-Path $build 'Modules'
    $null = New-Item -ItemType Directory -Path $modules -Force
    $links = @()
    $savedModulePath = $env:PSModulePath
    try {
        foreach ($moduleName in @('CertificateDsc', 'ComputerManagementDsc', 'SqlServerDsc', 'ActiveDirectoryDsc', 'FailoverClusterDsc', 'AccessControlDSC')) {
            $module = Get-Module -ListAvailable $moduleName | Sort-Object Version -Descending | Select-Object -First 1
            if (-not $module) { throw "Compile prerequisite $moduleName is absent." }
            $link = Join-Path $modules $moduleName
            $null = New-Item -ItemType Junction -Path $link -Target $module.ModuleBase
            $links += $link
        }
        $link = Join-Path $modules 'TemplateHelpDSC'
        $null = New-Item -ItemType Junction -Path $link -Target (Join-Path $root 'DSC\TemplateHelpDSC')
        $links += $link
        $env:PSModulePath = "$modules;$PSHOME\Modules"
        $count = 0
        foreach ($phase in @('Phase4', 'Phase8')) {
            $ast = Read-TestAst (Join-Path $root "DSC\phases\$phase.ps1")
            $keyAssignment = Get-TestAssignment $ast 'pkiKeyLength'
            $blocks = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.IfStatementAst] -and
                    $node.Clauses[0].Item1.Extent.Text -eq '$AddIISCert'
            }, $true))
            $expected = if ($phase -eq 'Phase4') { 1 } else { 5 }
            Assert-True ($blocks.Count -eq $expected) "$phase did not expose every certificate request block."
            foreach ($block in $blocks) {
                $name = "PkiRequestFixture$count"
                $source = @'
configuration __NAME__ {
    param($RequestedKeyLength)
    Import-DscResource -ModuleName TemplateHelpDSC, CertificateDsc
    $deployConfig = [pscustomobject]@{ pkiOptions = [pscustomobject]@{ KeyLength = $RequestedKeyLength } }
    __KEY_ASSIGNMENT__
    Node 'FIXTURE' {
        $ThisVM = [pscustomobject]@{ vmName = 'FIXTURE'; role = 'Primary' }
        $DomainName = 'lab.test'
        $password = ConvertTo-SecureString 'compile-only' -AsPlainText -Force
        $Admincreds = [pscredential]::new('LAB\fixture', $password)
        ModuleAdd SQLServerModule { Key = 'Always'; CheckModuleName = 'SqlServer' }
        $nextDepend = '[ModuleAdd]SQLServerModule'
        $AddIISCert = $true
        __CERTIFICATE_BLOCK__
    }
}
'@
                $source = $source.Replace('__NAME__', $name).Replace('__KEY_ASSIGNMENT__', $keyAssignment.Extent.Text).Replace('__CERTIFICATE_BLOCK__', $block.Extent.Text)
                $path = Join-Path $build "$name.ps1"
                Set-Content -LiteralPath $path -Value $source -Encoding UTF8
                . $path
                foreach ($length in @($null, 2048, 3072, 4096)) {
                    $label = if ($null -eq $length) { 'default' } else { "$length" }
                    $output = Join-Path $build "$name-$label"
                    $configurationData = @{ AllNodes = @(@{
                        NodeName = 'FIXTURE'; PSDscAllowPlainTextPassword = $true; PSDscAllowDomainUser = $true
                    }) }
                    & $name -RequestedKeyLength $length -ConfigurationData $configurationData -OutputPath $output | Out-Null
                    $mof = Get-Content -LiteralPath (Join-Path $output 'FIXTURE.mof') -Raw
                    $type = if ($length -eq 3072) { 'PkiCertificateRequest' } else { 'CertReq' }
                    $actualLength = if ($null -eq $length) { 2048 } else { $length }
                    Assert-True ($mof.Contains("ResourceID = `"[$type]PkiWebCert`";")) "$phase/$name/$label lost its web request."
                    $requests = @([regex]::Matches($mof, '(?ms)^instance of\s+\S+.*?^\};') |
                        Where-Object { $_.Value -match 'ResourceID = "\[(?:CertReq|PkiCertificateRequest)\]Pki(?:Web|Dp)Cert";' })
                    Assert-True ($requests.Count -gt 0) "$phase/$name/$label measured no certificate requests."
                    foreach ($request in $requests) {
                        Assert-True ($request.Value -match "KeyLength = `"?$actualLength`"?;") "$phase/$name/$label compiled the wrong RSA key length."
                    }
                    if ($block.Extent.Text -match 'CertificateExport PkiDpCertExport') {
                        $export = @([regex]::Matches($mof, '(?ms)^instance of\s+\S+.*?^\};') |
                            Where-Object { $_.Value.Contains('ResourceID = "[CertificateExport]PkiDpCertExport";') })
                        Assert-True ($export.Count -eq 1 -and $export[0].Value -match
                            ('DependsOn\s*=\s*\{\s*"' + [regex]::Escape("[$type]PkiDpCert") + '"\s*\};')) `
                            "$phase/$name/$label lost the specific DP export dependency."
                    }
                    $count++
                }
            }
        }
        Assert-True ($count -eq 24) "Expected 24 certificate-block MOFs; measured $count."
        Write-Host "PASS -- $count source-isolated Phase 4/8 certificate-block MOFs; none applied."
    }
    finally {
        $env:PSModulePath = $savedModulePath
        foreach ($junction in $links) { [IO.Directory]::Delete($junction) }
        Remove-Item -LiteralPath $build -Recurse -Force
    }
    return
}

function Write-Log { param($Message, [switch]$Failure, [switch]$Warning, [switch]$LogOnly, [switch]$NoIndent) }
function Write-Status { param($Status) }
$pkiAst = Read-TestAst (Join-Path $root 'common\Common.PKI.ps1')
if (-not $GuestOnly) {
    $menuAst = Read-TestAst (Join-Path $root 'common\Common.GenConfig.PKIMenus.ps1')
    . (Import-TestFunction $menuAst 'Select-PKIOptions')
    function Add-MenuItem { param($MenuName, $MenuItems, $ItemName, $ItemText, $Selectable, $Color1, $HelpFunction, $Selected) }
    function Get-Menu2 {
        param($MenuName, $MenuItems, $Prompt, $HideHelp, $Test, $OptionArray, $CurrentValue)
        if ($MenuName -eq 'PKI RSA Key Length') {
            Assert-True (($OptionArray -join ',') -eq 'Default,2048,3072,4096') 'The key-length picker omitted a supported choice.'
        }
        if ($script:Responses.Count -eq 0) { throw "Unexpected menu $MenuName." }
        return $script:Responses.Dequeue()
    }
    $savedConfig = Get-Variable Config -Scope Global -ErrorAction SilentlyContinue
    $savedCommon = Get-Variable Common -Scope Global -ErrorAction SilentlyContinue
    try {
        $global:Common = [pscustomobject]@{ Colors = [pscustomobject]@{} }
        $global:Config = [pscustomobject]@{
            pkiOptions = [pscustomobject]@{ EnablePKI = $true; IssuingCAVM = 'DC1'; UseOfflineRoot = $false }
            virtualMachines = @()
        }
        foreach ($choice in @('3072', '4096', '2048', 'ESCAPE', 'Default')) {
            $before = $global:Config.pkiOptions.KeyLength
            $script:Responses = [Collections.Queue]::new()
            foreach ($response in @('5', $choice, '!')) { $script:Responses.Enqueue($response) }
            Select-PKIOptions
            $expected = if ($choice -eq 'Default') { $null } elseif ($choice -eq 'ESCAPE') { $before } else { [int]$choice }
            Assert-True ($global:Config.pkiOptions.KeyLength -ceq $expected) "The menu did not persist/cancel '$choice' correctly."
        }
    }
    finally {
        if ($savedConfig) { $global:Config = $savedConfig.Value } else { Remove-Variable Config -Scope Global }
        if ($savedCommon) { $global:Common = $savedCommon.Value } else { Remove-Variable Common -Scope Global }
    }

    $configAst = Read-TestAst (Join-Path $root 'common\Common.Config.ps1')
    foreach ($name in @('Get-UserConfiguration', 'Resolve-ConfigVmReference', 'Test-SiteSystemClientOperatingSystem',
        'Resolve-ConfigCmVersionAliases', 'Move-CmOptionsToTopLevelSiteServer', 'Test-PushClientRequested')) {
        . (Import-TestFunction $configAst $name)
    }
    . (Import-TestFunction (Read-TestAst (Join-Path $root 'Common.ps1')) 'Test-VmIsLinux')
    . (Import-TestFunction (Read-TestAst (Join-Path $root 'common\Common.Internet.ps1')) 'Test-VmNoInternetEligible')
    function Get-List { param($Type, $DomainName) @() }
    $scratch = Join-Path $env:TEMP ('memlabs-pki-config-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $scratch
    try {
        foreach ($length in @($null, 2048, 3072, 4096)) {
            $config = [pscustomobject]@{
                vmOptions = [pscustomobject]@{ domainName = 'lab.test'; domainNetBiosName = 'LAB'; prefix = '' }
                pkiOptions = [pscustomobject]@{ EnablePKI = $true; IssuingCAVM = 'DC1'; UseOfflineRoot = $false; OfflineRootCAVM = '' }
                virtualMachines = @([pscustomobject]@{ vmName = 'DC1'; role = 'DC'; operatingSystem = 'Server 2022' })
            }
            if ($null -ne $length) { $config.pkiOptions | Add-Member -NotePropertyName KeyLength -NotePropertyValue $length }
            $path = Join-Path $scratch 'config.json'
            $config | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding UTF8
            $loaded = Get-UserConfiguration -Configuration $path
            Assert-True $loaded.Loaded "PKI configuration failed to load: $($loaded.Message)"
            Assert-True ($loaded.Config.pkiOptions.KeyLength -eq $length) "Key length '$length' did not survive JSON normalization."
            Assert-True ($null -eq $length -or $loaded.Config.pkiOptions.KeyLength -is [ValueType]) 'The key length became a JSON string.'
        }
    }
    finally { Remove-Item -LiteralPath $scratch -Recurse -Force }

    $validationAst = Read-TestAst (Join-Path $root 'common\Common.Validation.ps1')
    $assignment = Get-TestAssignment $validationAst 'pkiKeyLength'
    $guard = @($validationAst.FindAll({
        param($node)
        $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text.Contains('$pkiKeyLength -isnot [int]')
    }, $true))
    Assert-True ($guard.Count -eq 1) 'Expected one PKI key-length validation guard.'
    $validate = [scriptblock]::Create($assignment.Extent.Text + "`n" + $guard[0].Extent.Text)
    function Add-ValidationMessage { param($Message, $ReturnObject, [switch]$Failure) $ReturnObject.Add("$Message") }
    foreach ($length in @($null, 2048, 3072, 4096, 1024, 8192, 0, '', '3072', $true, 3072.5)) {
        $deployConfig = [pscustomobject]@{ pkiOptions = [pscustomobject]@{ KeyLength = $length } }
        $return = [Collections.Generic.List[string]]::new()
        & $validate
        $valid = $null -eq $length -or (($length -is [int] -or $length -is [long]) -and $length -in @(2048, 3072, 4096))
        Assert-True (($return.Count -eq 0) -eq $valid) "PKI validation accepted/rejected '$length' incorrectly."
    }

    $script:CapturedArguments = @()
    function Invoke-VmCommand {
        param($VmName, $VmDomainName, $ScriptBlock, $ArgumentList, $DisplayName, [switch]$AsJob, [switch]$PollProgress,
            $TimeoutSeconds, [switch]$SuppressLog)
        $script:CapturedArguments = $ArgumentList
        [pscustomobject]@{ ScriptBlockOutput = [pscustomobject]@{ Success = $true; Log = @() } }
    }
    function Flush-LogBuffer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseApprovedVerbs', '', Justification = 'Matches the production logging command.')]
        [CmdletBinding()]
        param([switch]$All)
    }
    . (Import-TestFunction $pkiAst 'Install-PKICertificateTemplates')
    . (Import-TestFunction $pkiAst 'Test-PKIStepResult')
    foreach ($length in @($null, 2048, 3072, 4096)) {
        $config = [pscustomobject]@{
            pkiOptions = [pscustomobject]@{ KeyLength = $length }
            virtualMachines = @([pscustomobject]@{ vmName = 'SITE'; role = 'Primary' })
        }
        Assert-True (Install-PKICertificateTemplates -CAVMName 'CA' -DomainName 'lab.test' -DeployConfig $config -LogPrefix 'fixture') `
            'Template preparation rejected its remoted result.'
        Assert-True ($script:CapturedArguments.Count -eq 7 -and $script:CapturedArguments[5] -eq $length -and
            ($script:CapturedArguments[1] -split '\|').Count -eq 3) 'Template remoting lost the selected length or a certificate template.'
    }
    $config = [pscustomobject]@{
        pkiOptions = [pscustomobject]@{ KeyLength = 3072 }
        virtualMachines = @([pscustomobject]@{ vmName = 'R3-MEMBER1'; role = 'DomainMember' })
    }
    $templates = @('ConfigMgrClientCertificate','ConfigMgrWebServerCertificate','ConfigMgrClientDistributionPointCertificate')
    Assert-True (Install-PKICertificateTemplates -CAVMName 'R3-DC1' -DomainName 'rsa3072.lab' -DeployConfig $config `
        -LogPrefix 'fixture' -TemplateNames $templates -EnrollmentComputerNames @('R3-MEMBER1')) 'Non-ConfigMgr PKI template preparation failed.'
    Assert-True (($script:CapturedArguments[1] -split '\|').Count -eq 3 -and $script:CapturedArguments[3] -eq $true -and
        $script:CapturedArguments[5] -eq 3072 -and $script:CapturedArguments[6] -eq 'R3-MEMBER1') 'Explicit PKI templates or exact enrollment-computer binding were lost.'
    Assert-Throws { Install-PKICertificateTemplates -CAVMName 'R3-DC1' -DomainName 'rsa3072.lab' -DeployConfig $config `
        -LogPrefix 'fixture' -TemplateNames $templates -EnrollmentComputerNames @('OTHER') } 'exact configured VM names'
}

. (Import-TestFunction $pkiAst 'Set-TemplateKeyLength')
foreach ($template in @('ConfigMgrClientCertificate', 'ConfigMgrWebServerCertificate', 'ConfigMgrClientDistributionPointCertificate')) {
    foreach ($initialSize in @(0, 2048)) {
        foreach ($length in @(2048, 3072, 4096)) {
            $entry = [pscustomobject]@{
                Properties = @{ 'msPKI-Minimal-Key-Size' = [pscustomobject]@{ Value = $initialSize } }
                CommittedSize = $initialSize; CommitCalls = 0; RefreshCalls = 0
                CommitFailure = $false; ReadbackMismatch = $false
            }
            $entry | Add-Member -MemberType ScriptMethod -Name CommitChanges -Value {
                $this.CommitCalls++
                if ($this.CommitFailure) { throw 'Fixture directory commit failure.' }
                $this.CommittedSize = $this.Properties['msPKI-Minimal-Key-Size'].Value
            }
            $entry | Add-Member -MemberType ScriptMethod -Name RefreshCache -Value {
                param($Names)
                $this.RefreshCalls++
                if ($Names[0] -ne 'msPKI-Minimal-Key-Size') { throw 'Wrong directory readback property.' }
                $this.Properties['msPKI-Minimal-Key-Size'].Value = $this.CommittedSize
                if ($this.ReadbackMismatch) { $this.Properties['msPKI-Minimal-Key-Size'].Value = 1024 }
            }
            Set-TemplateKeyLength -TemplateEntry $entry -TemplateName $template -KeyLength $length
            Assert-True ($entry.CommittedSize -eq $length -and $entry.CommitCalls -eq 1 -and $entry.RefreshCalls -eq 1) `
                "$template did not commit and independently read back $length (initial size $initialSize)."
            $entry.CommitFailure = $true
            Assert-Throws { Set-TemplateKeyLength -TemplateEntry $entry -TemplateName $template -KeyLength $length } 'directory commit failure'
            $entry.CommitFailure = $false; $entry.ReadbackMismatch = $true
            Assert-Throws { Set-TemplateKeyLength -TemplateEntry $entry -TemplateName $template -KeyLength $length } 'readback did not match'
        }
    }
}
$templateFunction = Import-TestFunction $pkiAst 'Install-PKICertificateTemplates'
$templateAssignment = Get-TestAssignment $templateFunction.Ast 'templateScript'
$templateGuard = @($templateAssignment.FindAll({
    param($node)
    $node -is [Management.Automation.Language.IfStatementAst] -and
        $node.Clauses[0].Item1.Extent.Text -eq '$null -ne $KeyLength'
}, $true))
Assert-True ($templateGuard.Count -eq 1) 'The optional template key-length write guard is missing.'
$KeyLength = $null
& ([scriptblock]::Create($templateGuard[0].Extent.Text))
$KeyLength = ''
Assert-Throws { & ([scriptblock]::Create($templateGuard[0].Extent.Text)) } 'Unsupported PKI RSA key length'

& {
    $memberships=@($templateAssignment.FindAll({
        param($node)
        $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -eq '$EnrollmentComputerNames'
    },$true))
    Assert-True ($memberships.Count -eq 1) 'Expected one production explicit-enrollment membership boundary.'
    $membership=[scriptblock]::Create($memberships[0].Extent.Text)
    $DomainName='fixture.lab';$dnPath='DC=fixture,DC=lab'
    $probe=@{Exists=$true;Members=@();Creates=0;Adds=0;Reads=0;Mismatch=$false}
    function Import-Module { [CmdletBinding()]param($Name) }
    function Get-ADGroup {
        [CmdletBinding()]param($LDAPFilter,$SearchBase,$Server,$Properties,$Identity)
        $probe.Reads++
        if (-not $probe.Exists) {return}
        $members=@($probe.Members)
        if ($probe.Mismatch) {$members=@($members | Where-Object {$_ -like 'CN=UNRELATED,*'})}
        [pscustomobject]@{member=$members}
    }
    function New-ADGroup {
        [CmdletBinding()]param($Name,$GroupScope,$GroupCategory,$Path,$Server,[switch]$PassThru)
        $probe.Exists=$true;$probe.Creates++
        [pscustomobject]@{member=@($probe.Members)}
    }
    function Get-ADComputer {
        [CmdletBinding()]param($Identity,$Server)
        if ($Identity -notin @('MEMBER1','MEMBER2')) {throw 'Fixture computer lookup failure.'}
        [pscustomobject]@{DistinguishedName="CN=$Identity,CN=Computers,DC=fixture,DC=lab"}
    }
    function Add-ADGroupMember {
        [CmdletBinding()]param($Identity,$Members,$Server)
        $probe.Adds++;$probe.Members+=@($Members.DistinguishedName)
    }
    foreach($existing in @($false,$true)) {
        $probe.Exists=$existing;$probe.Creates=0;$probe.Adds=0;$probe.Members=@('CN=UNRELATED,CN=Computers,DC=fixture,DC=lab')
        $EnrollmentComputerNames='MEMBER1|MEMBER2'
        & $membership
        Assert-True ($probe.Creates -eq [int](-not $existing) -and $probe.Adds -eq 2 -and $probe.Members.Count -eq 3) `
            'New/existing enrollment groups must retain unrelated members and bind both exact computers.'
        & $membership
        Assert-True ($probe.Adds -eq 2 -and $probe.Members.Count -eq 3) 'Enrollment-group reruns must not repeat existing membership additions.'
    }
    $probe.Members=@('CN=UNRELATED,CN=Computers,DC=fixture,DC=lab');$probe.Mismatch=$true
    $EnrollmentComputerNames='MEMBER1'
    Assert-Throws {& $membership} 'membership readback failed'
    $probe.Mismatch=$false
    & $membership
    Assert-True ($probe.Members.Count -eq 2) 'Membership readback recovery must preserve existing and newly added entries.'
    $reads=$probe.Reads;$EnrollmentComputerNames=''
    & $membership
    Assert-True ($probe.Reads -eq $reads) 'An absent enrollment-computer request must not query or change AD groups.'
}

& {
    $controlAst=Read-TestAst (Join-Path $root 'control\Common.ControlDeployment.ps1')
    . (Import-TestFunction $controlAst 'Get-MemLabsControlActivePkiCaProof')
    $probe=@{Certificate=$null;Hashes=@();Exit=0;Service='Running'}
    function Get-Service {[CmdletBinding()]param($Name) [pscustomobject]@{Status=$probe.Service}}
    function Get-ItemProperty {
        [CmdletBinding()]param($Path,$Name)
        if ($Name -eq 'Active') {return [pscustomobject]@{Active='Fixture-CA'}}
        [pscustomobject]@{CACertHash=$probe.Hashes}
    }
    function certutil.exe {
        if ($args.Count -ne 4 -or $args[0] -cne '-config' -or
            $args[1] -cne "$env:COMPUTERNAME\Fixture-CA" -or $args[2] -cne '-ca.cert') {
            throw 'The CA query must pass four literal native arguments, including the complete dotted switch.'
        }
        $CertificatePath=[string]$args[-1]
        if ([IO.Path]::GetDirectoryName($CertificatePath).TrimEnd('\') -ine [IO.Path]::GetTempPath().TrimEnd('\') -or
            [IO.Path]::GetFileName($CertificatePath) -cnotmatch '^MemLabs-PkiCa-[a-f0-9]{32}\.cer$') {throw 'Fixture CA export escaped its exact temporary file boundary.'}
        $global:LASTEXITCODE=$probe.Exit
        if ($probe.Exit -eq 0) {
            try {[IO.File]::WriteAllBytes($CertificatePath,$probe.Certificate.Export('Cert'))}
            catch {throw "Fixture CA export failed: $($_.Exception.Message)"}
        }
        'Fixture native CA query'
    }
    function Get-ChildItem {throw 'Active CA proof must not select from a subject-filtered certificate store.'}
    $rsa=[Security.Cryptography.RSACng]::new(3072)
    $wrongRsa=[Security.Cryptography.RSACng]::new(2048)
    $certificates=@()
    try {
        foreach($kind in @('full-dn','inactive-same-subject','wrong-key','future','expired','not-ca','native-failure','service-stopped')) {
            $key=if($kind -eq 'wrong-key'){$wrongRsa}else{$rsa}
            $subject=if($kind -eq 'full-dn'){'CN=Fixture-CA,DC=rsa3072,DC=lab'}else{'CN=Fixture-CA'}
            $request=[Security.Cryptography.X509Certificates.CertificateRequest]::new($subject,$key,[Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new(($kind -ne 'not-ca'),$false,0,$true))
            $before=[DateTimeOffset]::Now.AddDays(-1);$after=[DateTimeOffset]::Now.AddDays(10)
            if($kind -eq 'future'){$before=[DateTimeOffset]::Now.AddDays(1)}
            if($kind -eq 'expired'){$before=[DateTimeOffset]::Now.AddDays(-10);$after=[DateTimeOffset]::Now.AddDays(-1)}
            $certificate=$request.CreateSelfSigned($before,$after)
            $certificates+=$certificate
            $probe.Certificate=$certificate;$probe.Hashes=@($certificate.Thumbprint);$probe.Exit=0;$probe.Service='Running'
            if($kind -eq 'inactive-same-subject'){$probe.Hashes=@('0'*40)}
            if($kind -eq 'native-failure'){$probe.Exit=7}
            if($kind -eq 'service-stopped'){$probe.Service='Stopped'}
            if($kind -eq 'full-dn') {
                $proof=Get-MemLabsControlActivePkiCaProof -ExpectedKeyLength 3072
                Assert-True ($proof.caKeyLength -eq 3072 -and $proof.caThumbprint -eq $certificate.Thumbprint) `
                    'Active CA proof must accept a real valid CA with a full DN without subject-store selection.'
            }
            else {Assert-Throws {Get-MemLabsControlActivePkiCaProof -ExpectedKeyLength 3072} 'CA|native exit'}
        }
    }
    finally {foreach($certificate in $certificates){$certificate.Dispose()};$rsa.Dispose();$wrongRsa.Dispose()}
}

function Install-AdcsCertificationAuthority {
    [CmdletBinding()]
    param($CAType, $CACommonName, $CryptoProviderName, $KeyLength, $HashAlgorithmName,
        $ValidityPeriod, $ValidityPeriodUnits, $OutputCertRequestFile, [switch]$OverwriteExistingKey, [switch]$Force)
    $script:InstalledKeyLength = $KeyLength
}
foreach ($case in @(
    @{ Function = 'Install-SingleTierPKI'; Block = 'singleTierScript'; Key = 'keyLength'; Default = 2048 },
    @{ Function = 'Install-TwoTierPKI'; Block = 'step1Script'; Key = 'rootKeyLength'; Default = 4096 },
    @{ Function = 'Install-TwoTierPKI'; Block = 'step2Script'; Key = 'keyLength'; Default = 2048 }
)) {
    $function = Import-TestFunction $pkiAst $case.Function
    $assignment = Get-TestAssignment $function.Ast $case.Key
    $guestAssignment = Get-TestAssignment $function.Ast $case.Block
    $guest = $guestAssignment.Right.Find({ param($node) $node -is [Management.Automation.Language.ScriptBlockExpressionAst] }, $true).ScriptBlock
    $install = @($guest.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Install-AdcsCertificationAuthority'
    }, $true))
    Assert-True ($install.Count -eq 1) "Expected one CA setup command in $($case.Block)."
    $policy = Get-TestAssignment $guest 'caPolicyContent'
    $invoke = [scriptblock]::Create($guest.ParamBlock.Extent.Text + "`n" + $install[0].Extent.Text + " | Out-Null`n" + $policy.Extent.Text + "`n" + '$caPolicyContent')
    foreach ($length in @($null, 2048, 3072, 4096)) {
        $DeployConfig = [pscustomobject]@{ pkiOptions = [pscustomobject]@{ KeyLength = $length } }
        . ([scriptblock]::Create($assignment.Extent.Text))
        $effective = Get-Variable -Name $case.Key -ValueOnly
        $expected = if ($null -eq $length) { $case.Default } else { $length }
        Assert-True ($effective -eq $expected) "$($case.Block) lost its configured/default key length."
        $arguments = @($guest.ParamBlock.Parameters | ForEach-Object {
            if ($_.Name.VariablePath.UserPath -eq 'KeyLength') { $effective } else { 'fixture' }
        })
        $policyText = & $invoke @arguments
        Assert-True ($script:InstalledKeyLength -eq $expected -and $policyText -match "(?m)^RenewalKeyLength=$expected`r?$") `
            "$($case.Block) did not use $expected for both CA setup and renewal policy."
        if (-not $GuestOnly) {
            foreach ($parameter in $guest.ParamBlock.Parameters) {
                $parameterName = $parameter.Name.VariablePath.UserPath
                if ($parameterName -ne 'KeyLength') { Set-Variable -Name $parameterName -Value 'fixture' }
            }
            Set-Variable -Name $case.Block -Value $guest.GetScriptBlock()
            if ($case.Block -eq 'step2Script') {
                . ([scriptblock]::Create((Get-TestAssignment $function.Ast 'step2Args').Extent.Text))
            }
            $call = @($function.Ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-VmCommand' -and
                    $node.Extent.Text.Contains('-ScriptBlock $' + $case.Block)
            }, $true))
            Assert-True ($call.Count -eq 1) "Expected one host invocation for $($case.Block)."
            & ([scriptblock]::Create($call[0].Extent.Text)) | Out-Null
            Assert-True ($script:CapturedArguments[-1] -eq $expected) "$($case.Block) lost $expected at the remoting boundary."
        }
    }
}

. (Join-Path $root 'DSC\TemplateHelpDSC\WsusHttps.ps1')
$moduleAst = Read-TestAst (Join-Path $root 'DSC\TemplateHelpDSC\TemplateHelpDSC.psm1')
$class = $moduleAst.Find({
    param($node)
    $node -is [Management.Automation.Language.TypeDefinitionAst] -and $node.Name -eq 'PkiCertificateRequest'
}, $true)
Assert-True ($null -ne $class) 'The 3072-bit native DSC request resource is missing.'
. ([scriptblock]::Create($class.Extent.Text))
function Get-MemLabsCertificateTemplateOid { param($TemplateName) '1.3.6.1.4.1' }
$script:Certificates = @()
$script:EnrollmentStatus = 'Issued'
$script:EnrollmentCalls = 0
$script:HideStore = $false
$script:StoreFailure = $false
function Get-ChildItem {
    param($Path)
    if ($Path -ne 'Cert:\LocalMachine\My') { throw "Unexpected certificate-store read '$Path'." }
    if ($script:StoreFailure) { throw 'Fixture certificate-store failure.' }
    if ($script:HideStore) { return }
    $script:Certificates
}
function Get-Certificate {
    param($Template, $SubjectName, $DnsName, $CertStoreLocation)
    $script:EnrollmentCalls++
    Assert-True ($Template -eq $script:ExpectedTemplate -and $SubjectName -eq $script:ExpectedSubject -and
        $DnsName.Count -eq 2 -and $CertStoreLocation -eq 'Cert:\LocalMachine\My') `
        'Native enrollment lost its template, machine store, or DNS SANs.'
    if ($script:EnrollmentStatus -eq 'Issued' -and $script:IssuedCertificate) {
        $script:Certificates += $script:IssuedCertificate
    }
    [pscustomobject]@{ Status = $script:EnrollmentStatus; Certificate = $script:IssuedCertificate }
}
$templateBytes = [byte[]]@(0x30,0x0d,0x06,0x05,0x2b,0x06,0x01,0x04,0x01,0x02,0x01,0x01,0x02,0x01,0x00)
foreach ($template in @('ConfigMgrWebServerCertificate', 'ConfigMgrClientDistributionPointCertificate')) {
    $script:ExpectedTemplate = $template
    $eku = if ($template -eq 'ConfigMgrWebServerCertificate') { '1.3.6.1.5.5.7.3.1' } else { '1.3.6.1.5.5.7.3.2' }
    $subject = if ($template -eq 'ConfigMgrWebServerCertificate') { 'FIXTURE.lab.test' } else { 'Client DistributionPoint Cert' }
    $script:ExpectedSubject = "CN=$subject"
    $resource = New-Object -TypeName PkiCertificateRequest -Property @{
        Subject = $subject; DnsName = @('FIXTURE.lab.test', 'FIXTURE')
        CertificateTemplate = $template; FriendlyName = 'Fixture certificate'; KeyLength = 3072
    }
    $rsa = [Security.Cryptography.RSACng]::new(3072)
    try {
        $san = [Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
        $san.AddDnsName('FIXTURE.lab.test'); $san.AddDnsName('FIXTURE')
        $script:IssuedCertificate = [pscustomobject]@{
            Subject = "CN=$subject"; Issuer = 'CN=Fixture CA'; FriendlyName = ''
            HasPrivateKey = $true; NotBefore = (Get-Date).AddDays(-1); NotAfter = (Get-Date).AddDays(365)
            PublicKey = [pscustomobject]@{ Oid = [pscustomobject]@{ Value = '1.2.840.113549.1.1.1' }; Key = $rsa }
            EnhancedKeyUsageList = @([pscustomobject]@{ ObjectId = $eku })
            Extensions = @($san.Build(), [pscustomobject]@{ Oid = [pscustomobject]@{ Value = '1.3.6.1.4.1.311.21.7' }; RawData = $templateBytes })
        }
        $script:Certificates = @()
        Assert-True (-not $resource.Test()) 'An empty store was considered enrolled.'
        $resource.Set()
        $calls = $script:EnrollmentCalls
        Assert-True ($resource.Test() -and $script:IssuedCertificate.FriendlyName -eq $resource.FriendlyName -and
            $script:EnrollmentCalls -eq $calls) 'The native request was not idempotent after a successful enrollment.'
        $resource.DnsName = @('FIXTURE.lab.test', 'OTHER')
        Assert-True (-not $resource.Test()) 'The native request ignored a missing short-name SAN.'
        $resource.DnsName = @('FIXTURE.lab.test', 'FIXTURE')
        $resource.KeyLength = 4096
        Assert-Throws { $resource.Test() } 'Existing certificate.+not replaced'
        Assert-Throws { $resource.Set() } 'Existing certificate.+not replaced'
        $resource.KeyLength = 3072
        $good = $script:IssuedCertificate

        $good.FriendlyName = ''
        Assert-True (-not $resource.Test()) 'An unnamed retained certificate was incorrectly considered named.'
        $calls = $script:EnrollmentCalls
        $resource.Set()
        Assert-True ($resource.Test() -and $script:EnrollmentCalls -eq $calls -and $script:Certificates.Count -eq 1) `
            'An interrupted successful enrollment was not adopted without reissuing.'

        foreach ($wrongSize in @(2048, 4096)) {
            $wrong = $good.PSObject.Copy()
            $wrong.FriendlyName = ''
            $wrong.NotBefore = (Get-Date).AddHours(-1)
            $wrong.PublicKey = [pscustomobject]@{
                Oid = [pscustomobject]@{ Value = '1.2.840.113549.1.1.1' }
                Key = [pscustomobject]@{ KeySize = $wrongSize }
            }
            $script:IssuedCertificate = $wrong
            $script:Certificates = @()
            $calls = $script:EnrollmentCalls
            Assert-Throws { $resource.Set() } 'unexpected key'
            foreach ($pass in 1..2) {
                Assert-Throws { $resource.Test() } 'Existing certificate.+not replaced'
                Assert-Throws { $resource.Set() } 'Existing certificate.+not replaced'
            }
            Assert-True ($script:EnrollmentCalls -eq ($calls + 1) -and $script:Certificates.Count -eq 1 -and $wrong.FriendlyName -eq '') `
                "A rejected RSA $wrongSize certificate caused repeat enrollment or was renamed."
            $script:Certificates += $good
            Assert-True ($resource.Test()) 'A newer wrong-key certificate masked an eligible retained certificate.'
        }

        $script:Certificates = @()
        $script:IssuedCertificate = $good
        $good.FriendlyName = ''
        $script:HideStore = $true
        $calls = $script:EnrollmentCalls
        Assert-Throws { $resource.Set() } 'readback failed'
        $script:HideStore = $false
        $resource.Set()
        Assert-True ($resource.Test() -and $script:EnrollmentCalls -eq ($calls + 1) -and $script:Certificates.Count -eq 1) `
            'Recovery after failed readback reissued an installed certificate.'

        $script:StoreFailure = $true
        $calls = $script:EnrollmentCalls
        Assert-Throws { $resource.Test() } 'certificate-store failure'
        Assert-Throws { $resource.Set() } 'certificate-store failure'
        Assert-True ($script:EnrollmentCalls -eq $calls) 'A store read failure was treated as an empty store.'
        $script:StoreFailure = $false
        $script:Certificates = @()
        $script:IssuedCertificate = $null
        $script:EnrollmentStatus = 'Pending'
        Assert-Throws { $resource.Set() } 'did not issue'
        Assert-True ($script:Certificates.Count -eq 0) 'A pending enrollment fabricated an issued certificate.'
        $script:EnrollmentStatus = 'Issued'
    }
    finally { $rsa.Dispose() }
}
Write-Host "PASS -- $script:Assertions PKI key-length configuration, CA policy, and native-enrollment assertions."
