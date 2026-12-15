<#
.SYNOPSIS
    Verifies domain-sensitive PSDirect work cannot run as a local SAM account.
#>
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference = 'Stop'
if (-not $RootPath) { $RootPath = Split-Path -Parent $PSScriptRoot }
$commonPath = Join-Path $RootPath 'Common.ps1'

function Import-FunctionDefinition {
    param([string]$Name)
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($commonPath, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw "$commonPath has parse errors: $($errors -join '; ')" }
    $definitions = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
            }, $true))
    if ($definitions.Count -ne 1) { throw "Expected one $Name definition; found $($definitions.Count)." }
    [scriptblock]::Create($definitions[0].Extent.Text)
}

function New-TestSecureString {
    param([Parameter(Mandatory = $true)][string]$Value)
    $secure = [Security.SecureString]::new()
    foreach ($character in $Value.ToCharArray()) { $secure.AppendChar($character) }
    $secure.MakeReadOnly()
    return $secure
}

. (Import-FunctionDefinition -Name 'Get-VmSessionCredentialUserName')
. (Import-FunctionDefinition -Name 'Get-VmSessionCredentialUserNames')
. (Import-FunctionDefinition -Name 'Invoke-VmSessionCredentialDiagnostics')
. (Import-FunctionDefinition -Name 'Get-VmSessionGuestIdentity')
. (Import-FunctionDefinition -Name 'Test-VmSessionIdentityProbeCompatible')
. (Import-FunctionDefinition -Name 'Test-VmSessionIdentityCompatible')

if ((Get-VmSessionCredentialUserName -VmName 'CT1-PS2SITE' -VmDomainName 'cstest1.com' -AccountName 'vmbuildadmin') -ne 'vmbuildadmin@cstest1.com') {
    throw 'DNS-domain credentials are not rendered as a UPN.'
}
if ((Get-VmSessionCredentialUserName -VmName 'CT1-PS2SITE' -VmDomainName 'WORKGROUP' -AccountName 'vmbuildadmin') -ne 'CT1-PS2SITE\vmbuildadmin') {
    throw 'Workgroup credentials are not rendered as a local SAM principal.'
}
if ((Get-VmSessionCredentialUserName -VmName 'CT1-PS2SITE' -VmDomainName 'cstest1.com' -AccountName 'admin@cstest1.com') -ne 'admin@cstest1.com') {
    throw 'An explicit UPN was not preserved.'
}
function Get-VMNote {
    param([string]$VMName)
    if ($VMName -eq 'LEGACY-SRV') {
        return [pscustomobject]@{ domain = 'contoso.com' }
    }
    [pscustomobject]@{
        domain = 'cstest1.com'
        domainNetBiosName = 'CSTEST1'
    }
}
$domainCredentialNames = @(Get-VmSessionCredentialUserNames -VmName 'CT1-PS2SITE' `
        -VmDomainName 'cstest1.com' -AccountName 'vmbuildadmin')
if (($domainCredentialNames -join '|') -ne 'vmbuildadmin@cstest1.com|CSTEST1\vmbuildadmin') {
    throw "Domain credential forms are incomplete or misordered: $($domainCredentialNames -join ', ')."
}
$legacyCredentialNames = @(Get-VmSessionCredentialUserNames -VmName 'LEGACY-SRV' `
        -VmDomainName 'contoso.com' -AccountName 'vmbuildadmin')
if (($legacyCredentialNames -join '|') -ne 'vmbuildadmin@contoso.com|CONTOSO\vmbuildadmin') {
    throw "Legacy Notes did not derive the default NetBIOS credential form: $($legacyCredentialNames -join ', ')."
}
$disjointCredentialNames = @(Get-VmSessionCredentialUserNames -VmName 'LAB-SRV' `
        -VmDomainName 'ad.example.test' -DomainNetBiosName 'CORP' -AccountName 'admin@ad.example.test')
if (($disjointCredentialNames -join '|') -ne 'admin@ad.example.test|CORP\admin') {
    throw "Disjoint DNS/NetBIOS credential forms are incorrect: $($disjointCredentialNames -join ', ')."
}
$workgroupCredentialNames = @(Get-VmSessionCredentialUserNames -VmName 'LAB-SRV' `
        -VmDomainName 'WORKGROUP' -AccountName 'vmbuildadmin')
if ($workgroupCredentialNames.Count -ne 1 -or $workgroupCredentialNames[0] -ne 'LAB-SRV\vmbuildadmin') {
    throw 'Workgroup credential candidates included a domain fallback.'
}

& {
    $tokens = $null
    $errors = $null
    $sessionAst = [Management.Automation.Language.Parser]::ParseFile($commonPath, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw 'Session source has parser errors.' }
    $sessionDefinition = $sessionAst.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-VmSession'
        }, $true)
    $statements = @($sessionDefinition.Body.EndBlock.Statements)
    $first = $statements | Where-Object {
        $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$credEntries'
    } | Select-Object -First 1
    $last = $statements | Where-Object {
        $_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$lastGood'
    } | Select-Object -First 1
    if (-not $first -or -not $last) { throw 'Cannot locate the production credential-candidate builder.' }
    $builderStatements = @($statements | Where-Object {
            $_.Extent.StartOffset -ge $first.Extent.StartOffset -and $_.Extent.EndOffset -le $last.Extent.StartOffset
        })
    $builder = [scriptblock]::Create(($builderStatements.Extent.Text -join "`n") + "`n`$credEntries")
    $Common = [pscustomobject]@{
        InJob = $true
        LocalAdmin = [pscredential]::new('vmbuildadmin', (New-TestSecureString -Value 'fixture-password'))
    }
    $VmName = 'CT1-PS2SITE'
    $VmDomainName = 'cstest1.com'
    $requestedDomainName = $VmDomainName
    $requireDomain = $false
    $LocalOnly = $false
    foreach ($requestedAccount in @('vmbuildadmin', 'Administrateur', 'Administrator')) {
        $credentialUserNames = @(Get-VmSessionCredentialUserNames -VmName $VmName `
                -VmDomainName $requestedDomainName -AccountName $requestedAccount)
        $username = $credentialUserNames[0]
        $cacheKey = "$VmName-$requestedDomainName-$requestedAccount"
        $candidates = @(& $builder)
        $expectedNames = @($credentialUserNames) + "$VmName\vmbuildadmin"
        if (($candidates.Username -join '|') -cne ($expectedNames -join '|') -or
            @($candidates | Where-Object Tag -eq 'administrator').Count -ne 0) {
            throw 'Session credentials guessed an unconfigured built-in account or discarded an explicit account.'
        }
    }
}

$script:DiagnosticAttempts = [System.Collections.Generic.List[string]]::new()
$script:DiagnosticRemovals = 0
$script:DiagnosticLogs = [System.Collections.Generic.List[string]]::new()
$diagnosticPasswordText = 'DIAGNOSTIC_TEST_SECRET'
$global:Common = [pscustomobject]@{
    LocalAdmin = [pscredential]::new(
        'vmbuildadmin',
        (New-TestSecureString -Value $diagnosticPasswordText)
    )
}
function Get-VMNote {
    param([string]$VMName)
    [pscustomobject]@{
        domain = 'cstest1.com'
        domainNetBiosName = 'CSTEST1'
        adminName = 'cmadmin'
    }
}
function Write-Log {
    param([string]$Message, [switch]$Warning, [switch]$LogOnly)
    $script:DiagnosticLogs.Add($Message)
}
function Remove-VmSession {
    param($Session)
    $script:DiagnosticRemovals++
}
$diagnosticResults = @(Invoke-VmSessionCredentialDiagnostics -VmName 'CT1-PS2SITE' `
        -VmId ([guid]'11111111-1111-1111-1111-111111111111') `
        -VmDomainName 'cstest1.com' -RequestedAccount 'vmbuildadmin' `
        -PrimaryUserNames @('vmbuildadmin@cstest1.com', 'CSTEST1\vmbuildadmin') `
        -ConnectOperation {
            param($TargetName, $TargetId, $Credential)
            $script:DiagnosticAttempts.Add($Credential.UserName)
            if ($Credential.UserName -eq 'cmadmin@cstest1.com') {
                return [pscustomobject]@{
                    Session = $null
                    TimedOut = $false
                    ErrorMessage = 'The credential is invalid.'
                }
            }
            [pscustomobject]@{
                Session = [pscustomobject]@{
                    Availability = 'Available'
                    CredentialUserName = $Credential.UserName
                }
                TimedOut = $false
                ErrorMessage = $null
            }
        } -ProbeOperation {
            param($Session, $DomainName)
            [pscustomobject]@{
                Identity = $Session.CredentialUserName
                ComputerName = 'CT1-PS2SITE'
                UserDomain = 'CSTEST1'
                UserDnsDomain = $DomainName
                ExpectedDomain = $DomainName
                PartOfDomain = $true
                ComputerDomain = $DomainName
                SecureChannel = $false
                SecureChannelError = $null
                LocalVmbuildAdmin = [pscustomobject]@{ Exists = $true; Enabled = $true }
            }
        })
$expectedDiagnosticAttempts = 'cmadmin@cstest1.com|CSTEST1\cmadmin|CT1-PS2SITE\vmbuildadmin'
if (($script:DiagnosticAttempts -join '|') -ne $expectedDiagnosticAttempts) {
    throw "Alternate diagnostic credential order is incorrect: $($script:DiagnosticAttempts -join ', ')."
}
if ($diagnosticResults.Count -ne 3 -or
    @($diagnosticResults | Where-Object Status -eq 'authenticated').Count -ne 2 -or
    $script:DiagnosticRemovals -ne 2) {
    throw "Alternate diagnostic sessions were not classified and disposed correctly: results=$($diagnosticResults.Count) removals=$script:DiagnosticRemovals."
}
$diagnosticLogText = $script:DiagnosticLogs -join "`n"
if (-not $diagnosticLogText.Contains('"SecureChannel":false') -or
    -not $diagnosticLogText.Contains('maintenance remains blocked because a domain identity is required')) {
    throw 'Alternate credential diagnostics did not retain the safe trust evidence or safety boundary.'
}
if ($diagnosticLogText.Contains($diagnosticPasswordText)) {
    throw 'Alternate credential diagnostics logged the credential secret.'
}

if (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue) {
    $transportPassword = New-TestSecureString -Value 'test-only'
    $transportSet = [pscustomobject]@{
        Credentials = @($domainCredentialNames | ForEach-Object {
                [pscredential]::new($_, $transportPassword)
            })
    }
    $transportJob = Start-ThreadJob -ScriptBlock {
        param($CredentialSet)
        @($CredentialSet.Credentials | ForEach-Object { $_.UserName })
    } -ArgumentList $transportSet
    try {
        $null = Wait-Job -Job $transportJob -Timeout 15
        $transportedNames = @(Receive-Job -Job $transportJob -ErrorAction Stop)
        if (($transportedNames -join '|') -ne ($domainCredentialNames -join '|')) {
            throw "ThreadJob credential-set transport changed the candidate order: $($transportedNames -join ', ')."
        }
    }
    finally {
        Remove-Job -Job $transportJob -Force -ErrorAction SilentlyContinue
    }
}

$localSession = [pscustomobject]@{
    _GuestIdentity = 'DESKTOP-123\vmbuildadmin'
    _GuestComputerName = 'DESKTOP-123'
    _GuestIdentityIsLocal = $true
    _GuestUserDomain = 'DESKTOP-123'
    _GuestUserDnsDomain = ''
    _GuestUserName = 'vmbuildadmin'
}
$domainSession = [pscustomobject]@{
    _GuestIdentity = 'CSTEST1\vmbuildadmin'
    _GuestComputerName = 'CT1-PS2SITE'
    _GuestIdentityIsLocal = $false
    _GuestUserDomain = 'CSTEST1'
    _GuestUserDnsDomain = 'cstest1.com'
    _GuestUserName = 'vmbuildadmin'
}
if (Test-VmSessionIdentityCompatible -Session $localSession -VmName 'CT1-PS2SITE' -RequireDomainIdentity $true `
    -ExpectedDomainName 'cstest1.com' -ExpectedAccountName 'vmbuildadmin') {
    throw 'A local SAM session was accepted for domain-required work.'
}
if (-not (Test-VmSessionIdentityCompatible -Session $domainSession -VmName 'CT1-PS2SITE' -RequireDomainIdentity $true `
        -ExpectedDomainName 'cstest1.com' -ExpectedAccountName 'vmbuildadmin')) {
    throw 'A domain session was rejected for domain-required work.'
}
if (-not (Test-VmSessionIdentityCompatible -Session $localSession -VmName 'CT1-PS2SITE' -RequireDomainIdentity $false)) {
    throw 'A local session was rejected for ordinary non-strict work.'
}
$wrongDomainSession = [pscustomobject]@{
    _GuestIdentity = 'FABRIKAM\vmbuildadmin'
    _GuestComputerName = 'CT1-PS2SITE'
    _GuestIdentityIsLocal = $false
    _GuestUserDomain = 'FABRIKAM'
    _GuestUserDnsDomain = 'fabrikam.com'
    _GuestUserName = 'vmbuildadmin'
}
if (Test-VmSessionIdentityCompatible -Session $wrongDomainSession -VmName 'CT1-PS2SITE' -RequireDomainIdentity $true `
    -ExpectedDomainName 'cstest1.com' -ExpectedAccountName 'vmbuildadmin') {
    throw 'A trusted-forest session from the wrong DNS domain was accepted.'
}
$wrongUserSession = [pscustomobject]@{
    _GuestIdentity = 'CSTEST1\admin'
    _GuestComputerName = 'CT1-PS2SITE'
    _GuestIdentityIsLocal = $false
    _GuestUserDomain = 'CSTEST1'
    _GuestUserDnsDomain = 'cstest1.com'
    _GuestUserName = 'admin'
}
if (Test-VmSessionIdentityCompatible -Session $wrongUserSession -VmName 'CT1-PS2SITE' -RequireDomainIdentity $true `
    -ExpectedDomainName 'cstest1.com' -ExpectedAccountName 'vmbuildadmin') {
    throw 'A different user from the requested domain was accepted.'
}

$script:IdentityProbeMode = 'Timeout'
$script:OrphanCalls = 0
function Add-OrphanRunspace {
    param($Runspace, $PowerShell, $Session, [string]$Reason, [string]$VmName, $Job)
    $script:OrphanCalls++
}

$timeoutProbe = Get-VmSessionGuestIdentity -Session ([pscustomobject]@{}) -VmName 'CT1-PS2SITE' `
    -TimeoutSeconds 1 -ProbeOperation { param($Session); Start-Sleep -Seconds 10 }
if ($timeoutProbe.Succeeded -or -not $timeoutProbe.TimedOut -or -not $timeoutProbe.ChannelBroken -or
    -not $timeoutProbe.Abandoned -or $script:OrphanCalls -ne 1) {
    throw "Identity timeout was not bounded/classified/parked: succeeded=$($timeoutProbe.Succeeded) timedOut=$($timeoutProbe.TimedOut) channelBroken=$($timeoutProbe.ChannelBroken) abandoned=$($timeoutProbe.Abandoned) orphanCalls=$script:OrphanCalls."
}

$successProbe = Get-VmSessionGuestIdentity -Session ([pscustomobject]@{}) -VmName 'CT1-PS2SITE' `
    -TimeoutSeconds 3 -ProbeOperation {
        param($Session)
        [pscustomobject]@{
            Identity = 'DESKTOP-456\vmbuildadmin'
            ComputerName = 'DESKTOP-456'
            IsLocal = $true
            UserDomain = 'DESKTOP-456'
            UserDnsDomain = ''
            UserName = 'vmbuildadmin'
        }
    }
if (-not $successProbe.Succeeded -or -not $successProbe.IsLocal -or
    $successProbe.Identity -ne 'DESKTOP-456\vmbuildadmin' -or
    $successProbe.ComputerName -ne 'DESKTOP-456') {
    throw "Identity probe did not classify the guest's actual computer authority: identity=$($successProbe.Identity) computer=$($successProbe.ComputerName) local=$($successProbe.IsLocal)."
}

$identityDiagnostics = @{ ChannelBroken = $false; FailureReasons = @(); LastError = $null }
$compatible = Test-VmSessionIdentityCompatible -Session ([pscustomobject]@{}) -VmName 'CT1-PS2SITE' `
    -RequireDomainIdentity $true -Diagnostics $identityDiagnostics `
    -ProbeOperation { param($Session); Start-Sleep -Seconds 10 }
if ($compatible -or -not $identityDiagnostics.ChannelBroken -or
    $identityDiagnostics.FailureReasons -notcontains 'identity-probe-failed') {
    throw 'A timed-out identity probe was not propagated as a broken session channel.'
}

$reprobeMarker = Join-Path ([IO.Path]::GetTempPath()) "memlabs-identity-reprobe-$PID.txt"
Remove-Item -LiteralPath $reprobeMarker -Force -ErrorAction SilentlyContinue
$escapedMarker = $reprobeMarker.Replace("'", "''")
$reprobeOperation = [scriptblock]::Create(
    "param(`$Session) [IO.File]::WriteAllText('$escapedMarker', 'ran'); throw 'must not run'"
)
$abandonedSession = [pscustomobject]@{ _IdentityProbeAbandoned = $true }
$abandonedDiagnostics = @{ ChannelBroken = $false; FailureReasons = @(); LastError = $null }
$abandonedCompatible = Test-VmSessionIdentityCompatible -Session $abandonedSession -VmName 'CT1-PS2SITE' `
    -RequireDomainIdentity $true -ExpectedDomainName 'cstest1.com' -ExpectedAccountName 'vmbuildadmin' `
    -Diagnostics $abandonedDiagnostics -ProbeOperation $reprobeOperation
if ($abandonedCompatible -or (Test-Path -LiteralPath $reprobeMarker) -or
    $abandonedDiagnostics.FailureReasons -notcontains 'identity-probe-abandoned') {
    throw 'An abandoned identity session was re-probed or accepted.'
}
$abandonedNonStrict = Test-VmSessionIdentityCompatible -Session $abandonedSession -VmName 'CT1-PS2SITE' `
    -RequireDomainIdentity $false
if ($abandonedNonStrict) {
    throw 'A non-strict cache lookup accepted an abandoned identity session.'
}
Remove-Item -LiteralPath $reprobeMarker -Force -ErrorAction SilentlyContinue

$commonText = Get-Content -LiteralPath $commonPath -Raw
$jobsText = Get-Content -LiteralPath (Join-Path $RootPath 'common\Common.ScriptBlocks.ps1') -Raw
$runnerText = Get-Content -LiteralPath (Join-Path $RootPath 'tools\Invoke-MainToDevelopExpansionTest.ps1') -Raw
if ($commonText -notmatch 'if \(-not \$requireDomain -and \$localUser -ne \$username\)') {
    throw 'Get-VmSession still offers local fallback during domain-required work.'
}
if ($commonText -notmatch '(?s)if \(\$requireDomain -and -not \$credentialDiagnosticsRun.+?Invoke-VmSessionCredentialDiagnostics') {
    throw 'Domain authentication failure does not invoke the diagnostics-only alternate credential probes.'
}
if ($commonText -notmatch '(?s)Invoke-VmSessionCredentialDiagnostics -VmName \$VmName.+?Start-Sleep -Seconds 60') {
    throw 'Domain authentication failure does not wait one minute after diagnostics before retrying.'
}
if ($commonText -notmatch '\$diagnosticRetryGranted\s*=\s*\$true' -or
    $commonText -notmatch '(?s)if \(\$failCount -gt \$MaxRetries\).+?\$diagnosticRetryGranted.+?\$diagnosticRetryUsed') {
    throw 'Diagnostic failure handling does not grant exactly one retry after the diagnostics delay.'
}
if ($commonText -notmatch 'Rejecting session created with.+guest identity') {
    throw 'Get-VmSession does not verify the actual guest identity after authentication.'
}
if ($commonText -notmatch 'AsyncWaitHandle\.WaitOne\(\$TimeoutSeconds \* 1000\)') {
    throw 'The guest identity probe is not bounded by a timeout.'
}
if ($commonText -notmatch 'BeginStop\(\$null, \$null\)' -or
    $commonText -notmatch "Reason 'identity probe timeout'") {
    throw 'Timed-out identity probes are not asynchronously cancelled and parked.'
}
$identityFunction = (Import-FunctionDefinition -Name 'Get-VmSessionGuestIdentity').ToString()
if ($identityFunction -match '\bStop-Job\b|\bRemove-Job\b|\bRemove-VmSession\b') {
    throw 'The bounded identity probe synchronously stops/removes a job or session.'
}
if ($commonText -notmatch 'Test-VmSessionIdentityCompatible -Session \$existingPs.+?-RequireDomainIdentity:\$requireDomain') {
    throw 'Cross-key session reuse does not enforce domain identity compatibility.'
}
$creationBlock = [regex]::Match(
    $commonText,
    '(?s)\$identityProbe\s*=\s*if\s*\(\$requireDomain\).+?\$cacheKey\s*=\s*\$entry\.CacheKey'
).Value
if (-not $creationBlock -or
    $creationBlock -notmatch 'Test-VmSessionIdentityProbeCompatible -Probe \$identityProbe' -or
    $creationBlock -match 'Test-VmSessionIdentityCompatible -Session \$ps') {
    throw 'Session creation does not evaluate exactly the first identity probe result.'
}
if (@([regex]::Matches($jobsText, '\$global:MemLabsRequireDomainIdentity\s*=\s*\[bool\]')).Count -ne 2) {
    throw 'Phase 10 and Phase 11 do not both require domain identity for domain-joined Windows roles.'
}
if ($jobsText -notmatch '(?s)Get-VmSessionCredentialUserNames.+?-VmDomainName \$deployConfig\.vmOptions\.domainName.+?-DomainNetBiosName \$deployConfig\.vmOptions\.domainNetBiosName' -or
    $jobsText -notmatch '(?s)foreach \(\$vmCredential in @\(\$VmCredentialSet\.Credentials\)\).+?New-PSSession -VMId \$VmId -Credential \$vmCredential' -or
    -not $jobsText.Contains('Identity mismatch: expected $targetUser@$targetDomain')) {
    throw 'The direct parallel node-readiness probe bypasses domain credential fallbacks or guest identity validation.'
}
if ($runnerText -notmatch '(?s)New-DomainCredentials.+?Invoke-CrossRevisionDomainProbe' -or
    $runnerText -notmatch 'Identity mismatch: expected \$ExpectedUser@\$ExpectedDomain') {
    throw 'The mixed-revision runner bypasses domain credential fallbacks or exact guest identity validation.'
}
$serialReadinessCalls = @([regex]::Matches(
        $jobsText,
        '(?s)Invoke-VmCommand\s+-VmName\s+\$node\s+-VmDomainName\s+\$deployConfig\.vmOptions\.domainName.+?-DisplayName\s+"DSC: Check Nodes Ready(?: \(fallback\))?"'
    ))
if ($serialReadinessCalls.Count -ne 2 -or
    @($serialReadinessCalls | Where-Object { $_.Value -notmatch '-RequireDomainIdentity' }).Count -ne 0) {
    throw 'A serial node-readiness path can bypass strict domain identity.'
}

$productionFiles = @(
    (Join-Path $RootPath 'Common.ps1'),
    (Join-Path $RootPath 'common\Common.ScriptBlocks.ps1'),
    (Join-Path $RootPath 'common\Common.Phases.ps1'),
    (Join-Path $RootPath 'tools\Invoke-MainToDevelopExpansionTest.ps1')
)
$directConstructors = [System.Collections.Generic.List[string]]::new()
foreach ($path in $productionFiles) {
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    $commands = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'New-PSSession'
            }, $true))
    foreach ($command in $commands) {
        $parameters = @($command.CommandElements | Where-Object {
                $_ -is [Management.Automation.Language.CommandParameterAst]
            } | ForEach-Object { $_.ParameterName })
        if ($parameters -contains 'VMId' -or $parameters -contains 'VMName') {
            $directConstructors.Add("$([IO.Path]::GetFileName($path)):$($command.Extent.StartLineNumber)")
        }
    }
}
if ($directConstructors.Count -ne 2) {
    throw "Unexpected production PowerShell Direct constructors found: $($directConstructors -join ', ')"
}

Write-Host 'PASS -- PSDirect uses UPN/NetBIOS domain credentials and rejects local identities for domain-required work.'
