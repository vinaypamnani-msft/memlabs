[CmdletBinding()]
param (
    [Parameter(Mandatory = $false, HelpMessage = "Used when calling from New-Lab")]
    [Switch] $InternalUseOnly
)

$return = [PSCustomObject]@{
    ConfigFileName = $null
    DeployNow      = $false
}

# Set Debug & Verbose
$enableVerbose = if ($PSBoundParameters.Verbose -eq $true) { $true } else { $false };
$enableDebug = if ($PSBoundParameters.Debug -eq $true) { $true } else { $false };
$DebugPreference = "SilentlyContinue"
if (-not $InternalUseOnly.IsPresent) {
    if ($Common.Initialized) {
        $Common.Initialized = $false
    }

    # Dot source common
    . $PSScriptRoot\Common.ps1 -VerboseEnabled:$enableVerbose

    if (-not $global:init_failed) {
        try {
            Initialize-RDCManAtStartup
        }
        catch {
            Write-Log "Could not prepare RDCMan at startup. $($_.Exception.Message)" -Warning
        }
    }

    Write-Host2 -ForegroundColor Cyan ""
}

$configDir = Join-Path $PSScriptRoot "config"

# Clear any stale validation state from a previous genconfig invocation in the
# same PowerShell session. Without this, $global:PendingValidationErrors set
# by a prior save attempt (potentially under different validation rules) gets
# re-injected by the carryOver merge in Select-MainMenu and surfaces ghost
# errors that the current validation no longer produces.
$global:PendingValidationErrors = $null
$global:GenConfigErrorMessages = @()
# Also drop the Test-Configuration -Fast memoization cache. It's keyed by a
# hash of the InputObject JSON only, so if validation logic was changed
# (e.g. a new Linux/Proxy bypass) between runs, a cache hit on the same
# config returns the OLD TestObject - failures and all - and ghost errors
# show up in the banner even though current validators no longer produce
# them. Add-ValidationMessage logging won't fire on a cache hit either,
# which is the telltale we just chased.
$global:TestConfigFastCache = $null

Write-Host2 -ForegroundColor $Global:Common.Colors.GenConfigNotice "New-Lab Configuration generator:"
Write-Host2 -ForegroundColor DeepSkyBlue "You can use this tool to customize your MemLabs deployment."
Write-Host2 -ForegroundColor DeepSkyBlue "Press Ctrl-C to exit without saving."
Write-Host2 -ForegroundColor DeepSkyBlue ""
Write-Host2 -ForegroundColor Snow "Select the " -NoNewline
Write-Host2 -ForegroundColor Yellow "numbers or letters" -NoNewline
Write-Host2 -ForegroundColor Snow " on the left side of the options menu to navigate."


Function Show-Passwords {

    param (
        [Parameter(Mandatory = $false)]
        [switch] $LineCount
    )

    $DCs = get-list -type vm | Where-Object { $_.Role -eq "DC" }
    if ($LineCount) {
        return $DCs.Count + 3
    }
    Write-WhiteI "Default Password for all accounts is: " -NoNewline
    Write-Host2 -foregroundColor $Global:Common.Colors.GenConfigNotice "$($Global:Common.LocalAdmin.GetNetworkCredential().Password)"
    Write-Host
    $DCs | Format-Table domain, adminName , @{Name = "Password"; Expression = { $($Common.LocalAdmin.GetNetworkCredential().Password) } } | out-host
}

Function Select-PasswordMenu {
    $customOptions = [ordered]@{"*F" = "Show-Passwords" }
    $response = Get-Menu2 -MenuName "Show Passwords" -AdditionalOptions $customOptions -Prompt "Press Enter" -HideHelp:$true -test:$false               
}

# GenConfig main-menu action ("A"): opt-in maintenance for ALL currently deployed
# Windows VMs (not just this session's config). Reconciles DHCP/networking first
# (the appliance on Windows Client hosts, or the native DHCP Server role on
# Windows Server hosts) via Confirm-MemLabsDhcpReadiness. New-Lab.ps1's mandatory
# pre-Phase-1 gate performs the equivalent DHCP-readiness logic inline (it does
# not call this helper -- see Confirm-MemLabsDhcpReadiness's own comments), so
# this menu action's networking check is equivalent to, not shared with, that
# gate. After networking is confirmed ready, this calls the existing interactive
# Start-Maintenance (no -DeployConfig => every managed VM, prompts preserved: the
# user still decides whether to run it and whether to start stopped VMs). Unlike
# the mandatory deployment-time gate, this path is entirely optional and can be
# skipped or declined at any prompt.
# Host-side automatic startup maintenance has its own confirmation and also
# covers eligible Linux VMs without starting them.
Function Select-PendingVMMaintenance {
    Write-Log "Apply Pending VM Maintenance: reconciling DHCP/networking before maintenance." -Activity
    $dhcpReady = Confirm-MemLabsDhcpReadiness
    if (-not $dhcpReady) {
        Write-RedX "DHCP/networking is not ready. Maintenance was not started; resolve the issue above and try again."
        return
    }
    Start-Maintenance
}

function Invoke-CopilotControlCommand {
    param([ValidateSet('Start', 'Stop', 'Status', 'Diagnostics')][string]$Action)
    & (Join-Path $PSScriptRoot 'control\Start-Control.ps1') -Action $Action
}

function Show-CopilotControlFailure {
    param([Parameter(Mandatory)][Management.Automation.ErrorRecord]$Failure, [string]$Action)

    Write-Log "Copilot Control $Action failed: $($Failure.Exception.Message)" -Failure
    while ($true) {
        $choice = Read-Host2 -Prompt 'Copilot Control: [R] Retry after resolving the cause, [L] Diagnostics, [Enter/B] Back' -HideHelp
        if ([string]::IsNullOrWhiteSpace($choice) -or $choice -ieq 'b') { return $false }
        if ($choice -ieq 'r') { return $true }
        if ($choice -ieq 'l') {
            try {
                $details = Invoke-CopilotControlCommand -Action Diagnostics
                if ($details.latestAttempt) {
                    Write-Log "Latest startup attempt: $($details.latestAttempt.attemptId) - $($details.latestAttempt.state)"
                    if ($details.latestAttempt.error) { Write-Log "$($details.latestAttempt.error)" -Warning }
                }
                Write-Log "Startup details: $($details.attemptPath)"
                Write-Log "Worker state: $($details.runtimePath)"
                Write-Log "Worker errors: $($details.workerErrorLog)"
                if ($details.PSObject.Properties.Name -contains 'adapterLog') { Write-Log "MCP adapter: $($details.adapterLog)" }
                Write-Log "Host coordination journal: $($details.journalPath)"
            }
            catch { Write-Log "Could not read startup diagnostics: $($_.Exception.Message)" -Failure }
        }
        else { Write-Log 'Choose R to retry, L for diagnostics, or Enter/B to return safely.' -Warning }
    }
}

function Invoke-CopilotControlMenuAction {
    param([ValidateSet('Start', 'Stop', 'Status')][string]$Action)

    $interlockRequired = $false
    try {
        if ($PSVersionTable.PSVersion -lt [version]'7.4' -or -not [Environment]::Is64BitProcess) {
            throw 'Copilot Control requires 64-bit PowerShell 7.4 or newer.'
        }
        $interlockRequired = ($Action -eq 'Start')
        do {
            $retry = $false
            try {
                $result = Invoke-CopilotControlCommand -Action $Action
                Write-Log "Copilot Control: $($result.state)."
                if ($Action -eq 'Start') {
                    foreach ($configuration in $result.mcpConfiguration) {
                        $registration = if ($configuration.Added) { 'Added' } else { 'Already registered' }
                        Write-Log "$registration MemLabs MCP in '$($configuration.Path)'."
                    }
                    Write-Log 'Keep VS Code unelevated. Approve its MCP trust/tool prompts yourself. Deployment, guarded deletion and prepared lab replacement require explicit confirmation; arbitrary host PowerShell is not exposed.'
                }
                if ($result.activeOperation) {
                    Write-Log "Active operation: $($result.activeOperation.operationId) $($result.activeOperation.action)."
                }
            }
            catch { $retry = Show-CopilotControlFailure -Failure $_ -Action $Action }
        } while ($retry)
    }
    catch { $null = Show-CopilotControlFailure -Failure $_ -Action $Action }
    finally {
        if ($interlockRequired) {
            $stopped = $false
            while (-not $stopped) {
                try {
                    Show-CopilotControlSession
                    $status = Invoke-CopilotControlCommand -Action Status
                    if ($status.state -ne 'Stopped') { throw 'Worker shutdown has not been verified.' }
                    $stopped = $true
                }
                catch {
                    Write-Log "Deployment menus remain locked until Copilot Control is verified stopped. Close this window to leave the worker running. $($_.Exception.Message)" -Failure
                    Start-Sleep -Seconds 1
                }
            }
        }
    }
}

function Get-CopilotControlStatusPanel {
    param([Parameter(Mandatory)]$Status)

    $rows = [ordered]@{}
    $rows['*STATUS0'] = "Worker: $($Status.state)"
    if ($Status.PSObject.Properties.Name -contains 'processId' -and $Status.processId) {
        $rows['*STATUS1'] = "Host: $($Status.hostName) | Worker PID: $($Status.processId) | Version: $($Status.version)"
        $uptime = [TimeSpan]::FromSeconds([math]::Max(0, $Status.uptimeSeconds))
        $rows['*STATUS2'] = "Uptime: $($uptime.ToString('d\.hh\:mm\:ss')) | Requests handled: $($Status.requestCount)"
    }
    if ($Status.PSObject.Properties.Name -contains 'lastMcpActivity' -and $Status.lastMcpActivity) {
        $activityTime = [datetimeoffset]$Status.lastMcpActivity.timeUtc
        $when = $activityTime.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss zzz')
        $rows['*STATUS3'] = "Last MCP tool request: $($Status.lastMcpActivity.method) at $when (client PID $($Status.lastMcpActivity.processId))"
    }
    elseif ($Status.PSObject.Properties.Name -contains 'lastMcpActivity') {
        $rows['*STATUS3'] = 'MCP tool activity: no request observed by this worker yet; Ready does not mean Copilot is connected'
    }
    else { $rows['*STATUS3'] = 'MCP activity telemetry unavailable in this older worker; restart control to apply the updated status support' }
    if ($Status.activeOperation) {
        $rows['*STATUS4'] = "Active: $($Status.activeOperation.action) | Operation: $($Status.activeOperation.operationId)"
        $activeFields = if ($Status.activeOperation -is [Collections.IDictionary]) { @($Status.activeOperation.Keys) } else { @($Status.activeOperation.PSObject.Properties.Name) }
        if ($activeFields -contains 'vmId') { $rows['*STATUS5'] = "VM: $($Status.activeOperation.vmId)" }
        elseif ($activeFields -contains 'vmName') {
            $rows['*STATUS5'] = "VM: $($Status.activeOperation.vmName) | Domain: $($Status.activeOperation.domain)"
        }
        if ($Status.PSObject.Properties.Name -contains 'progress' -and $Status.progress) {
            $rows['*STATUSP'] = "Progress: $($Status.progress.stage) | Phase: $($Status.progress.phase)"
        }
    }
    else { $rows['*STATUS4'] = 'Active operation: none (idle)' }
    if ($Status.PSObject.Properties.Name -contains 'lastOperation' -and $Status.lastOperation) {
        $rows['*STATUS6'] = "Last operation: $($Status.lastOperation.state) | $($Status.lastOperation.operationId)"
        $resultFields = if ($null -eq $Status.lastOperation.result) { @() }
            elseif ($Status.lastOperation.result -is [Collections.IDictionary]) { @($Status.lastOperation.result.Keys) }
            else { @($Status.lastOperation.result.PSObject.Properties.Name) }
        if ($Status.lastOperation.result -and $resultFields -contains 'error') {
            $rows['*STATUS7'] = "Last error: $($Status.lastOperation.result.error)"
        }
    }
    else { $rows['*STATUS6'] = 'Last operation: none recorded in this worker session' }
    $deployment = if ($Status.PSObject.Properties.Name -contains 'deploymentSupported' -and $Status.deploymentSupported) { 'Available' } else { 'Not enabled' }
    $rows['*STATUS8'] = "Full MemLabs deployment: $deployment"
    $rows['*STATUS9'] = "Status refreshed: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') | S refreshes this panel"
    foreach ($key in @($rows.Keys)) { $rows[$key] = $rows[$key].Replace('%', ' percent ').Replace("`r", ' ').Replace("`n", ' ') }
    return $rows
}

function Show-CopilotControlSession {
    while ($true) {
        try {
            $status = Invoke-CopilotControlCommand -Action Status
            if ($status.state -eq 'Stopped') { return }
            $label = "Copilot Control: $($status.state)"
            $panel = Get-CopilotControlStatusPanel -Status $status
            if ($status.activeOperation) { $label += " - $($status.activeOperation.operationId)" }
        }
        catch {
            Write-Log "Copilot Control status failed: $($_.Exception.Message)" -Failure
            $label = 'Copilot Control: Connection failed'
            $panel = [ordered]@{ '*STATUS0' = 'Status unavailable. Worker readiness and active-operation state could not be verified.' }
        }
        $options = [ordered]@{
            'S' = 'Refresh status'
            'X' = 'Stop control and return to Tools'
            'HX' = 'Wait for any active VM operation; stopping never interrupts it'
        }
        $response = Get-Menu2 -MenuName $label -Prompt 'Keep this control session open for Copilot, or stop control to return' `
            -PreOptions $panel -AdditionalOptions $options -NoNewLine -test:$false -return
        if ($response -and $response.ToLowerInvariant() -eq 'x') {
            Invoke-CopilotControlMenuAction -Action Stop
        }
        elseif ($response -ne 's' -and $response -ne 'S') {
            Write-Log 'Stop Copilot Control before returning to deployment menus. Closing this window leaves the worker running.' -Warning
        }
    }
}

Function Select-ToolsMenu {

    while ($true) {
        $customOptions = [ordered]@{
            "1"  = "Update Tools On Currently Running VMs (C:\Tools)%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" 
            "H1" = "Refresh or add tools that are usually installed at lab deployment to any running VMs"
        }
        $customOptions += [ordered]@{
            "2"  = "Copy Optional Tools (eg Windbg)%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" 
            "H2" = "Add additional tools, like windbg, Azure Data Studio, and others to a running VM"
        }

        $customOptions += [ordered]@{
            "M" = "Start Copilot / MCP Control"
            "HM" = "Approve elevation once for the protected local worker; register MCP in VS Code without changing existing servers or trust settings"
            "S" = "Copilot Control Status"
            "HS" = "Show whether the local control worker is Ready, Busy, or Stopped"
            "X" = "Stop Copilot Control"
            "HX" = "Stop the worker only when idle; never interrupt an active VM operation"
        }

        $response = Get-Menu2 -MenuName "Tools Menu" -Prompt "Select tools option" -AdditionalOptions $customOptions -NoNewLine -test:$false -return

        if ([String]::IsNullOrWhiteSpace($response) -or $response -eq "ESCAPE") {
            return
        }

        switch ($response.ToLowerInvariant()) {
            "1" { Invoke-ToolDeployment -Optional:$false }
            "2" { Invoke-ToolDeployment -Optional:$true }
            "m" { Invoke-CopilotControlMenuAction -Action Start }
            "s" { Invoke-CopilotControlMenuAction -Action Status }
            "x" { Invoke-CopilotControlMenuAction -Action Stop }
            default { continue }
        }
    }
}

# Inner loop for Select-ToolsMenu option "1" (default tools) and "2" (optional
# tools). Both repeatedly prompt for a tool, then a target VM, then call
# Get-Tools -Inject. The only differences captured by -Optional are:
#   - which tools the user can pick from (Optional eq $true/$false; default
#     also filters out NoUpdate-marked entries).
#   - menu titles / prompt text.
function Invoke-ToolDeployment {
    param(
        [switch] $Optional
    )

    if ($Optional) {
        $toolFilter      = { $_.Optional -eq $true }
        $toolMenuName    = "Optional Tool Selection"
        $toolPrompt      = "Select Optional tool to Copy"
        $vmMenuSuffix    = "Optional deployment VM Selection"
        $vmMenuReturn    = $false
    }
    else {
        $toolFilter      = { $_.Optional -eq $false -and (-not $_.NoUpdate) }
        $toolMenuName    = "Tool Selection"
        $toolPrompt      = "Select tool to Install"
        $vmMenuSuffix    = "deployment VM Selection"
        $vmMenuReturn    = $true
    }

    while ($true) {
        $toolList = $Common.AzureFileList.Tools | Where-Object $toolFilter | Select-Object -ExpandProperty Name | Sort-Object
        $tool = Get-Menu2 -MenuName $toolMenuName -Prompt $toolPrompt -OptionArray $toolList -NoNewLine -test:$false -return -MultiSelect
        if (-not $tool -or $tool -eq "ESCAPE" -or $tool -eq "NOITEMS") {
            break
        }
        while ($true) {
            $runningVMs = get-list -type vm | Where-Object { $_.State -eq "Running" } | Select-Object -ExpandProperty vmName | Sort-Object
            $vmName = Get-Menu2 -MenuName "$($tool -join ',') $vmMenuSuffix" -Prompt "Select VM to deploy '$tool' to" -OptionArray $runningVMs -AdditionalOptions $customOptions2 -NoNewLine -test:$false -return:$vmMenuReturn -MultiSelect
            if (-not $vmName -or $vmName -eq "ESCAPE" -or $vmName -eq "NOITEMS") {
                break
            }

            Get-Tools -Inject -vmName $vmName -ToolName $tool
        }
    }
}


function Select-ConfigMenu {
    $Global:EnterKey = $true
    clear-host
    # Pre-populate Quick Stats cache so the first menu render is instant.
    # Subsequent redraws (every keystroke) reuse this cache for ~20s.
    try { Get-HealthStats -Force | Out-Null } catch {}
    while ($true) {

        Complete-PendingVMOperation | Out-Null

        $built = Build-ConfigMenuOptions
        $customOptions = $built.Options
        $domainMap = $built.DomainMap

        if ($global:GoBack) {
            $SelectedConfig = Select-DomainMenu -DomainName $global:SavedConfig.VmOptions.DomainName | Out-Null
            $response = "!"   
            $global:GoBack = $false        
        }
        else {
            $response = Get-Menu2 -MenuName "MemLabs Main Menu" -Prompt "Select menu option" -AdditionalOptions $customOptions -NoNewLine -test:$false -AcceptsDelete -SplitEscapeFromGoBack
        }

        write-Verbose "1 response $response"
        if (-not $response) {
            continue
        }
        if (-not $response -is [string]) {
            continue
        }

        if ($response -eq "ESCAPE") {
            exit 0
        }
        if ($response -eq "GOBACK") {
            $response = "!"
        }
        $SelectedConfig = $null
        switch ($response.ToLowerInvariant()) {
            #"1" { $SelectedConfig = Select-NewDomainConfig }
            #"2" { $SelectedConfig = Show-ExistingNetwork }
            #"C" { $SelectedConfig = Show-ExistingNetwork2 }
            "^" { exit 0 }
            "C" { $SelectedConfig = Select-NewDomainConfig }
            #"3" { $SelectedConfig = Select-Config $sampleDir -NoMore }
           
            "l" { $SelectedConfig = Select-Config $configDir -NoMore }           
            "x" {
                $testPath = Join-Path $configDir "tests"
                $SelectedConfig = Select-Config $testPath -NoMore
            }
            "!" {
                if ($Global:SavedConfig) {
                    $SelectedConfig = Restore-SavedConfigState
                }
                else {
                    continue
                }
            }
            "e" {
                if ($Global:EnterKey -eq $true) {
                    $Global:EnterKey = $false
                }
                else {
                    $Global:EnterKey = $true
                }
            }
            "v" { Select-VMMenu }
            "a" { Select-PendingVMMaintenance }
            "m" {
                $Global:Common.MouseEnabled = -not $Global:Common.MouseEnabled
                try {
                    [PSCustomObject]@{
                        MouseEnabled = $Global:Common.MouseEnabled
                    } | ConvertTo-Json | Set-Content -Path (Join-Path $Global:Common.CachePath "mouse-preference.json") -Encoding UTF8 -ErrorAction Stop
                }
                catch {
                    Write-Log "Could not save mouse preference; the change applies only to this session. $($_.Exception.Message)" -Warning
                    $null = Read-Host2 -Prompt "Press Enter to return to the menu" -HideHelp
                }
            }
            "r" { 
                Select-RDCSettingsMenu
                Restore-TerminalFocus
            }
            "f" { Select-DeletePending; Clear-HealthStatsCache }
            "d" { 
                $SelectedConfig = Select-DomainMenu
                if (-not $SelectedConfig) {
                    continue
                }
            }
            "n" { Select-NetworkMenu }
            "t" { Select-ToolsMenu }
            "P" { Select-PasswordMenu }
            "u" { Install-HostToServer2025 }
            "#" {
                # This block is the only thing in memlabs that changes the checked-out
                # branch, so these log lines are what attributes a MemLabsVersion change
                # in a later build log back to an operator keypress.
                $fromBranch = Get-BranchName
                if ([string]::IsNullOrWhiteSpace($fromBranch)) {
                    Write-Log "Branch switch via '#' aborted: could not read the current git branch." -Failure
                    continue
                }
                # Same rule Common.ps1 uses to derive $Common.DevBranch, but read live --
                # the cached value can be up to $GitBranchCacheMinutes stale and would
                # then toggle the wrong way.
                $targetBranch = if ($fromBranch -match "main") { "develop" } else { "main" }
                Write-Log "Branch switch via '#' requested: '$fromBranch' -> '$targetBranch'." -Activity

                # git checkout writes even its SUCCESS line to stderr, which throws under
                # $ErrorActionPreference='Stop' on PS5.1 before $LASTEXITCODE can be read.
                $savedEap = $ErrorActionPreference
                try {
                    $ErrorActionPreference = 'Continue'
                    $checkoutOutput = @(& git checkout $targetBranch 2>&1 | ForEach-Object { "$_" })
                    $checkoutExit = $LASTEXITCODE
                }
                finally { $ErrorActionPreference = $savedEap }

                # Exit code alone is not enough -- confirm where HEAD actually landed.
                $nowBranch = Get-BranchName
                if ($checkoutExit -ne 0 -or $nowBranch -ne $targetBranch) {
                    Write-Log "Branch switch via '#' FAILED: still on '$nowBranch' (git checkout exit $checkoutExit): $($checkoutOutput -join ' | ')" -Failure
                    Write-Host "Branch is still '$nowBranch'. Resolve the above and try again." -ForegroundColor Yellow
                    continue
                }
                Write-Log "Branch switch via '#' succeeded: '$fromBranch' -> '$nowBranch'." -Success
                Write-Host "Your branch is now $nowBranch. Please close this window and restart the shortcut."
                exit 0
            }
            Default {
                write-log -verbose "Response $response"
                $deleteDomain = $false
                if ($response.StartsWith("-D") -and $response.Length -gt 2) {
                    $response = $response.SubString(2)
                    $deleteDomain = $true
                }
                $domainIndex = 0
                if ([int]::TryParse([string]$response, [ref]$domainIndex)) {
                    if ($domainMap[$domainIndex]) {
                        $domain = $domainMap[$domainIndex]
                        if ($deleteDomain) {
                            Write-Host "Do you want to delete $domain permanently?"
                            $response2 = Read-YesOrNoWithTimeout -Prompt "Are you sure? (Y/n)" -HideHelp -timeout 45 -Default "y"
                            if (-not [String]::IsNullOrWhiteSpace($response)) {
                                if ($response2.ToLowerInvariant() -eq "y" -or $response2.ToLowerInvariant() -eq "yes") {
                                    Remove-Domain -DomainName $domain
                                    Clear-HealthStatsCache
                                    continue
                                }
                            }
                        }
                        else {
                            $SelectedConfig = Select-DomainMenu -DomainName $domainMap[$domainIndex]
                        }
                    }
                }
                
            }
        }
        if ($SelectedConfig -and $SelectedConfig -ne "ESCAPE") {
            Write-Verbose "SelectedConfig : $SelectedConfig"
            $global:existingMachines = $null
            if (-not $SelectedConfig.vmOptions) {

                Add-ErrorMessage -Warning "Config is invalid, as it does not contains vmOptions"

                continue
            }
            else {
                return $SelectedConfig
            }
        }
    }
}

# Builds the MemLabs Main Menu (Select-ConfigMenu's top-level menu): Create
# New Domain / per-domain entries / Load Config / Manage Lab / List Resources
# / Other / etc. Returns @{ Options = <ordered hashtable>; DomainMap = <int->name> }.
# DomainMap is used by the caller's default-case dispatch to translate the
# numeric domain shortcuts back to domain names.
function Build-ConfigMenuOptions {
    $customOptions = [ordered]@{}

    $customOptions += [ordered]@{ "*C9" = "   ┌─────────       Quick Stats      ────────┒%MediumPurple" }
    $customOptions += [ordered]@{ "*F0" = "Check-OverallHealth" }
    $customOptions += [ordered]@{ "*HELP" = "Update-HelpText" }
    $customOptions += [ordered]@{ "*BT" = "" }

    # Background operation status banner (visible from main menu too)
    $allOps = @()
    if ($global:PendingVMOperations) {
        foreach ($d in @($global:PendingVMOperations.Keys)) {
            $o = $global:PendingVMOperations[$d]
            if ($o) { $allOps += $o }
        }
    }
    if ($allOps.Count -gt 0) {
        $parts = @()
        foreach ($aop in $allOps) {
            $shortDomain = $aop.Domain.Split('.')[0]
            if ($aop.Completed) {
                $marker = if ($aop.Failures -eq 0) { [char]0x2713 } else { '!' }
                $parts += "$marker $shortDomain`: $($aop.VMCount)/$($aop.VMCount)"
            } else {
                $doneCount = $aop.VMCount - $aop.StillActive
                $parts += "$($aop.Type) $shortDomain`: $doneCount/$($aop.VMCount)"
            }
        }
        $oldest = $allOps | Sort-Object StartTime | Select-Object -First 1
        $elapsedSec = [math]::Round(((Get-Date) - $oldest.StartTime).TotalSeconds)
        $bannerText = ($parts -join ' | ') + " ($($elapsedSec)s)"
        $customOptions += [ordered]@{
            "*BG" = "$bannerText%DarkGoldenrod"
        }
    }

    $customOptions += [ordered]@{ "*B0" = "Create or Modify domain configs%$($Global:Common.Colors.GenConfigHeader)" }
    $customOptions += [ordered]@{ "C" = "Create New Domain%$($Global:Common.Colors.GenConfigNewVM)%$($Global:Common.Colors.GenConfigNewVM)" }
    $customOptions += [ordered]@{ "HC" = "Use this option to create a new domain!" }

    $domainMap = @{}
    $i = 0
    foreach ($item in (Get-DomainList)) {
        $i++
        $stats = Get-DomainStatsLine -DomainName $item

        $customOptions += [ordered]@{"-D$i" = "$($item.PadRight(22," ")) $stats%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)" }
        $customOptions += [ordered]@{ "H$($i)" = "Manage or edit $item" }
        $domainMap[$i] = $item
    }

    if ($null -ne $Global:SavedConfig) {
        $customOptions += [ordered]@{"!" = "Restore In-Progress configuration [$($Global:SavedConfig.VmOptions.DomainName)]%Yellow" }
        $customOptions += [ordered]@{ "H!" = "You have a configuration in progress. Use this to go back and edit it." }
    }
    $customOptions += [ordered]@{"*B" = ""; "*BREAK" = "Load Config ($configDir)%$($Global:Common.Colors.GenConfigHeader)" }
    $customOptions += [ordered]@{"L" = "Load saved config from file %$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HL" = "You can find all your previously saved configuration files here" }
    if ($Global:common.Devbranch) {
        $customOptions += [ordered]@{"X" = "Load TEST config from file (develop branch only)%$($Global:Common.Colors.GenConfigHidden)%$($Global:Common.Colors.GenConfigHiddenNumber)"; }
        $customOptions += [ordered]@{ "HX" = "Here you can find some pre-configured test configuration files." }
    }

    $customOptions += [ordered]@{"*B3" = ""; }
    $customOptions += [ordered]@{"*BREAK2" = "Manage Lab%$($Global:Common.Colors.GenConfigHeader)" }
    $customOptions += [ordered]@{"T" = "Update Tools or Copy Optional Tools to VMs%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HT" = "Use this to refresh tools on a VM, or add new ones, like Azure Data Studio!" }
    $customOptions += [ordered]@{"A" = "Apply Pending VM Maintenance%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HA" = "Reconciles DHCP/networking, offers dependency-ordered automatic startup settings, then applies pending Windows VM fixes. Optional -- you decide whether to apply settings and whether to start stopped VMs." }

    $customOptions += [ordered]@{"*B4" = ""; "*BREAK4" = "List Resources%$($Global:Common.Colors.GenConfigHeader)" }
    $customOptions += [ordered]@{"V" = "Show Virtual Machines%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HV" = "Show stats about currently deployed Virtual Machines" }
    $customOptions += [ordered]@{"N" = "Show Networks%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HN" = "Show network subnets currently in use by your VMs" }

    $customOptions += [ordered]@{"P" = "Show Passwords" }
    $customOptions += [ordered]@{ "HP" = "Show the default passwords for all accounts in all domains" }
    $customOptions += [ordered]@{"*B5" = ""; "*BREAK5" = "Other%$($Global:Common.Colors.GenConfigHeader)" }
    $customOptions += [ordered]@{"R" = "RDC Settings (grouping / display names) + regenerate connection files%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HR" = "Configure how RDCMan / mRemoteNG group VMs and build display names, then regenerate the .rdg / .xml files" }
    if ($common.DevBranch) {
        $customOptions += [ordered]@{"#" = "Switch to Main branch%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
        $customOptions += [ordered]@{ "H#" = "You are currently on the develop branch. This will exit the script and change back to the official branch" }
    }
    else {
        $customOptions += [ordered]@{"#" = "[Experimental] Switch to develop branch%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
        $customOptions += [ordered]@{ "H#" = "Like the bleeding edge? Try testing out the new features in the development branch" }
    }
    $pendingCount = (Get-HealthStats).PendingCount

    if ($pendingCount -gt 0 ) {
        $customOptions += @{"F" = "Delete ($($pendingCount)) Failed/In-Progress VMs (These may have been orphaned by a cancelled deployment)%$($Global:Common.Colors.GenConfigFailedVM)%$($Global:Common.Colors.GenConfigFailedVMNumber)" }
        $customOptions += [ordered]@{ "HF" = "Uh oh.. Looks like a deployment may have failed.  Delete the failed VMs and start over!" }
    }
    $mouseState = if ($Global:Common.MouseEnabled) { "ON" } else { "OFF" }
    $customOptions += [ordered]@{"M" = "Mouse Support [$mouseState]%$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HM" = "Toggle mouse support in menus (hover, click, scroll). Setting is remembered across sessions." }
    $customOptions += [ordered]@{"^" = "Exit script" }
    $customOptions += [ordered]@{ "H^" = "Same as Ctrl-C, Exits the script without saving." }
    if ([Environment]::OSVersion.Version -ge [System.version]"10.0.26100.0") {
        # No-op: host is already on Server 2025+ so no upgrade option is shown.
    }
    else {
        if ($Global:Common.IsAzureVM) {
            $customOptions += [ordered]@{"*BU" = ""; "*UBREAK" = "Host machine needs to be on server 2025 to activate Server 2025 VMs" }
            $customOptions += [ordered]@{ "U" = "Upgrade HOST to server 2025%$($Global:Common.Colors.GenConfigNewVM)%$($Global:Common.Colors.GenConfigNewVM)" }
            $customOptions += [ordered]@{ "HU" = "Your host machine is not 2025.  You should upgrade!" }
        }
    }

    return @{ Options = $customOptions; DomainMap = $domainMap }
}

function Show-Networks {
    param(
        [Parameter(Mandatory = $false)]
        [switch] $LineCount
    )
    
    $networks = Get-EnhancedNetworkList
    if ($LineCount) {
        return $networks.Count
    }
    ($networks | Select-Object Network, Domain, SiteCodes, "Virtual Machines" | Format-Table | Out-String).Trim() | out-host
}
function  Select-NetworkMenu {
    #get-list -type network | out-host
    
    $customOptions = [ordered]@{"*F" = "Show-Networks" }
    $response = Get-Menu2 -MenuName "Display Networks" -Prompt "Press Enter" -OptionArray $subnetlistEnhanced -AdditionalOptions $customOptions -HideHelp:$true -test:$false
    if (-not $response) {
        return
    }
}

function Show-VMS {

    param(
        [Parameter(Mandatory = $false)]
        [switch] $LineCount
    )
    $vms = get-list -type vm
    if ($LineCount) {
        return $vms.Count
    }
    if (-not $vms) {
        Write-RedX "No VMs currently deployed"
        return
    }

    ($vms | Select-Object VmName, Domain, State, Role, SiteCode, DeployedOS, @{E = { "$($_.DynamicMinRam)-$($_.Memory)" }; L = "Memory" }, DiskUsedGB, SqlVersion, LastKnownIP | Sort-Object -property VmName | Format-Table | Out-String).Trim() | out-host
}
function Select-VMMenu {

    Write-Verbose "2 Select-VMMenu"
    while ($true) {
        $customOptions = [ordered]@{"*F" = "Get-LabVMs" }
        $response = Get-Menu2 -MenuName "Currently Deployed VMs" -Prompt "Press Enter" -AdditionalOptions $customOptions -HideHelp:$true -test:$false

        write-Verbose "1 response $response"
        if (-not $response -or $response -eq "ESCAPE" -or $response -eq "NOITEMS") {
            return
        }
      
    }
}
function Select-DomainMenu {
    param (
        [Parameter(Mandatory = $false, HelpMessage = "Domain Name")]
        [string] $DomainName
    )

    while ($true) {
        if ([string]::IsNullOrWhiteSpace($DomainName)) {

            $domainList = @()
            foreach ($item in (Get-DomainList)) {
                $stats = Get-DomainStatsLine -DomainName $item

                $domainList += "$($item.PadRight(22," ")) $stats"
            }

            if ($domainList.Count -eq 0) {
                Write-Host
                Write-Host2 -ForegroundColor FireBrick "No Domains found. Please delete VMs manually from Hyper-V"

                return
            }

            $domain = Get-Menu2 -MenuName "Domain Management Menu" -Prompt "Select existing domain" -OptionArray $domainList -split -test:$false -return
            if ($domain -eq "ESCAPE") {
                return
            }
            if ([string]::IsNullOrWhiteSpace($domain)) {
                continue
            }
        }
        else {
            $domain = $DomainName            
        }

        $vms = get-list -type vm -DomainName $domain -SmartUpdate
        if (-not $vms) {
            return
        }

        Write-Verbose "2 Select-DomainMenu"
        while ($true) {

            # Check whether a background Stop/Start operation has finished
            Complete-PendingVMOperation | Out-Null

            $vms = get-list -type vm -DomainName $domain -SmartUpdate
            if (-not $vms) { break }

            $customOptions = Build-DomainSubMenuOptions -domain $domain -vms $vms
            $response = Get-Menu2 -MenuName "$domain Management Menu" -Prompt "Select domain options" -AdditionalOptions $customOptions -test:$false -return

            write-Verbose "1 response $response"
            if (-not $response -or $response -eq "ESCAPE") {
                if ($global:GoBack) {
                    return $global:SavedConfig
                }
                else {
                    return
                }
            }

            switch ($response.ToLowerInvariant()) {
                "2" { Select-StopDomain -domain $domain -AllSelected }
                "1" { Select-StartDomain -domain $domain }
                "3" { select-OptimizeDomain -domain $domain }
                "d" { Select-DeleteDomain -domain $domain }
                "s" { select-SnapshotDomain -domain $domain }
                "r" { select-RestoreSnapshotDomain -domain $domain }
                "x" { select-DeleteSnapshotDomain -domain $domain }
                "e" { select-ChangeDynamicMemory -domain $domain -Enable }
                "f" { select-ChangeDynamicMemory -domain $domain -Disable }
                "m" {
                    if ($global:GoBack) {
                        return $global:SavedConfig
                    }
                    else {
                        return Show-ExistingNetwork2 -domainName $domain
                    }
                }
                Default {}
            }
        }
    }
}

# Builds the per-domain submenu (VM start/stop, snapshots, dynamic memory,
# danger zone) for Select-DomainMenu. Option visibility depends on current
# VM state and whether any MemLabs snapshots exist.
function Build-DomainSubMenuOptions {
    param(
        [Parameter(Mandatory = $true)] [string] $domain,
        [Parameter(Mandatory = $true)] $vms
    )

    $notRunning = ($vms | Where-Object { $_.State -ne "Running" }).Count
    $running = ($vms | Where-Object { $_.State -eq "Running" }).Count
    $stopping = ($vms | Where-Object { $_.State -eq "Stopping" }).Count
    $starting = ($vms | Where-Object { $_.State -eq "Starting" }).Count

    $checkPoint = $null
    $DC = $vms | Where-Object { $_.role -eq "DC" }
    if ($DC) {
        $checkPoint = (Get-VMCheckpoint2 -vmname $DC.vmName | where-object { $_.Name -like '*MemLabs*' }).Count
    }

    # Background operation status banner
    $bgBanner = [ordered]@{}
    $allOps = @()
    if ($global:PendingVMOperations) {
        foreach ($d in @($global:PendingVMOperations.Keys)) {
            $o = $global:PendingVMOperations[$d]
            if ($o) { $allOps += $o }
        }
    }
    if ($allOps.Count -gt 0) {
        $parts = @()
        foreach ($aop in $allOps) {
            $shortDomain = $aop.Domain.Split('.')[0]
            if ($aop.Completed) {
                $marker = if ($aop.Failures -eq 0) { [char]0x2713 } else { '!' }
                $parts += "$marker $shortDomain`: $($aop.VMCount)/$($aop.VMCount)"
            } else {
                $doneCount = $aop.VMCount - $aop.StillActive
                $parts += "$($aop.Type) $shortDomain`: $doneCount/$($aop.VMCount)"
            }
        }
        $oldest = $allOps | Sort-Object StartTime | Select-Object -First 1
        $elapsedSec = [math]::Round(((Get-Date) - $oldest.StartTime).TotalSeconds)
        $bannerText = ($parts -join ' | ') + " ($($elapsedSec)s)"
        $bgBanner = [ordered]@{
            "*BG" = "$bannerText%DarkGoldenrod"
        }
    }

    $customOptions = [ordered]@{
        "*F1"   = "Get-LabVMs -DomainName $domain"
        "*BZ"   = ""
        "*HELP" = "Update-HelpText"
        "*B0"   = ""
    }
    if ($bgBanner.Count -gt 0) { $customOptions += $bgBanner }
    $customOptions += [ordered]@{
        "*B1"   = "VM Management%$($Global:Common.Colors.GenConfigHeader)"
        "M"     = "Modify - Edit or Add VMs to this domain%$($Global:Common.Colors.GenConfigNewVM)%$($Global:Common.Colors.GenConfigNewVM)"
        "HM"    = "Use this option to modify the domain, adding new roles, or new VMs"
        "1"     = "Start VMs in domain [$notRunning VMs are not started]%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
        "H1"    = "Select any stopped VMs to start.  List will be empty if nothing is stopped."
        "2"     = "Stop VMs in domain  [$running VMs are running]%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
        "H2"    = "Select any running VMs to stop.  List will be empty if nothing is running."
        "3"     = "Compact VHDXs in domain%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
        "H3"    = "Select VMs to optimize. Running VMs are cleaned, stopped, checkpoints merged, VHDXs zeroed and compacted in parallel. Previously-running VMs auto-restart when done."
        "*S"    = ""
        "*B2"   = "Snapshot Management%$($Global:Common.Colors.GenConfigHeader)"
        "S"     = "Snapshot all VMs in domain%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
        "HS"    = "Create a Hyper-V snapshot/checkpoint of the domain.  All VMs will be stopped, then restarted"
    }

    if ($checkPoint) {
        $customOptions += [ordered]@{
            "R"  = "Restore all VMs to a snapshot%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
            "HR" = "Restore a domain checkpoint/snapshot taken by this script. All VMs in the snapshot will be restored"
            "X"  = "Delete (merge) domain Snapshots [$checkPoint Snapshot(s)]%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
            "HX" = "Merges snapshots back into the VHDX file, effectively 'deleting' them.  This can help with performance and disk usage"
        }
    }

    $enabled = ($vms | Where-Object { ($_.Memory / 1 ) -gt ($_.DynamicMinRam / 1) }).Count
    $disabled = ($vms | Where-Object { ($_.Memory / 1 ) -le ($_.DynamicMinRam / 1) }).Count

    $customOptions += [ordered]@{
        "*E"  = ""
        "*B4" = "Dynamic Memory%$($Global:Common.Colors.GenConfigHeader)"
    }
    if ($disabled -ge 1) {
        $customOptions += [ordered]@{
            "E"  = "Enable Dynamic Memory  [$disabled VMs eligible]%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
            "HE" = "Select VMs to enable dynamic memory on"
        }
    }
    if ($enabled -ge 1) {
        $customOptions += [ordered]@{
            "F"  = "Disable Dynamic Memory [$enabled VMs eligible]%$($Global:Common.Colors.GenConfigNormal)%$($Global:Common.Colors.GenConfigNormalNumber)"
            "HF" = "Select VMs to disable dynamic memory on"
        }
    }
    $customOptions += [ordered]@{
        "*Z"  = ""
        "*B3" = "Danger Zone%$($Global:Common.Colors.GenConfigHeader)"
        "D"   = "Delete VMs in Domain%$($Global:Common.Colors.GenConfigDangerous)%$($Global:Common.Colors.GenConfigDangerous)"
        "HD"  = "Delete selected VMs from Hyper-V. This can be used to remove your entire domain, or individual VMs"
    }

    return $customOptions
}


function Get-ExistingVMs {

    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $false, HelpMessage = "Config")]
        [object] $config = $global:Config
    )
    write-Log -Verbose "Refreshing existing VMs"
    $existingMachines = get-list -type vm -domain $config.vmOptions.DomainName | Where-Object { $_.vmName }

    foreach ($vm in $config.virtualMachines) {
        # if ($vm.modified -and $vm.vmName -in $existingMachines.vmName) {
        $vmName = $config.vmOptions.Prefix + $($vm.vmName)
        Write-Log -Verbose "Checking if $($vmName) is in ExistingMachines"
        if ($vmName -in $existingMachines.vmName) {
            $existingMachines = @($existingMachines | Where-Object { $_.vmName -ne $vmName })
        }
    }

    # Transient/runtime-only properties that should not appear in the edit-existing-VM
    # view (they come from get-list but are not part of the saved deployment config).
    $propsToStrip = @(
        'memLabsDeployVersion', 'memLabsVersion', 'domainDefaults', 'success',
        'vmBuild', 'deployedOS', 'switch', 'source', 'memoryGB', 'memoryStartupGB',
        'inProgress', 'lastUpdate', 'DiskUsedGB'
    )
    foreach ($evm in $existingMachines) {
        foreach ($prop in $propsToStrip) {
            if ($null -ne $evm.$prop) {
                $evm.PsObject.Members.Remove($prop)
            }
        }
        # "-Original" markers are per-session genconfig diff artifacts (stamped by
        # Select-Options the first time a prop is edited to remember its pre-edit
        # value). They are NOT real deployment state, but Set-VMNote can merge them
        # into the VM note, so a prior "add a SUP" session (which toggled InstallSUP
        # false->true and stamped InstallSUP-Original=false) can leave that stale
        # marker on the deployed VM. Loading it would fool the deployed-state locks
        # (e.g. re-allow toggling a now-deployed SUP off). Strip them so every edit
        # session starts from clean, authoritative deployed values and re-stamps as
        # the user actually edits.
        foreach ($origProp in @($evm.PSObject.Properties | Where-Object { $_.Name.EndsWith("-Original") })) {
            $evm.PsObject.Members.Remove($origProp.Name)
        }
        if ($evm.SqlVersion -and $null -eq $evm.sqlInstanceName) {
            $evm | Add-Member -MemberType NoteProperty -Name 'sqlInstanceName' -Value "MSSQLSERVER" -force
        }
        # Inject useProxy=$false on existing VMs that don't have it yet
        # (deployed before the proxy feature). Excluded roles never get
        # useProxy -- mirrors Test-VmUsesProxy hard-excludes. Both Windows
        # and Linux VMs are eligible (Linux clients route via the Phase 3
        # roles/proxy-client module).
        $proxyExcluded = @('Proxy', 'DC', 'BDC', 'StandaloneRootCA')
        if ($null -eq $evm.useProxy -and $evm.role -notin $proxyExcluded) {
            $evm | Add-Member -MemberType NoteProperty -Name 'useProxy' -Value $false -Force
        }
    }



    return $existingMachines
}

# Push any in-memory edits to existing (already-deployed) VMs back into the
# deploy config as hidden VM entries, so Test-Configuration / deployment can
# see them. No-op if nothing was edited.
function Add-ModifiedExistingVMsToConfig {
    foreach ($virtualMachine in $global:existingMachines) {
        if (get-IsExistingVMModified -virtualMachine $virtualMachine) {
            Add-ModifiedExistingVMToDeployConfig -vm $virtualMachine -configToModify $global:config -hidden:$true
        }
    }
}

# Returns $true if any already-deployed VM has been edited in this session.
function Test-AnyExistingVMModified {
    foreach ($virtualMachine in $global:existingMachines) {
        if (get-IsExistingVMModified -virtualMachine $virtualMachine) {
            return $true
        }
    }
    return $false
}

function Get-ExistingVmQuickUpdatePlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][object[]]$ExistingMachines,
        [Parameter(Mandatory = $false)][AllowNull()][string]$ConfigBaselineJson
    )

    $configChanged = [string]::IsNullOrWhiteSpace($ConfigBaselineJson) -or
        (($Config | ConvertTo-Json -Depth 10 -Compress) -cne $ConfigBaselineJson)
    $newVms = @($Config.virtualMachines | Where-Object { $null -ne $_ -and -not $_.Hidden -and -not $_.ExistingVM })
    $modified = @($ExistingMachines | Where-Object { $null -ne $_ -and (get-IsExistingVMModified -virtualMachine $_) })
    $unsupported = [System.Collections.Generic.List[string]]::new()
    foreach ($vm in $modified) {
        foreach ($prop in $vm.PSObject.Properties | Where-Object { $_.Name.EndsWith('-Original') }) {
            $name = $prop.Name.Replace('-Original', '')
            if ($prop.Value -ne $vm."$name" -and $name -notin @('memory', 'dynamicMinRam')) {
                $unsupported.Add("$($vm.vmName):$name")
            }
        }
    }

    $rejectionReasons = @()
    if ($modified.Count -eq 0) { $rejectionReasons += 'No modified existing VMs' }
    if ($newVms.Count -gt 0) { $rejectionReasons += "$($newVms.Count) new VM(s)" }
    if ($unsupported.Count -gt 0) { $rejectionReasons += "Non-memory VM edits: $($unsupported -join ', ')" }
    if ($configChanged) { $rejectionReasons += 'Global configuration changed or its baseline is unavailable' }
    return [pscustomobject]@{
        CanApplyQuickly = $modified.Count -gt 0 -and $newVms.Count -eq 0 -and
            $unsupported.Count -eq 0 -and -not $configChanged
        VMs = @($modified)
        NewVmCount = $newVms.Count
        UnsupportedChanges = @($unsupported)
        ConfigurationChanged = $configChanged
        RejectionReasons = $rejectionReasons
        RequiresScopeConfirmation = $modified.Count -gt 0 -and $newVms.Count -eq 0 -and
            $unsupported.Count -eq 0 -and $configChanged
    }
}

function Invoke-ExistingVmQuickUpdates {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][object[]]$ExistingMachines
    )

    $plan = Get-ExistingVmQuickUpdatePlan -Config $Config -ExistingMachines $ExistingMachines `
        -ConfigBaselineJson $global:GenConfigQuickApplyBaselineJson
    if (-not $plan.CanApplyQuickly) {
        Write-Log "GenConfig RAM fast path rejected: $($plan.RejectionReasons -join '; '). Modified=$($plan.VMs.Count), New=$($plan.NewVmCount), Unsupported=$($plan.UnsupportedChanges.Count), ConfigurationChanged=$($plan.ConfigurationChanged)." -LogOnly
        return [pscustomobject]@{ Handled = $false; Applied = 0; Failed = 0; Plan = $plan }
    }

    $applied = 0
    $failed = 0
    Write-Host
    Write-Log "Applying existing-VM memory changes directly to Hyper-V; deployment phases are not required." -Activity
    foreach ($vm in $plan.VMs) {
        try {
            $result = Set-MemLabsVmMemoryConfiguration -VmName $vm.vmName -Memory $vm.memory `
                -DynamicMinRam $vm.dynamicMinRam -Role $vm.role -SqlVersion $vm.sqlVersion
            $memoryNote = [pscustomobject]@{
                memory = $vm.memory
                dynamicMinRam = $vm.dynamicMinRam
            }
            Set-VMNote -vmName $vm.vmName -vmNote $memoryNote
            foreach ($propertyName in @('memory', 'dynamicMinRam')) {
                $originalName = "$propertyName-Original"
                if ($vm.PSObject.Properties.Name -contains $originalName) {
                    $vm."$originalName" = $vm."$propertyName"
                }
            }
            $message = if ($result.Changed) { "Applied memory $($vm.dynamicMinRam)-$($vm.memory) to $($vm.vmName)" }
            else { "$($vm.vmName) already has memory $($vm.dynamicMinRam)-$($vm.memory)" }
            if ($result.Restarted) { $message += ' (VM restarted)' }
            Write-GreenCheck $message
            $applied++
        }
        catch {
            $failed++
            Write-RedX "Could not update $($vm.vmName) memory: $($_.Exception.Message)"
            Write-Log "Quick existing-VM memory update failed for $($vm.vmName): $($_.Exception.Message)" -Failure -LogOnly
        }
    }
    $global:vm_List_Dirty = $true
    $global:vm_List_LastUpdate = $null
    if ($failed -eq 0) {
        Write-GreenCheck "Applied $applied existing-VM memory update(s). Returning to the domain menu."
    }
    else {
        Write-OrangePoint "$applied update(s) applied; $failed update(s) remain queued for retry."
    }
    return [pscustomobject]@{ Handled = $true; Applied = $applied; Failed = $failed; Plan = $plan }
}

function Save-CurrentConfigState {
    $Global:SavedConfig = $Global:Config
    $Global:SavedConfigFile = $Global:configfile
}

function Restore-SavedConfigState {
    $restoredConfig = $Global:SavedConfig
    $Global:configfile = $Global:SavedConfigFile
    $Global:SavedConfig = $null
    $Global:SavedConfigFile = $null
    return $restoredConfig
}

# Shared exit handler for the '!' (return-to-main-menu) and '*' (go-back) paths
# in Select-MainMenu. Both prompt to confirm losing unsaved edits to existing
# VMs, flush the VM cache, and signal the outer loop via a global flag.
#   Mode = 'StartOver' -> sets $global:StartOver (used by '!')
#   Mode = 'GoBack'    -> sets $global:GoBack and stashes $global:SavedConfig (used by '*')
# Returns:
#   $null  - caller should not return; just continue the menu loop
#   $false - caller should "return $false" to leave the menu
function Invoke-MainMenuExit {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('StartOver', 'GoBack')]
        [string] $Mode
    )

    if (Test-AnyExistingVMModified) {
        $response = Read-YesOrNoWithTimeout -Prompt "One or more modified existing machines found. These changes will not be saved. Continue?" -HideHelp -Default "y" -timeout 15
        # NOTE: the existing semantics are inverted vs. what the prompt suggests:
        # answering "y" cancels the exit (caller returns from Select-MainMenu),
        # and answering anything else (incl. "n") *also* cancels but falls back
        # to the menu loop. Either way, when modified, we do NOT proceed to the
        # flag-setting exit path below. We preserve that here.
        if ($response -eq "y") {
            # Signal caller to plain-return (exits Select-MainMenu entirely).
            return 'PlainReturn'
        }
        # Non-"y" -> caller should continue the menu loop without setting flags.
        return $null
    }

    if ($Mode -eq 'StartOver') {
        $global:StartOver = $true
    }
    else {
        $global:GoBack = $true
        Save-CurrentConfigState
    }
    $global:DisableSmartUpdate = $false
    Get-List -FlushCache
    return $false
}

function Select-MainMenu {
    if (-not $global:existingMachines) {   
        Set-Variable -Scope "Global" -Name "DisableSmartUpdate" -Value $false 
        $global:existingMachines = Get-ExistingVMs -config $global:config        
    }

    while ($true) {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Scope = 'Function')]
        $global:StartOver = $false
        $global:GoBack = $false
        Set-Variable -Scope "Global" -Name "DisableSmartUpdate" -Value $true
        # Preserve any validation errors carried over from a full (non-fast)
        # validation pass (e.g. disk-space warnings that -fast skips).
        $carryOver = $global:PendingValidationErrors
        $global:PendingValidationErrors = $null
        $global:GenConfigErrorMessages = @()
        # Auto-add a StandaloneRootCA VM if a DC has UseOfflineRoot enabled but
        # one doesn't exist in this config or in the target domain. Conversely,
        # if UseOfflineRoot is now disabled on all DCs, auto-remove any
        # StandaloneRootCA VM that we previously auto-added (user-created ones are preserved).
        try { Add-OfflineRootCAVMIfMissing -ConfigToModify $Global:Config } catch { Write-Log "Add-OfflineRootCAVMIfMissing failed: $_" -LogOnly }
        try { Remove-OfflineRootCAVMIfAutoAdded -ConfigToModify $Global:Config } catch { Write-Log "Remove-OfflineRootCAVMIfAutoAdded failed: $_" -LogOnly }
        # Same pattern for Proxy: if anything opted into the proxy (domainDefaults
        # UseProxyFor* or a per-VM useProxy=true flipped on) and no Proxy VM
        # exists in this config or the existing domain, auto-add one.
        try { Add-ProxyVMIfMissing -ConfigToModify $Global:Config } catch { Write-Log "Add-ProxyVMIfMissing failed: $_" -LogOnly }
        try { Remove-ProxyVMIfAutoAdded -ConfigToModify $Global:Config } catch { Write-Log "Remove-ProxyVMIfAutoAdded failed: $_" -LogOnly }
        $tc = Test-Configuration -InputObject $Global:Config -fast
        Convert-ValidationMessages -TestObject $tc
        if ($carryOver) {
            # Re-inject messages from the full validation that fast mode
            # doesn't reproduce (they'd otherwise vanish from the error box).
            # Skip any that fast validation already added (avoid duplicates).
            $existingMsgs = @($global:GenConfigErrorMessages | ForEach-Object { $_.Message })
            # Drop carryOver entries that reference VMs no longer present in
            # the current config (e.g. config was rebuilt, VM was renamed, or
            # an auto-add changed the shape). Without this filter, a stale
            # "VM Validation: [OLDNAME] does not contain a supported
            # operatingSystem [Ubuntu Server 24.04 LTS]" from a prior pass
            # keeps surfacing even after the Linux bypass correctly fires.
            $currentVmNames = @($Global:Config.virtualMachines | ForEach-Object { $_.vmName } | Where-Object { $_ })
            foreach ($co in $carryOver) {
                if (-not $co.Message) { continue }
                if ($co.Message -in $existingMsgs) { continue }
                # If the message looks like "[VMNAME] ..." but VMNAME isn't in
                # the current config, drop it as stale.
                if ($co.Message -match '\[([^\]]+)\]') {
                    $refVm = $matches[1]
                    if ($currentVmNames -and ($currentVmNames -notcontains $refVm)) {
                        Write-Log "[carryOver] Dropping stale msg for missing VM [$refVm]: $($co.Message)" -LogOnly
                        continue
                    }
                }
                Write-Log "[carryOver] Re-injecting validation msg from prior save: $($co.Message)" -LogOnly
                $global:GenConfigErrorMessages += $co
            }
        }

        # Sort virtualMachines so DC/BDC come first, then everything else by
        # name. Modifies $global:Config in-place. Wrapped in try/catch because
        # very early in startup $global:Config may still be missing.
        try {
            if ($global:Config.virtualMachines) {
                $virtualMachines = @($global:Config.virtualMachines | Where-Object { $_.role -in "DC", "BDC" })
                $virtualMachines += @($global:Config.virtualMachines | Where-Object { $_.role -notin "DC", "BDC" } | Sort-Object { $_.vmName })

                if ($virtualMachines -and $global:Config.virtualMachines) {
                    $global:Config.virtualMachines = $virtualMachines
                }
            }
        }
        catch {
            if (-not $global:Config) {
                Write-RedX "Global:Config is missing.  Please restart the script."
                exit 1
            }
            write-Log "Exception from global:Config.virtualMachines: $($global:Config | ConvertTo-Json -Depth 3 -Compress -ErrorAction SilentlyContinue)" -Failure

            $global:Config.virtualMachines = @()
        }
        $built = Build-MainMenuOptions
        # Rendering fills legacy defaults before user edits begin.
        if ([string]::IsNullOrWhiteSpace($global:GenConfigQuickApplyBaselineJson)) {
            $global:GenConfigQuickApplyBaselineJson = $Global:Config | ConvertTo-Json -Depth 10 -Compress
        }

        $preOptions = $built.PreOptions
        $customOptions = $built.Options
        $vmNameToNumberMap = $built.VMNameToNumberMap

        $MenuName = "VM Deployment Menu - $($Global:Config.vmOptions.DomainName)"
        if ($Global:configfile) {
            $ShortName = [io.path]::GetFileNameWithoutExtension($global:configfile)
            $MenuName += " - $ShortName"
        }
        $response = Get-Menu2 -MenuName $MenuName -Prompt "Select menu option" -OptionArray $optionArray -AdditionalOptions $customOptions -preOptions $preOptions -Test:$false -AcceptsDelete
        write-Verbose "response $response"
        if ($response -eq "ESCAPE") {
            if (-not $global:existingMachines) {
                $response = "!"
            }
            else {
                $response = "*"
            }
        }
        if (-not $response -or $response -eq "ESCAPE") {
            continue
        }
        if (-not ($response -is [string])) {
            continue
        }
        try {
            switch ($response.ToLowerInvariant()) {
                "q" {
                    $global:DisableSmartUpdate = $false
                    exit(0)
                }
                "v" {
                    Select-Options -MenuName "Global VM Options Menu" -Rootproperty $($Global:Config) -PropertyName vmOptions -prompt "Select Global Property to modify" -HelpFunction "Get-GenericHelp"
                }
                "c" {
                    Invoke-CMOptionsMenu
                }
                "p" {
                    Select-PKIOptions
                }
                "d" {
                    $quickResult = Invoke-ExistingVmQuickUpdates -Config $Global:Config -ExistingMachines $global:existingMachines
                    if ($quickResult.Handled) {
                        $null = Read-Host2 -Prompt "Press Enter to return to the menu" -HideHelp
                        continue
                    }
                    if ($quickResult.Plan.RequiresScopeConfirmation) {
                        Write-OrangePoint "The VM edits are RAM-only, but other configuration changes prevent the direct RAM path. Continuing can configure dependency servers."
                        $confirmScope = Read-YesOrNoWithTimeout -Prompt "Apply the broader configuration instead of RAM-only changes? (y/N)" -Default 'n' -HideHelp -timeout 60
                        if ($confirmScope -notin @('y', 'yes')) {
                            Write-Log "GenConfig broader deployment declined after RAM fast-path rejection; no existing VM edits were staged." -LogOnly
                            continue
                        }
                    }
                    Add-ModifiedExistingVMsToConfig
                    $global:DisableSmartUpdate = $false
                    return $true
                }
                "s" {
                    $global:DisableSmartUpdate = $false
                    return $false
                }
                "r" {
                    Add-ModifiedExistingVMsToConfig
                    $c = Test-Configuration -InputObject $Global:Config
                    $global:DebugConfig = $c.DeployConfig
                    write-Host 'Debug Config stored in $global:DebugConfig'
                    $global:DisableSmartUpdate = $false
                    return $global:DebugConfig
                }
                "!" {
                    $r = Invoke-MainMenuExit -Mode StartOver
                    if ($r -eq 'PlainReturn') { return }
                    if ($r -eq $false) { return $false }
                }
                "*" {
                    $r = Invoke-MainMenuExit -Mode GoBack
                    if ($r -eq 'PlainReturn') { return }
                    if ($r -eq $false) { return $false }
                }
                "z" {
                    $i = 0
                    $filename = Save-Config $Global:Config
                    if (-not $filename) { continue }
                    #$creds = New-Object System.Management.Automation.PSCredential ($Global:Config.vmOptions.adminName, $Global:Common.LocalAdmin.GetNetworkCredential().Password)
                    $t = Test-Configuration -InputObject $Global:Config
                    $response = Get-Menu2 -MenuName "Generate DSC.Zip" -Prompt "Select menu option" -OptionArray $($t.DeployConfig.virtualMachines.vmName) -Test:$false
                    if ($response -eq "ESCAPE") {
                        continue
                    }
                    $vmName = $response

                    $params = @{configName = $filename; vmName = $vmName; Debug = $false }

                    write-host "& .\dsc\createGuestDscZip.ps1 -configName ""$fileName"" -vmName $vmName"
                    Add-CmdHistory ".\dsc\createGuestDscZip.ps1 -configName `"$fileName`" -vmName $vmName"
                    #Invoke-Expression  ".\dsc\createGuestDscZip.ps1 -configName ""$fileName"" -vmName $vmName -confirm:$false"
                    & ".\dsc\createGuestDscZip.ps1" @params | Out-Host
                    Set-Location $PSScriptRoot | Out-Null
                }
                "n" {
                    Select-VirtualMachines $response
                }
                default {
                    # This will be a VM number, or 'N' for new VM

                    if ($response.StartsWith("-D")) {
                        $response = $response.SubString(2)
                        write-log -verbose "Deleting VM '$response' from config"
                        Select-VirtualMachines $vmNameToNumberMap[$response] "Z"
                    }
                    else {
                        Select-VirtualMachines $vmNameToNumberMap[$response]
                    }
                }
            }
        }
        catch [System.Management.Automation.ParameterBindingException] {
            Add-ErrorMessage -property 'Configuration' -Persist "Cannot complete menu action '$response': a configuration argument is missing or invalid. $($_.Exception.Message)"
            Write-Log "GenConfig menu action '$response' failed: $($_.Exception.Message)`r`n$($_.ScriptStackTrace)" -Failure -LogOnly
        }
    }
}

# Builds the VM Deployment Menu (Select-MainMenu's menu): Global Options pre-list,
# Existing VMs (already deployed), VMs to be deployed, then Add VM / Save /
# Deploy / Quit / debug actions. Returns:
#   @{ PreOptions = <ordered>; Options = <ordered>; VMNameToNumberMap = <string->name> }
# VMNameToNumberMap lets the caller's default-case dispatch translate the
# numbered VM shortcuts back into VM names.
#
# Reads $global:Config, $global:existingMachines, $InternalUseOnly, $enableDebug.
function Build-MainMenuOptions {
    $preOptions = [ordered]@{}
    $preOptions += [ordered]@{ "*F1" = "Show-GenConfigErrorMessages" }
    $preOptions += [ordered]@{ "*B" = "Global Options%$($Global:Common.Colors.GenConfigHeader)" }
    $preOptions += [ordered]@{ "V" = "$('Global VM Options'.PadRight(25)) $(get-VMOptionsSummary) %$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigHelpHighlight)" }
    $preOptions += [ordered]@{ "HV" = "Change Global Options, such as domain name, netbios name, timezone, etc" }
    # Top-level site servers (CAS, or standalone Primary) own cmOptions per-VM.
    # Display rules:
    #   1 top-level -> summary inline (uses that VM's cmOptions block).
    #   2+         -> literal "<Multiple Options>" (use the C picker to drill in).
    #   0 + root cmOptions present -> legacy "expand existing domain" path, root
    #                                  block stays editable until a top-level VM
    #                                  is added to the config.
    #   0 + no root -> hide the row.
    $topLevelSiteServers = @($Global:Config.virtualMachines | Where-Object {
        $_.role -in 'CAS', 'Primary' -and -not $_.parentSiteCode
    })
    $rootCmOptions = $Global:Config.cmOptions
    if ($topLevelSiteServers.Count -ge 1 -or $rootCmOptions) {
        if ($topLevelSiteServers.Count -eq 1) {
            $cmSummary = get-CMOptionsSummary -CmOptions $topLevelSiteServers[0].cmOptions
        }
        elseif ($topLevelSiteServers.Count -eq 0) {
            $cmSummary = get-CMOptionsSummary -CmOptions $rootCmOptions
        }
        else {
            # Multi-top-level: build a compact per-server summary so the row
            # tells the user which site servers and CM versions are configured
            # before they drill into the picker.
            $sep = Format-OptionToken -Color "DimGray" -Text "  ·  "
            $parts = foreach ($tl in $topLevelSiteServers) {
                $opts = $tl.cmOptions
                $verText = if ($opts) { $opts.version } else { "?" }
                $verColor = if ($opts -and $opts.version -eq "tech-preview") { "Tomato" } else { "ForestGreen" }
                (Format-OptionToken -Color "LightSteelBlue" -Text $tl.vmName) +
                (Format-OptionToken -Color "DimGray" -Text " [$($tl.role) $($tl.siteCode)] CM ") +
                (Format-OptionToken -Color $verColor -Text $verText)
            }
            $cmSummary = $parts -join $sep
        }
        $preOptions += [ordered]@{"C" = "$('ConfigMgr Options'.PadRight(25)) $cmSummary %$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigHelpHighlight)" }
        $preOptions += [ordered]@{ "HC" = "Change Configuration Manager Options on the top-level site server (Version, licensing, PKI, BitLocker, etc.)" }
    }
    $preOptions += [ordered]@{ "P" = "$('PKI Settings'.PadRight(25)) $(Get-PKIOptionsSummary) %$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigHelpHighlight)" }
    $preOptions += [ordered]@{ "HP" = "Configure PKI Certificate Authority settings, Issuing CA, and Offline Root CA" }

    $customOptions = [ordered]@{}
    $VMNameToNumberMap = @{}
    $i = 0

    if ($global:existingMachines) {
        $preOptions += [ordered]@{ "*B1" = ""; "*B2" = "Existing Virtual Machines%$($Global:Common.Colors.GenConfigHeader)" }
        foreach ($existingVM in $global:existingMachines | Sort-Object -Property vmName) {
            $i = $i + 1
            $name = Get-VMString -config $global:config -virtualMachine $existingVM -colors
            $customOptions += [ordered]@{"-D$i" = "$name" }
            $customOptions += [ordered]@{"H$i" = "Modify the properties of the already deployed VM named $($existingVM.vmName). Press [Del] to delete from Hyper-V. Only some properties can be adjusted." }
            $VMNameToNumberMap[$i.ToString()] = $existingVM.vmName
        }
    }
    $customOptions += [ordered]@{"*V2" = "" }
    $customOptions += [ordered]@{"*B3" = "Virtual Machines to be deployed%$($Global:Common.Colors.GenConfigHeader)" }

    if ($global:config.virtualMachines) {
        foreach ($virtualMachine in $global:config.virtualMachines | Where-Object { -not $_.Hidden }) {
            if ($null -eq $virtualMachine) {
                continue
            }
            $i = $i + 1
            $name = Get-VMString -config $global:config -virtualMachine $virtualMachine -colors
            $customOptions += [ordered]@{"-D$i" = "$name" }
            $customOptions += [ordered]@{"H$i" = "Modify the installation properties for $($virtualMachine.Vmname). Press [Del] to remove. This is a new VM that has not yet deployed." }
            $VMNameToNumberMap[$i.ToString()] = $virtualMachine.vmName
        }
    }

    $customOptions += [ordered]@{ "N" = "Add New Virtual Machine%$($Global:Common.Colors.GenConfigNewVM)%$($Global:Common.Colors.GenConfigNewVMNumber)" }
    $customOptions += [ordered]@{ "HN" = "Adds a new VM to this deployment. You can add clients, servers, or even new siteservers." }
    $customOptions += [ordered]@{ "*D1" = ""; "*BD" = "Deployment Actions%$($Global:Common.Colors.GenConfigHeader)" }
    $customOptions += [ordered]@{ "!" = "Return to main menu %$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "H!" = "Saves the current configuration, and returns to the main menu.  You can return to this deployment from the main menu." }
    $customOptions += [ordered]@{ "S" = "Save Configuration and Exit %$($Global:Common.Colors.GenConfigNonDefault)%$($Global:Common.Colors.GenConfigNonDefaultNumber)" }
    $customOptions += [ordered]@{ "HS" = "Saves the current configuration to your config folder, but does not deploy. You can load it from the main menu" }
    if ($InternalUseOnly.IsPresent) {
        $customOptions += [ordered]@{ "Q" = "Quit Without Saving!%$($Global:Common.Colors.GenConfigDangerous)%$($Global:Common.Colors.GenConfigDangerous)" }
        $customOptions += [ordered]@{ "HQ" = "Exits the script. Warning: Does not save." }
        $customOptions += [ordered]@{ "D" = "Deploy / Apply Changes And Save Config%$($Global:Common.Colors.GenConfigDeploy)%$($Global:Common.Colors.GenConfigDeployNumber)" }
        $customOptions += [ordered]@{ "HD" = "Saves the configuration, creates new VMs, and applies staged changes to existing VMs. No new VM is required for updates." }
    }
    if ($enableDebug) {
        $customOptions += [ordered]@{ "R" = "Return deployConfig" }
        $customOptions += [ordered]@{ "HR" = "Debug option to return `$deployconfig" }
        $customOptions += [ordered]@{ "Z" = "Generate DSC.Zip" }
        $customOptions += [ordered]@{ "HZ" = "Debug option to regenerate DSC.ZIP" }
    }

    return @{
        PreOptions        = $preOptions
        Options           = $customOptions
        VMNameToNumberMap = $VMNameToNumberMap
    }
}


function Get-AvailableConfigFilePath {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string] $Path
    )

    $candidate = $Path
    if (-not $candidate.ToLowerInvariant().EndsWith('.json')) {
        $candidate += '.json'
    }
    if (-not [System.IO.File]::Exists($candidate)) {
        return $candidate
    }

    $directory = [System.IO.Path]::GetDirectoryName($candidate)
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($candidate)
    $extension = [System.IO.Path]::GetExtension($candidate)
    $suffix = 2
    do {
        $candidate = Join-Path $directory "$baseName-$suffix$extension"
        $suffix++
    } while ([System.IO.File]::Exists($candidate))

    return $candidate
}

function Save-Config {
    [CmdletBinding()]
    param (
        [Parameter()]
        [object]
        $config
    )
    Write-Host
    Write-Verbose "9 Save-Config"



    $domainName = "$($config.vmOptions.domainName)"
    $domainLabel = $domainName.Split('.')[0].ToLowerInvariant()
    try {
        $cfgCmOptions = Get-ConfigCmOptions -Config $config
    }
    catch {
        Write-Log "Could not safely determine ConfigMgr options before saving: $($_.Exception.Message)" -Failure
        Write-RedX "Configuration was not saved. Start the existing site server if it is stopped, then retry. $($_.Exception.Message)"
        return $null
    }
    $intent = 'expand'
    if ($config.virtualMachines | Where-Object { $_.Role -eq 'DC' }) {
        $intent = 'newdomain'
    }
    $virtualMachineCount = @($config.virtualMachines | Where-Object { $null -ne $_ }).Count
    $filename = "$domainLabel-$intent-${virtualMachineCount}vm"
    $fullFileName = $null
    if ($Global:configfile) {
        write-host $Global:configfile
        $filename = [System.Io.Path]::GetFileNameWithoutExtension(($Global:configfile))
        #if ($filename.StartsWith("PSTest") -or $filename.StartsWith("CSTest")) {
        #return Split-Path -Path $fileName -Leaf
        #    return $fileName
        #}
        #$filename = Join-Path $configDir $filename
        $fullFilename = $Global:configfile
        $contentEqual = $false
        try {
            $contentEqual = (Get-Content $fullFileName | ConvertFrom-Json | ConvertTo-Json -Depth 5 -Compress) -eq
            ($config | ConvertTo-Json -Depth 5 -Compress)
        }
        catch {
            Write-Log "Loaded config '$fullFileName' can no longer be parsed and will be replaced if this save is confirmed: $($_.Exception.Message)" -Warning
        }
        if ($contentEqual) {
            #return Split-Path -Path $fileName -Leaf
            Write-Log -HostOnly -Verbose "(2)Returning File: $fileName"
            return $fileName
        }
        else {
            # Write-Host "Content Not Equal"
            # (Get-Content $fullFilename | ConvertFrom-Json| ConvertTo-Json -Depth 5) | out-host
            # ($config | ConvertTo-Json -Depth 5) | out-host
        }
    }
    if ($fileName.contains(":")) {
        $fileName = Split-Path -Path $fileName -Leaf
    }
    $response = Read-Single -Prompt "Save Filename" -currentValue $filename -HideHelp -Timeout 30 -useReadHost

    if ($fullFileName -and (-not $response)) {
        try {
            Write-ConfigJsonFile -Config $config -Path $fullfilename
            Write-Host "Saved to $fullfilename"
        }
        catch {
            Write-Log "Failed to save config to '$fullfilename': $_" -Failure
        }
        Write-Log -HostOnly -Verbose "(3)Returning File: $fileName -> $fullFileName"
        return $filename
    }

    if (-not [String]::IsNullOrWhiteSpace($response)) {
        $filename = Join-Path $configDir $response
    }
    else {
        $filename = Join-Path $configDir $filename
    }

    if (!$filename.ToLowerInvariant().EndsWith(".json")) {
        $filename += ".json"
    }

    $sameAsLoadedConfig = $fullFileName -and [string]::Equals(
        [System.IO.Path]::GetFullPath($filename),
        [System.IO.Path]::GetFullPath($fullFileName),
        [System.StringComparison]::OrdinalIgnoreCase)
    try {
        if ($sameAsLoadedConfig) {
            Write-ConfigJsonFile -Config $config -Path $filename
        }
        else {
            $requestedFilename = $filename
            while ($true) {
                $filename = Get-AvailableConfigFilePath -Path $requestedFilename
                try {
                    Write-ConfigJsonFile -Config $config -Path $filename -NoClobber
                    break
                }
                catch [System.IO.IOException] {
                    if (-not [System.IO.File]::Exists($filename)) {
                        throw
                    }
                }
            }
        }
        #$return.ConfigFileName = Split-Path -Path $fileName -Leaf
        Write-Host "Saved to $filename"
    }
    catch {
        Write-Log "Failed to save config to '$filename': $_" -Failure
    }
    Write-Host
    Write-Verbose "11"
    $filename = Split-Path -Path $fileName -Leaf
    Write-Log -HostOnly -Verbose "Returning File: $fileName"
    return $filename
}

$Global:SavedConfig = $null
$Global:SavedConfigFile = $null
do {
    $Global:Config = $null
    $Global:configfile = $null
    $global:StartOver = $false
    $global:GoBack = $false
    $Global:Config = Select-ConfigMenu
    $global:GenConfigQuickApplyBaselineJson = $null


    # $DeployConfig = (Test-Configuration -InputObject $Global:Config).DeployConfig

    $valid = $false
    while ($valid -eq $false) {
      

        $return.DeployNow = Select-MainMenu
       
        if ($Global:GoBack -eq $true) {
            
            Save-CurrentConfigState
            $Global:Config = Select-ConfigMenu
            Write-Host "Configuration restored to previous state."            
            $Global:GoBack = $false
            $global:SavedConfig = $null
            continue
        }

        if ($global:StartOver -eq $true) {
            Write-Host2 -ForegroundColor MediumAquamarine "Saving Configuration... use ""!"" to return."
            Save-CurrentConfigState
            Write-Host
            break
        }
        if ($return.DeployNow -is [PSCustomObject]) {
            return $return.DeployNow
        }
        $c = Test-Configuration -InputObject $Global:Config -RequireDeploymentTargets:([bool]$return.DeployNow)
        Convert-ValidationMessages -TestObject $c
        # Non-blocking informational advisories (auto-fix notices + "incomplete
        # domain" style warnings). These do NOT fail validation, so surface them
        # in yellow so the operator sees what was auto-corrected / advised.
        if ($c.InfoMessage -and $c.InfoMessage.Length -gt 0) {
            foreach ($infoMsg in (($c.InfoMessage.ToString() -split "\r\n"))) {
                if (-not [string]::IsNullOrWhiteSpace($infoMsg)) {
                    Write-Host2 -ForegroundColor Yellow "  [i] $($infoMsg.Trim())"
                    Write-Log "Deploy advisory: $($infoMsg.Trim())" -LogOnly
                }
            }
        }
        Write-Host
        Write-Verbose "12"

        if ($c.Valid) {
            $valid = $true
        }
        else {
            if ($return.DeployNow -eq $false) {
                write-host2 -ForegroundColor $Global:Common.Colors.GenConfigError1 "Configuration is not valid. Saving is not advised. Proceed with caution. Hit CTRL-C to exit.`r`n"
                Write-ValidationMessages -TestObject $c
                $valid = $true
                break
            }
            else {
                Write-Host2 -ForegroundColor $Global:Common.Colors.GenConfigError2 "Config file is not valid:`r`n"
                Write-ValidationMessages -TestObject $c
                Write-Host2 -ForegroundColor $Global:Common.Colors.GenConfigError2 "`r`nPlease fix the problem(s), or hit CTRL-C to exit."
                # Log validation failures so they appear in vmbuild.log
                $messages = $($c.Message) -split "\r\n"
                foreach ($msg in $messages.Trim()) {
                    if (-not [string]::IsNullOrWhiteSpace($msg)) {
                        Write-Log "Deploy validation failed: $msg" -Warning -LogOnly
                    }
                }
                # Carry these errors forward so they persist in the menu's
                # error box after the fast-validation pass clears and
                # repopulates $global:GenConfigErrorMessages.
                $global:PendingValidationErrors = @($global:GenConfigErrorMessages)
            }
        }

        if ($valid) {
            Show-Summary ($c.DeployConfig)
            Write-Host
            Write-verbose "13"
            if ($return.DeployNow -eq $true) {
                Write-Host2 -ForegroundColor $Global:Common.Colors.GenConfigNotice "Please close any open RDCMan sessions. Deployment will update the MemLabs.rdg file on the desktop."
            }
            Write-Host "Answering 'no' below will take you back to the previous menu to allow you to make modifications"
            $response = Read-YesOrNoWithTimeout -Prompt "Everything correct? (Y/n)" -HideHelp -timeout 180 -Default "y"
            if (-not [String]::IsNullOrWhiteSpace($response)) {
                if ($response.ToLowerInvariant() -eq "n" -or $response.ToLowerInvariant() -eq "no") {
                    $valid = $false
                }
                else {
                    break
                }
            }
            else {
                break
            }
        }
    }
} while ($null -ne $Global:SavedConfig -and (($global:StartOver -eq $true) -or ($global:GoBack -eq $true)))

$return.ConfigFileName = Save-Config $Global:Config
if (-not $return.ConfigFileName) {
    $return.DeployNow = $false
    if ($InternalUseOnly.IsPresent) { return $return }
    exit 1
}


if (-not $InternalUseOnly.IsPresent) {
    Write-Host "You may deploy this configuration by running the following command:"
    Write-Host "$($PSScriptRoot)\New-Lab.ps1 -Configuration ""$($return.ConfigFileName)"""
    Add-CmdHistory "$($PSScriptRoot)\New-Lab.ps1 -Configuration ""$($return.ConfigFileName)"""
}

#================================= NEW LAB SCENARIO ============================================
if ($InternalUseOnly.IsPresent) {
    $domainExists = Get-List -Type VM -DomainName $Global:Config.vmOptions.domainName
    if ($domainExists -and ($return.DeployNow)) {
        write-host2 -ForegroundColor $Global:Common.Colors.GenConfigNotice "This configuration will make modifications to $($Global:Config.vmOptions.DomainName)"
        Write-OrangePoint -NoIndent "Without a snapshot, if something fails it may not be possible to recover"
        $response = Read-YesOrNoWithTimeout -Prompt "Do you wish to take a Hyper-V snapshot of the domain now? (y/N)" -HideHelp -Default "n" -timeout 30
        if (-not [String]::IsNullOrWhiteSpace($response) -and $response.ToLowerInvariant() -eq "y") {
            $result = Select-StopDomain -domain $Global:Config.vmOptions.DomainName -response "C" -Sync
            $filename = $splitpath = Split-Path -Path $return.ConfigFileName -Leaf
            $comment = [System.Io.Path]::GetFileNameWithoutExtension($filename)
            if ($comment -ne $splitpath) {
                get-SnapshotDomain -domain $Global:Config.vmOptions.DomainName -comment $comment
            }
            else {
                get-SnapshotDomain -domain $Global:Config.vmOptions.DomainName
            }
            Select-StartDomain -domain $Global:Config.vmOptions.DomainName -response "C" -Sync
        }
    }
    return $return
}
