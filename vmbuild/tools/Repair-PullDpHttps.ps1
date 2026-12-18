<#
.SYNOPSIS
    Repairs an exact existing HTTPS-source Pull DP through its owning Primary.
.DESCRIPTION
    Run on the labhost with Hyper-V PowerShell Direct access. Mutates only the
    named source DP's provider-managed HTTPS configuration and the named Pull
    DP's full ConfigMgr client. Does not weaken IIS SSL, edit transport registry
    values, change source lists, redistribute packages, or restart site services.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9-]*$')][string]$SiteServerVmName,
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9]{3}$')][string]$SiteCode,
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$PullDpFqdn,
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9.-]*$')][string]$SourceDpFqdn,
    [Parameter(Mandatory)][pscredential]$Credential,
    [string]$MemLabsRoot
)

$ErrorActionPreference = 'Stop'
if (-not $MemLabsRoot) { $MemLabsRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot) }
$functionsPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'DSC\phases\ScriptFunctions.ps1'
$tokens = $null
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($functionsPath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count -or -not $ast) { throw "Cannot read repair helpers from '$functionsPath': $parseErrors" }
$definitions = foreach ($name in @('Get-MemLabsConfigMgrRoleHttpsState', 'Wait-CMRoleRegistered',
    'Get-MemLabsPullDpClientState', 'Confirm-CMDistributionPointHttps', 'Confirm-MemLabsPullDpHttpsClient')) {
    $nodes = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $true))
    if ($nodes.Count -ne 1) { throw "Expected one '$name' helper in '$functionsPath'." }
    $nodes[0].Extent.Text
}
$helperText = $definitions -join [Environment]::NewLine
if (-not $PSCmdlet.ShouldProcess("$SiteServerVmName ($SiteCode): source=$SourceDpFqdn; pull=$PullDpFqdn",
    'Mutate: converge source DP HTTPS and install/verify the Pull DP full PKI client')) { return }

$repair = {
    param($ExpectedServer, $Code, $Pull, $Source, $Helpers, [bool]$VerifyOnly = $false)
    $ErrorActionPreference = 'Stop'
    if ($env:COMPUTERNAME -ine $ExpectedServer -or $Pull -ieq $Source) {
        throw 'Repair endpoint identity is incorrect or the Pull DP equals its source.'
    }
    $diagnostics = [Collections.Generic.List[string]]::new()
    function Write-DscStatus {
        param([string]$Message, [switch]$Failure, [switch]$Warning)
        $diagnostics.Add($Message)
        if ($Failure -or $Warning) { Write-Warning $Message }
        else { Write-Information $Message -InformationAction Continue }
    }
    . ([scriptblock]::Create($Helpers))
    if (-not $env:SMS_ADMIN_UI_PATH) { throw 'The ConfigMgr console PowerShell module is not installed on the named Primary.' }
    Import-Module "$env:SMS_ADMIN_UI_PATH\..\ConfigurationManager.psd1" -ErrorAction Stop
    if (-not (Get-PSDrive -Name $Code -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        $null = New-PSDrive -Name $Code -PSProvider CMSite -Root $env:COMPUTERNAME -ErrorAction Stop
    }
    Push-Location "$Code`:\"
    try {
        $site = @(Get-CMSite -SiteCode $Code -ErrorAction Stop)
        if ($site.Count -ne 1 -or $site[0].Type -ne 2 -or
            ("$($site[0].ServerName)".TrimStart('\') -split '\.')[0] -ine $ExpectedServer) {
            throw 'The provider does not identify this VM as the owning Primary.'
        }
        $roles = @(Get-WmiObject -Namespace "root\SMS\site_$Code" -Class SMS_SCI_SysResUse -Filter "SiteCode='$Code' AND RoleName='SMS Distribution Point'" -ErrorAction Stop)
        $pullRoles = @($roles | Where-Object { "$($_.NALPath)".IndexOf("\\$Pull\", [StringComparison]::OrdinalIgnoreCase) -ge 0 })
        $sourceRoles = @($roles | Where-Object { "$($_.NALPath)".IndexOf("\\$Source\", [StringComparison]::OrdinalIgnoreCase) -ge 0 })
        if ($pullRoles.Count -ne 1 -or $sourceRoles.Count -ne 1) { throw 'The exact source/Pull DP roles are not uniquely present in this site.' }
        $pullRoles[0].Get()
        $pullFlag = @($pullRoles[0].Props | Where-Object { $_.PropertyName -eq 'IsPullDP' -and $_.Value -eq 1 })
        $sources = @($pullRoles[0].PropLists | Where-Object PropertyListName -eq 'SourceDistributionPoints')
        $sourceValues = @($sources | ForEach-Object { $_.Values })
        if ($pullFlag.Count -ne 1 -or $sourceValues.Count -ne 1 -or
            "$($sourceValues[0])".IndexOf("\\$Source\", [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            throw 'The Pull DP does not have exactly the named source. No source-list changes were attempted.'
        }
        if (-not (Confirm-CMDistributionPointHttps -ServerFQDN $Source -SiteCode $Code -ReadOnly:$VerifyOnly)) {
            throw "Source HTTPS repair failed. $($diagnostics -join '; ')"
        }
        if (-not (Confirm-MemLabsPullDpHttpsClient -ServerFQDN $Pull -SiteCode $Code -ReadOnly:$VerifyOnly)) {
            throw "Pull DP full-client PKI prerequisite failed. $($diagnostics -join '; ')"
        }
        if (-not (Confirm-CMDistributionPointHttps -ServerFQDN $Source -SiteCode $Code -ReadOnly)) { throw 'Final source HTTPS readback failed.' }
        if (-not (Get-MemLabsPullDpClientState -ServerFQDN $Pull -SiteCode $Code).Ready) { throw 'Final client PKI preflight failed.' }
        [pscustomobject]@{
            SiteCode = $Code; SourceDp = $Source; PullDp = $Pull
            Status = 'PKI preflight verified'
            ContentTransfersVerified = $false
            Diagnostics = @($diagnostics)
            NextStep = 'Allow failed content jobs to retry, then verify content completion and collect fresh DP diagnostics if needed.'
        }
    }
    finally { Pop-Location }
}

$coordinator = Join-Path $MemLabsRoot 'vmbuild\tools\Invoke-MemLabsLiveOperation.ps1'
if (-not (Test-Path -LiteralPath $coordinator -PathType Leaf)) {
    throw "Required host-wide mutation coordinator is missing: '$coordinator'. Update the labhost checkout before repair."
}
$remoteArguments = @($SiteServerVmName, $SiteCode, $PullDpFqdn, $SourceDpFqdn, $helperText)
$targets = @($SiteServerVmName, ($PullDpFqdn -split '\.')[0], ($SourceDpFqdn -split '\.')[0]) | Select-Object -Unique
$outcome = [pscustomobject]@{ Error = $null; Diagnostics = @(); DiagnosticError = $null }
try {
    & $coordinator -Mode Mutate -Intent "Repair HTTPS source/client preflight for Pull DP $PullDpFqdn" -Target $targets -Operation {
        try {
            Invoke-Command -VMName $SiteServerVmName -Credential $Credential -ScriptBlock $repair -ArgumentList $remoteArguments -ErrorAction Stop
        }
        catch { $outcome.Error = $_.Exception; throw }
    } -Postcondition {
        try {
            $result = @(Invoke-Command -VMName $SiteServerVmName -Credential $Credential -ScriptBlock $repair -ArgumentList ($remoteArguments + @($true)) -ErrorAction Stop)
            $verified = $result.Count -eq 1 -and $result[0].Status -eq 'PKI preflight verified'
            if (-not $verified) { $outcome.Error = [InvalidOperationException]::new('Independent PKI postcondition returned an unexpected result.') }
            return $verified
        }
        catch { $outcome.Error = $_.Exception; throw }
    } -FailureDiagnostics {
        try {
            $outcome.Diagnostics = @(Invoke-Command -VMName $SiteServerVmName -Credential $Credential -ScriptBlock $repair -ArgumentList ($remoteArguments + @($true)) -ErrorAction Stop)
            return $outcome.Diagnostics
        }
        catch {
            $outcome.DiagnosticError = $_.Exception.Message
            return [pscustomobject]@{ Status = 'Failure preflight read failed'; Error = $outcome.DiagnosticError }
        }
    } -IncludeOperationOutput
}
catch {
    if ($outcome.Error) {
        throw [InvalidOperationException]::new(
            "Pull DP repair failed: $($outcome.Error.Message) Coordinator: $($_.Exception.Message) Post-failure read error: $($outcome.DiagnosticError)",
            $outcome.Error)
    }
    throw
}
