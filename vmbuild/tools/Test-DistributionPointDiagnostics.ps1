#requires -Version 5.1
<#
.SYNOPSIS
    Exercises Pull DP discovery, rolled logs and explicit collection failures offline.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Synthetic isolated credential fixtures; never used for authentication.')]
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
$collector = Join-Path $PSScriptRoot 'Get-DistributionPointDiagnostics.ps1'
$work = Join-Path ([IO.Path]::GetTempPath()) "MemLabs-PullDp-$([guid]::NewGuid().ToString('N'))"
$null = New-Item -ItemType Directory -Path $work
$savedWindows = $env:windir
try {
    $client = Join-Path $work 'Client'
    $dp = Join-Path $work 'DP'
    $dpLogs = Join-Path $dp 'sms\logs'
    $iis = Join-Path $work 'IIS'
    $iisSite = Join-Path $iis 'W3SVC17'
    $config = Join-Path $work 'System32\inetsrv\config'
    foreach ($directory in @($client, $dpLogs, $iisSite, $config)) {
        $null = New-Item -ItemType Directory -Path $directory -Force
    }
    foreach ($name in @('PullDP.log', 'PullDP.lo_', 'DataTransferService.log', 'ContentTransferManager.log')) {
        [IO.File]::WriteAllText((Join-Path $client $name), "attempt-start NOM00006`r`n" + ('old-event ' * 6000) + "`r`nHTTP 404 NOM00006")
    }
    [IO.File]::WriteAllText((Join-Path $dpLogs 'smsdpprov.lo_'), 'rolled provider import failure')
    [IO.File]::WriteAllText((Join-Path $iisSite 'u_ex261218.log'), '#Fields: date time cs-uri-stem sc-status' + "`r`n2026-12-18 03:08:00 /SMS_DP_SMSPKG$/NOM00006 404")
    $escapedIis = [Security.SecurityElement]::Escape($iis)
    [IO.File]::WriteAllText((Join-Path $config 'applicationHost.config'), "<configuration><system.applicationHost><sites><siteDefaults><logFile directory='$escapedIis'/></siteDefaults><site name='SMSWEB' id='17'><bindings><binding protocol='http' bindingInformation='*:80:'/></bindings><application path='/SMS_DP_SMSPKG$'><virtualDirectory path='/' physicalPath='C:\DP' userName='do-not-export' password='do-not-export'/></application><application path='/Other'><virtualDirectory path='/' physicalPath='C:\Other'/></application></site></sites></system.applicationHost></configuration>")
    $env:windir = $work
    & {
        $fixture = [pscustomobject]@{ RegistryFailure = $false; ReadFailure = $false; MissingService = $false }
        function Get-Service {
            [CmdletBinding()]param($Name)
            if ($fixture.MissingService -and $Name -eq 'CcmExec') { throw 'service absent fixture' }
            [pscustomobject]@{ Name = $Name; Status = 'Stop Pending' }
        }
        function Import-Module { [CmdletBinding()]param($Name) }
        function Get-BitsTransfer {
            [CmdletBinding()]param([switch]$AllUsers)
            [pscustomobject]@{ JobId = [guid]::NewGuid(); JobState = 'Error'; ErrorDescription = 'HTTP 404'; BytesTransferred = 0; BytesTotal = 512MB }
        }
        function Get-ItemProperty {
            [CmdletBinding()]param($LiteralPath, $Name)
            if ($fixture.RegistryFailure) { throw 'registry access denied fixture' }
            [pscustomobject]@{ LogDirectory = $client }
        }
        function Get-CimInstance {
            [CmdletBinding()]param($ClassName, $Filter, $OperationTimeoutSec)
            if ($ClassName -eq 'Win32_Share') { return [pscustomobject]@{ Name = 'SMS_DP$'; Path = $dp } }
            [pscustomobject]@{ DeviceID = 'C:'; FreeSpace = 1GB; Size = 10GB }
        }
        function Get-Content {
            [CmdletBinding()]param($LiteralPath, [switch]$Raw, $Tail)
            if ($fixture.ReadFailure -and $LiteralPath -like '*PullDP*') { throw 'log read denied fixture' }
            Microsoft.PowerShell.Management\Get-Content @PSBoundParameters
        }
        $document = (& $collector -AsJson -ExpectPullDp) | ConvertFrom-Json
        Assert-True ($document.CollectionErrors.Count -eq 0) "Fixture collection failed: $($document.CollectionErrors -join '; ')"
        Assert-True (@($document.Logs | Where-Object Path -like '*PullDP.lo_').Count -eq 1) 'Rolled Pull DP log was omitted.'
        Assert-True (@($document.Logs | Where-Object Path -like '*smsdpprov.lo_').Count -eq 1) 'Share-derived rolled provider log was omitted.'
        Assert-True (($document.Logs | Where-Object Path -like '*PullDP.log').Content -match 'attempt-start.*NOM00006') 'Full small-log capture lost earlier attempt evidence.'
        Assert-True (@($document.Logs | Where-Object Path -like '*u_ex261218.log').Count -eq 1) 'Custom inherited IIS directory was not captured.'
        Assert-True (($document | ConvertTo-Json -Depth 20) -notmatch 'do-not-export') 'IIS credentials were exported.'
        Assert-True (($document.Probes | Where-Object Name -eq 'Service:BITS').Data[0].Status -eq 'Stop Pending') 'Service state was truncated.'
        $mappings = ($document.Probes | Where-Object Name -eq IisSites).Data[0].ContentDirectories
        Assert-True (($mappings.UrlPath -join ',') -eq '/SMS_DP_SMSPKG$/,/Other/') 'IIS application prefixes were lost from URL-to-directory mappings.'
        $fixture.RegistryFailure = $true
        $fixture.ReadFailure = $true
        $fixture.MissingService = $true
        $document = (& $collector -AsJson -ExpectPullDp) | ConvertFrom-Json
        Assert-True (($document.CollectionErrors -join '; ') -match 'registry access denied fixture') 'Discovery failure was hidden.'
        Assert-True (@($document.Logs | Where-Object Path -like '*smsdpprov.lo_').Count -eq 1) 'Failed client discovery suppressed independent DP-provider evidence.'
        Assert-True (($document.CollectionErrors -join '; ') -match 'No readable PullDP') 'Unavailable pull evidence was reported as measured.'
        Assert-True (@($document.Probes | Where-Object { $_.Name -like 'Service:*' -and $_.Success }).Count -eq 3 -and
            ($document.CollectionErrors -join '; ') -match 'service absent fixture') 'One missing service suppressed available service states.'
    }
    & {
        if ($PSVersionTable.PSVersion.Major -lt 7) { return }
        $hostFixture = [pscustomobject]@{ Mode = 'Success'; Calls = 0 }
        $Common = [pscustomobject]@{ LocalAdmin = [pscredential]::new('fixture', (ConvertTo-SecureString 'fixture-only' -AsPlainText -Force)) }
        function Get-List {
            param($Type)
            $role = if ($hostFixture.Mode -eq 'WrongRole') { 'DomainMember' } else { 'Primary' }
            [pscustomobject]@{ vmName = 'PRI'; domain = 'lab.test'; role = $role; siteCode = 'NOM' }
            if ($hostFixture.Mode -ne 'Missing') {
                [pscustomobject]@{ vmName = 'PULL'; domain = 'lab.test'; role = 'SiteSystem' }
            }
            if ($hostFixture.Mode -eq 'Duplicate') {
                [pscustomobject]@{ vmName = 'PULL'; domain = 'lab.test'; role = 'SiteSystem' }
            }
            $sourceDomain = if ($hostFixture.Mode -eq 'InvalidDomain') { 'other.test' } else { 'lab.test' }
            [pscustomobject]@{ vmName = 'SOURCE'; domain = $sourceDomain; role = 'SiteSystem' }
        }
        function Save-CMRoleFailureDiagnostics {
            param($VmName, $DomainName, $Phase, $Roles, $DeployConfig, $OutputDirectory, [switch]$PassThru)
            $hostFixture.Calls++
            Assert-True ($Roles -eq 'DP' -and $PassThru -and $DomainName -eq 'lab.test') 'Labhost collector lost scope or manifest mode.'
            Assert-True ($DeployConfig.virtualMachines[1].pullDPSourceDP -eq 'SOURCE') 'Labhost collector lost the source association.'
            $path = Join-Path $OutputDirectory 'status.json'
            '{"CaptureStatus":"Partial","CollectionErrors":["fixture unavailable"],"Targets":[]}' | Set-Content -LiteralPath $path
            'must-not-be-archived' | Set-Content -LiteralPath (Join-Path $OutputDirectory 'unpublished.json')
            $path
        }
        $archive = & (Join-Path $PSScriptRoot 'Export-PullDpDiagnostics.ps1') -SiteServerVmName PRI -PullDpVmName PULL -SourceDpVmName SOURCE -OutputDirectory $work -WarningAction SilentlyContinue
        Assert-True ($archive.Extension -eq '.zip' -and $archive.Length -gt 0 -and $hostFixture.Calls -eq 1) 'Partial labhost evidence was not archived.'
        $zip = [IO.Compression.ZipFile]::OpenRead($archive.FullName)
        try { Assert-True (@($zip.Entries | Where-Object Name -eq 'unpublished.json').Count -eq 0) 'Unpublished evidence entered the shareable archive.' }
        finally { $zip.Dispose() }
        foreach ($mode in @('InvalidDomain', 'Missing', 'Duplicate', 'WrongRole', 'Repeated')) {
            $hostFixture.Mode = $mode
            $output = Join-Path $work "invalid-$mode"
            $pullName = if ($mode -eq 'Repeated') { 'SOURCE' } else { 'PULL' }
            $caught = $null
            try {
                & (Join-Path $PSScriptRoot 'Export-PullDpDiagnostics.ps1') -SiteServerVmName PRI -PullDpVmName $pullName -SourceDpVmName SOURCE -OutputDirectory $output
            }
            catch { $caught = $_ }
            Assert-True ($caught -and $hostFixture.Calls -eq 1 -and -not (Test-Path -LiteralPath $output)) "Invalid $mode selection started collection or created artifacts."
        }
        $bootstrap = Join-Path $work 'bootstrap'
        $null = New-Item -ItemType Directory -Path (Join-Path $bootstrap 'tools') -Force
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Export-PullDpDiagnostics.ps1') -Destination (Join-Path $bootstrap 'tools\Export.ps1')
        $bootstrapSource = @'
param([switch]$InJob, [switch]$VerboseEnabled, [switch]$SkipStorageInit,
    [switch]$SkipMaintenanceRefresh, [switch]$SkipVmCacheRefresh,
    [switch]$SkipEnvironmentDetection, [switch]$SkipHostPreparation)
if (-not ($InJob -and $SkipStorageInit -and $SkipMaintenanceRefresh -and
    $SkipVmCacheRefresh -and $SkipEnvironmentDetection -and $SkipHostPreparation)) {
    throw 'Unsafe diagnostic bootstrap.'
}
$hostFixture.Mode = 'Success'
'cached-fixture' | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'vmbuildadmin.txt')
$Common = [pscustomobject]@{ LocalAdmin = $null; CachePath = $PSScriptRoot }
'@
        [IO.File]::WriteAllText((Join-Path $bootstrap 'Common.ps1'), $bootstrapSource)
        function Get-Command { [CmdletBinding()]param($Name) }
        function Get-LocalAdminCredential {
            $Common.LocalAdmin = [pscredential]::new('fixture', (ConvertTo-SecureString 'fixture-only' -AsPlainText -Force))
            $true
        }
        $null = & (Join-Path $bootstrap 'tools\Export.ps1') -SiteServerVmName PRI -PullDpVmName PULL -SourceDpVmName SOURCE -OutputDirectory $work -WarningAction SilentlyContinue
        Assert-True ($hostFixture.Calls -eq 2) 'Fresh-entry restricted bootstrap did not preserve credential loading.'
    }
    & {
        $tokens = $null; $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($collector, [ref]$tokens, [ref]$errors)
        Assert-True ($errors.Count -eq 0) 'Collector parse failed.'
        $definition = $ast.Find({ param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Read-DpDiagnosticLog'
            }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
        $readerFixture = [pscustomobject]@{ Length = 9MB; ReadFailure = $false; TailReads = 0; FullReads = 0 }
        function Get-Item {
            [CmdletBinding()]param($LiteralPath)
            [pscustomobject]@{ Length = $readerFixture.Length; LastWriteTimeUtc = [datetime]::UtcNow }
        }
        function Get-Content {
            [CmdletBinding()]param($LiteralPath, $Tail, [switch]$Raw)
            if ($readerFixture.ReadFailure) { throw 'forced read denied' }
            if ($Raw) {
                $readerFixture.FullReads++
                if ($readerFixture.Length -eq 0) { return '' }
                return 'full-sample'
            }
            $readerFixture.TailReads++
            Assert-True ($Tail -eq 12000) 'Oversized logs were read without a tail bound.'
            ('x' * (4MB + 1))
        }
        $log = Read-DpDiagnosticLog -Path oversized.log
        Assert-True ($log.Truncated -and $log.Content.Length -eq 4MB) 'Oversized-line capture exceeded its explicit text bound.'
        foreach ($length in @(0, 8MB, (8MB + 1))) {
            $readerFixture.Length = $length
            $log = Read-DpDiagnosticLog -Path boundary.log
            Assert-True ($log.Truncated -eq ($length -gt 8MB) -and -not $log.Error) "Log boundary $length selected the wrong read mode."
        }
        $readerFixture.ReadFailure = $true
        $log = Read-DpDiagnosticLog -Path unreadable.log
        Assert-True ($log.CaptureMode -eq 'Failed' -and $log.Error -match 'forced read denied' -and $null -eq $log.Content) 'A denied read was presented as empty measured content.'
    }
    Write-Host 'PASS: Pull DP discovery, full/rolled/IIS logs, unavailable evidence and oversized-log bounds.'
}
finally {
    $env:windir = $savedWindows
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction Stop
}
