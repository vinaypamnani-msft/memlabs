# This file must be saved with UTF-8 BOM. createGuestDscZip.ps1 loads it under PS 5.1, which needs the BOM to parse Unicode.

function Get-MemLabsDomainControllerReadinessProbe {
    {
        param(
            [string]$Role,
            [string]$ExpectedDomain,
            [string]$DomainController,
            [pscredential]$Credential
        )

        $netlogonService = Get-Service -Name Netlogon -ErrorAction SilentlyContinue
        $dnsService = Get-Service -Name DNS -ErrorAction SilentlyContinue
        $ntdsService = Get-Service -Name NTDS -ErrorAction SilentlyContinue
        $dnsInstalled = $null -ne $dnsService
        $dnsRequired = $Role -eq 'DC' -or $dnsInstalled
        $netlogonState = if ($netlogonService) { "$($netlogonService.Status)" } else { 'NotInstalled' }
        $dnsState = if ($dnsService) { "$($dnsService.Status)" } else { 'NotInstalled' }
        $ntdsState = if ($ntdsService) { "$($ntdsService.Status)" } else { 'NotInstalled' }
        $servicesReady = $netlogonState -eq 'Running' -and $ntdsState -eq 'Running' -and
            (-not $dnsRequired -or $dnsState -eq 'Running')
        $requiresDirectory = -not [string]::IsNullOrWhiteSpace($ExpectedDomain)
        $directoryChecked = $false
        $directoryReady = -not $requiresDirectory
        $directoryError = $null
        $permanentFailure = $false
        if ($requiresDirectory -and $servicesReady) {
            $directoryChecked = $true
            $connection = $null
            try {
                if (-not $Credential -or [string]::IsNullOrWhiteSpace($DomainController)) {
                    $permanentFailure = $true
                    throw 'Explicit directory credentials and a selected controller are required.'
                }
                Add-Type -AssemblyName System.DirectoryServices.Protocols -ErrorAction Stop
                $connection = [DirectoryServices.Protocols.LdapConnection]::new($DomainController)
                $connection.AuthType = [DirectoryServices.Protocols.AuthType]::Negotiate
                $connection.Credential = $Credential.GetNetworkCredential()
                $connection.Timeout = [TimeSpan]::FromSeconds(10)
                $connection.SessionOptions.ProtocolVersion = 3
                $connection.SessionOptions.Signing = $true
                $connection.SessionOptions.Sealing = $true
                $connection.SessionOptions.ReferralChasing = [DirectoryServices.Protocols.ReferralChasingOptions]::None
                $connection.Bind()
                $request = [DirectoryServices.Protocols.SearchRequest]::new(
                    '', '(objectClass=*)', [DirectoryServices.Protocols.SearchScope]::Base,
                    [string[]]@('defaultNamingContext', 'dnsHostName', 'isSynchronized'))
                $reply = $connection.SendRequest($request, [TimeSpan]::FromSeconds(10))
                if ([int]$reply.ResultCode -in @(49, 50)) { $permanentFailure = $true }
                if ($reply.ResultCode -ne [DirectoryServices.Protocols.ResultCode]::Success -or
                    $reply.Entries.Count -ne 1) { throw 'RootDSE returned no unique successful directory response.' }
                $entry = $reply.Entries[0]
                foreach ($attributeName in @('defaultNamingContext', 'dnsHostName', 'isSynchronized')) {
                    if (-not $entry.Attributes[$attributeName]) { throw "RootDSE omitted $attributeName." }
                }
                $namingContext = $entry.Attributes['defaultNamingContext'].GetValues([string])[0]
                $dnsHostName = $entry.Attributes['dnsHostName'].GetValues([string])[0]
                $synchronized = $entry.Attributes['isSynchronized'].GetValues([string])[0]
                $expectedNamingContext = ($ExpectedDomain.TrimEnd('.').Split('.') |
                    ForEach-Object { "DC=$_" }) -join ','
                if ($namingContext -ine $expectedNamingContext -or
                    $dnsHostName.TrimEnd('.') -ine $DomainController.TrimEnd('.')) {
                    $permanentFailure = $true
                    throw "RootDSE identity mismatch: domain=$namingContext; controller=$dnsHostName."
                }
                $directoryReady = $synchronized -ieq 'TRUE'
                if (-not $directoryReady) { $directoryError = 'The selected directory has not completed initial synchronization.' }
            }
            catch {
                $directoryError = "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
                $cause = $_.Exception
                while ($cause) {
                    $ldapResultCode = $null
                    if ($cause.GetType().FullName -eq 'System.DirectoryServices.Protocols.LdapException') {
                        $ldapResultCode = $cause.ErrorCode
                    }
                    elseif ($cause.GetType().FullName -eq 'System.DirectoryServices.Protocols.DirectoryOperationException' -and
                        $cause.Response) { $ldapResultCode = [int]$cause.Response.ResultCode }
                    if ($ldapResultCode -in @(49, 50)) { $permanentFailure = $true }
                    $cause = $cause.InnerException
                }
            }
            finally { if ($connection) { $connection.Dispose() } }
        }

        [pscustomobject]@{
            Ready = $servicesReady -and $directoryReady
            Role = $Role
            Netlogon = $netlogonState
            DNS = $dnsState
            NTDS = $ntdsState
            DNSRequired = $dnsRequired
            DirectoryChecked = $directoryChecked
            DirectoryReady = $directoryReady
            DirectoryError = $directoryError
            PermanentFailure = $permanentFailure
        }
    }
}

function Wait-MemLabsPhase8DomainController {
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$DomainName,
        [Parameter(Mandatory)][pscredential]$Credential,
        [ValidateSet('DC', 'BDC')][string]$Role = 'DC'
    )

    $readinessProbe = Get-MemLabsDomainControllerReadinessProbe
    $controllerFqdn = if ($VmName.Contains('.')) { $VmName } else { "$VmName.$DomainName" }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $detail = 'No readiness result returned.'
    for ($attempt = 1; $attempt -le 30 -and $timer.Elapsed.TotalSeconds -lt 300; $attempt++) {
        $result = Invoke-VmCommand -VmName $VmName -VmDomainName $DomainName -ScriptBlock $readinessProbe `
            -ArgumentList @($Role, $DomainName, $controllerFqdn, $Credential) `
            -AsJob -TimeoutSeconds 30 -SessionMaxRetries 1 -SkipDomainFallback `
            -SuppressLog -DisplayName 'Phase8-DCReady'
        if ($result -and $result.ScriptBlockFailed -is [bool] -and -not $result.ScriptBlockFailed) {
            $snapshot = $result.ScriptBlockOutput
            if ($snapshot.Ready -is [bool] -and $snapshot.Ready -and
                $snapshot.DirectoryChecked -is [bool] -and $snapshot.DirectoryChecked -and
                $snapshot.DirectoryReady -is [bool] -and $snapshot.DirectoryReady) {
                Write-Log "[Phase 8] Domain controller $VmName services and authenticated RootDSE are ready: Netlogon=$($snapshot.Netlogon), NTDS=$($snapshot.NTDS), DNS=$($snapshot.DNS)." -LogOnly
                return $true
            }
            $detail = "Netlogon=$($snapshot.Netlogon), NTDS=$($snapshot.NTDS), DNS=$($snapshot.DNS), directory=$($snapshot.DirectoryReady), error=$($snapshot.DirectoryError)"
            if ($snapshot.PermanentFailure -is [bool] -and $snapshot.PermanentFailure) {
                Write-Log "[Phase 8] Domain readiness cannot be established with the selected identity/controller: $detail. No trust repair was attempted." -Failure
                return $false
            }
        }
        else {
            $detail = if ($result) {
                (@($result.ErrorDetails) + @($result.ScriptBlockOutput)) -join '; '
            } else { 'No readiness result returned.' }
        }
        Write-Log "[Phase 8] Waiting for domain controller $VmName before trust repair (attempt $attempt/30): $detail" -LogOnly
        $remaining = [int][Math]::Ceiling(300 - $timer.Elapsed.TotalSeconds)
        if ($attempt -lt 30 -and $remaining -gt 0) { Start-Sleep -Seconds ([Math]::Min(10, $remaining)) }
    }
    Write-Log "[Phase 8] Domain controller $VmName did not become ready within the bounded startup wait. No SQL-host trust or membership changes were attempted. Last state: $detail" -Failure
    return $false
}

function Get-MemLabsPhase8SqlAdminPreflightProbe {
    {
        param(
            [string]$Account,
            [pscredential]$RepairCredential,
            [string]$DomainController,
            [string]$ExpectedDomain
        )

        function Invoke-Phase8NetlogonCommand {
            param([Parameter(Mandatory)][string]$Argument)

            $process = $null
            try {
                $startInfo = [Diagnostics.ProcessStartInfo]::new()
                $startInfo.FileName = Join-Path $env:SystemRoot 'System32\nltest.exe'
                $startInfo.Arguments = $Argument
                $startInfo.UseShellExecute = $false
                $startInfo.CreateNoWindow = $true
                $startInfo.RedirectStandardOutput = $true
                $startInfo.RedirectStandardError = $true
                $process = [Diagnostics.Process]::Start($startInfo)
                if (-not $process) { throw 'nltest did not start.' }
                $stdout = $process.StandardOutput.ReadToEndAsync()
                $stderr = $process.StandardError.ReadToEndAsync()
                if (-not $process.WaitForExit(15000)) { throw 'nltest timed out after 15 seconds.' }
                [pscustomobject]@{
                    ExitCode = $process.ExitCode
                    Output = "$($stdout.Result)`n$($stderr.Result)".Trim()
                }
            }
            finally {
                if ($process) {
                    try {
                        if (-not $process.HasExited) {
                            Stop-Process -Id $process.Id -Force -ErrorAction Stop
                            if (-not $process.WaitForExit(5000)) { throw 'nltest did not exit after termination.' }
                        }
                    }
                    finally { $process.Dispose() }
                }
            }
        }

        try {
            $computer = Get-CimInstance -ClassName Win32_ComputerSystem -OperationTimeoutSec 15 -ErrorAction Stop
            if ($computer.PartOfDomain -ne $true -or $computer.Domain -ine $ExpectedDomain -or
                $null -eq $computer.DomainRole -or $computer.DomainRole -ge 4) {
                return 'error: SQL host is not a member computer in the expected domain; refusing secure-channel repair.'
            }
            $secure = Test-ComputerSecureChannel -Server $DomainController -ErrorAction Stop
            if ($secure -isnot [bool]) {
                return 'error: secure-channel test returned an invalid result; no repair or membership change was attempted.'
            }
            $note = ''
            if (-not $secure) {
                if (-not $RepairCredential) { return 'error: explicit domain repair credentials are unavailable.' }
                $repaired = Test-ComputerSecureChannel -Server $DomainController -Repair `
                    -Credential $RepairCredential -Confirm:$false -ErrorAction Stop
                if ($repaired -isnot [bool]) {
                    return 'error: secure channel repair returned an invalid result; membership was not checked or changed.'
                }
                if (-not $repaired) {
                    # Windows PowerShell resets the password on -Server, but rediscovers the channel by domain only.
                    $reset = Invoke-Phase8NetlogonCommand -Argument "/sc_reset:$ExpectedDomain\$DomainController"
                    if ($reset.ExitCode -ne 0) {
                        return "error: secure channel repair returned False; selected-DC Netlogon reset failed (DC=$DomainController, exit=$($reset.ExitCode)): $($reset.Output); membership was not checked or changed."
                    }
                }
                for ($verification = 1; $verification -le 6; $verification++) {
                    $verified = Test-ComputerSecureChannel -Server $DomainController -ErrorAction Stop
                    if ($verified -isnot [bool]) {
                        return 'error: secure-channel verification returned an invalid result; membership was not checked or changed.'
                    }
                    if ($verified) { break }
                    if ($verification -lt 6) { Start-Sleep -Seconds 5 }
                }
                if (-not $verified) {
                    $status = Invoke-Phase8NetlogonCommand -Argument "/sc_query:$ExpectedDomain"
                    return "error: secure channel repair did not pass independent verification after 6 samples (repair=$repaired, DC=$DomainController); nltest /sc_query exit=$($status.ExitCode): $($status.Output); membership was not checked or changed."
                }
                $note = if ($repaired) { ' (secure channel repaired and verified)' }
                    else { " (secure channel repaired and verified after selected-DC Netlogon reset against $DomainController)" }
            }
            $groups = @(Get-CimInstance -ClassName Win32_Group -Filter 'LocalAccount = True AND SID = "S-1-5-32-544"' -ErrorAction Stop)
            if ($groups.Count -ne 1 -or [string]::IsNullOrWhiteSpace("$($groups[0].Name)")) {
                return 'error: could not resolve one local Administrators group by SID.'
            }
            $grpName = $groups[0].Name
            $g = [ADSI]"WinNT://$env:COMPUTERNAME/$grpName,group"
            $parts = $Account.Split('\')
            $path = "WinNT://$($parts[0])/$($parts[1])"
            if ($g.IsMember($path)) { return "already-member$note" }
            $g.Add($path)
            if ($g.IsMember($path)) { return "added$note" }
            return "error: Add returned success but IsMember still false$note"
        }
        catch { return "error: $($_.Exception.Message)" }
    }
}

function Test-MemLabsIncludeHiddenVmForPhase {
    param(
        [object] $Vm,
        [int] $Phase
    )

    if (-not $Vm.hidden) { return $true }
    if ($Phase -in @(1, 10)) { return $false }
    if ($Vm.ExistingVM -eq $true -or $Vm.pkiReconfigure -eq $true) { return $true }
    if ($Phase -eq 11 -and ($Vm.osdValidate -eq $true -or $Vm.phase11Validate -eq $true)) { return $true }
    return $Phase -in @(8, 11) -and $Vm.cmOptionsChanged -eq $true
}

function Get-MemLabsExistingClientPushPlan {
    param([Parameter(Mandatory)]$DeployConfig)

    if (@($DeployConfig.virtualMachines | Where-Object { $_.role -eq 'Primary' -and (Test-MemLabsContextOnlyVM -VM $_) }).Count -eq 0) { return }
    $targets = @($DeployConfig.virtualMachines | Where-Object {
            $null -ne $_ -and (-not $_.hidden -or $_.ExistingVM -eq $true) -and
            $_.role -in @('DomainMember', 'Primary', 'CAS', 'Secondary', 'SiteSystem', 'PassiveSite') -and
            (Test-PushClientRequested -VM $_)
        })
    $sites = @($DeployConfig.virtualMachines | Where-Object { $_.role -in @('Primary', 'Secondary') })
    foreach ($target in $targets) {
        $siteCode = "$($target.pushClient)"
        if ($target.pushClient -eq $true) {
            $primaries = @($sites | Where-Object { $_.role -eq 'Primary' })
            if ($primaries.Count -ne 1) { throw "Client push for '$($target.vmName)' has no unambiguous owning site." }
            $siteCode = "$($primaries[0].siteCode)"
        }
        $owners = @($sites | Where-Object { "$($_.siteCode)" -eq $siteCode })
        if ($owners.Count -eq 1 -and $owners[0].role -eq 'Secondary') {
            $siteCode = "$($owners[0].parentSiteCode)"
            $owners = @($sites | Where-Object { $_.role -eq 'Primary' -and "$($_.siteCode)" -eq $siteCode })
        }
        if ($owners.Count -ne 1) { throw "Client push for '$($target.vmName)' cannot resolve exactly one owner for site '$siteCode'." }
        if (-not (Test-MemLabsContextOnlyVM -VM $owners[0])) { continue }
        [pscustomobject]@{ OwnerVMName = $owners[0].vmName; SiteCode = $siteCode; ClientVMName = $target.vmName }
    }
}

function Select-MemLabsPhaseConfigurationData {
    param($ConfigurationData, [Parameter(Mandatory)]$DeployConfig, [int]$Phase)

    if (-not $ConfigurationData -or $ConfigurationData.AllNodes.NodeName -contains 'LOCALHOST') { return $ConfigurationData }
    $nodes = @($ConfigurationData.AllNodes | Where-Object {
            $nodeName = "$($_.NodeName)"
            if ($nodeName -eq '*') { return $true }
            $nodeVms = @($DeployConfig.virtualMachines | Where-Object {
                    $nodeDomain = if ($_.domain) { $_.domain } else { $DeployConfig.vmOptions.domainName }
                    $_.vmName -eq $nodeName -or "$($_.vmName).$nodeDomain" -eq $nodeName
                })
            if ($nodeVms.Count -ne 1) { return $true }
            $selected = Test-MemLabsIncludeHiddenVmForPhase -Vm $nodeVms[0] -Phase $Phase
            if (-not $selected) {
                Write-Log "[Phase $Phase] $nodeName is dependency context, not a configuration target; preserving its existing state." -LogOnly
            }
            return $selected
        })
    if (@($nodes | Where-Object { $_.NodeName -ne '*' }).Count -eq 0) { return }
    $ConfigurationData.AllNodes = $nodes
    return $ConfigurationData
}

function Assert-MemLabsExistingDeploymentDependencies {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$DeployConfig, [switch]$WhatIf)

    if (-not (Test-MemLabsPreserveExistingHierarchy -DeployConfig $DeployConfig)) { return }
    $targets = @($DeployConfig.virtualMachines | Where-Object { -not $_.hidden -or $_.ExistingVM -eq $true })
    $contextVms = @($DeployConfig.virtualMachines | Where-Object { Test-MemLabsContextOnlyVM -VM $_ })
    $required = @{}
    foreach ($action in @(Get-MemLabsExistingHierarchyActions -DeployConfig $DeployConfig)) {
        $required[$action.OwnerVMName] = "$($action.Kind) only for $(@($action.TargetVMNames) -join ', ')"
    }
    if ($DeployConfig.parameters.ExistingDCName -and @($targets | Where-Object {
                $_.role -notin @('DC', 'WorkgroupMember', 'InternetClient', 'AADClient', 'OSDClient', 'StandaloneRootCA', 'Proxy', 'DHCPRelay') -and
                -not ($_.osFamily -eq 'Linux' -and $_.joinDomain -eq $false)
            }).Count -gt 0) {
        $required["$($DeployConfig.parameters.ExistingDCName)"] = 'domain join/authentication for requested VMs'
    }
    foreach ($target in $targets) {
        foreach ($property in @('remoteSQLVM', 'OtherNode', 'fileServerVM', 'remoteContentLibVM', 'pullDPSourceDP')) {
            if ($target.$property) { $required["$($target.$property)"] = "$property required by $($target.vmName)" }
        }
    }
    foreach ($vm in $contextVms) {
        $reason = $required["$($vm.vmName)"]
        if (-not $reason) {
            Write-Log "[Deployment intent] $($vm.vmName): context only; not a deployment, maintenance, validation, or repair target." -LogOnly
            continue
        }
        Write-Log "[Deployment intent] $($vm.vmName): observe existing prerequisite only ($reason); no automatic repair."
        if ($WhatIf) { continue }
        $live = Get-VM -Name $vm.vmName -ErrorAction Stop
        if ("$($live.State)" -ne 'Running') {
            throw "'$($vm.vmName)' is '$($live.State)' and is required for $reason. Start or repair it explicitly; the deployment will not change its power state."
        }
        if ($vm.role -in @('DC', 'BDC')) {
            $probe = Invoke-VmCommand -VmName $vm.vmName -VmDomainName $DeployConfig.vmOptions.domainName `
                -ScriptBlock (Get-MemLabsDomainControllerReadinessProbe) -ArgumentList @($vm.role) `
                -AsJob -TimeoutSeconds 60 -SessionMaxRetries 1 -RebootIfUnresponsive:$false -SuppressLog
            $state = @($probe.ScriptBlockOutput | Where-Object { $_.PSObject.Properties['Ready'] })
            if (-not $probe -or $probe.ScriptBlockFailed -or $state.Count -ne 1 -or $state[0].Ready -ne $true) {
                throw "'$($vm.vmName)' cannot provide existing AD DS/DNS/Netlogon needed for $reason. Its services, configuration, and power state were left unchanged. State: $($state | ConvertTo-Json -Compress). $($probe.ErrorDetails)"
            }
        }
    }
}

function Invoke-MemLabsExistingClientPush {
    param([Parameter(Mandatory)]$DeployConfig, [string[]]$OnlyVMs, [string[]]$OnlyClients)

    $plan = @(Get-MemLabsExistingClientPushPlan -DeployConfig $DeployConfig)
    if ($PSBoundParameters.ContainsKey('OnlyVMs')) {
        $plan = @($plan | Where-Object { $_.OwnerVMName -in $OnlyVMs })
    }
    if ($PSBoundParameters.ContainsKey('OnlyClients')) {
        $plan = @($plan | Where-Object { $_.ClientVMName -in $OnlyClients })
        if ((@($plan.ClientVMName | Sort-Object -Unique) -join ',') -ne (@($OnlyClients | Sort-Object -Unique) -join ',')) {
            throw 'The requested client-push action does not match the authorized owner/client deployment plan.'
        }
    }
    foreach ($ownerGroup in @($plan | Group-Object OwnerVMName)) {
        $requests = @($ownerGroup.Group)
        $siteCodes = @($requests.SiteCode | Select-Object -Unique)
        if ($siteCodes.Count -ne 1) { throw "Existing client-push owner '$($ownerGroup.Name)' has conflicting site codes." }
        $clientNames = @($requests.ClientVMName | Select-Object -Unique)
        $ownerVm = @($DeployConfig.virtualMachines | Where-Object { $_.vmName -eq $ownerGroup.Name })[0]
        $ownerDomain = if ($ownerVm.domain) { $ownerVm.domain } else { $DeployConfig.vmOptions.domainName }
        $ownerAdmin = if ($ownerVm.adminName) { $ownerVm.adminName } else { $DeployConfig.vmOptions.adminName }
        $liveOwner = Get-VM -Name $ownerGroup.Name -ErrorAction Stop
        if ("$($liveOwner.State)" -ne 'Running') {
            throw "Existing client-push owner '$($ownerGroup.Name)' is '$($liveOwner.State)'; start or repair it explicitly. Its power state was left unchanged."
        }
        Write-Log "[Deployment intent] $($ownerGroup.Name): submit client push only for $($clientNames -join ', '); no site configuration or recovery."
        $result = Invoke-VmCommand -VmName $ownerGroup.Name -VmDomainName $ownerDomain `
            -VmDomainAccount $ownerAdmin -RequireDomainIdentity -AsJob -TimeoutSeconds 180 -SessionMaxRetries 1 -RebootIfUnresponsive:$false -FailOnRemoteError -ScriptBlock {
            param([string]$ExpectedSiteCode, [string[]]$ClientNames, [string]$ConnectionScriptText)
            $ErrorActionPreference = 'Stop'
            . ([scriptblock]::Create($ConnectionScriptText)) $ExpectedSiteCode
            $pushSetup = @(Get-CMClientPushInstallation -SiteCode $siteCode -ErrorAction Stop)
            if ($pushSetup.Count -ne 1) { throw 'Existing client-push configuration is missing or ambiguous; no account or site settings were changed.' }
            $resolved = @(
                foreach ($client in $ClientNames) {
                    $devices = @(Get-CMDevice -Name $client -ErrorAction Stop | Where-Object { $_.Name -ieq $client })
                    $resourceId = 0
                    if ($devices.Count -ne 1 -or
                        -not [int]::TryParse("$($devices[0].ResourceID)", [ref]$resourceId) -or $resourceId -le 0) {
                        throw "Client '$client' is not uniquely discovered/visible in the existing site. Resolve discovery explicitly; no discovery, cleanup, or site repair was triggered."
                    }
                    [pscustomobject]@{ Client = $client; ResourceID = "$resourceId" }
                }
            )
            foreach ($request in $resolved) {
                Install-CMClient -DeviceId $request.ResourceID -SiteCode $siteCode -ErrorAction Stop | Out-Null
            }
            [pscustomobject]@{ Status = 'Submitted'; SiteCode = $siteCode; Clients = @($resolved.Client) }
        } -ArgumentList @($siteCodes[0], $clientNames, (Get-MemLabsExistingSiteConnectionScript).ToString())
        $receipts = @($result.ScriptBlockOutput | Where-Object { $_.Status -eq 'Submitted' })
        if (-not $result -or $result.ScriptBlockFailed -or $receipts.Count -ne 1 -or
            $receipts[0].SiteCode -ne $siteCodes[0] -or
            (@($receipts[0].Clients | Sort-Object) -join ',') -ne (@($clientNames | Sort-Object) -join ',')) {
            throw "Existing client-push prerequisite/request failed on '$($ownerGroup.Name)'; no general hierarchy repair was attempted. $($result.ScriptBlockOutput) $($result.ErrorDetails)"
        }
    }
}

function Get-MemLabsExistingSiteConnectionScript {
    {
        param([string]$ExpectedSiteCode)
        $siteCode = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -Name 'Site Code'
        if ($siteCode -ne $ExpectedSiteCode) { throw "Existing site identity '$siteCode' does not match required site '$ExpectedSiteCode'." }
        if ((Get-Service -Name SMS_EXECUTIVE -ErrorAction Stop).Status -ne 'Running') {
            throw 'Existing SMS_EXECUTIVE is not running. The requested action is blocked; no service recovery was attempted.'
        }
        $consoleKey = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\ConfigMgr10\Setup'
        if (-not (Test-Path -LiteralPath $consoleKey)) { $consoleKey = 'HKLM:\SOFTWARE\Microsoft\ConfigMgr10\Setup' }
        $installation = Get-ItemPropertyValue -Path $consoleKey -Name 'UI Installation Directory'
        $modulePath = Join-Path $installation 'bin\ConfigurationManager.psd1'
        if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
            throw "Existing ConfigMgr console module is missing at '$modulePath'; it will not be installed automatically."
        }
        if (Get-Command -Name Initialize-CMConsoleAssemblyResolver -CommandType Function -ErrorAction SilentlyContinue) {
            $null = Initialize-CMConsoleAssemblyResolver -ModulePath $modulePath
        }
        Import-Module -Name $modulePath -ErrorAction Stop
        $providers = @(Get-WmiObject -Namespace 'root\SMS' -Class SMS_ProviderLocation -ErrorAction Stop |
            Where-Object { $_.ProviderForLocalSite -eq $true -and $_.SiteCode -eq $siteCode -and $_.Machine })
        $drive = Get-PSDrive -Name $siteCode -PSProvider CMSite -ErrorAction SilentlyContinue
        if ($drive) {
            $driveRoot = "$($drive.Root)".TrimStart('\').TrimEnd('.')
            $matchingProviders = @($providers | Where-Object {
                    $machine = "$($_.Machine)".TrimStart('\').TrimEnd('.')
                    $machine -eq $driveRoot -or (($machine -notlike '*.*' -or $driveRoot -notlike '*.*') -and
                        ($machine -split '\.')[0] -eq ($driveRoot -split '\.')[0])
                })
            if (-not $driveRoot -or $matchingProviders.Count -ne 1) {
                throw 'Existing CMSite drive does not identify a verified provider for this site; it was not repointed or repaired.'
            }
        }
        else {
            if ($providers.Count -ne 1) { throw 'Existing SMS Provider cannot be resolved uniquely; no provider recovery was attempted.' }
            $null = New-PSDrive -Name $siteCode -PSProvider CMSite -Root $providers[0].Machine -ErrorAction Stop
        }
        Set-Location "$($siteCode):"
    }
}

function Sync-MemLabsRequestedDhcpRelays {
    param([Parameter(Mandatory)]$DeployConfig, [string[]]$OnlyVMs)

    $relays = @(Get-MemLabsRequestedDeploymentVMs -DeployConfig $DeployConfig | Where-Object { $_.role -eq 'DHCPRelay' -and (-not $OnlyVMs -or $_.vmName -in $OnlyVMs) })
    if ($relays.Count -eq 0) { return }
    $names = @($relays.vmName)
    $networks = @($DeployConfig.osdPxePaths | Where-Object { $_.relayVM -in $names } | ForEach-Object { $_.clientNetwork })
    $paths = @(Get-OsdPxePaths -Config $DeployConfig | Where-Object { $_.relayVM -in $names -or $_.clientNetwork -in $networks })
    $projection = $DeployConfig.PSObject.Copy()
    $projection.virtualMachines = @($DeployConfig.virtualMachines | Where-Object { $_.role -ne 'DHCPRelay' -or $_.vmName -in $names })
    $projection | Add-Member -NotePropertyName osdPxePaths -NotePropertyValue $paths -Force
    Write-Log "[Deployment intent] Configure requested relay(s) only: $($names -join ', '); existing relays are read-only prerequisites."
    if (-not (Sync-LinuxDhcpRelay -DeployConfig $projection -Paths $paths)) { throw "Requested relay configuration failed for $($names -join ', ')." }
}

function Get-MemLabsRequestedDirectoryBindingPlan {
    param([Parameter(Mandatory)]$DeployConfig)

    $newTargets = @(Get-MemLabsRequestedDeploymentVMs -DeployConfig $DeployConfig | Where-Object { -not $_.hidden -and $_.ExistingVM -ne $true })
    $bindings = @(
        foreach ($vm in $newTargets) {
            $siteServer = $vm.role -in @('Primary', 'CAS', 'Secondary', 'PassiveSite')
            $options = if ($vm.cmOptions) { $vm.cmOptions } else { $DeployConfig.cmOptions }
            $iis = $options.UsePKI -eq $true -and ($siteServer -or $vm.installDP -or $vm.installMP -or $vm.installSUP -or $vm.installRP)
            if (-not $siteServer -and -not $iis) { continue }
            $domain = if ($vm.domain) { "$($vm.domain)" } else { "$($DeployConfig.vmOptions.domainName)" }
            [pscustomobject]@{ VMName = "$($vm.vmName)"; Domain = $domain; SiteServer = $siteServer; IIS = [bool]$iis }
        }
    )
    foreach ($group in @($bindings | Group-Object Domain)) {
        $dcs = @($DeployConfig.virtualMachines | Where-Object {
                $_.role -in @('DC', 'OtherDC') -and
                $(if ($_.domain) { $_.domain } else { $DeployConfig.vmOptions.domainName }) -eq $group.Name
            })
        if ($dcs.Count -ne 1) { throw "Required directory bindings for '$($group.Name)' have no unique declared DC." }
        if (-not (Test-MemLabsContextOnlyVM -VM $dcs[0])) { continue }
        $existingSites = @($DeployConfig.virtualMachines | Where-Object {
                $_.role -in @('Primary', 'CAS', 'Secondary', 'PassiveSite') -and ($_.hidden -or $_.ExistingVM -eq $true) -and
                $(if ($_.domain) { $_.domain } else { $DeployConfig.vmOptions.domainName }) -eq $group.Name
            })
        [pscustomobject]@{
            OwnerVMName = "$($dcs[0].vmName)"; Domain = $group.Name
            AdminName = $(if ($dcs[0].adminName) { $dcs[0].adminName } else { $DeployConfig.vmOptions.adminName })
            Bindings = @($group.Group)
            NewHierarchy = $existingSites.Count -eq 0 -and @($group.Group | Where-Object SiteServer).Count -gt 0
        }
    }
}

function Invoke-MemLabsRequestedDirectoryBindings {
    param([Parameter(Mandatory)]$DeployConfig)

    foreach ($plan in @(Get-MemLabsRequestedDirectoryBindingPlan -DeployConfig $DeployConfig)) {
        Write-Log "[Deployment intent] $($plan.OwnerVMName): authorize only requested new computer bindings; no existing AD/PKI policy or membership repair."
        $result = Invoke-VmCommand -VmName $plan.OwnerVMName -VmDomainName $plan.Domain -VmDomainAccount $plan.AdminName `
            -RequireDomainIdentity -AsJob -TimeoutSeconds 180 -SessionMaxRetries 1 -RebootIfUnresponsive:$false -FailOnRemoteError -ScriptBlock {
            param([string]$BindingsJson, [string]$Domain, [bool]$NewHierarchy)
            $ErrorActionPreference = 'Stop'
            Import-Module ActiveDirectory -ErrorAction Stop
            $bindings = ConvertFrom-Json -InputObject $BindingsJson
            $bindings = @($bindings)
            $groups = @{}
            $groupNames = @()
            if (@($bindings | Where-Object SiteServer).Count) { $groupNames += 'ConfigMgr Site Servers' }
            if (@($bindings | Where-Object IIS).Count) { $groupNames += 'ConfigMgr IIS Servers' }
            foreach ($name in $groupNames) {
                try { $group = Get-ADGroup -Identity $name -ErrorAction Stop }
                catch {
                    if (-not $NewHierarchy -or $_.CategoryInfo.Category -ne 'ObjectNotFound') { throw }
                    $group = New-ADGroup -Name $name -GroupScope Global -GroupCategory Security -PassThru -ErrorAction Stop
                }
                if ($group.GroupCategory -ne 'Security' -or -not $group.SID) { throw "Required existing group '$name' has invalid security identity; it was not repaired." }
                $groups[$name] = $group
            }
            $containerPath = $null
            $acl = $null
            if (@($bindings | Where-Object SiteServer).Count) {
                $root = (Get-ADRootDSE -ErrorAction Stop).defaultNamingContext
                $dn = "CN=System Management,CN=System,$root"
                try { $container = Get-ADObject -Identity $dn -ErrorAction Stop }
                catch {
                    if (-not $NewHierarchy -or $_.CategoryInfo.Category -ne 'ObjectNotFound') { throw }
                    $container = New-ADObject -Type Container -Name 'System Management' -Path "CN=System,$root" -PassThru -ErrorAction Stop
                }
                if ($container.ObjectClass -ne 'container') { throw 'Existing System Management identity is not a container; it was not replaced.' }
                $containerPath = "AD:\$dn"
                $acl = Get-Acl -LiteralPath $containerPath -ErrorAction Stop
            }
            $computers = @{}
            foreach ($binding in $bindings) {
                $computer = Get-ADComputer -Identity $binding.VMName -Properties DNSHostName, tokenGroups -ErrorAction Stop
                if (-not $computer.SID -or $computer.DNSHostName -ne "$($binding.VMName).$Domain") {
                    throw "Requested new computer '$($binding.VMName)' has not proved its domain identity."
                }
                $computers[$binding.VMName] = $computer
                if ($binding.SiteServer) {
                    $sids = @("$($computer.SID)", 'S-1-1-0', 'S-1-5-11', "$($groups['ConfigMgr Site Servers'].SID)")
                    foreach ($token in @($computer.tokenGroups | Where-Object { $null -ne $_ })) {
                        $sids += [Security.Principal.SecurityIdentifier]::new([byte[]]$token, 0).Value
                    }
                    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
                    if (@($rules | Where-Object { "$($_.IdentityReference)" -in $sids -and $_.AccessControlType -eq 'Deny' }).Count) {
                        throw "Existing System Management deny policy blocks '$($binding.VMName)'; it was not changed."
                    }
                }
            }
            $aclChanged = $false
            foreach ($binding in $bindings) {
                $computer = $computers[$binding.VMName]
                foreach ($name in @($groupNames | Where-Object {
                            ($_ -eq 'ConfigMgr Site Servers' -and $binding.SiteServer) -or ($_ -eq 'ConfigMgr IIS Servers' -and $binding.IIS)
                        })) {
                    $members = @(Get-ADGroupMember -Identity $groups[$name].DistinguishedName -Recursive -ErrorAction Stop)
                    if (@($members | Where-Object { "$($_.SID)" -eq "$($computer.SID)" }).Count -eq 0) {
                        Add-ADGroupMember -Identity $groups[$name].DistinguishedName -Members $computer.DistinguishedName -ErrorAction Stop
                        if (@(Get-ADGroupMember -Identity $groups[$name].DistinguishedName -Recursive -ErrorAction Stop |
                                Where-Object { "$($_.SID)" -eq "$($computer.SID)" }).Count -ne 1) {
                            throw "New requested group binding for '$($binding.VMName)' could not be verified."
                        }
                    }
                }
                if ($binding.SiteServer) {
                    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
                    $granted = @($rules | Where-Object {
                            "$($_.IdentityReference)" -eq "$($computer.SID)" -and $_.AccessControlType -eq 'Allow' -and
                            ($_.ActiveDirectoryRights -band [DirectoryServices.ActiveDirectoryRights]::GenericAll) -eq [DirectoryServices.ActiveDirectoryRights]::GenericAll -and
                            $_.InheritanceType -eq [DirectoryServices.ActiveDirectorySecurityInheritance]::All -and
                            $_.ObjectType -eq [guid]::Empty -and $_.InheritedObjectType -eq [guid]::Empty -and
                            $_.PropagationFlags -eq [Security.AccessControl.PropagationFlags]::None
                        }).Count -gt 0
                    if (-not $granted) {
                        $rule = [DirectoryServices.ActiveDirectoryAccessRule]::new($computer.SID,
                            [DirectoryServices.ActiveDirectoryRights]::GenericAll, [Security.AccessControl.AccessControlType]::Allow,
                            [guid]::Empty, [DirectoryServices.ActiveDirectorySecurityInheritance]::All, [guid]::Empty)
                        $acl.AddAccessRule($rule)
                        $aclChanged = $true
                    }
                }
            }
            if ($aclChanged) {
                Set-Acl -LiteralPath $containerPath -AclObject $acl -ErrorAction Stop
                $verified = Get-Acl -LiteralPath $containerPath -ErrorAction Stop
                foreach ($binding in @($bindings | Where-Object SiteServer)) {
                    if (@($verified.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object {
                                "$($_.IdentityReference)" -eq "$($computers[$binding.VMName].SID)" -and $_.AccessControlType -eq 'Allow' -and
                                ($_.ActiveDirectoryRights -band [DirectoryServices.ActiveDirectoryRights]::GenericAll) -eq [DirectoryServices.ActiveDirectoryRights]::GenericAll -and
                                $_.InheritanceType -eq [DirectoryServices.ActiveDirectorySecurityInheritance]::All -and
                                $_.ObjectType -eq [guid]::Empty -and $_.InheritedObjectType -eq [guid]::Empty -and
                                $_.PropagationFlags -eq [Security.AccessControl.PropagationFlags]::None
                            }).Count -eq 0) { throw "New System Management binding for '$($binding.VMName)' could not be verified." }
                }
            }
            'READY'
        } -ArgumentList @((ConvertTo-Json -InputObject @($plan.Bindings) -Depth 8 -Compress), $plan.Domain, $plan.NewHierarchy)
        if (-not $result -or $result.ScriptBlockFailed -or @($result.ScriptBlockOutput).Count -ne 1 -or $result.ScriptBlockOutput -ne 'READY') {
            throw "Requested directory bindings on '$($plan.OwnerVMName)' failed; no baseline repair was attempted. $($result.ErrorDetails)"
        }
    }
}

function Assert-MemLabsExistingSqlPrerequisite {
    param([Parameter(Mandatory)]$VM, [Parameter(Mandatory)][string]$Domain,
        [Parameter(Mandatory)][string]$Account, [switch]$ProvisionNewSiteAccount)

    $live = Get-VM -Name $VM.vmName -ErrorAction Stop
    if ("$($live.State)" -ne 'Running') { throw "Existing SQL dependency '$($VM.vmName)' is not running; it will not be started or repaired." }
    $instance = if ($VM.sqlInstanceName) { "$($VM.sqlInstanceName)" } else { 'MSSQLSERVER' }
    $serviceName = if ($instance -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { 'MSSQL$' + $instance }
    $result = Invoke-VmCommand -VmName $VM.vmName -VmDomainName $Domain -RequireDomainIdentity -AsJob -TimeoutSeconds 60 `
        -SessionMaxRetries 1 -RebootIfUnresponsive:$false -FailOnRemoteError -SuppressLog -ScriptBlock {
        param([string]$SqlService, [string]$Account, [bool]$ProvisionNewSiteAccount)
        $ErrorActionPreference = 'Stop'
        if ((Get-Service -Name $SqlService -ErrorAction Stop).Status -ne 'Running') {
            throw "Required existing SQL service '$SqlService' is not running."
        }
        if (-not (Test-ComputerSecureChannel -ErrorAction Stop)) { throw 'Existing SQL domain trust is broken.' }
        $sid = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
        $groupName = ($sid.Translate([Security.Principal.NTAccount]).Value -split '\\')[-1]
        $group = [ADSI]("WinNT://$env:COMPUTERNAME/$groupName,group")
        $expectedPath = 'WinNT://' + ($Account -replace '\\', '/')
        $members = @($group.psbase.Invoke('Members') | ForEach-Object {
                $_.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $_, $null)
            })
        if ($expectedPath -notin $members) {
            if (-not $ProvisionNewSiteAccount) {
                throw "Required existing site-server account '$Account' is missing; existing SQL group membership was not repaired."
            }
            $group.Add($expectedPath)
            $members = @($group.psbase.Invoke('Members') | ForEach-Object {
                    $_.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $_, $null)
                })
            if ($expectedPath -notin $members) { throw "New requested site-server account '$Account' could not be verified after its scoped authorization." }
        }
        'READY'
    } -ArgumentList @($serviceName, $Account, [bool]$ProvisionNewSiteAccount)
    if (-not $result -or $result.ScriptBlockFailed -or @($result.ScriptBlockOutput).Count -ne 1 -or $result.ScriptBlockOutput -ne 'READY') {
        $authorization = if ($ProvisionNewSiteAccount) { 'Only the requested new-site account authorization may have been added.' } else { 'Existing group membership was left unchanged.' }
        throw "Existing SQL prerequisite '$($VM.vmName)' for '$Account' is blocked. No service or trust repair was attempted. $authorization $($result.ScriptBlockOutput) $($result.ErrorDetails)"
    }
}

function Get-CriticalVMs {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true, HelpMessage = "Domain To Stop")]
        [string] $domain,
        [Parameter(Mandatory = $false, HelpMessage = "VMs to bucketize, names only")]
        [object] $vmNames = $null,
        [Parameter(Mandatory = $false, HelpMessage = "Use an existing domain inventory instead of refreshing Hyper-V")]
        [object[]] $InputVMs
    )

    $return = [pscustomObject]@{
        DC      = @()
        FS      = @()
        SQL     = @()
        CAS     = @()
        PRI     = @()
        ALLCRIT = @()
        NONCRIT = @()
    }

    $allvms = @()
    if ($PSBoundParameters.ContainsKey('InputVMs')) {
        $allvms += $InputVMs | Where-Object { $_.domain -eq $domain }
    }
    elseif ($vmNames) {
        write-log -LogOnly "[Get-CriticalVMs] Requested $vmNames"
        $allvms += get-list -type vm -SmartUpdate
    }
    else {
        $allvms += get-list -type vm -DomainName $domain -SmartUpdate
    }

    $vms = @()
    if ($vmNames) {
        $vms += $allvms | Where-Object { $_.vmName -in $vmNames }
        write-log -verbose "[Get-CriticalVMs] Adding $($vms.VmName)"
    }
    else {
        $vms += $allvms
    }

    $vms = $vms | Where-Object { $_.Role -ne "StandaloneRootCA" }

    $return.dc += $vms | Where-Object { $_.Role -in "DC", "BDC" }
    $return.ALLCRIT += $vms | Where-Object { $_.Role -in "DC", "BDC" }
    $vms = $vms | Where-Object { $_.Role -notin "DC", "BDC" }

    $fileServerNames = @()
    $fileServerNames += ($vms | Where-Object { $_.remoteContentLibVM }).remoteContentLibVM
    $fileServerNames += ($vms | Where-Object { $_.fileServerVM }).fileServerVM
    $fileServerNames += ($vms | Where-Object { $_.patchMyPCFileServer }).patchMyPCFileServer
    $fileServerNames = $fileServerNames | Select-Object -Unique

    $sqlServerNames = ($vms | Where-Object { $_.remoteSQLVM }).remoteSQLVM | Select-Object -Unique

    foreach ($sqlName in $sqlServerNames) {
        $thisSql = $vms | Where-Object { $_.vmName -eq $sqlName }
        $vms = $vms | Where-Object { $_.vmName -ne $sqlName }
        $return.SQL += $thisSql
        $return.ALLCRIT += $thisSql
        if ($thisSql.OtherNode) {
            $return.SQL += $vms | Where-Object { $_.vmName -eq $thisSql.OtherNode }
            $return.ALLCRIT += $vms | Where-Object { $_.vmName -eq $thisSql.OtherNode }
            $vms = $vms | Where-Object { $_.vmName -ne $thisSql.OtherNode }
        }
    }

    foreach ($fsName in $fileServerNames) {
        $thisfs = $vms | Where-Object { $_.vmName -eq $fsName }
        $vms = $vms | Where-Object { $_.vmName -ne $fsName }
        $return.FS += $thisfs
        $return.ALLCRIT += $thisfs
    }

    $return.CAS += $vms | Where-Object { $_.Role -eq "CAS" }
    $return.ALLCRIT += $vms | Where-Object { $_.Role -eq "CAS" }
    $vms = $vms | Where-Object { $_.Role -ne "CAS" }
    $return.PRI += $vms | Where-Object { $_.Role -eq "Primary" }
    $return.ALLCRIT += $vms | Where-Object { $_.Role -eq "Primary" }
    $vms = $vms | Where-Object { $_.Role -ne "Primary" }
    $return.NONCRIT += $vms

    return $return
}

Function Show-StatusEraseLine {
    param (
        [Parameter(Mandatory = $true, HelpMessage = "role")]
        [string] $data,
        [Parameter(Mandatory = $false, HelpMessage = "role")]
        [switch] $indent
    )
    if ($indent) {
        Write-Host "  " -NoNewline
    }
    Write-Host $data -NoNewline
    Write-Host "`r" -NoNewline
}

function Invoke-SmartStartVMs {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true, HelpMessage = "VMs To Start, from Get-CriticalVMs")]
        [psCustomObject] $CritList,
        [Parameter(Mandatory = $false, HelpMessage = "Critical Only")]
        [switch] $CriticalOnly = $false,
        [Parameter(Mandatory = $false, HelpMessage = "Non Critical Only")]
        [switch] $NonCriticalOnly = $false,
        [Parameter(Mandatory = $false, HelpMessage = "quiet mode")]
        [bool] $quiet = $false
    )
    $waitSecondsDC = 20
    $waitSeconds = 10

    function invoke-StartVM {
        param(
            [object] $vm,
            [bool] $quiet,
            [int] $wait = 0
        )

        $worked = $true
        $returnWait = $null
        if ($vm.State -ne "Running") {
            if (-not $quiet ) { Show-StatusEraseLine "$($vm.Role) [$($vm.vmName)] state is [$($vm.State)]. Starting VM" -indent }
            $worked = start-vm2 $vm.vmName -PassThru
            if (-not $quiet) {
                if ($worked) {
                    if ($wait -ne 0) {
                        Write-GreenCheck "VM [$($vm.vmName)] has been started. Waiting $wait Seconds.                                                                "
                        $returnWait = $wait
                    }
                    else {
                        Write-GreenCheck "VM [$($vm.vmName)] has been started.                                                                 "
                    }
                }
                else {
                    Write-Redx "VM [$($vm.vmName)] could not be started."
                }
            }
        }
        if (-not $worked) {
            if ($quiet) {
                Write-Log -Failure "Failed to start $($vm.vmName)" -LogOnly
            }
            else {
                Write-Log -Failure "Failed to start $($vm.vmName)"
            }
        }
        if ($returnWait) {
            return $returnWait
        }
        else {
            return $worked
        }
    }

    $worked = $true
    $failures = 0
    if ($NonCriticalOnly) {
        foreach ($vm in $CritList.NONCRIT) {
            $worked = invoke-StartVM -vm $vm -quiet:$quiet
            if (-not $worked) {
                $failures++
            }
            if ($worked -is [int]) {
                $sleepSecs = $worked
            }
        }
        return $failures
    }

    $sleepSecs = $null
    if ($CritList.DC) {
        foreach ($dc in $CritList.DC) {
            $worked = invoke-StartVM -vm $dc -quiet:$quiet -wait $waitSecondsDC
            if (-not $worked) {
                $failures++
            }
            elseif ($worked -is [int]) {
                $sleepSecs = $worked
            }
        }
        if ($sleepSecs) { start-Sleep -Seconds $sleepSecs }
    }
    $sleepSecs = $null
    if ($CritList.FS) {
        foreach ($fs in $CritList.FS) {
            $worked = invoke-StartVM -vm $fs -quiet:$quiet -wait $waitSeconds
            if (-not $worked) {
                $failures++
            }
            elseif ($worked -is [int]) {
                $sleepSecs = $worked
            }
        }
        if ($sleepSecs) { start-Sleep -Seconds $sleepSecs }
    }
    $sleepSecs = $null
    if ($CritList.SQL) {
        foreach ($sql in $CritList.SQL) {
            $worked = invoke-StartVM -vm $sql -quiet:$quiet -wait $waitSeconds
            if (-not $worked) {
                $failures++
            }
            elseif ($worked -is [int]) {
                $sleepSecs = $worked
            }
        }
        if ($sleepSecs) { start-Sleep -Seconds $sleepSecs }
    }
    $sleepSecs = $null
    if ($CritList.CAS) {
        foreach ($ss in $CritList.CAS) {
            $worked = invoke-StartVM -vm $ss -quiet:$quiet -wait $waitSeconds
            if (-not $worked) {
                $failures++
            }
            elseif ($worked -is [int]) {
                $sleepSecs = $worked
            }
        }
        if ($sleepSecs) { start-Sleep -Seconds $sleepSecs }
    }
    $sleepSecs = $null
    if ($CritList.PRI) {
        foreach ($ss in $CritList.PRI) {
            $worked = invoke-StartVM -vm $ss -quiet:$quiet -wait $waitSeconds
            if (-not $worked) {
                $failures++
            }
            elseif ($worked -is [int]) {
                $sleepSecs = $worked
            }
        }
        if ($sleepSecs) { start-Sleep -Seconds $sleepSecs }
    }
    if ($CriticalOnly -eq $false) {
        foreach ($vm in $CritList.NONCRIT) {
            $worked = invoke-StartVM -vm $vm -quiet:$quiet
            if (-not $worked) {
                $failures++
            }
        }
    }
    $global:vm_List_LastUpdate = $null
    get-list -type VM -SmartUpdate | out-null
    return $failures
}

# ThreadJob (PS7+) exposes its data streams directly on the job object and
# has an empty ChildJobs collection, whereas Start-Job wraps the work in a
# child PSRemotingChildJob whose streams hold the data. Return whichever
# object actually carries Output/Error/Progress for a given job.
function Get-JobStreamSource {
    param($Job)
    if (-not $Job) { return $null }
    if ($Job.ChildJobs -and $Job.ChildJobs.Count -gt 0) { return $Job.ChildJobs[0] }
    return $Job
}

# Block until the DC's Phase 2 job leaves its prologue and reaches DSC.
#
# The head start below is timed from job DISPATCH, but a Phase 2 job spends its
# first minute-plus on bootstrap, session setup and tool injection before any
# DSC runs. Measured on cstest5 (10 fresh members -> 100s hold): the DC copied a
# 207.5 MB tool bundle until t+79s and did not reach DSC until t+103s, so every
# member was released BEFORE the promotion the hold exists to protect had begun.
# Reads the marker off the job's Progress stream, which the parent already
# consumes to render "<vm>: Creating DSC [Invoking DSC_CreateConfig]".
#
# Always returns a result object -- a wait that could not observe the DC must say
# so rather than pass silently as "DC is ready".
function Wait-Phase2DcDscStart {
    param(
        $DcJob,
        [int]$TimeoutSeconds
    )

    if (-not $DcJob) { return [pscustomobject]@{ Reached = $false; Seconds = 0; Reason = 'no DC job to observe' } }
    if ($TimeoutSeconds -le 0) { return [pscustomobject]@{ Reached = $false; Seconds = 0; Reason = 'no time budget to observe the DC' } }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $scanned = 0
    while ($true) {
        # Read state BEFORE the scan so a job that ends holding the marker is
        # still credited with reaching DSC instead of scored as an early death.
        $state = "$($DcJob.State)"
        $source = Get-JobStreamSource -Job $DcJob
        if ($source -and $source.Progress) {
            $count = $source.Progress.Count
            for ($pi = $scanned; $pi -lt $count; $pi++) {
                $status = "$($source.Progress[$pi].StatusDescription)".Trim()
                if ($status -eq 'Starting DSC' -or $status -eq 'Invoking DSC_CreateConfig') {
                    return [pscustomobject]@{ Reached = $true; Seconds = [int]$sw.Elapsed.TotalSeconds; Reason = "DC reached '$status'" }
                }
            }
            $scanned = $count
        }
        if ($state -ne 'Running' -and $state -ne 'NotStarted') {
            return [pscustomobject]@{ Reached = $false; Seconds = [int]$sw.Elapsed.TotalSeconds; Reason = "DC job is $state without reaching DSC" }
        }
        if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
            return [pscustomobject]@{ Reached = $false; Seconds = [int]$sw.Elapsed.TotalSeconds; Reason = "DC had not reached DSC within ${TimeoutSeconds}s" }
        }
        Start-Sleep -Seconds 1
    }
}

# A Start-Job whose scriptblock RAN TO COMPLETION (emitting its terminal
# VM-create/preparation success line or "[Phase N] ... Completed in ..." line)
# can still end up State=Failed when the runspace/transport Close that happens
# AFTER the scriptblock returns times out. The usual trigger: an
# Invoke-VmCommand -AsJob step inside the scriptblock timed out under
# concurrent-boot load and was abandoned via asynchronous cancellation -- the
# abandoned PSDirect pipeline never acknowledges cancellation, so closing the
# parent runspace hits its 60s CancelTimeout and surfaces a
# PSRemotingTransportException (ErrorCode 2106: "The client did not receive a
# response for a Close operation in the specified time interval. This can happen
# when a command is not responding to a Stop message in a timely manner.").
# The VM was actually created fine -- only the teardown failed. Detect that exact
# shape so Wait-Phase scores the job by its own output instead of as a spurious
# phase failure. Conservative by design: requires BOTH the transport-close reason
# AND a terminal success sentinel AND the absence of any failure-level (LogLevel 3)
# output, so a genuine scriptblock failure is never misclassified.
function Test-JobTransportCloseFalseFailure {
    param($Job)
    if (-not $Job -or $Job.State -ne "Failed") { return $false }
    $streamSource = Get-JobStreamSource -Job $Job
    if (-not $streamSource) { return $false }

    # 1. The terminating reason must be the remoting transport teardown, not a
    #    genuine scriptblock error.
    $reason = $null
    try { $reason = $streamSource.JobStateInfo.Reason } catch {}
    if (-not $reason) { try { $reason = $Job.JobStateInfo.Reason } catch {} }
    if (-not $reason) { return $false }
    $reasonText = "$($reason.Message)"
    try { $reasonText += " $($reason.GetType().FullName)" } catch {}
    try { if ($reason.ErrorRecord -and $reason.ErrorRecord.Exception) { $reasonText += " $($reason.ErrorRecord.Exception.Message)" } } catch {}
    try { if ($reason.FullyQualifiedErrorId) { $reasonText += " $($reason.FullyQualifiedErrorId)" } } catch {}
    $isTransportClose = $reasonText -match 'Close operation in the specified time interval|not responding to a Stop message|PSRemotingTransportException|PSRemotingDataStructureException'
    if (-not $isTransportClose) { return $false }

    # 2. No failure-level output, AND a terminal per-VM success line present.
    $jobOutput = @($streamSource | Select-Object -ExpandProperty Output -ErrorAction SilentlyContinue)
    if ($jobOutput | Where-Object { $_.LogLevel -eq 3 }) { return $false }
    $hasSuccessSentinel = $jobOutput | Where-Object {
        if ($_.LogLevel -ne 1) { return $false }
        $text = "$($_.Text)".Trim()
        return $text -match 'VM Creation completed successfully|Preparation completed successfully' -or
            $text -match '^\[Phase \d+\]: .+\s+\[[^\]]+\]\s+:\s+Completed in \d{2}:\d{2}:\d{2}$'
    }
    return [bool]$hasSuccessSentinel
}

# Diagnostic (gated by $global:ProgressDiag): log the volume and last record of a
# running job's Progress stream, throttled to ~2s per job. Tags each record
# MANAGED (Activity carries the VM-name prefix) vs RAW (child's own ActivityId-0
# record that PS7 may auto-render as an orphan). Used to confirm the Phase 2
# flood vs Phase 3 trickle and pinpoint which records cause the bottom orphan.
function Write-JobProgressDiag {
    param($Job)
    if (-not $global:ProgressDiag) { return }
    try {
        if (-not $global:ProgressDiagJobVolume) { $global:ProgressDiagJobVolume = @{} }
        $streamSource = Get-JobStreamSource -Job $Job
        if (-not $streamSource -or -not $streamSource.Progress) { return }
        $now = [DateTime]::UtcNow
        $key = $Job.Id
        $entry = $global:ProgressDiagJobVolume[$key]
        if ($entry -and (($now - $entry.Time).TotalSeconds -lt 2)) { return }
        $count = $streamSource.Progress.Count
        if ($entry) { $prevCount = $entry.Count } else { $prevCount = 0 }
        $delta = $count - $prevCount
        $global:ProgressDiagJobVolume[$key] = @{ Time = $now; Count = $count }
        if ($count -gt 0) {
            $last = $streamSource.Progress[$count - 1]
            $vmPrefix = ($Job.Name -split " ")[0]
            $tag = "RAW"
            if ($last.Activity -and $last.Activity.TrimStart().StartsWith($vmPrefix)) { $tag = "MANAGED" }
            Write-ProgressDiagLog ("[Vol] job={0} count={1} (+{2}) lastId={3} {4} act='{5}' status='{6}'" -f $Job.Name.Trim(), $count, $delta, $last.ActivityId, $tag, $last.Activity, $last.StatusDescription)
        }
    }
    catch {}
}

function Write-JobProgress {
    param($Job, $AdditionalData)

    try {
        if (-not $global:JobProgressHistory) {
            $global:JobProgressHistory = @{}
        }
        $latestActivity = $null
        $latestStatus = $null
        # ThreadJob has no ChildJobs -- streams live directly on the job.
        $streamSource = Get-JobStreamSource -Job $Job
        if ($null -ne $job -and $null -ne $streamSource -and $null -ne $streamSource.Progress) {
            #Extracts the latest progress of the job and writes the progress
            $latestPercentComplete = 0
            # Notes: "Preparing modules for first use" is translated when other than en-US
            # Index directly instead of piping through Where-Object | Select-Object -Last 1
            # to avoid enumerating the full PSDataCollection, which can cause PS7 to
            # auto-render the child job's raw progress records as orphan bars (no VM name prefix).
            $lastProgress = $null
            $progressCount = $streamSource.Progress.Count
            for ($pi = $progressCount - 1; $pi -ge 0; $pi--) {
                $candidate = $streamSource.Progress[$pi]
                if ($candidate.Activity -ne "Preparing modules for first use." -and
                    $candidate.Activity -ne "Compress-Archive" -and
                    $candidate.ActivityId -eq 0) {
                    $lastProgress = $candidate
                    break
                }
            }
            if ($lastProgress) {
                $latestPercentComplete = $lastProgress | Select-Object -expand PercentComplete;
                $latestActivity = $lastProgress | Select-Object -expand Activity;
                $latestStatus = $lastProgress | Select-Object -expand StatusDescription;
                $secondsRemaining = $lastProgress | Select-Object -expand SecondsRemaining;
                $jobName = $job.Name
                if ($latestActivity) {
                    $latestActivity = $latestActivity.Replace("$jobName`: ", "").Trim()
                }
                if (-not $latestStatus) {
                    $latestStatus = ""
                }
            }

            if ($latestActivity -and $latestStatus.Trim().Length) {
                #When adding multiple progress bars, a unique ID must be provided. Here I am providing the JobID as this
                if ($latestPercentComplete -gt 0 -and $latestPercentComplete -lt 101) {

                }
                else {
                    $latestPercentComplete = 0
                }
                try {
                    $padding = 0
                    $jobName2 = "[Unknown]"
                    if ($jobName) {
                        $jobName2 = "  $($jobName.PadRight($padding," "))"
                    }
                    else {
                        $jobName = "[Unknown VM] [Unknown Role]"
                    }

                    if ($Common.PS7) {
                        if ($AdditionalData) {
                            $padding1 = $AdditionalData.MaxVmNameLength
                            $padding2 = $AdditionalData.MaxRoleNameLength
                            $vmName = ($jobName -split " ")[0]
                            $roleName = ($jobName -split " ")[1]
                            $jobName2 = "  $($vmName.PadRight($padding1," ")) $($roleName.PadRight($padding2," "))"
                        }
                    }
                    $CurrentActivity = "$jobName2`: $latestActivity"
                    $HistoryLine = $Job.Id.ToString() + $CurrentActivity + $latestStatus + $latestPercentComplete
                    $jobKey = $Job.Id
                    $now = [DateTime]::UtcNow
                    $lastEntry = $global:JobProgressHistory[$jobKey]
                    $changed = (-not $lastEntry) -or ($lastEntry.Line -ne $HistoryLine)
                    $stale = $lastEntry -and (($now - $lastEntry.Time).TotalSeconds -ge 10)
                    # "Elapsed" in the activity is the VM's TOTAL time in the phase, so pairing
                    # it with a status reads as "this step has taken 8 minutes" when the step
                    # actually took 4 seconds and something later went quiet. Track when the
                    # status text last changed so the bar can say which it is.
                    $statusUnchanged = $lastEntry -and
                        (Get-WorkflowReceiptProgressKey -StatusText "$($lastEntry.Status)") -eq
                        (Get-WorkflowReceiptProgressKey -StatusText "$latestStatus")
                    $statusSince = if ($statusUnchanged -and $lastEntry.StatusSince) { $lastEntry.StatusSince } else { $now }
                    if ($changed -or $stale) {
                        # Status is kept unconcatenated (Line mixes in id/activity/percent) so
                        # Wait-Phase can read "Waiting on <VM> to Complete" and spot a wait on a
                        # dependency that has already failed.
                        $global:JobProgressHistory[$jobKey] = @{
                            Line            = $HistoryLine
                            Time            = $now
                            Status          = $latestStatus
                            Activity        = $latestActivity
                            PercentComplete = $latestPercentComplete
                            JobName         = $jobName
                            StatusSince     = $statusSince
                        }
                        if ($secondsRemaining -gt 0) {
                            $latestStatus += " (Remaining: $($secondsRemaining)s)"
                        }
                        $held = $now - $statusSince
                        if ($held.TotalSeconds -ge 60) {
                            # Floor, not [int]: [int](90/60) banker's-rounds to 2, printing 1m30s as 2m30s.
                            $latestStatus += " [{0}m{1:00}s on this step]" -f [Math]::Floor($held.TotalMinutes), $held.Seconds
                        }
                        Write-Progress2 -Activity $CurrentActivity -Id $Job.Id -Status $latestStatus -PercentComplete $latestPercentComplete -force
                        write-host -NoNewline "$hideCursor"

                        # Dismiss any orphan progress bar that PS7 may auto-render from
                        # the child job's original progress record. Child jobs write with
                        # the default ActivityId (0), but the managed bar above uses
                        # $Job.Id. If PS7 surfaces the child's record at its original Id,
                        # an extra bar appears without the VM name prefix.
                        $childActivityId = $lastProgress.ActivityId
                        if ($childActivityId -ne $Job.Id) {
                            if ($global:ProgressDiag) {
                                if (-not $global:OrphanDismissHits) { $global:OrphanDismissHits = 0 }
                                $global:OrphanDismissHits++
                                Write-ProgressDiagLog ("[OrphanDismiss] job={0} childActId={1} act='{2}'" -f $Job.Name.Trim(), $childActivityId, $lastProgress.Activity)
                            }
                            Write-Progress2 -Activity $lastProgress.Activity -Id $childActivityId -Status "Completed" -Completed -force
                        }
                    }
                }
                catch {
                    Write-Log "[$jobName] Exception during job progress reporting. $vmName; $roleName; $AdditionalData. $_" -failure
                }
            }
        }
    }
    catch {
        Write-Log "[$jobName] Exception during job progress reporting. $vmName; $roleName; $AdditionalData. $_" -failure
    }
    finally {
    }
}

# Returns the host path to the SQL ISO for a given VM (resolved from the Azure
# file list by sqlVersion), or $null if it can't be resolved.
function Get-SqlIsoPathForVm {
    param([object]$VirtualMachine)

    if (-not $VirtualMachine.sqlVersion) { return $null }
    $azureFileList = if ($Common) { $Common.AzureFileList } else { $null }
    if (-not $azureFileList) { return $null }

    $sqlFiles = $azureFileList.ISO | Where-Object { $_.id -eq $VirtualMachine.sqlVersion }
    $sqlIso = $sqlFiles.filename | Where-Object { $_.ToLowerInvariant().EndsWith(".iso") }
    if (-not $sqlIso) { return $null }

    return (Join-Path $Common.AzureFilesPath $sqlIso)
}

# Mounts the SQL ISO to the DVD drive of every SQL VM in the config, just before
# Phase 4 installs SQL directly from it. Idempotent: if the correct ISO is
# already mounted (e.g. a -StartPhase 4 retry after a failed run left it
# attached), the VM is skipped. The single DVD drive is free by Phase 4 because
# the create-time CM/OSD copies (Common.ScriptBlocks.ps1) eject when done.

# Returns the set (case-insensitive) of SQL VM names that must have the SQL
# 'Replication' feature for an MP database replica: every replica SQL host, plus
# the site DB SQL (publisher/distributor) of any site that has a replica MP. Used
# to also mount the SQL ISO on EXISTING (hidden) SQL VMs so Phase 4 can add the
# feature (transactional replication requires it; see Phase4.ps1 EnsureSqlReplication).
function Get-SqlVMNamesNeedingReplication {
    param([object]$deployConfig)
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $replicaMPs = @($deployConfig.virtualMachines | Where-Object { $_.role -eq 'SiteSystem' -and $_.installMP -and $_.useDatabaseReplica })
    foreach ($mp in $replicaMPs) {
        if ($mp.replicaSqlServerVM) { [void]$set.Add([string]$mp.replicaSqlServerVM) }
        # Publisher = the site DB SQL for the MP's site (the site server's own SQL, or its remote SQL VM).
        $ss = $deployConfig.virtualMachines | Where-Object { $_.role -in @('Primary', 'CAS') -and $_.siteCode -eq $mp.siteCode } | Select-Object -First 1
        if ($ss) {
            if ($ss.sqlVersion) { [void]$set.Add([string]$ss.vmName) }
            elseif ($ss.remoteSQLVM) { [void]$set.Add([string]$ss.remoteSQLVM) }
        }
    }
    # Return with the unary comma so PowerShell does NOT unroll the HashSet into
    # the pipeline. Plain 'return $set' enumerates it: an empty set yields $null
    # and a single-element set yields a bare string, so callers' $replNeeded.Contains()
    # then threw "You cannot call a method on a null-valued expression."
    return , $set
}

function Mount-SqlIsoForPhase {
    param([object]$deployConfig)

    $mountSucceeded = $true

    # New SQL installs (non-hidden) always need the media. ALSO mount for existing
    # (hidden) SQL VMs that must gain the 'Replication' feature for an MP replica.
    $replNeeded = Get-SqlVMNamesNeedingReplication -deployConfig $deployConfig
    $sqlVMs = $deployConfig.virtualMachines | Where-Object {
        $_.sqlVersion -and (Test-MemLabsIncludeHiddenVmForPhase -Vm $_ -Phase 4) -and
        (-not $_.hidden -or $replNeeded.Contains([string]$_.vmName))
    }
    foreach ($vm in $sqlVMs) {
        $sqlIsoPath = Get-SqlIsoPathForVm -VirtualMachine $vm
        if (-not $sqlIsoPath) {
            Write-Log "[Phase 4]: $($vm.vmName): Could not resolve SQL ISO path for '$($vm.sqlVersion)'; skipping mount." -Warning
            $mountSucceeded = $false
            continue
        }
        # Idempotent, per-drive, multi-drive-safe (see Mount-IsoOnVm): a re-run is a
        # no-op, and it never evicts another disc that may be co-mounted. The guest
        # picks the SQL disc by content (Phase4 AssignSqlIsoDriveLetter -> S:).
        # -RepresentIfAttached: if a prior (killed) run left the SQL ISO inserted
        # across the guest's reboot, rebuild the DVD devices so the guest receives
        # a fresh device-arrival event and the Phase 4 DSC can see the disc.
        $mountState = Test-VmMediaChangeReadiness -VmName $vm.vmName -TimeoutSeconds 120
        if (-not $mountState.Ok) {
            Write-Log "[Phase 4]: $($vm.vmName): cannot attach the SQL ISO -- VM state '$($mountState.State)' does not accept a DVD change ($($mountState.Reason)). SQL install will fail without media." -Failure
            $mountSucceeded = $false
            continue
        }
        Write-Log "[Phase 4]: $($vm.vmName): SQL ISO mount pre-check: state=$($mountState.State) gen=$($mountState.Generation) uptime=$($mountState.Uptime) $($mountState.Heartbeat)$(if ($mountState.Actions.Count) { " actions=[$($mountState.Actions -join '; ')]" })" -LogOnly
        if (-not (Mount-IsoOnVm -VmName $vm.vmName -IsoPath $sqlIsoPath -Context "SQL" -Phase 4 -RepresentIfAttached)) {
            Write-Log "[Phase 4]: $($vm.vmName): Failed mounting SQL ISO $sqlIsoPath as a DVD drive" -Failure
            Write-VmMediaHostDiag -VmName $vm.vmName -IsoPath $sqlIsoPath -Context 'SQL' -Phase 4
            $mountSucceeded = $false
            continue
        }

        # POSTCONDITION: confirm the GUEST actually enumerates the SQL disc, on a
        # fresh PSDirect session (Mount-IsoOnVm already evicted the stale one). This
        # front-loads visibility to the host -- where we hold the fresh-session lever
        # -- so the disc is proven present BEFORE Phase 4 DSC runs, instead of relying
        # solely on the in-guest AssignSqlIsoDriveLetter to re-find it. On a miss, one
        # clean DVD reset un-wedges a two-disc Gen2 enumeration; a persistent miss is
        # left to the in-guest helper (which polls + re-enumerates for 2 min). Never
        # fatal here -- a false host-side miss must not fail the mount.
        #
        # The mount runs BEFORE Start-PhaseJobs' "Starting required VMs" preflight, so
        # a VM that is off / still booting is entirely normal here. Probing it would
        # measure the transport, not the media, so skip when it isn't running and say
        # so; the disc enumerates cleanly at boot.
        $sqlDomainName = if ($vm.Domain) { $vm.Domain } else { $deployConfig.vmOptions.domainName }
        if (-not $mountState.Running) {
            Write-Log "[Phase 4]: $($vm.vmName): SQL ISO attached while the VM is '$($mountState.State)'; skipping the in-guest visibility probe (the disc enumerates at boot)." -LogOnly
            continue
        }
        $mediaDiag = @{}
        if (-not (Confirm-IsoVisibleInGuest -VmName $vm.vmName -VmDomainName $sqlDomainName -MarkerRelativePath 'setup.exe' -Context 'SQL' -Phase 4 -TimeoutSeconds 90 -Diagnostics $mediaDiag)) {
            if ($mediaDiag['Reason'] -eq 'guest-unreachable') {
                # Churning the optical stack cannot fix a guest that never answered,
                # and repeated add/remove is itself what wedges Gen2 enumeration.
                Write-Log "[Phase 4]: $($vm.vmName): skipping the DVD reset -- the guest answered none of $($mediaDiag['Attempts']) probe(s), so there is no evidence the media is the problem. Phase 4's in-guest AssignSqlIsoDriveLetter will re-enumerate." -Warning
                continue
            }
            Write-Log "[Phase 4]: $($vm.vmName): SQL media not yet visible in guest after mount (guest answered $($mediaDiag['Answered']) of $($mediaDiag['Attempts']) probes, reason=$($mediaDiag['Reason'])); clean DVD reset + recheck." -Warning -LogOnly
            $resetOk = Reset-AllDvdDrivesOnVm -VmName $vm.vmName -RequiredIsoPath $sqlIsoPath -Context "SQL" -Phase 4
            $recheckDiag = @{}
            if (Confirm-IsoVisibleInGuest -VmName $vm.vmName -VmDomainName $sqlDomainName -MarkerRelativePath 'setup.exe' -Context 'SQL' -Phase 4 -TimeoutSeconds 60 -Diagnostics $recheckDiag) {
                if ($resetOk) {
                    Write-Log "[Phase 4]: $($vm.vmName): SQL media recovered at $($recheckDiag['Root']) after a clean DVD device rebuild." -Warning
                }
                else {
                    Write-Log "[Phase 4]: $($vm.vmName): SQL media is visible at $($recheckDiag['Root']), but the DVD rebuild did not restore the complete optical topology; detailed diagnostics are in the log." -Failure
                    $mountSucceeded = $false
                }
            }
            else {
                if ($resetOk) {
                    Write-Log "[Phase 4]: $($vm.vmName): SQL media is still not visible after a clean DVD device rebuild (reason=$($recheckDiag['Reason'])); detailed diagnostics are in the log and Phase 4 will retry in-guest." -Warning
                }
                else {
                    Write-Log "[Phase 4]: $($vm.vmName): SQL media is still not visible and the DVD rebuild did not restore the complete optical topology; detailed diagnostics are in the log." -Failure
                    $mountSucceeded = $false
                }
            }
        }
    }
    return $mountSucceeded
}

# Ejects the SQL ISO from every SQL VM in the config. Called after a SUCCESSFUL
# Phase 4 so nothing is mounted at rest (avoids baking a host ISO path into
# checkpoints / .memlabs exports). On a failed Phase 4 the ISO is deliberately
# left mounted for debugging. Per-ISO eject (Dismount-IsoFromVm) so a co-mounted
# cache / CM disc is left untouched.
function Dismount-SqlIsoForPhase {
    param([object]$deployConfig)

    $replNeeded = Get-SqlVMNamesNeedingReplication -deployConfig $deployConfig
    $sqlVMs = $deployConfig.virtualMachines | Where-Object {
        $_.sqlVersion -and (Test-MemLabsIncludeHiddenVmForPhase -Vm $_ -Phase 4) -and
        (-not $_.hidden -or $replNeeded.Contains([string]$_.vmName))
    }
    foreach ($vm in $sqlVMs) {
        $sqlIsoPath = Get-SqlIsoPathForVm -VirtualMachine $vm
        if ($sqlIsoPath) {
            Dismount-IsoFromVm -VmName $vm.vmName -IsoPath $sqlIsoPath -Context "SQL" -Phase 4
        }
    }
}

# ---------------------------------------------------------------------------
# ConfigMgr media (ISO) mount-on-demand.
#
# When the selected CM version is an ISO (cmDownloadVersion.filename ends .iso),
# we no longer copy ~800MB of media to C:\CMCB at VM-create time. Instead we
# mount the CM ISO on the site server's DVD drive on-demand right before the
# phase that needs it (Phase 8 install; Phase 9 secondary/passive add; Phase 2
# cross-forest schema extension), install directly from the DVD, and eject
# after the phase succeeds.
#
# All mounts/ejects go through Mount-IsoOnVm / Dismount-IsoFromVm, which are
# idempotent, drive-specific (keyed by ISO path), and multi-drive-safe: the CM
# ISO gets its own DVD drive and can coexist with a SQL / cache disc on the same
# VM. The guest reads the CM disc by content (SMSSETUP\BIN\X64\Setup.exe), never
# by "the CD-ROM", so co-mounted discs don't confuse it.
#
# The CMCB SMB share (read by the schema-extension resources over SMB as
# \\<server>\CMCB\SMSSETUP\BIN\X64\extadsch.exe) is pointed at the CM DVD drive.
# REdist stays a LOCAL writable folder C:\<CM>\REdist (setupdl writes there);
# the share NAME "CMCB" and the local folder path are independent objects.
#
# URL-download CM versions (cmDownloadVersion.downloadUrl) are unaffected: they
# keep the old method (DownloadSCCM extracts to C:\CMCB, DSC FileReadAccessShare
# shares C:\CMCB). Get-CmIsoPathForVersion returns $null for those, so nothing
# below mounts anything and every function no-ops.
# ---------------------------------------------------------------------------

# Host path to the CM ISO for a CM version, or $null when the version is a
# URL-download (no ISO in the file list).
function Get-CmIsoPathForVersion {
    param([string]$CmVersion)
    if (-not $CmVersion) { return $null }
    $azureFileList = if ($Common) { $Common.AzureFileList } else { $null }
    if (-not $azureFileList) { return $null }
    $cmFiles = @($azureFileList.CMVersions | Where-Object { $_.versions -contains $CmVersion })
    $cmIso = $cmFiles.filename | Where-Object { $_ -and $_.ToLowerInvariant().EndsWith(".iso") } | Select-Object -First 1
    if (-not $cmIso) { return $null }
    return (Join-Path $Common.AzureFilesPath $cmIso)
}

# CM share name: CMTP for tech-preview, CMCB otherwise (matches Phase8/9 $CM).
function Get-CmShareName {
    param([object]$Vm, [object]$deployConfig)
    $cmVer = if ($Vm.cmOptions -and $Vm.cmOptions.version) { $Vm.cmOptions.version } else { $deployConfig.cmOptions.version }
    if ($cmVer -eq "tech-preview") { return "CMTP" }
    return "CMCB"
}

# Top-level site servers (CAS / standalone or top-level Primary; no
# ParentSiteServer) that install CM from LOCAL media and expose the CMCB share.
# Child Primaries / Secondaries install from the parent's CM-owned
# SMS_<sitecode>\cd.latest share, so they are excluded. Returns objects carrying
# the VM, resolved ISO path, and share name; ISO-only (URL versions skipped).
function Get-CmMediaSiteServers {
    param([object]$deployConfig, [switch]$IncludeHidden)
    $list = @()
    foreach ($vm in $deployConfig.virtualMachines) {
        if ($vm.role -notin @('CAS', 'Primary')) { continue }
        if ($vm.thisParams -and $vm.thisParams.ParentSiteServer) { continue }
        if ($vm.hidden -and -not $IncludeHidden) { continue }
        $cmVer = if ($vm.cmOptions -and $vm.cmOptions.version) { $vm.cmOptions.version } else { $deployConfig.cmOptions.version }
        $isoPath = Get-CmIsoPathForVersion -CmVersion $cmVer
        if (-not $isoPath) { continue }
        $list += [pscustomobject]@{ Vm = $vm; IsoPath = $isoPath; ShareName = (Get-CmShareName -Vm $vm -deployConfig $deployConfig) }
    }
    return $list
}

# External top-level site servers referenced by cross-forest joiners
# (thisParams.ExternalTopLevelSiteServer). A different domain's DC reads their
# CMCB share during its Phase 2 schema extension, so their media must be mounted
# before Phase 2. Resolvable from the (multi-domain / add-run) deployConfig.
function Get-CmExternalSchemaServers {
    param([object]$deployConfig)
    $list = @()
    $seen = @{}
    foreach ($vm in $deployConfig.virtualMachines) {
        $ext = if ($vm.thisParams) { $vm.thisParams.ExternalTopLevelSiteServer } else { $null }
        if (-not $ext) { continue }
        $extName = ($ext -split '\.')[0]
        if ($seen.ContainsKey($extName)) { continue }
        $seen[$extName] = $true
        $extVm = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $extName } | Select-Object -First 1
        if ($extVm) {
            $cmVer = if ($extVm.cmOptions -and $extVm.cmOptions.version) { $extVm.cmOptions.version } else { $deployConfig.cmOptions.version }
            $isoPath = Get-CmIsoPathForVersion -CmVersion $cmVer
            if (-not $isoPath) { continue }
            $list += [pscustomobject]@{ Vm = $extVm; IsoPath = $isoPath; ShareName = (Get-CmShareName -Vm $extVm -deployConfig $deployConfig) }
            continue
        }

        # Not in this deployConfig: the cross-forest joiner (e.g. cstest8b) was
        # deployed as a SEPARATE lab from the external CAS (e.g. cstest8's
        # CST-CASSITE). An ISO-based CM ejects its media after its OWN Phase 8, so
        # that CAS's CMCB share now points at an empty ejected DVD -- the joiner's
        # Phase 2 schema-extend then waits forever for extadsch.exe. Resolve the
        # external CAS host-wide from persisted VM notes and re-mount its CM ISO +
        # CMCB share for the duration of this Phase 2.
        $hostVm = $null
        try { $hostVm = Get-List -Type VM -SmartUpdate | Where-Object { $_.vmName -eq $extName } | Select-Object -First 1 }
        catch { $hostVm = $null }
        if (-not $hostVm) {
            Write-Log "[Phase 2]: External schema server '$extName' (referenced by cross-forest joiner) not found on this host; its CMCB share must already exist for schema extension to succeed." -Warning
            continue
        }
        $cmVer = if ($hostVm.cmOptions -and $hostVm.cmOptions.version) { $hostVm.cmOptions.version } else { $null }
        $isoPath = Get-CmIsoPathForVersion -CmVersion $cmVer
        if (-not $isoPath) {
            # URL-download CM -> persistent C:\CMCB share on the CAS; nothing to re-mount.
            Write-Log "[Phase 2]: External schema server '$extName' uses URL-download CM (persistent CMCB share); no ISO re-mount needed." -LogOnly
            continue
        }
        $shareName = if ($cmVer -eq "tech-preview") { "CMTP" } else { "CMCB" }
        Write-Log "[Phase 2]: External schema server '$extName' resolved host-wide (domain '$($hostVm.domain)', CM '$cmVer'); verify existing '$shareName' schema media without repair." -LogOnly
        $list += [pscustomobject]@{ Vm = $hostVm; IsoPath = $isoPath; ShareName = $shareName }
    }
    return $list
}

# Mount the CM ISO on one site server's single DVD (idempotent) and (re)create
# the CMCB SMB share pointing at that DVD + ensure the writable REdist folder.
function Set-CmMediaMountAndShare {
    param([object]$Target, [object]$deployConfig, [int]$Phase)
    $vm = $Target.Vm
    $vmName = $vm.vmName
    $isoPath = $Target.IsoPath
    $shareName = $Target.ShareName
    $domain = if ($vm.Domain) { $vm.Domain } else { $deployConfig.vmOptions.domainName }
    if (-not (Test-MemLabsRequestedVMIdentity -DeployConfig $deployConfig -VMName $vmName)) {
        $result = Invoke-VmCommand -VmName $vmName -VmDomainName $domain -AsJob -TimeoutSeconds 30 `
            -SessionMaxRetries 1 -RebootIfUnresponsive:$false -FailOnRemoteError -ScriptBlock {
            param([string]$ShareName)
            $share = Get-SmbShare -Name $ShareName -ErrorAction Stop
            if (-not $share -or -not (Test-Path -LiteralPath (Join-Path $share.Path 'SMSSETUP\BIN\X64\extadsch.exe') -PathType Leaf)) {
                throw 'Required existing ConfigMgr schema media share is missing or unreadable.'
            }
            'READY'
        } -ArgumentList @($shareName)
        if (-not $result -or $result.ScriptBlockFailed -or @($result.ScriptBlockOutput).Count -ne 1 -or $result.ScriptBlockOutput -ne 'READY') {
            throw "Required existing CM media on '$vmName' is unavailable; no ISO, volume or share was changed. $($result.ErrorDetails)"
        }
        Write-Log "[Deployment intent] Existing schema media on '$vmName' was observed; mounting/share repair is not authorized."
        return
    }

    # ---- Guest probe: locate the CM media DVD, returning structured diagnostics.
    # This is the "signal back to the host": a short, self-contained in-guest check
    # that (a) assigns a drive letter to any letterless optical volume, (b) nudges
    # a device rescan, (c) looks for a CD-ROM carrying the CM media, and (d) ALWAYS
    # returns the guest's optical inventory so the host can diagnose a miss and
    # decide whether to repair (re-present the disc) and retry.
    $probeScript = {
        param($ProbeSeconds)
        $diag = [System.Collections.Generic.List[string]]::new()
        $deadline = (Get-Date).AddSeconds([int]$ProbeSeconds)
        $cd = $null
        while (-not $cd -and (Get-Date) -lt $deadline) {
            # Give any letterless CD-ROM volume a drive letter so the content probe
            # can see it (diskpart/pnputil rescans never letter optical media).
            try {
                $letterless = @(Get-CimInstance -ClassName Win32_Volume -Filter 'DriveType = 5' -ErrorAction SilentlyContinue | Where-Object { -not $_.DriveLetter })
                if ($letterless.Count -gt 0) {
                    $free = @()
                    foreach ($n in 70..90) { $l = [char]$n; if (-not (Test-Path "${l}:\")) { $free += $l } }
                    $i = 0
                    foreach ($vol in $letterless) {
                        if ($i -ge $free.Count) { break }
                        Set-CimInstance -InputObject $vol -Property @{ DriveLetter = "$($free[$i]):" } -ErrorAction SilentlyContinue
                        $i++
                    }
                }
            }
            catch { }
            # STRONGEST signal first: if CM Setup / Setupdl is already executing
            # from the media, its open image handle proves the disc is present and
            # names the drive. This survives the Gen2 optical-enumeration flakiness
            # that hides a busy disc from Get-Volume / Win32_CDROMDrive / a bare
            # drive-letter Test-Path scan (observed: setup was running from F:\ for
            # 26s while Win32_CDROMDrive enumerated only the idle cache disc D:).
            # A running process's ExecutablePath cannot be an enumeration phantom.
            $cd = $null
            try {
                $sp = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='setupdl.exe' OR Name='setup.exe'" -ErrorAction SilentlyContinue |
                        Where-Object { $_.ExecutablePath -match '(?i)^[A-Za-z]:\\SMSSETUP\\BIN\\X64\\setup(dl)?\.exe$' }) |
                    Select-Object -First 1
                if ($sp -and $sp.ExecutablePath) {
                    $cd = $sp.ExecutablePath.Substring(0, 2)  # e.g. 'F:'
                    $diag.Add("CM Setup already running from ${cd} ($($sp.Name)); media present (process handle).")
                }
            }
            catch { }
            # Fallback: scan EVERY drive letter (C..Z) for the setup binary, NOT by
            # filtering Get-Volume on DriveType -eq 'CD-ROM'. The DriveType filter
            # proved unreliable: when the disc is busy (the site's own setup reads
            # it concurrently) or enumerated in a different session, Get-Volume can
            # omit the very CD-ROM the guest is actively using. A direct Test-Path
            # on each letter finds the media wherever it landed, regardless of
            # volume-type classification.
            if (-not $cd) {
                foreach ($n in 67..90) {
                    $dl = [char]$n
                    if (Test-Path ("${dl}:\SMSSETUP\BIN\X64\Setup.exe")) { $cd = "${dl}:"; break }
                }
            }
            if (-not $cd) {
                try { & pnputil.exe /scan-devices *>$null } catch { }
                try { "rescan" | & diskpart.exe *>$null } catch { }
                Start-Sleep -Seconds 5
            }
        }
        # Always snapshot the guest's optical + drive-scan state for the host log.
        try {
            # PID identifies the wsmprovhost backing THIS PSDirect session. When the
            # host evicts the cached session before each probe, a fresh session ->
            # a new PID here; a stale reused runspace keeps the same PID. So a
            # changing PID across attempts confirms the probe is genuinely running
            # on a fresh session (the fix), and a device count that jumps when the
            # PID changes is the smoking gun for a cached-session stale device view.
            $diag.Add("probe session PID=$PID")
            $cdVols = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 'CD-ROM' })
            if ($cdVols.Count -eq 0) { $diag.Add("guest sees NO CD-ROM volumes") }
            foreach ($v in $cdVols) {
                $lbl = if ($v.DriveLetter) { "$($v.DriveLetter):" } else { "(no letter)" }
                $hasCm = $false
                if ($v.DriveLetter) { $hasCm = Test-Path ("$($v.DriveLetter):\SMSSETUP\BIN\X64\Setup.exe") }
                $diag.Add("CD-ROM $lbl size=$([math]::Round(($v.Size / 1MB)))MB cmMedia=$hasCm")
            }
            # Also report which lettered drives (any type) carry the CM setup, since
            # the media can surface on a letter Get-Volume doesn't call 'CD-ROM'.
            $cmLetters = @()
            foreach ($n in 67..90) { $dl = [char]$n; if (Test-Path ("${dl}:\SMSSETUP\BIN\X64\Setup.exe")) { $cmLetters += "${dl}:" } }
            $diag.Add("Drives with CM setup (any type): $(if ($cmLetters.Count) { $cmLetters -join ', ' } else { '<none>' })")
            $drv = @(Get-CimInstance -ClassName Win32_CDROMDrive -ErrorAction SilentlyContinue)
            $diag.Add("Win32_CDROMDrive=$($drv.Count): " + (($drv | ForEach-Object { "$($_.Drive)|MediaLoaded=$($_.MediaLoaded)" }) -join '; '))
            # Cross-check the CIM count with the legacy WMI provider and .NET
            # DriveInfo. All three read the SAME global device layer, so if they
            # disagree the session's view is split/stale rather than the media
            # being absent -- the decisive signal that separates a detection bug
            # from a genuine "no disc" case.
            try {
                $wmi = @(Get-WmiObject -Class Win32_CDROMDrive -ErrorAction SilentlyContinue)
                $diag.Add("Win32_CDROMDrive(WMI)=$($wmi.Count): " + (($wmi | ForEach-Object { "$($_.Drive)|MediaLoaded=$($_.MediaLoaded)|Vol='$($_.VolumeName)'" }) -join '; '))
            }
            catch { $diag.Add("Win32_CDROMDrive(WMI) query failed: $($_.Exception.Message)") }
            try {
                $di = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'CDRom' })
                $diag.Add("DriveInfo CDRom=$($di.Count): " + (($di | ForEach-Object { "$($_.Name)|Ready=$($_.IsReady)|Label='$(if ($_.IsReady) { $_.VolumeLabel } else { '' })'" }) -join '; '))
            }
            catch { $diag.Add("DriveInfo query failed: $($_.Exception.Message)") }
            # Report any running CM Setup and where it's reading from -- the
            # authoritative 'media is present' signal when enumeration is flaky.
            $spAll = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='setupdl.exe' OR Name='setup.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.ExecutablePath })
            $diag.Add("CM Setup processes: $(if ($spAll.Count) { ($spAll | ForEach-Object { "$($_.Name)@$($_.ExecutablePath)" }) -join '; ' } else { '<none>' })")
        }
        catch { $diag.Add("diag error: $($_.Exception.Message)") }
        return @{ Found = [bool]$cd; Root = $(if ($cd) { "$cd\" } else { $null }); Diag = $diag }
    }

    # Lightweight, churn-free check: is CM Setup already reading the media? A
    # running setupdl.exe/setup.exe whose image lives on \SMSSETUP\BIN\X64 proves
    # the disc is present and names its drive -- an open image handle can't be an
    # enumeration phantom. Used to AVOID yanking the DVD out from under a live
    # install (a reset/reboot mid-setup would corrupt it).
    $setupRunningScript = {
        $sp = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='setupdl.exe' OR Name='setup.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.ExecutablePath -match '(?i)^[A-Za-z]:\\SMSSETUP\\BIN\\X64\\setup(dl)?\.exe$' }) |
            Select-Object -First 1
        if ($sp -and $sp.ExecutablePath) { return @{ Running = $true; Root = $sp.ExecutablePath.Substring(0, 3) } }
        return @{ Running = $false; Root = $null }
    }

    # ---- Host-driven diagnose -> repair loop, BUDGETED to the DC's tolerance.
    # The DC's WaitForExtendSchemaFile polls the CMCB share for extadsch.exe for up
    # to 30 minutes before it throws, so giving up after a few quick tries here just
    # deadlocks the DC waiting on a share we stopped trying to create. Instead we
    # keep re-presenting/probing for nearly that whole window as long as there is
    # ANY chance the disc is present (the host ISO still exists), and only declare
    # failure when that budget is exhausted.
    #
    # Escalation stays gentle, spaced out, and NEVER churns the DVD while CM Setup
    # is reading it (a reset/reboot mid-install would corrupt setup):
    #   - every loop: a cheap, churn-free guest probe. It also detects a running
    #     Setup (proof-positive the media is present, and it names the drive).
    #   - a clean DVD reset (remove all + re-add discs fresh at low locations --
    #     de-churns, un-wedges Gen2 optical enumeration) at most ~every 4 min.
    #   - a reboot from the clean topology (a disc present at boot is always
    #     enumerated) at most ~every 10 min, capped at 2, and only when Setup is
    #     NOT running -- re-checked immediately before the reboot.
    $mediaRoot = $null
    $loopStart = Get-Date
    $mediaDeadline = $loopStart.AddMinutes(28)
    $attempt = 0
    $answered = 0
    $lastProbeFailure = ''
    $lastResetAt = [DateTime]::MinValue
    $lastRebootAt = [DateTime]::MinValue
    $rebootCount = 0
    while (-not $mediaRoot -and (Get-Date) -lt $mediaDeadline) {
        $attempt++
        $minsLeft = [int]((($mediaDeadline) - (Get-Date)).TotalMinutes)

        # There's no chance to present anything if the host ISO itself is gone.
        # Treat as a transient host blip and re-check rather than failing outright.
        if (-not (Test-Path $isoPath)) {
            Write-Log "[Phase $Phase]: $($vmName): CM ISO path missing on host: $isoPath [attempt $attempt, ~$minsLeft min left]; re-checking." -Warning
            Start-Sleep -Seconds 15
            continue
        }

        # Idempotently ensure the ISO is attached at the hypervisor (no churn).
        $attached = $false
        try { $attached = [bool](@(Get-VMDvdDrive -VMName $vmName -ErrorAction SilentlyContinue) | Where-Object { $_.Path -eq $isoPath }) } catch { }
        if (-not $attached) {
            $null = Mount-IsoOnVm -VmName $vmName -IsoPath $isoPath -Context "CM" -Phase $Phase
            try { $attached = [bool](@(Get-VMDvdDrive -VMName $vmName -ErrorAction SilentlyContinue) | Where-Object { $_.Path -eq $isoPath }) } catch { $attached = $false }
        }

        # A VM that is still powering on cannot answer a guest probe. Starting an
        # attached-media target here is safe and avoids repeated expected
        # vm-not-running warnings while the normal phase startup catches up.
        $vmState = $null
        try { $vmState = [string](Get-VM -Name $vmName -ErrorAction Stop).State } catch { }
        if ($vmState -and $vmState -ne 'Running') {
            if ($attempt -eq 1 -or $lastProbeFailure -ne "VM state is $vmState") {
                Write-Log "[Phase $Phase]: $($vmName): CM media probe deferred while VM state is $vmState." -LogOnly
            }
            $lastProbeFailure = "VM state is $vmState"
            if ($vmState -eq 'Off') {
                try {
                    Start-VM -Name $vmName -ErrorAction Stop
                    Write-Log "[Phase $Phase]: $($vmName): started VM for attached CM media enumeration." -LogOnly
                }
                catch {
                    Write-Log "[Phase $Phase]: $($vmName): could not start VM for CM media enumeration: $($_.Exception.Message)" -Warning
                }
            }
            $null = Wait-ForVm -VmName $vmName -VmDomainName $domain -PathToVerify "C:\Windows\System32\cmd.exe" -TimeoutMinutes 3 -Quiet
            Start-Sleep -Seconds 5
            continue
        }
        $vmUptimeSeconds = $null
        try {
            $vmUptime = (Get-VM -Name $vmName -ErrorAction Stop).Uptime
            if ($vmUptime -is [TimeSpan]) { $vmUptimeSeconds = $vmUptime.TotalSeconds }
        }
        catch { }
        if ($null -ne $vmUptimeSeconds -and $vmUptimeSeconds -lt 90) {
            if ($lastProbeFailure -ne 'VM is in post-boot settling interval') {
                Write-Log "[Phase $Phase]: $($vmName): CM media probe deferred during the first 90 seconds after boot." -LogOnly
            }
            $lastProbeFailure = 'VM is in post-boot settling interval'
            Start-Sleep -Seconds 10
            continue
        }

        # DETECTION FIX + DIAG: run the media probe on a FRESH PSDirect session.
        # Get-VmSession hands Invoke-VmCommand a LONG-LIVED cached session (one per
        # VM, reused for the whole build). A cached runspace created BEFORE the CM
        # disc was attached can hold a STALE optical / DOS-device view: the disc
        # that arrived after the session started is invisible to it, even though
        # every FRESH session sees it at D: -- the guest's own CM Setup, an
        # interactive logon, and a standalone Invoke-Command all read the media
        # fine while only this reused probe session reported "CD-ROM D: 700MB
        # cmMedia=False, Win32_CDROMDrive=1" (the cache disc) for 28 min straight.
        # This is the same cached-vs-fresh split as the PKI Step 2 token race.
        # Evicting the cached session forces the next Invoke-VmCommand to build a
        # fresh, validated session that sees current media. It's cheap (~1-2s
        # rebuild vs the loop's 15s+ cadence) and turns a 28-min churn-and-fail
        # into an instant hit when the media is genuinely present. The probe is
        # synchronous with no in-flight job bound to the session, so disposing it
        # here is safe.
        Remove-VmSessionFromCache -VmName $vmName

        # Churn-free guest probe: detects a running CM Setup (proof of media) or the
        # setup binary on any drive letter, and returns the guest's optical diag.
        $probe = Invoke-VmCommand -VmName $vmName -VmDomainName $domain -ScriptBlock $probeScript -ArgumentList @(60) -SuppressLog -DisplayName "Locate CM media ($attempt)"
        $out = $probe.ScriptBlockOutput
        if ($out -is [hashtable]) { $answered++ }
        else {
            # Track WHY the guest said nothing. Without this the 28-minute failure
            # cannot say whether the media was absent or the guest was never reachable.
            $lastProbeFailure = if (-not $probe) { 'Invoke-VmCommand returned nothing' }
            elseif ($probe.ChannelBroken) { 'PSDirect transport broken (no session)' }
            elseif ($probe.TimedOut) { 'probe timed out' }
            elseif ($probe.ErrorDetails) { "error: $($probe.ErrorDetails)" }
            else { 'no session / no output' }
            Write-Log "[Phase $Phase]: $($vmName): CM media probe could not run [attempt $attempt]: $lastProbeFailure" -LogOnly
        }
        if ($out -is [hashtable] -and $out.Found) {
            $mediaRoot = [string]$out.Root
            Write-Log "[Phase $Phase]: $($vmName): CM media visible at $mediaRoot [attempt $attempt]." -LogOnly
            break
        }
        # Signal back to host: log the guest's optical inventory so a miss is diagnosable.
        if ($out -is [hashtable] -and $out.Diag) {
            foreach ($d in $out.Diag) { Write-Log "[Phase $Phase]: $($vmName): [CM media diag] $d" -LogOnly }
        }
        elseif ($probe.ScriptBlockFailed) {
            Write-Log "[Phase $Phase]: $($vmName): CM media probe errored [attempt $attempt]: $($probe.ScriptBlockOutput)" -Warning
        }

        # FINAL guard before any disruptive repair: re-confirm Setup did not start
        # during the probe. If it did, the media is present -- use it and never
        # churn the disc out from under the running install.
        $sr = Invoke-VmCommand -VmName $vmName -VmDomainName $domain -ScriptBlock $setupRunningScript -SuppressLog -DisplayName "Recheck CM setup ($attempt)"
        if ($sr.ScriptBlockOutput -is [hashtable] -and $sr.ScriptBlockOutput.Running) {
            $mediaRoot = [string]$sr.ScriptBlockOutput.Root
            Write-Log "[Phase $Phase]: $($vmName): CM Setup now running from $mediaRoot; using it as the media root (no DVD churn)." -LogOnly
            break
        }

        # Not visible yet, and Setup isn't reading it -> safe to escalate. Space the
        # disruptive repairs out so we don't churn the optical stack every loop.
        $now = Get-Date
        $elapsedMin = ($now - $loopStart).TotalMinutes
        if ($elapsedMin -ge 8 -and ($now - $lastRebootAt).TotalMinutes -ge 10 -and $rebootCount -lt 2) {
            Write-Log "[Phase $Phase]: $($vmName): CM media still not visible after clean resets; rebooting from the clean topology so the attached disc enumerates at boot [reboot $($rebootCount + 1)/2, ~$minsLeft min left]." -Warning
            $null = Reset-AllDvdDrivesOnVm -VmName $vmName -RequiredIsoPath $isoPath -Context "CM" -Phase $Phase
            try {
                Restart-VM -Name $vmName -Force -ErrorAction Stop
            }
            catch {
                Write-Log "[Phase $Phase]: $($vmName): graceful Restart-VM failed ($($_.Exception.Message)); hard power-cycling." -Warning
                try { Stop-VM -Name $vmName -TurnOff -Force -ErrorAction SilentlyContinue } catch { }
                Start-Sleep -Seconds 5
                try { Start-VM -Name $vmName -ErrorAction SilentlyContinue } catch { }
            }
            # Wait for the guest to come back before probing (a path that always
            # exists once Windows is up).
            $null = Wait-ForVm -VmName $vmName -VmDomainName $domain -PathToVerify "C:\Windows\System32\cmd.exe" -TimeoutMinutes 10 -Quiet
            $lastRebootAt = Get-Date
            $rebootCount++
        }
        elseif (($now - $lastResetAt).TotalMinutes -ge 4) {
            Write-Log "[Phase $Phase]: $($vmName): CM media not visible [attempt $attempt, ~$minsLeft min left]; clean DVD reset to un-wedge guest enumeration." -Warning
            $null = Reset-AllDvdDrivesOnVm -VmName $vmName -RequiredIsoPath $isoPath -Context "CM" -Phase $Phase
            $lastResetAt = $now
        }
        else {
            Start-Sleep -Seconds 15
        }
    }

    if (-not $mediaRoot) {
        $waited = [int](((Get-Date) - $loopStart).TotalMinutes)
        if ($answered -eq 0) {
            Write-RedX "[Phase $Phase]: $($vmName): the guest answered NONE of $attempt CM media probes over ~$waited min, so the media state was never measured -- this is a guest/transport failure, not a media failure. Last: $lastProbeFailure. The CMCB share (DC schema extension depends on it) cannot be created." -WriteLog -ForegroundColor Red
        }
        else {
            Write-RedX "[Phase $Phase]: $($vmName): CM media DVD never became visible in the guest after $attempt attempts over ~$waited min ($answered probe(s) answered; clean DVD resets and guest reboots); the CMCB share (DC schema extension depends on it) cannot be created." -WriteLog -ForegroundColor Red
        }
        Write-VmMediaHostDiag -VmName $vmName -IsoPath $isoPath -Context 'CM' -Phase $Phase
        return
    }

    # ---- Create the CMCB share off the resolved media root. Preferred: share the
    # CM DVD directly (zero-copy) so the schema extension reads
    # \\<server>\CMCB\SMSSETUP\BIN\X64\extadsch.exe off the media. If a host won't
    # share a read-only optical volume, fall back to staging just extadsch.exe (a
    # few MB) into a local folder and sharing that. Setup.exe installs directly
    # from the DVD either way; setupdl writes REdist locally to C:\<CM>\REdist.
    $shareScript = {
        param($ShareName, $Root)
        $readAccount = ([Security.Principal.SecurityIdentifier]::new('S-1-1-0')).Translate(
            [Security.Principal.NTAccount]).Value
        New-Item -Path "C:\$ShareName\REdist" -ItemType Directory -Force | Out-Null
        try {
            $share = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
            if ($share -and $share.Path -ne $Root) {
                Remove-SmbShare -Name $ShareName -Force -ErrorAction SilentlyContinue
                $share = $null
            }
            if (-not $share) {
                New-SmbShare -Name $ShareName -Path $Root -ReadAccess $readAccount -ErrorAction Stop | Out-Null
            }
            return "OK: $ShareName -> $Root"
        }
        catch {
            $localRoot = "C:\$ShareName"
            $localBin = Join-Path $localRoot "SMSSETUP\BIN\X64"
            New-Item -Path $localBin -ItemType Directory -Force | Out-Null
            Copy-Item -Path (Join-Path $Root "SMSSETUP\BIN\X64\extadsch.exe") -Destination $localBin -Force -ErrorAction SilentlyContinue
            $share = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
            if ($share -and $share.Path -ne $localRoot) {
                Remove-SmbShare -Name $ShareName -Force -ErrorAction SilentlyContinue
                $share = $null
            }
            if (-not $share) {
                New-SmbShare -Name $ShareName -Path $localRoot -ReadAccess $readAccount -ErrorAction Stop | Out-Null
            }
            return "OK(local extadsch fallback): $ShareName -> $localRoot"
        }
    }
    # Every branch of $shareScript -- primary AND the local-extadsch fallback -- goes
    # through the SMB CIM provider, so a guest whose WMI stack has not finished
    # loading fails all of them at once. cstest3 2026-08-25 lost the share to
    # "Cannot connect to CIM server. Class not registered" (fqeid
    # CimJob_BrokenCimSession,Get-SmbShare on MSFT_SMBShare) 69s after the guest
    # rebooted out of Phase 7, while PSDirect itself was healthy -- the autopsy's
    # post-failure trivial command answered in 7ms on the same session. The step had
    # exactly one attempt, so a provider that would have been ready seconds later
    # produced a hard RedX. Retry across that settling window instead; it is bounded
    # well inside the DC's 30-minute WaitForExtendSchemaFile tolerance, and the
    # scriptblock is idempotent (it reconciles an existing share before creating one).
    $shareStart = Get-Date
    $shareDeadline = $shareStart.AddMinutes(5)
    $shareTry = 0
    while ($true) {
        $shareTry++
        $res = Invoke-VmCommand -VmName $vmName -VmDomainName $domain -ScriptBlock $shareScript -ArgumentList @($shareName, $mediaRoot) -SuppressLog -DisplayName "Share CM media ($shareName)"
        # A null result is "never measured", not "succeeded" -- keep retrying on it.
        $shareFailed = (-not $res) -or $res.ScriptBlockFailed
        if (-not $shareFailed) { break }
        if ((Get-Date) -ge $shareDeadline) { break }
        $why = if ($res) { "$($res.ScriptBlockOutput)" } else { 'Invoke-VmCommand returned nothing' }
        Write-Log "[Phase $Phase]: $($vmName): CM media share attempt $shareTry failed, retrying: $why" -LogOnly
        Start-Sleep -Seconds 15
    }
    if ($shareFailed) {
        $shareWaited = [int]((Get-Date) - $shareStart).TotalSeconds
        $why = if ($res) { "$($res.ScriptBlockOutput)" } else { 'Invoke-VmCommand returned nothing' }
        Write-RedX "[Phase $Phase]: $($vmName): Failed to create CM media share '$shareName' after $shareTry attempt(s) over ~$($shareWaited)s (DC schema extension depends on it). $why" -WriteLog -ForegroundColor Red
    }
    else {
        if ($shareTry -gt 1) { Write-Log "[Phase $Phase]: $($vmName): CM media share succeeded on attempt $shareTry." -LogOnly }
        Write-Log "[Phase $Phase]: $($vmName): CM media share ready ($($res.ScriptBlockOutput))" -LogOnly
    }
}

# Remove the CMCB share on one site server and eject the CM ISO (leaves any
# SQL / cache / OS ISO on the drive untouched by matching the exact ISO path).
function Clear-CmMediaMount {
    param([object]$Target, [object]$deployConfig, [int]$Phase)
    if (-not (Test-MemLabsRequestedVMIdentity -DeployConfig $deployConfig -VMName $Target.Vm.vmName)) {
        Write-Log "[Deployment intent] Existing CM media on '$($Target.Vm.vmName)' was left mounted/shared."
        return
    }
    $vm = $Target.Vm
    $vmName = $vm.vmName
    $isoPath = $Target.IsoPath
    $shareName = $Target.ShareName
    $domain = if ($vm.Domain) { $vm.Domain } else { $deployConfig.vmOptions.domainName }

    $unshare = { param($ShareName) Remove-SmbShare -Name $ShareName -Force -ErrorAction SilentlyContinue; "ok" }
    $null = Invoke-VmCommand -VmName $vmName -VmDomainName $domain -ScriptBlock $unshare -ArgumentList @($shareName) -SuppressLog -DisplayName "Remove CM media share ($shareName)"

    # Per-ISO eject (leaves any co-mounted SQL / cache disc untouched).
    Dismount-IsoFromVm -VmName $vmName -IsoPath $isoPath -Context "CM" -Phase $Phase
}

# Mount CM media for the top-level site servers this phase needs. Hidden top-level
# site servers are INCLUDED: in an add scenario (e.g. AddPS2) the existing CAS/Primary
# is hidden, but a Phase 8 DC still schema-extends against its \\<server>\CMCB share
# (WaitForExtendSchemaFile) and the guest installs off its CM DVD -- excluding it left
# the media unmounted, so the DC hung waiting for extadsch.exe on a share never created.
function Mount-CmIsoForPhase {
    param([object]$deployConfig, [int]$Phase)
    $targets = Get-CmMediaSiteServers -deployConfig $deployConfig -IncludeHidden |
        Where-Object { Test-MemLabsIncludeHiddenVmForPhase -Vm $_.Vm -Phase $Phase }
    foreach ($t in $targets) { Set-CmMediaMountAndShare -Target $t -deployConfig $deployConfig -Phase $Phase }
}

# Eject CM media from the top-level site servers after a successful phase. Mirrors
# Mount-CmIsoForPhase's target set (IncludeHidden) so a hidden site server's ISO/share
# isn't left mounted and baked into checkpoints / .memlabs exports.
function Dismount-CmIsoForPhase {
    param([object]$deployConfig, [int]$Phase)
    $targets = Get-CmMediaSiteServers -deployConfig $deployConfig -IncludeHidden |
        Where-Object { Test-MemLabsIncludeHiddenVmForPhase -Vm $_.Vm -Phase $Phase }
    foreach ($t in $targets) { Clear-CmMediaMount -Target $t -deployConfig $deployConfig -Phase $Phase }
}

# Mount CM media on the external top-level site servers referenced by
# cross-forest joiners, so their CMCB share serves extadsch to the joining
# domain's DC during Phase 2. No-op unless a cross-forest join is configured.
function Mount-CmIsoForExternalSchema {
    param([object]$deployConfig)
    foreach ($t in (Get-CmExternalSchemaServers -deployConfig $deployConfig)) {
        Set-CmMediaMountAndShare -Target $t -deployConfig $deployConfig -Phase 2
    }
}

function Dismount-CmIsoForExternalSchema {
    param([object]$deployConfig)
    foreach ($t in (Get-CmExternalSchemaServers -deployConfig $deployConfig)) {
        Clear-CmMediaMount -Target $t -deployConfig $deployConfig -Phase 2
    }
}

function Resolve-PhaseResult {
    <#
    .SYNOPSIS
    Reduce Start-Phase's return to the single boolean it meant to return.

    .DESCRIPTION
    Start-Phase is ~300 lines and calls a dozen helpers as bare statements
    (Build-ToolZipsForPhase2, Mount-/Dismount-*IsoForPhase, Clean-StaleToolZips,
    Invoke-Phase8PreInstallSnapshot ...). If any of them ever emits to the success
    stream, the caller's `$configured = Start-Phase ...` gets an ARRAY, and
    `-not $configured` on a multi-element array is FALSE -- so a phase that
    returned $false would be treated as a pass and New-Lab would roll on to the
    next phase. That exact defect has already been found twice in this codebase:
    Run-Test/New-Lab (beb5673d, the harness ran the next TEST after a failed build)
    and Install-Tools (723507fd, a failed tool injection reported a clean phase).

    Take the LAST boolean -- Start-Phase's own `return` is always last -- and treat
    "no boolean at all" as failure. Any non-boolean in the stream is a latent leak,
    so name what it was: that's the only way we'll find the offender.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Raw,
        [object]$Phase
    )

    $items = @($Raw)
    $bools = @($items | Where-Object { $_ -is [bool] })

    if ($items.Count -ne 1 -or $bools.Count -ne 1) {
        $shape = ($items | ForEach-Object {
                if ($null -eq $_) { '<null>' } else { "$($_.GetType().Name)='$("$_" -replace '\s+', ' ')'" }
            }) -join ' , '
        if ($shape.Length -gt 300) { $shape = $shape.Substring(0, 300) + '...' }
        Write-Log "[Phase $Phase] Start-Phase returned $($items.Count) object(s) instead of one boolean -- something in Start-Phase leaked to the success stream. Shape: [$shape]. Judging on the last boolean; suppress the leaking call with `$null = ." -Warning
    }

    if ($bools.Count -eq 0) {
        Write-Log "[Phase $Phase] Start-Phase returned no boolean at all; treating the phase as FAILED." -Failure
        return $false
    }
    return [bool]($bools[-1])
}

function Resolve-WaitPhaseResult {
    <#
    .SYNOPSIS
    Reduce Wait-Phase's return to the single tally object it meant to return.

    .DESCRIPTION
    Same defect class as Resolve-PhaseResult, one level down. Every caller reads
    $result.Failed / .Success / .Warning / .Elapsed / .Crashed, and PowerShell member
    enumeration turns each of those into an Object[] the moment ANYTHING else lands on
    Wait-Phase's success stream. A host-side `Write-Log ... -OutputStream` (it calls
    Write-Output) leaked one object when a job was stopped for waiting on a failed
    dependency; $result.Elapsed reached $global:BuildStats as an Object[] and
    Write-BuildSummary died on .ToString("hh\:mm\:ss") at the end of a 90-minute build.

    Take the LAST object carrying the tally's own members -- Wait-Phase's `return` is
    always last -- and name whatever else was in the stream so the leak gets fixed at
    its source rather than absorbed here forever.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Raw,
        [object]$Phase
    )

    $items = @($Raw)
    if ($items.Count -ne 1) {
        $shape = ($items | ForEach-Object { if ($null -eq $_) { '<null>' } else { $_.GetType().Name } }) -join ', '
        if ($shape.Length -gt 300) { $shape = $shape.Substring(0, 300) + '...' }
        Write-Log "[Phase $Phase] Wait-Phase returned $($items.Count) object(s) instead of one tally. Shape: [$shape]. Something in it leaked to the success stream; suppress it with `$null = or drop -OutputStream (that switch is for job scriptblocks only)." -Warning
    }

    $tally = @($items | Where-Object { $_ -and ($_.PSObject.Properties.Name -contains 'Crashed') })
    if ($tally.Count -eq 0) {
        throw "[Phase $Phase] Wait-Phase returned no tally object; treating the phase as FAILED."
    }
    $result = $tally[-1]
    foreach ($field in @('Failed', 'Success', 'Warning')) {
        $count = $result.$field
        if (($count -isnot [int] -and $count -isnot [long]) -or $count -lt 0) {
            throw "[Phase $Phase] Wait-Phase returned an invalid '$field' count; treating the phase as FAILED."
        }
    }
    if ($result.Elapsed -isnot [timespan] -or $result.Elapsed -lt [timespan]::Zero -or
        $null -eq $result.Crashed -or $result.Crashed -isnot [System.Collections.IEnumerable] -or $result.Crashed -is [string]) {
        throw "[Phase $Phase] Wait-Phase returned an invalid elapsed time or crash list; treating the phase as FAILED."
    }
    return $result
}

function Invoke-Phase8DscRecovery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$VmDomainName,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [Parameter(Mandatory)][scriptblock]$ProbeScriptBlock,
        [Parameter(Mandatory)][hashtable]$RecoveryState,
        [object[]]$ArgumentList,
        [object[]]$ProbeArgumentList,
        [string]$FailureText,
        [string]$DscSourcePath,
        [switch]$ProbeOnly
    )

    if (($RecoveryState.Attempts -isnot [int] -and $RecoveryState.Attempts -isnot [long]) -or
        $RecoveryState.Attempts -lt 0 -or $RecoveryState.Attempts -gt 2) {
        throw 'Phase 8 DSC recovery requires an attempt count between zero and two.'
    }
    $outcome = [pscustomobject]@{
        Succeeded = $false
        Deferred = $false
        Exhausted = $false
        Permanent = $false
        Ready = $false
        Result = $null
        Reason = ''
    }
    $permanentPattern = 'Could not find mandatory property|Compilation errors occurred|NODE_ROLE_UNRESOLVED|MOF_FOLDER_UNRESOLVED|RUN_GUID_MISMATCH|Cannot bind (argument|parameter)|Access is denied|Logon failure|user name or password is incorrect'
    while ($true) {
        $probe = $null
        for ($probeTry = 0; $probeTry -lt 2; $probeTry++) {
            try {
                $probe = Invoke-VmCommand -VmName $VmName -VmDomainName $VmDomainName -ScriptBlock $ProbeScriptBlock `
                    -ArgumentList $ProbeArgumentList -DisplayName 'DSC: Phase 8 recovery safety probe' -AsJob -TimeoutSeconds 60 -SessionMaxRetries 1
            }
            catch {
                if ($_.Exception -isnot [System.TimeoutException] -and
                    $_.Exception -isnot [System.IO.IOException] -and
                    $_.Exception -isnot [System.Management.Automation.Remoting.PSRemotingTransportException]) { throw }
                $probe = [pscustomobject]@{ ScriptBlockFailed = $true; ScriptBlockOutput = @(); ErrorDetails = @($_.Exception.Message) }
            }
            if (-not $probe -or $probe.ScriptBlockFailed -isnot [bool] -or -not $probe.ScriptBlockFailed) { break }
        }
        $outcome.Result = $probe
        if (-not $probe -or $probe.ScriptBlockFailed -isnot [bool]) {
            $outcome.Permanent = $true
            $outcome.Reason = 'Recovery safety probe returned an invalid result envelope.'
            return $outcome
        }
        if ($probe.ScriptBlockFailed) {
            $outcome.Exhausted = $true
            $outcome.Reason = 'Cannot verify recovery ownership/readiness after two read-only probes.'
            return $outcome
        }
        $probeMessages = @($probe.ScriptBlockOutput)
        if ($probeMessages.Count -ne 1 -or $probeMessages[0] -isnot [string]) {
            $outcome.Permanent = $true
            $outcome.Reason = 'Recovery safety probe returned invalid or ambiguous state.'
            return $outcome
        }
        $probeStatus = $probeMessages[0]
        if ($probeStatus -eq 'ALREADY_COMPLETE') {
            $outcome.Succeeded = $true
            return $outcome
        }
        if ($probeStatus -in @('LCM_Busy', 'LCM_PendingReboot', 'WORKFLOW_RUNNING', 'MOF_NOT_READY', 'REBOOT_STATE_UNKNOWN')) {
            $outcome.Deferred = $true
            $outcome.Reason = $probeStatus
            return $outcome
        }
        if ($probeStatus -ne 'READY' -or $FailureText -match $permanentPattern) {
            $outcome.Permanent = $true
            $outcome.Reason = if ($probeStatus -ne 'READY') { $probeStatus } else { $FailureText }
            return $outcome
        }
        if ($ProbeOnly) {
            $outcome.Ready = $true
            return $outcome
        }
        if ($RecoveryState.Attempts -ge 2) {
            $outcome.Exhausted = $true
            if (-not $outcome.Reason) { $outcome.Reason = 'The two automatic DSC recovery attempts were already used.' }
            return $outcome
        }
        try {
            $result = Invoke-VmCommand -VmName $VmName -VmDomainName $VmDomainName -ScriptBlock $ScriptBlock `
                -ArgumentList $ArgumentList -DisplayName 'DSC: Phase 8 automatic recovery' -AsJob -TimeoutSeconds 300 -SessionMaxRetries 1
        }
        catch {
            if ($_.Exception -isnot [System.TimeoutException] -and
                $_.Exception -isnot [System.IO.IOException] -and
                $_.Exception -isnot [System.Management.Automation.Remoting.PSRemotingTransportException]) { throw }
            $result = [pscustomobject]@{ ScriptBlockFailed = $true; ScriptBlockOutput = @(); ErrorDetails = @($_.Exception.Message) }
        }
        $outcome.Result = $result
        if ($result -and $result.ScriptBlockFailed -is [bool] -and -not $result.ScriptBlockFailed) {
            $messages = @($result.ScriptBlockOutput)
            if ($messages.Count -eq 1 -and $messages[0] -in @('LCM_Busy', 'LCM_PendingReboot', 'WORKFLOW_RUNNING', 'MOF_NOT_READY', 'REBOOT_STATE_UNKNOWN')) {
                $outcome.Deferred = $true
                $outcome.Reason = [string]$messages[0]
                return $outcome
            }
            if ($messages.Count -eq 1 -and $messages[0] -eq 'ALREADY_COMPLETE') {
                $outcome.Succeeded = $true
                return $outcome
            }
        }

        $RecoveryState.Attempts++
        Write-Log "[Phase 8]: ${VmName}: automatic DSC recovery attempt $($RecoveryState.Attempts)/2." -Warning
        if (-not $result -or $result.ScriptBlockFailed -isnot [bool]) {
            $outcome.Permanent = $true
            $outcome.Reason = 'Recovery returned an invalid result envelope.'
            return $outcome
        }
        $detail = (@($result.ErrorDetails) + @($result.ScriptBlockOutput) | Where-Object { $_ }) -join '; '
        $outcome.Reason = $detail
        if ($detail -match $permanentPattern -or @($result.ScriptBlockOutput) -contains 'COMPILE_FAILED') {
            $outcome.Permanent = $true
            return $outcome
        }
        if (-not $result.ScriptBlockFailed -and @($result.ScriptBlockOutput).Count -eq 1 -and
            $result.ScriptBlockOutput -contains 'STARTED') {
            $outcome.Succeeded = $true
            return $outcome
        }
        if (-not $result.ScriptBlockFailed -and
            (@($result.ScriptBlockOutput) -contains 'SCRIPT_NOT_FOUND' -or
                @($result.ScriptBlockOutput) -contains 'MOF_NOT_FOUND')) {
            if ([string]::IsNullOrWhiteSpace($DscSourcePath) -or -not (Test-Path -LiteralPath $DscSourcePath -PathType Leaf)) {
                $outcome.Permanent = $true
                $outcome.Reason = "The host Phase 8 DSC source is missing: $DscSourcePath"
                return $outcome
            }
            if ($RecoveryState.Attempts -lt 2) {
                $copied = Copy-ItemSafe -VmName $VmName -VmDomainName $VmDomainName -Path $DscSourcePath `
                    -Destination 'C:\staging\DSC\phases' -Force -RequireDomainIdentity
                if (-not $copied) { $outcome.Reason = 'Could not restore the guest Phase 8 DSC source.' }
            }
        }
        elseif (-not $result.ScriptBlockFailed) {
            $outcome.Permanent = $true
            $outcome.Reason = "Unexpected recovery status: $detail"
            return $outcome
        }
        if ($RecoveryState.Attempts -lt 2) {
            Write-Log "[Phase 8]: ${VmName}: transient DSC recovery failure; reconnecting for the remaining attempt. $($outcome.Reason)" -Warning
            Start-Sleep -Seconds 5
        }
    }
}

function Start-Phase {

    param(
        [int]$Phase,
        [object]$deployConfig,
        [switch]$WhatIf
    )

    if ($WhatIf) {
        Write-Log "[WhatIf] Will Start Phase $Phase"
        return $true
    }

    if ($Phase -eq 0) {
        try {
            $registeredNames = @((Get-VM -ErrorAction Stop).Name)
            $missingRequiredVMs = @($deployConfig.virtualMachines | Where-Object {
                    (-not (Test-MemLabsContextOnlyVM -VM $_)) -and
                    ($_.hidden -or ($deployConfig.parameters.RequireExistingVMs -and
                        -not ($_.role -eq 'AADClient' -and $deployConfig.parameters.AllowAADClientRecovery))) -and
                    $_.vmName -notin $registeredNames
                })
            if ($missingRequiredVMs.Count -gt 0) {
                Write-RedX "[Phase 0] Required VMs do not exist in Hyper-V: $($missingRequiredVMs.vmName -join ', '). Aborting before VM preparation. Re-run from Phase 1 to create missing lab VMs; restore missing hidden/external dependencies separately." -WriteLog
                return $false
            }
        }
        catch {
            Write-Exception -ExceptionInfo $_
            Write-RedX "[Phase 0] Hyper-V inventory could not be verified; aborting before VM preparation." -WriteLog
            return $false
        }
    }

    # ExistingDCName only means a VM with role DC exists on this host -- not that it is
    # promoted and serving DNS. After a failed first attempt it is a leftover, unpromoted
    # VM, and every removal below then reports "record not found" for a zone nobody could
    # read. Ask the DC once instead of 15 times.
    $dcServesDns = $false
    if ($deployConfig.parameters.ExistingDCName -and $Phase -eq 1) {
        $dcName = $deployConfig.parameters.ExistingDCName
        $dnsZone = $deployConfig.vmOptions.domainName
        # Probe only a DC that is actually here: Invoke-VmCommand on a missing VM makes
        # Get-VMSession log an ERROR before this code can decide anything, so a brand-new
        # domain reported a failure it did not have.
        if (-not (Get-VM2 -Fallback -Name $dcName -ErrorAction SilentlyContinue)) {
            Write-Log "[Phase $Phase] No DNS/AD cleanup needed: DC '$dcName' does not exist on this host yet (new domain)." -LogOnly
        }
        else {
            $zoneProbe = Invoke-VmCommand -VmName $dcName -VmDomainName $dnsZone -SuppressLog -ScriptBlock {
                $null = Get-DnsServerZone -Name $using:dnsZone -ErrorAction Stop
            }
            $dcServesDns = ($zoneProbe -and -not $zoneProbe.ScriptBlockFailed)
            if (-not $dcServesDns) {
                Write-Log "[Phase $Phase] Skipping DNS/AD cleanup: '$dcName' exists but is not serving zone '$dnsZone' -- not promoted yet. Nothing could be removed from it."
            }
        }
    }

    # Remove DNS records for VM's in this config, if the DC can actually answer
    if ($dcServesDns) {
        $existingDC = $deployConfig.parameters.ExistingDCName
        # Which VMs are already on this host decides both which VMs get cleaned
        # and, below, whether a SQLAO cluster still has a surviving node.
        $existingVmNameSet = @((Get-List -Type VM -SmartUpdate -DomainName $deployConfig.vmOptions.domainName).vmName)
        # Scope DNS removal to ONLY the VMs Phase 1 will actually (re)create.
        if ($global:ForcePhase1VmNames -and $global:ForcePhase1VmNames.Count -gt 0) {
            # Phase 1 was forced for specific VMs only (e.g. AADClient cleanup).
            $dnsTargets = @($deployConfig.virtualMachines | Where-Object { $_.vmName -in $global:ForcePhase1VmNames })
            Write-Log "[Phase $Phase] Removing DNS records for re-created VM(s): $($global:ForcePhase1VmNames -join ', ')"
        }
        else {
            # Only VMs that DON'T already exist as Hyper-V VMs get created this
            # run -- Phase 1's job loop skips existing ones via the same
            # $existingVMs check. Removing DNS for VMs we aren't touching
            # de-registers healthy, running machines and forces a needless
            # domain-wide DNS re-registration cycle on every partial re-run.
            $dnsTargets = @($deployConfig.virtualMachines | Where-Object { -not ($_.hidden) -and ($_.vmName -notin $existingVmNameSet) })
            if ($dnsTargets.Count -gt 0) {
                Write-Log "[Phase $Phase] Removing DNS records for VM(s) to be created: $(($dnsTargets.vmName) -join ', ')"
            }
            else {
                Write-Log "[Phase $Phase] No new VMs to create; skipping DNS record removal."
            }
        }
        $blockingAdObjects = New-Object System.Collections.Generic.List[string]
        foreach ($item in $dnsTargets) {
            Remove-DnsRecord -DCName $existingDC -Domain $deployConfig.vmOptions.domainName -RecordToDelete $item.vmName

            # A replacement BDC cannot reuse a controller name the way an ordinary
            # member join reuses a machine account. Install-ADDSDomainController
            # rejects the old DC object with "The specified account already exists."
            # Remove it only when this BDC is absent from Hyper-V and Phase 1 is about
            # to recreate it; existing BDCs are never touched by this path.
            if ($item.role -eq 'BDC') {
                $adOutcome = Remove-StaleAdComputer -DCName $existingDC -Domain $deployConfig.vmOptions.domainName -ComputerName $item.vmName -Reason "BDC rebuild of $($item.vmName)"
                if ("$adOutcome" -notin @('Removed', 'NotPresent')) { $blockingAdObjects.Add($item.vmName) }
                $metadataOutcome = Remove-StaleAdDomainControllerMetadata -DCName $existingDC -Domain $deployConfig.vmOptions.domainName -ComputerName $item.vmName -Reason "BDC rebuild of $($item.vmName)"
                if ("$metadataOutcome" -notin @('Removed', 'NotPresent')) { $blockingAdObjects.Add("$($item.vmName) Sites/Services metadata") }
            }

            # SQLAO: when a node is recreated, also clear the cluster's virtual
            # DNS records -- the Cluster Name A record and the AG listener A
            # record. WSFC and the AG listener register these against the
            # node/listener IPs; left stale from the prior incarnation they
            # resolve the cluster/listener name to a dead address until the
            # rebuilt cluster re-registers (and a stale cluster-name record on
            # the old subnet is exactly the kind of thing that breaks a rebuilt
            # cluster). Only the primary node config carries ClusterName /
            # AlwaysOnListenerName. Remove-DnsRecord no-ops quietly when the
            # record is already gone.
            if ($item.role -eq 'SQLAO') {
                if ($item.ClusterName) {
                    Remove-DnsRecord -DCName $existingDC -Domain $deployConfig.vmOptions.domainName -RecordToDelete $item.ClusterName
                }
                if ($item.AlwaysOnListenerName) {
                    Remove-DnsRecord -DCName $existingDC -Domain $deployConfig.vmOptions.domainName -RecordToDelete $item.AlwaysOnListenerName
                }

                # The CNO/VCO computer objects outlive the VMs too, and unlike the
                # DNS records nothing ever puts them back into a usable state: the
                # DC prestages them with ADComputer's EnabledOnCreation, which does
                # nothing to an object that already exists, so the CNO stays ENABLED
                # from the last build and New-Cluster refuses it. Only purge when no
                # node of this cluster survives -- if the partner VM is still here it
                # may be running the cluster, and deleting its CNO would break it.
                $partnerSurvives = $item.OtherNode -and ($item.OtherNode -in $existingVmNameSet)
                foreach ($adName in @($item.ClusterName, $item.AlwaysOnListenerName)) {
                    if (-not $adName) { continue }
                    if ($partnerSurvives) {
                        Write-Log "[Phase $Phase] Keeping AD computer object '$adName': partner node '$($item.OtherNode)' still exists, so the cluster may be live." -LogOnly
                        continue
                    }
                    $adOutcome = Remove-StaleAdComputer -DCName $existingDC -Domain $deployConfig.vmOptions.domainName -ComputerName $adName -Reason "SQLAO rebuild of $($item.vmName)"
                    if ("$adOutcome" -notin @('Removed', 'NotPresent')) { $blockingAdObjects.Add($adName) }
                }

                # The file server normally survives the rebuild, so its AG seeding
                # backups outlive the database they were taken from. Purged even when
                # the partner node survives: unlike the CNO these are inert files that
                # setup rewrites, and a stale one is exactly what fails the restore.
                if ($item.ClusterName -and $item.FileServerVM) {
                    $clusterNoPrefix = Remove-VmNamePrefix -Name $item.ClusterName -Prefix $deployConfig.vmOptions.prefix
                    Clear-SqlAoBackupShare -FileServerVM $item.FileServerVM -Domain $deployConfig.vmOptions.domainName -BackupLocalPath "F:\$clusterNoPrefix-Backup" -Reason "SQLAO rebuild of $($item.vmName)" | Out-Null
                }
            }
        }

        Assert-StaleAdCleanupSucceeded -BlockingAdObjects $blockingAdObjects -DCName $existingDC -Phase $Phase
    }

    # Pre-allocate DHCP IPs for every VM before Phase 1 jobs start.
    # This runs serially so there are no race conditions, and every VM's
    # config gets an AssignedIP that New-VirtualMachine uses to create
    # the reservation immediately after creating the NIC.
    if ($Phase -eq 1) {

        # Memory pre-flight. Phase 1 starts every new VM concurrently for file
        # injection, so the host has to hold ALL their startup memory at once
        # on top of the OS/Hyper-V baseline and the ~N concurrent VM_Create job
        # processes that mount and inject VHDs. Re-check immediately before
        # creation because available memory can change after validation; a
        # config that fit earlier can still OOM mid-phase and force a full
        # rollback (seen on
        # wacky.sandwich.lab: ZZ-TURNIP, the 25th VM, failed to start with
        # 0x8007000E at ~93GB committed on a 128GB host). Re-check here against
        # REAL available memory and let the user bail before any VM is created.
        # Default to abort so unattended runs do not proceed into a predictable
        # OOM failure and full Phase 1 rollback.
        try {
            $existingVmNames = (Get-List -Type VM -SmartUpdate).vmName
            $newVMs = @($deployConfig.virtualMachines | Where-Object { -not $_.hidden -and $_.vmName -notin $existingVmNames })
            if ($newVMs.Count -gt 0) {
                $newStartupGB = [Math]::Round((($newVMs.memory | ForEach-Object { $_ / 1 } | Measure-Object -Sum).Sum) / 1GB, 1)
                $availMB = $null
                try { $availMB = (Get-Counter '\Memory\Available MBytes' -ErrorAction Stop).CounterSamples[0].CookedValue } catch {}
                if ($availMB) {
                    $availGB = [Math]::Round($availMB / 1024, 1)
                    # Reserve headroom for Hyper-V root-partition per-VM overhead
                    # and the concurrent Phase 1 job processes injecting VHDs.
                    $hostReserveGB = Get-HostMemoryReserveGB
                    $needGB = [Math]::Round($newStartupGB + $hostReserveGB, 1)

                    if ($needGB -gt $availGB) {
                        # Wait before asking. On a cumulative CSTest run the previous
                        # lab's VMs are still ballooning down, and available memory
                        # genuinely moves (the CSTest2-H failure sampled 12.8 -> 1.3 ->
                        # 8.8GB inside three minutes). A short wait costs nothing next
                        # to a 22-minute OOM rollback.
                        $waitDeadline = (Get-Date).AddMinutes(4)
                        while ($needGB -gt $availGB -and (Get-Date) -lt $waitDeadline) {
                            Write-Progress2 "Phase 1" -Status "Waiting for host memory: need ~${needGB}GB, ${availGB}GB available" -force
                            Start-Sleep -Seconds 15
                            try { $availMB = (Get-Counter '\Memory\Available MBytes' -ErrorAction Stop).CounterSamples[0].CookedValue } catch { break }
                            $availGB = [Math]::Round($availMB / 1024, 1)
                        }
                    }

                    if ($needGB -gt $availGB) {
                        Write-OrangePoint "[Phase 1] Memory pre-flight: creating $($newVMs.Count) VM(s) needs ~$($newStartupGB)GB startup + $($hostReserveGB)GB host reserve = $($needGB)GB, but only $($availGB)GB is currently available. The build may run out of memory mid-phase and roll back." -WriteLog
                        # Name the VMs holding the RAM. Without this the operator sees a
                        # shortfall with no idea which lab to shut down. NOT -OutputStream:
                        # that mode is for job scriptblocks and would leak into Start-Phase's
                        # pass/fail return without printing anything extra to the console.
                        Write-HostMemoryPressureDiag -Context "Phase 1 pre-flight shortfall (need ${needGB}GB, have ${availGB}GB)"
                        # ...and whether PowerShell itself is part of the problem: leftover
                        # job workers hold ~300MB each and are invisible in the VM totals.
                        $null = Write-PowerShellJobLeakDiag -Context 'Phase 1 pre-flight shortfall'

                        $memResp = Read-YesOrNoWithTimeout -timeout 30 -prompt "Continue Phase 1 anyway? (y/N)" -Default "n"
                        # Require an explicit single 'y'. The old test was
                        # `-eq "n"` on $memResp.ToString(), which silently CONTINUES for
                        # every other value -- a leaked object, an array, $null, anything.
                        # On the one run this ever fired (CSTest2-H, unattended at 01:35)
                        # it did not abort, and the log recorded nothing about why. Log
                        # exactly what came back so a repeat is diagnosable.
                        $memAnswer = "$(@($memResp) | Where-Object { "$_" -match '^[YyNn]$' } | Select-Object -Last 1)"
                        $memResponseCount = @($memResp | Where-Object { $null -ne $_ }).Count
                        Write-Log "[Phase 1] Memory pre-flight prompt returned type='$(if ($null -eq $memResp) { '<null>' } else { $memResp.GetType().Name })' count=$memResponseCount raw='$(@($memResp) -join '|')' -> answer='$memAnswer'" -LogOnly
                        if ($memAnswer -notmatch '^[Yy]$') {
                            Write-RedX "[Phase 1] Aborting: insufficient available memory (~$($needGB)GB needed, $($availGB)GB available after waiting). Shut down VMs from a previous lab, or re-run and answer 'y' to proceed anyway." -WriteLog
                            return $false
                        }
                        Write-Log "[Phase 1] Memory pre-flight: operator chose to continue despite the shortfall." -LogOnly
                    }
                    else {
                        Write-Log "[Phase 1] Memory pre-flight OK: ~$($newStartupGB)GB startup + $($hostReserveGB)GB reserve = $($needGB)GB <= $($availGB)GB available." -LogOnly
                    }
                }
            }
        }
        catch {
            Write-Log "[Phase 1] Memory pre-flight check skipped (non-fatal): $_" -LogOnly
        }

        $ipAllocationReady = Set-DeployConfigIPAddresses -DeployConfig $deployConfig
        if (-not $ipAllocationReady) {
            Write-RedX "[Phase 1] Aborting before VM creation: deterministic IP pre-allocation could not prove unique ownership for every requested address." -WriteLog
            return $false
        }
        # GenConfig can author a relay to a new dynamically addressed DPMP
        # before that VM has an AssignedIP. Re-resolve immediately after the
        # serial allocator stamps every VM so Phase 1 notes and all later
        # phases carry the concrete, conflict-checked target address.
        $resolvedOsdPaths = @(Get-OsdPxePaths -Config $deployConfig)
        $deployConfig | Add-Member -MemberType NoteProperty -Name 'osdPxePaths' -Value $resolvedOsdPaths -Force
        $unresolvedRelayPaths = @($resolvedOsdPaths | Where-Object {
                $_.mode -eq 'Relay' -and -not $_.distributionPointIPv4
            })
        if ($unresolvedRelayPaths.Count -gt 0) {
            $details = @($unresolvedRelayPaths | ForEach-Object {
                    "$($_.clientNetwork) -> $($_.relayVM) -> $($_.distributionPointVM)"
                }) -join '; '
            Write-Log "[Phase 1] OSD relay target IP remained unresolved after pre-allocation: $details" -Failure
            return $false
        }
    }

    # Linux Proxy Squid install is dispatched as a per-VM job through
    # Start-PhaseJobs in Phase 2 (see $global:Proxy_Install), so it shows
    # up in the same Wait-Phase progress block as the DC/client jobs and
    # benefits from the same lifetime/error handling.

    # Pre-build tools zips on the host so Phase 2 jobs skip Compress-Archive.
    # NOTE: every helper called at statement level in this function is $null-assigned.
    # Start-Phase's return value is the phase pass/fail gate in New-Lab, and anything
    # one of these emits to the success stream would turn it into a truthy array.
    if ($Phase -eq 2) {
        if (-not (Initialize-LocaleMediaForPhase2 -DeployConfig $deployConfig)) {
            Write-Log '[Phase 2] Locale media preparation failed; aborting before worker dispatch.' -Failure
            return $false
        }
        $null = Build-ToolZipsForPhase2 -deployConfig $deployConfig
    }

    # Mount the SQL ISO to each SQL VM just before Phase 4 installs SQL from it.
    # The single DVD drive is free here because the create-time CM/OSD copies
    # already ejected. Idempotent on -StartPhase 4 reruns.
    if ($Phase -eq 4) {
        if (-not (Mount-SqlIsoForPhase -deployConfig $deployConfig)) {
            Write-Log '[Phase 4] SQL media preparation failed; aborting before worker dispatch.' -Failure
            return $false
        }
    }

    # Cross-forest: mount the CM ISO on the EXTERNAL top-level site servers before
    # Phase 2 so a joining domain's DC can read their CMCB share for schema
    # extension. No-op for URL-download CM versions / non-cross-forest configs.
    # (Local site-server CM mounts happen in the Phase 8/9 block below, before
    # Start-PhaseJobs.)
    if ($Phase -eq 2) {
        $null = Mount-CmIsoForExternalSchema -deployConfig $deployConfig
    }

    # Allocate the SQLAO cluster heartbeat IPs (10.250.251.x) once, serially, here
    # -- before the parallel Phase 5 jobs fan out -- so every node gets a unique IP
    # with no mutex and no cross-job race. Only Phase 5 needs these.
    if ($Phase -eq 5) {
        # Get-SQLAOConfig returns nothing when no cluster IP is known for an owner
        # node, and the absence then travels silently: Get-Phase5ConfigurationData
        # still adds the pair (and its file server) to AllNodes, so Phase5.ps1
        # compiles NTFSAccessEntry/SmbShare/SqlRole resources with NULL keys and NULL
        # array elements. The DC's multi-node MOF dies ~30s later with "identical key
        # properties" and "Initializer not valid" -- an error that names neither the
        # VM nor the cause, and that fails every HEALTHY cluster in the config too.
        # Refuse to compile instead.
        $sqlaoMissingConfig = @($deployConfig.virtualMachines | Where-Object {
                $_.role -eq 'SQLAO' -and $_.OtherNode -and -not $_.hidden -and -not ($_.thisParams -and $_.thisParams.SQLAO)
            })
        if ($sqlaoMissingConfig.Count -gt 0) {
            foreach ($owner in $sqlaoMissingConfig) {
                $ownerVm = Get-VM2 -Name $owner.vmName -Fallback
                $reason = if ($ownerVm) {
                    "no cluster IP is assigned to it. Cluster/AG IPs are allocated in Phase 1, which -StartPhase 5 skips"
                }
                else {
                    "the VM does not exist in Hyper-V"
                }
                Write-RedX "[Phase 5] $($owner.vmName): cluster '$($owner.ClusterName)' has no SQLAO configuration -- $reason." -WriteLog
            }
            Write-RedX "[Phase 5] Aborting before the DSC compile: the above node(s) would produce an invalid MOF and fail every cluster in this config. Re-run from Phase 1 (or remove the incomplete SQLAO node(s) from the config)." -WriteLog
            return $false
        }

        $null = Set-SQLAOHeartbeatIPs -DeployConfig $deployConfig
    }

    # Phase 8/9 CM media: take the pre-install rollback snapshot and mount the CM
    # media BEFORE Start-PhaseJobs dispatches the DSC workers -- mirroring the
    # Phase 4 SQL ISO mount above. The ordering here is deliberate and load-bearing:
    #   1. Snapshot FIRST, while NO CM ISO is attached anywhere, so the rollback
    #      checkpoint never captures the host ISO path (this is the reason the mount
    #      used to be deferred until after Start-PhaseJobs).
    #   2. Mount the CM media SECOND and let drive letters settle, so the media is
    #      present and lettered before any guest CM setup runs.
    # Because the discs are locked in up front and never churned mid-phase, the old
    # host-side probe / DVD-reset race (cache disc grabbing D: while the CM disc
    # came up letterless -> false "media not visible" -> CMCB share never created
    # -> DC extadsch deadlock) can no longer happen. No-op for URL-download CM
    # versions; idempotent on -StartPhase reruns.
    if ($Phase -eq 8 -or $Phase -eq 9) {
        # Only mount CM media when this phase actually has DSC work. Phase 9
        # (multi-forest secondary/passive add) is a NO-OP unless there is a hidden
        # cross-domain Primary, and Phase 8 is a no-op on a -StartPhase run whose
        # site servers are already installed. Without this gate, Mount-CmIsoForPhase
        # still mounts + probes + DVD-resets the CM media on every top-level site
        # server for a phase that then reports "No VMs need this step. Skipping." --
        # wasteful churn that can even wedge the guest optical stack (observed:
        # Phase 9 "CM media not visible ... clean DVD reset" immediately before
        # "No VMs need this step"). Gate on the SAME pure config-data builder
        # Start-PhaseJobs uses to decide applicability (Get-PhaseNConfigurationData
        # returns null when no Windows DSC node needs the phase). Call the builder
        # directly -- NOT Get-ConfigurationData -- to avoid its critical-VM
        # verification side effect running twice.
        try {
            $cmConfigurationData = if ($Phase -eq 9) {
                Get-Phase9ConfigurationData -deployConfig $deployConfig
            }
            else {
                Get-Phase8ConfigurationData -deployConfig $deployConfig
            }
            $cmConfigurationData = Select-MemLabsPhaseConfigurationData -ConfigurationData $cmConfigurationData -DeployConfig $deployConfig -Phase $Phase
            $missingCmNodes = @(Get-MissingHyperVNodes -ConfigurationData $cmConfigurationData | Select-Object -Unique)
            if ($missingCmNodes.Count -gt 0) {
                Write-RedX "[Phase $Phase] Required DSC VMs do not exist in Hyper-V: $($missingCmNodes -join ', '). Aborting before snapshots, CM media preparation, or job dispatch. Re-run from Phase 1 to re-create them, or remove them from the config." -WriteLog
                return $false
            }
        }
        catch {
            Write-Exception -ExceptionInfo $_
            Write-RedX "[Phase $Phase] CM configuration/inventory preflight failed; aborting before snapshots, CM media preparation, or job dispatch." -WriteLog
            return $false
        }
        if ($cmConfigurationData) {
            if ($Phase -eq 8) {
                Write-Log "[Phase 8] Reconciling ConfigMgr setup proxy clients before prerequisite download." -LogOnly
                if (-not (Sync-CmSetupProxyClients -deployConfig $deployConfig)) {
                    Write-Log "[Phase 8] ConfigMgr setup proxy reconciliation failed; refusing to run setupdl with unverified proxy-only egress." -Failure
                    return $false
                }
                $snapshotReady = Invoke-Phase8PreInstallSnapshot -deployConfig $deployConfig
                if (-not $snapshotReady) {
                    Write-RedX "[Phase 8] Required pre-install rollback snapshot failed; aborting before CM media preparation or job dispatch." -WriteLog
                    return $false
                }
            }
            $null = Mount-CmIsoForPhase -deployConfig $deployConfig -Phase $Phase
        }
        else {
            Write-Log "[Phase $Phase] No DSC nodes need this phase; skipping CM media mount (avoids churning the optical stack for a no-op phase)." -LogOnly
        }
    }

    # Start Phase
    $start = Start-PhaseJobs -Phase $Phase -deployConfig $deployConfig
    # Hard-fail when a phase's preflight (e.g. the Phase 8 SQL-admin self-heal)
    # couldn't remediate. Returning $false here breaks the New-Lab phase loop
    # immediately so other VMs don't sit waiting through CM Setup's own multi-
    # hour internal timeouts on dependencies that we already know are broken.
    if (-not $start -or $start.Applicable -isnot [bool] -or
        $start.Failed -isnot [int] -or $start.Failed -lt 0 -or
        $start.PreflightFailed -or ($start.Applicable -and -not $start.Jobs) -or
        (-not $start.Applicable -and $start.Failed -gt 0)) {
        Write-RedX "[Phase $Phase] Preflight checks failed; aborting before any per-VM jobs are dispatched. See log for details." -WriteLog
        return $false
    }
    if (-not $start.Applicable) {
        $phaseSkipMessage = "[Phase $Phase] No VMs need this step. Skipping."
        Write-OrangePoint $phaseSkipMessage -ForegroundColor Yellow
        Write-Log $phaseSkipMessage -LogOnly
        $global:PhaseSkipped = $true
        return $true
    }
    $global:PhaseSkipped = $false

    try {
        $result = Resolve-WaitPhaseResult -Raw (Wait-Phase -Phase $Phase -Jobs $start.Jobs -AdditionalData $start.AdditionalData -DeployConfig $deployConfig) -Phase $Phase
    }
    catch {
        Write-Exception -ExceptionInfo $_
        Write-RedX "[Phase $Phase] Job waiting or result validation failed; aborting the deployment. $($_.Exception.Message)" -WriteLog
        return $false
    }

    $result.Failed += $start.Failed

    # Phase 2 builds tool zips keyed by fingerprint. Clean up any stale
    # zips from previous runs that are no longer referenced.
    if ($Phase -eq 2) {
        $null = Clean-StaleToolZips
    }

    # Hidden existing site servers skip New-VmNote, so persist the effective
    # hierarchy options once all Phase 8 workers have succeeded. A verified
    # write is required: otherwise the next extension reconstructs stale state.
    if ($Phase -eq 8 -and $result.Failed -eq 0) {
        try {
            $null = Sync-AddToExistingCmOptionsNotes -DeployConfig $deployConfig
        }
        catch {
            Write-Log "[Phase 8] Failed to persist add-to-existing ConfigMgr options: $($_.Exception.Message)" -Failure
            $result.Failed++
        }
    }

    # Eject the SQL ISO after a SUCCESSFUL Phase 4. On failure leave it mounted
    # so the VM can be inspected; a -StartPhase 4 retry re-mounts idempotently.
    if ($Phase -eq 4 -and $result.Failed -eq 0) {
        $null = Dismount-SqlIsoForPhase -deployConfig $deployConfig
    }

    # Eject the CM ISO + drop the CMCB share after a SUCCESSFUL CM phase, so the
    # host ISO path isn't baked into checkpoints / .memlabs exports. On failure
    # leave it mounted for inspection; a -StartPhase retry re-mounts idempotently.
    if ($Phase -eq 2 -and $result.Failed -eq 0) {
        $null = Dismount-CmIsoForExternalSchema -deployConfig $deployConfig
    }
    if (($Phase -eq 8 -or $Phase -eq 9) -and $result.Failed -eq 0) {
        $null = Dismount-CmIsoForPhase -deployConfig $deployConfig -Phase $Phase
    }

    Write-Log "[Phase $Phase] Jobs completed; $($result.Success) success, $($result.Warning) warnings, $($result.Failed) failures. Time: $($result.Elapsed)"

    # Record per-phase stats
    if ($global:BuildStats) {
        $vmCount = ($start.Success + $start.Failed)
        $global:BuildStats.Phases[$Phase] = @{
            Elapsed = $result.Elapsed
            Success = $result.Success
            Warning = $result.Warning
            Failed  = $result.Failed
            VMCount = $vmCount
        }
    }

    if ($result.Failed -gt 0) {
        return $false
    }

    if ($Phase -eq 3) {
        try { $null = Invoke-MemLabsRequestedDirectoryBindings -DeployConfig $deployConfig }
        catch {
            Write-Log "[Phase 3] Requested directory authorization failed: $($_.Exception.Message)" -Failure
            return $false
        }
    }

    # Provision requested relays after Linux setup; Phase 8 repeats only that scope.
    if ($Phase -eq 3 -and @($deployConfig.virtualMachines | Where-Object { $_.role -eq 'DHCPRelay' }).Count -gt 0) {
        try {
            Write-Log "[Phase 3] Reconciling DHCP relay networking and service state after Linux role setup." -Activity
            $null = Sync-MemLabsRequestedDhcpRelays -DeployConfig $deployConfig
        }
        catch {
            Write-Log "[Phase 3] DHCP relay reconciliation failed: $($_.Exception.Message)" -Failure
            return $false
        }
    }

    # After Phase 2 (domain-join + initial member config) succeeds, push proxy
    # client settings to any VM with useProxy=true. Done from the host over
    # PSDirect so we don't have to thread proxy config through DSC. No-op if
    # no Proxy VM or no opted-in clients are present.
    if ($Phase -eq 2) {
        $postPhaseTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $postPhaseScope = [System.Collections.Generic.List[string]]::new()

        # Flip Linux VMs (incl. the Proxy itself) from bootstrap public DNS
        # to the DC's DNS first, so the Proxy can resolve internal names
        # and clients pointed at it land on a fully-configured upstream.
        $hasLinux = @($deployConfig.virtualMachines | Where-Object { (Test-VmIsLinux -Vm $_) -and -not $_.hidden }).Count -gt 0
        if ($hasLinux) {
            $null = Set-LinuxVmsDcDns -DeployConfig $deployConfig
            $postPhaseScope.Add("Linux DNS")
        }

        # NOTE: Set-WindowsClientProxyForConfig used to run here as a serial
        # foreach over Windows clients. Per-VM proxy client config now lives in
        # $global:VM_Config (Phase 2 post-DSC block) so it parallelizes with
        # every other per-VM Phase 2 job. The function remains callable for
        # Fix-* scripts and manual reruns.

        # Per-deploy enforcement covers brand-new VMs whose useProxy lives only
        # in deployConfig (VM Notes not yet written on first-run cases). Only
        # run/label when a VM actually opts into the proxy -- with no useProxy
        # VM the call is a pure no-op, so there's nothing to log.
        $hasProxy = @($deployConfig.virtualMachines | Where-Object { $_.useProxy -eq $true -and -not $_.hidden }).Count -gt 0
        if ($hasProxy) {
            Set-VmProxyEnforcementForConfig -deployConfig $deployConfig | Out-Null
            $postPhaseScope.Add("Proxy config")
        }
        # NOTE: Cross-lab reconciliation (Set-VmProxyEnforcementForAllLabs)
        # runs from New-Lab.ps1 after Phase 11 succeeds, to clear stale ACLs
        # from VMs whose useProxy was flipped off. The ACL set itself is
        # fixed (RFC 1918 allow + deny public ports), so no subnet-union
        # timing concerns exist.

        # Clean up stale tool zips from previous runs that are no longer
        # referenced. Keeps current-fingerprint zips so reruns skip rebuild.
        $null = Clean-StaleToolZips

        $postPhaseTimer.Stop()
        if ($postPhaseScope.Count -gt 0) {
            Write-Log "[Phase 2] Post-processing ($($postPhaseScope -join ', ')) completed. Time: $($postPhaseTimer.Elapsed.ToString("hh\:mm\:ss"))"
        }
        if ($global:BuildStats -and $global:BuildStats.Phases.ContainsKey(2)) {
            $global:BuildStats.Phases[2].Elapsed += $postPhaseTimer.Elapsed
        }
    }

    return $true
}

function Start-NormalJobs {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
        Justification = 'deployConfigCopy/devBranchValue/azureFileList/localAdmin are consumed via $using: inside Start-Job/Start-ThreadJob scriptblocks, which PSScriptAnalyzer cannot trace.')]
    param (
        [object]$machines,
        [object]$scriptBlock,
        [object]$phase,
        [Object]$argument1,
        [Object]$argument2,
        [Object]$argument3,
        [switch]$MaintenanceDiagnostics,
        # When set and Start-ThreadJob is available (PS7+ with ThreadJob
        # module), spawn ThreadJobs instead of Start-Job. ThreadJobs share
        # the parent process and its already-loaded modules/assemblies, so
        # each worker skips powershell.exe startup (~1s) and Hyper-V /
        # DhcpServer module imports (~2-3s). Falls back to Start-Job when
        # ThreadJob isn't available. Throttle limit is set generously since
        # ThreadJobs are cheap; caller-controlled via -ThreadJobThrottle.
        [switch]$PreferThreadJob,
        [int]$ThreadJobThrottle = 16
    )

    $useThreadJob = $PreferThreadJob.IsPresent -and (Get-Command -Name Start-ThreadJob -ErrorAction SilentlyContinue)
    if ($PreferThreadJob.IsPresent -and -not $useThreadJob) {
        Write-Log "Start-NormalJobs: ThreadJob requested but not available; using Start-Job." -LogOnly
    }

    # A throttle below the machine count silently splits one parallel phase into waves,
    # which looks like "the lab got slower", not like an error. Start-ThreadJob's own
    # default is 5. Scale to the work unless the caller asked for a specific limit.
    $machineCount = @($machines | Where-Object { $null -ne $_ }).Count
    if (-not $PSBoundParameters.ContainsKey('ThreadJobThrottle')) {
        $ThreadJobThrottle = [Math]::Max($ThreadJobThrottle, $machineCount)
    }
    if ($useThreadJob) {
        Write-Log "Start-NormalJobs: dispatching $machineCount ThreadJob(s) with ThrottleLimit $ThreadJobThrottle." -LogOnly
        if ($ThreadJobThrottle -lt $machineCount) {
            Write-Log "Start-NormalJobs: ThrottleLimit $ThreadJobThrottle is below the $machineCount job(s) requested -- they will run in waves, not in parallel." -Warning
        }
    }

    [System.Collections.ArrayList]$jobs = @()
    $job_created_yes = 0
    $job_created_no = 0
    $maxVmNameLength = 0
    $maxRoleNameLength = 0

    if (-not $phase) {
        $phase = "NormalJob"
    }
    # Define $deployConfigCopy in local scope so $using:deployConfigCopy in
    # script blocks (e.g. Phase10Job) binds successfully even when this caller
    # (e.g. Start-Maintenance) has no deployConfig. The script blocks guard
    # against null before using it.
    $deployConfigCopy = $null

    # ThreadJob's $using: parser only supports bare variable expressions --
    # member access like $using:Common.DevBranch throws "Cannot get the value
    # of the Using expression". Pre-extract the few $Common properties used
    # by ThreadJob-eligible scriptblocks (Phase10Job, DeleteVMs) into locals
    # so they can be referenced as $using:devBranchValue / etc. Harmless when
    # ThreadJob isn't in play -- Start-Job also resolves these names fine.
    $devBranchValue = if ($Common) { $Common.DevBranch } else { $false }
    $azureFileList = if ($Common) { $Common.AzureFileList } else { $null }
    $localAdmin = if ($Common) { $Common.LocalAdmin } else { $null }
    $hasArgumentList = [bool]$argument1 -or [bool]$argument2 -or [bool]$argument3
    if ($MaintenanceDiagnostics) { Write-VMMaintenanceHostDiagnostics -VMName 'Maintenance-parent' }
    foreach ($currentItem in $machines) {
        $jobName = "$($currentItem.vmName) [$($currentItem.role)] "
        if ($currentItem.vmName.Length -gt $maxVmNameLength) {
            $maxVmNameLength = $currentItem.vmName.Length
        }
        if ($currentItem.role.Length -gt $maxRoleNameLength) {
            $maxRoleNameLength = $currentItem.role.Length
        }

        Write-Log -verbose "Starting Job for $jobName $argument2, $argument3"
        if ($MaintenanceDiagnostics) {
            $maintenanceIdentity = Write-VMMaintenanceIdentityDiagnostics -Target $currentItem -Stage parent
            if ($useThreadJob) {
                $job = Start-ThreadJob -ScriptBlock $scriptBlock -Name $jobName -ThrottleLimit $ThreadJobThrottle -ErrorAction Stop -ErrorVariable Err -ArgumentList $currentItem, (, $argument1), $argument2, $argument3, $PSScriptRoot, $maintenanceIdentity
            }
            else {
                $job = Start-Job -ScriptBlock $scriptBlock -Name $jobName -ErrorAction Stop -ErrorVariable Err -ArgumentList $currentItem, (, $argument1), $argument2, $argument3, $PSScriptRoot, $maintenanceIdentity
            }
        }
        elseif ($useThreadJob) {
            if ($hasArgumentList) {
                $job = Start-ThreadJob -ScriptBlock $scriptBlock -Name $jobName -ThrottleLimit $ThreadJobThrottle -ErrorAction Stop -ErrorVariable Err -ArgumentList $currentItem, (, $argument1), $argument2, $argument3, $PSScriptRoot
            }
            else {
                $job = Start-ThreadJob -ScriptBlock $scriptBlock -Name $jobName -ThrottleLimit $ThreadJobThrottle -ErrorAction Stop -ErrorVariable Err
            }
        }
        elseif ($hasArgumentList) {
            $job = Start-Job -ScriptBlock $scriptBlock -Name $jobName -ErrorAction Stop -ErrorVariable Err -ArgumentList $currentItem, (, $argument1), $argument2, $argument3, $PSScriptRoot
        }
        else {
            $job = Start-Job -ScriptBlock $scriptBlock -Name $jobName -ErrorAction Stop -ErrorVariable Err
        }
        if (-not $job) {
            Write-Log "[Phase $Phase] Failed to create job for VM $($currentItem.vmName). $Err" -Failure
            $job_created_no++
        }
        if ($Err.Count -ne 0) {
            Write-Log "[Phase $Phase] Failed to start job for VM $($currentItem.vmName). $Err" -Failure
            $job_created_no++
        }
        else {
            Write-Log "[Phase $Phase] Created job $($job.Id) for VM $($currentItem.vmName)" -LogOnly
            $jobs += $job
            $job_created_yes++
        }
    }

    $additionalData = [PSCustomObject]@{
        MaxVmNameLength   = $maxVmNameLength
        MaxRoleNameLength = $maxRoleNameLength + 2
    }

    # Create return object
    $return = [PSCustomObject]@{
        Failed         = $job_created_no
        Success        = $job_created_yes
        Jobs           = $jobs
        Applicable     = $true
        AdditionalData = $additionalData
    }
    return $return
}

function Get-MissingDscDispatchNodes {
    param (
        [object]$ConfigurationData,
        [object]$deployConfig
    )

    $dispatchNodeNames = @()
    foreach ($vm in $deployConfig.virtualMachines) {
        $dispatchNodeNames += $vm.vmName
        if ($vm.vmName -and $vm.domain) {
            $dispatchNodeNames += "$($vm.vmName).$($vm.domain)"
        }
    }

    foreach ($node in $ConfigurationData.AllNodes) {
        if ([string]::IsNullOrWhiteSpace([string]$node.NodeName)) {
            '<empty NodeName>'
        }
        elseif ($node.NodeName -notin @('*', 'LOCALHOST') -and $node.NodeName -notin $dispatchNodeNames) {
            $node.NodeName
        }
    }
}

function Get-MissingHyperVNodes {
    param (
        [object]$ConfigurationData
    )

    foreach ($node in $ConfigurationData.AllNodes) {
        $nodeName = [string]$node.NodeName
        if ([string]::IsNullOrWhiteSpace($nodeName)) { continue }
        if ($nodeName -in @('*', 'LOCALHOST')) { continue }
        # AllNodes may carry an FQDN; Hyper-V only knows the VM name.
        $vmName = $nodeName.Split('.')[0]
        # -Fallback so a VM that exists but has no memlabs note is not called missing.
        if (-not (Get-VM2 -Name $vmName -Fallback)) { $vmName }
    }
}

function Set-OsdClientMacAddresses {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [object]$DeployConfig,
        [string[]]$OnlyVMs
    )

    $seenMacs = @{}
    foreach ($osdVm in @(Get-MemLabsRequestedDeploymentVMs -DeployConfig $DeployConfig | Where-Object { $_.role -eq 'OSDClient' -and (-not $OnlyVMs -or $_.vmName -in $OnlyVMs) })) {
        $vmName = "$($osdVm.vmName)".Trim()
        if (-not $vmName) { throw 'An OSDClient has no vmName; OSDComputerName cannot be authored.' }

        $clientNetwork = Get-OsdEffectiveNetwork -VM $osdVm -Config $DeployConfig
        $matchingAdapters = @(Get-VMNetworkAdapter -VMName $vmName -ErrorAction Stop | Where-Object {
                -not $clientNetwork -or $_.SwitchName -eq $clientNetwork
            })
        if ($matchingAdapters.Count -ne 1) {
            throw "OSDClient '$vmName' expected exactly one Hyper-V adapter on '$clientNetwork', found $($matchingAdapters.Count)."
        }

        $compactMac = "$($matchingAdapters[0].MacAddress)" -replace '[^0-9A-Fa-f]', ''
        if ($compactMac -notmatch '^[0-9A-Fa-f]{12}$') {
            throw "OSDClient '$vmName' has unusable Hyper-V MAC '$($matchingAdapters[0].MacAddress)'."
        }
        $compactMac = $compactMac.ToUpperInvariant()
        if ($seenMacs.ContainsKey($compactMac)) {
            throw "OSDClients '$($seenMacs[$compactMac])' and '$vmName' have the same MAC '$compactMac'; per-device naming would be ambiguous."
        }
        $seenMacs[$compactMac] = $vmName

        $colonMac = $compactMac -replace '(..)(?!$)', '$1:'
        $osdVm | Add-Member -MemberType NoteProperty -Name 'osdMacAddress' -Value $colonMac -Force
        Write-Log "[Phase 8] OSD identity: $vmName -> $colonMac on $clientNetwork" -LogOnly
    }
}

function Test-OsdClientCreatedThisRun {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$VMName
    )
    return [bool]($global:OsdClientsCreatedThisRun -and $VMName -in @($global:OsdClientsCreatedThisRun))
}

function Get-OsdClientPhaseAction {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [int]$Phase,
        [Parameter(Mandatory = $true)]
        [string]$VMName
    )

    if ($Phase -le 1) { return 'Continue' }
    if ($Phase -le 8 -and (Test-OsdClientCreatedThisRun -VMName $VMName)) { return 'StopFreshPlaceholder' }
    return 'Skip'
}


function Start-PhaseJobs {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
        Justification = 'devBranchValue, phaseRunGuid and mofFolderName are consumed via $using: inside Start-Job/Start-ThreadJob scriptblocks, which PSScriptAnalyzer cannot trace.')]
    param (
        [int]$Phase,
        [object]$deployConfig,
        # Re-dispatch pass: restrict to these VMs and leave every other one alone.
        [string[]]$OnlyVMs,
        [string]$PreparationRunId,
        [hashtable]$CoordinatorConfigurationData
    )

    # Detect if DSC source files changed since last copy; if so, force re-copy
    $dscSourcePath = Join-Path (Split-Path $PSScriptRoot -Parent) "DSC"
    $newestFile = Get-ChildItem -Path "$dscSourcePath\phases" -Filter "*.ps1" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($newestFile -and $global:DSC_CopiedTime -and $newestFile.LastWriteTime -gt $global:DSC_CopiedTime) {
        Write-Log "[Phase $Phase] DSC source files modified since last copy; forcing re-copy" -LogOnly
        $global:DSC_Copied = @()
    }
    if (-not $global:DSC_CopiedTime) {
        $global:DSC_CopiedTime = Get-Date
    }

    $global:preparePhasePercent = 5
    Write-Progress2 "Preparing Phase $Phase" -Status "Getting configuration data" -PercentComplete $global:preparePhasePercent

    [System.Collections.ArrayList]$jobs = @()
    $job_created_yes = 0
    $job_created_no = 0
    $failedDispatchVMNames = [Collections.Generic.List[string]]::new()

    # Phase10Job/Phase11Job (and any other scriptblock dispatched from here
    # that uses the bare-name form) reference $using:devBranchValue. The
    # Start-Job/Start-ThreadJob parent must have it in scope or the job-
    # creation call throws "The value of the using variable
    # '$using:devBranchValue' cannot be retrieved because it has not been
    # set in the local session." Mirror the same shim Start-NormalJobs uses
    # so both call sites agree.
    $devBranchValue = if ($Common) { $Common.DevBranch } else { $false }

    # Phase 10 (Maintenance) and Phase 11 (Functional Validation) per-VM
    # work is short (~3-10s of PSDirect probes), so the ~10s of fresh
    # powershell.exe startup + module imports under Start-Job dominates.
    # When ThreadJob is available, both phases share the parent's already-
    # loaded Hyper-V module + assemblies and skip that init entirely.
    # Other phases (VM_Create, VM_Config) stay on Start-Job for now --
    # their per-VM payload is larger so the relative win is smaller, and
    # they touch $global:DSC_Copied which would need review for ThreadJob.
    $usePhaseThreadJob = $null -ne (Get-Command -Name Start-ThreadJob -ErrorAction SilentlyContinue)
    # Floor only; scaled up to the dispatch count once $vmDispatchList is known.
    $phaseThreadJobThrottle = 16

    # Determine single vs. multi-DSC
    $multiNodeDsc = $true
    $ConfigurationData = $null
    $linuxDispatchOnly = $false
    $scopedHierarchyActions = @()
    $hierarchyActionsOnly = $false
    if ($Phase -gt 1 -and $Phase -lt 10) {
        if ($Phase -eq 2) {
            $dcConfig = $deployConfig.virtualMachines | Where-Object { $_.role -eq 'DC' } | Select-Object -First 1
            $dcExists = if ($dcConfig) { Get-VM2 -Name $dcConfig.vmName -Fallback -ErrorAction SilentlyContinue } else { $null }
            $switchIp = ''
            if ($dcExists) {
                try {
                    $dcNetwork = Get-VmDomainNetworkFromSwitch -VmName $dcConfig.vmName
                    if ($dcNetwork) { $switchIp = $dcNetwork -replace '\.0$', '.1' }
                }
                catch {
                    Write-Log "[Phase 2] Preflight FAILED: could not resolve existing DC '$($dcConfig.vmName)' address from its Hyper-V switch. $($_.Exception.Message)" -Failure
                }
                if (-not $switchIp) {
                    return [PSCustomObject]@{
                        Failed          = 1
                        Success         = 0
                        Jobs            = 0
                        Applicable      = $true
                        AdditionalData  = $null
                        PreflightFailed = $true
                    }
                }
            }
            $configuredIp = if ($dcConfig -and $dcConfig.thisParams -and $dcConfig.thisParams.PSObject.Properties['DCIPAddress']) { [string]$dcConfig.thisParams.DCIPAddress } else { '' }
            if ($switchIp -and $configuredIp -ne $switchIp) {
                Write-Log "[Phase 2] Preflight FAILED: refusing to change existing DC '$($dcConfig.vmName)' from switch-derived IP $switchIp to $configuredIp. DC addressing is immutable after creation; the deploy configuration is stale/corrupt." -Failure
                return [PSCustomObject]@{
                    Failed          = 1
                    Success         = 0
                    Jobs            = 0
                    Applicable      = $true
                    AdditionalData  = $null
                    PreflightFailed = $true
                }
            }
        }
        try {
            if ($Phase -eq 8) {
                $null = Set-OsdClientMacAddresses -DeployConfig $deployConfig -OnlyVMs $OnlyVMs
                Sync-MemLabsRequestedDhcpRelays -DeployConfig $deployConfig -OnlyVMs $OnlyVMs
                $scopedHierarchyActions = @(Get-MemLabsExistingHierarchyActions -DeployConfig $deployConfig | Where-Object {
                        -not $OnlyVMs -or $_.OwnerVMName -in $OnlyVMs
                    })
            }
            $ConfigurationData = Get-ConfigurationData -Phase $Phase -deployConfig $deployConfig -ScopedRoleActions $scopedHierarchyActions -OnlyVMs $OnlyVMs
        }
        catch {
            Write-Log "[Phase $Phase] Configuration preflight FAILED: $($_.Exception.Message). Aborting before any per-VM jobs are dispatched." -Failure
            return [PSCustomObject]@{
                Failed          = 1
                Success         = 0
                Jobs            = 0
                Applicable      = $true
                AdditionalData  = $null
                PreflightFailed = $true
            }
        }
        if (-not $ConfigurationData) {
            # No Windows DSC nodes need this phase. Normally that means the phase
            # is a no-op -- EXCEPT when the only work is a non-DSC Linux dispatch
            # handled later in the per-VM loop:
            #   Phase 2 -> $global:Proxy_Install   (Proxy role: Squid install)
            #   Phase 3 -> $global:Linux_Configure (all Linux: realm-join, xrdp, etc.)
            # Get-PhaseNConfigurationData filters ALL Linux roles out and counts
            # only Windows nodes, so adding ONLY a Linux VM to an existing domain
            # (every Windows member already deployed/hidden) yields null here.
            # Without this guard we early-return Applicable=$false and never
            # dispatch the Linux job -- so a LinuxServer/LinuxClient with
            # joinDomain=true gets created but is never actually realm-joined.
            # Fall through with no DSC nodes so the loop reaches the Linux/Proxy
            # dispatch branches.
            $hasLinuxPhaseWork = $false
            if ($Phase -eq 3) {
                $hasLinuxPhaseWork = @($deployConfig.virtualMachines | Where-Object { (Test-VmIsLinux -Vm $_) -and -not $_.hidden }).Count -gt 0
            }
            elseif ($Phase -eq 2) {
                $hasLinuxPhaseWork = @($deployConfig.virtualMachines | Where-Object { $_.role -eq 'Proxy' -and -not $_.hidden }).Count -gt 0
            }

            if (-not $hasLinuxPhaseWork -and $scopedHierarchyActions.Count -eq 0) {
                # Nothing applicable for this phase
                return [PSCustomObject]@{
                    Failed         = 0
                    Success        = 0
                    Jobs           = 0
                    Applicable     = $false
                    AdditionalData = $null
                }
            }

            Write-Log "[Phase $Phase] No Windows DSC nodes; proceeding only with requested Linux/scoped hierarchy actions." -LogOnly
            $multiNodeDsc = $false
            # Linux-only fall-through: there is NO Windows DSC work this phase, so
            # the loop must dispatch ONLY the Linux/Proxy per-VM jobs and skip every
            # Windows VM (including the DC). Without this the DC would fall through
            # to a single-node Windows DSC dispatch and fail on a missing
            # Phase3DC.ps1 (the DC has no standalone Phase-3 config).
            $linuxDispatchOnly = $hasLinuxPhaseWork
            $hierarchyActionsOnly = -not $hasLinuxPhaseWork
        }
        elseif ($ConfigurationData.AllNodes.NodeName -contains "LOCALHOST") {
            $multiNodeDsc = $false
        }
    }
    else {
        $multiNodeDsc = $false
    }

    if ($multiNodeDsc) {
        $missingDispatchNodes = @(Get-MissingDscDispatchNodes -ConfigurationData $ConfigurationData -deployConfig $deployConfig | Select-Object -Unique)
        if ($missingDispatchNodes.Count -gt 0) {
            Write-Log "[Phase $Phase] ConfigurationData contains DSC node(s) with no dispatchable VM worker: $($missingDispatchNodes -join ', '). Aborting before the DC readiness handshake." -Failure
            return [PSCustomObject]@{
                Failed          = $missingDispatchNodes.Count
                Success         = 0
                Jobs            = 0
                Applicable      = $true
                AdditionalData  = $null
                PreflightFailed = $true
            }
        }

        # The "Starting required VMs" preflight cannot see this: Get-CriticalVMs
        # INTERSECTS the requested node names with Get-List, so a VM deleted
        # out-of-band drops out of the list and Invoke-SmartStartVMs reports it as
        # neither started nor failed. The phase then dispatches a job for it anyway
        # (Start-PhaseJobs walks deployConfig, not Get-List), and on a multi-node
        # compile its absent thisParams produce NULL resource keys that fail the MOF
        # for every OTHER node too. Ask Hyper-V directly and stop here.
        $missingHyperVNodes = @(Get-MissingHyperVNodes -ConfigurationData $ConfigurationData | Select-Object -Unique)
        if ($missingHyperVNodes.Count -gt 0) {
            Write-Log "[Phase $Phase] ConfigurationData contains DSC node(s) that do not exist in Hyper-V: $($missingHyperVNodes -join ', '). They cannot be configured and will fail the compile for every other node. Re-run from Phase 1 to re-create them, or remove them from the config." -Failure
            return [PSCustomObject]@{
                Failed          = $missingHyperVNodes.Count
                Success         = 0
                Jobs            = 0
                Applicable      = $true
                AdditionalData  = $null
                PreflightFailed = $true
            }
        }
    }

    if ($Phase -eq 3) {
        try {
            $localeMediaIssues = @()
            if ($ConfigurationData) {
                $phase3LocaleNodes = @($ConfigurationData.AllNodes.NodeName | Where-Object { $_ -and $_ -ne '*' -and $_ -ne 'LOCALHOST' })
                if ($OnlyVMs) {
                    $phase3LocaleNodes = @($phase3LocaleNodes | Where-Object { $_ -in $OnlyVMs })
                }
                if ($phase3LocaleNodes.Count -gt 0) {
                    $localeMediaIssues = @(Get-Phase3LocaleMediaIssues -DeployConfig $deployConfig -ApplicableVMNames $phase3LocaleNodes)
                }
            }
        }
        catch {
            Write-Log "[Phase 3] Locale media preflight FAILED: $($_.Exception.Message). Aborting before any per-VM jobs are dispatched." -Failure
            $localeMediaIssues = @([pscustomobject]@{ VMName = '<preflight>'; Locale = ''; OperatingSystem = ''; Stage = 'Probe'; Reason = $_.Exception.Message })
        }
        if ($localeMediaIssues.Count -gt 0) {
            foreach ($issue in $localeMediaIssues) {
                Write-Log "[Phase 3] Locale media preflight FAILED for $($issue.VMName) [$($issue.OperatingSystem), $($issue.Locale), $($issue.Stage)]: $($issue.Reason)." -Failure
            }
            Write-Log '[Phase 3] Aborting before DSC dispatch. Re-run from Phase 2 so MemLabs can automatically download, validate, and copy the required language media.' -Failure
            return [PSCustomObject]@{
                Failed          = $localeMediaIssues.Count
                Success         = 0
                Jobs            = 0
                Applicable      = $true
                AdditionalData  = $null
                PreflightFailed = $true
            }
        }
    }

    # Phase 8 preflight: ensure each CAS/Primary's machine account is in local
    # Administrators on every SQL host it will use. ConfigMgr Setup walks the
    # AG replica nodes via remote WMI to read the SQL config; if the site
    # server's machine account isn't admin on a replica, the prereq emits
    # "Computer account doesn't have admininstrative rights to the SQL Server"
    # and Setup fails before doing any real work. Phase 3 normally adds this
    # via AddUserToLocalAdminGroup, but `-StartPhase 8` skips Phase 3 and a
    # restored snapshot may predate the membership (config drift, prior
    # topology without this site server, secure-channel reset, etc.). Self-
    # heal here so a -Restore + -StartPhase 8 run is robust against drift.
    #
    # Fail-fast contract: actively try to remediate (start the SQL host if it
    # isn't Running, retry the self-heal up to 3 times). If we still can't
    # confirm membership, ABORT Phase 8 immediately by returning
    # PreflightFailed=$true. Without this, a single broken SQL host would let
    # CM Setup launch and wait through its multi-hour internal timeouts, and
    # every dependent node (Primary waiting on CAS replication, secondary
    # waiting on Primary) would block on the same wall-clock, turning a
    # 30-second misconfig into a 9-hour stuck deploy.
    if ($Phase -eq 8 -and $ConfigurationData) {
        # Finish media copies before DC readiness recovery can reboot a preparing Primary.
        try {
            $phase8PrimaryNames = @($ConfigurationData.AllNodes | Where-Object {
                    $_.Role -eq 'Primary' -and $_.NodeName -and $_.NodeName -ne '*'
                } | Select-Object -ExpandProperty NodeName)
            $prepopulationPrimaries = @($deployConfig.virtualMachines | Where-Object {
                    $_.role -eq 'Primary' -and $_.vmName -in $phase8PrimaryNames -and
                    (-not $OnlyVMs -or $_.vmName -in $OnlyVMs)
                })
            foreach ($primary in $prepopulationPrimaries) {
                $primaryCmOptions = if ($primary.cmOptions) { $primary.cmOptions } else { $deployConfig.cmOptions }
                if (-not $primaryCmOptions.PrePopulateObjects) { continue }
                $prepopulationDomain = if ($primary.domain) { $primary.domain } else { $deployConfig.parameters.DomainName }
                if ([string]::IsNullOrWhiteSpace($prepopulationDomain)) { throw "$($primary.vmName) has no domain for prepopulation preparation." }
                Write-Log "[Phase 8] Preparing $($primary.vmName) prepopulation payload before dispatching DSC workers."
                for ($preparationRetry = 0; $preparationRetry -le 2; $preparationRetry++) {
                    $payloadReady = $false
                    $payloadDiagnostics = @{ Retryable = $true }
                    try {
                        $connected = Wait-ForVM -VmName $primary.vmName -PathToVerify 'C:\Users' -VmDomainName $prepopulationDomain -TimeoutMinutes 5
                        if ($connected) {
                            $payloadDiagnostics.Retryable = $false
                            $payloadReady = Repair-PrimaryPrepopulationPayload -VirtualMachine $primary `
                                -VmDomainName $prepopulationDomain -AzureFileList $Common.AzureFileList `
                                -AzureFilesPath $Common.AzureFilesPath -Phase $Phase -RequireDomainIdentity -Diagnostics $payloadDiagnostics
                        }
                    }
                    catch {
                        if ($payloadDiagnostics.Retryable -isnot [bool] -or -not $payloadDiagnostics.Retryable) { throw }
                        Write-Log "[Phase 8] $($primary.vmName) preparation connection/copy failed: $($_.Exception.Message)" -Warning
                    }
                    if ($payloadReady) {
                        if ($payloadDiagnostics.RetainedSite -isnot [bool]) { throw "$($primary.vmName) preparation did not report whether a ConfigMgr site already existed." }
                        $primary | Add-Member -NotePropertyName 'phase8RetainedSite' -NotePropertyValue $payloadDiagnostics.RetainedSite -Force
                        break
                    }
                    if ($payloadDiagnostics.Retryable -isnot [bool] -or -not $payloadDiagnostics.Retryable -or $preparationRetry -ge 2) {
                        throw "$($primary.vmName) prepopulation preparation failed after $preparationRetry recovery attempt(s). See preceding diagnostics."
                    }
                    Write-Log "[Phase 8] $($primary.vmName) transient preparation failure; reconnecting and retrying incomplete payloads (recovery $($preparationRetry + 1)/2)." -Warning
                    Start-Sleep -Seconds 5
                }
            }
        }
        catch {
            Write-Log "[Phase 8] Primary prepopulation preflight failed: $($_.Exception.Message). Aborting before any per-VM jobs are dispatched." -Failure
            return [PSCustomObject]@{
                Failed          = 1
                Success         = 0
                Jobs            = 0
                Applicable      = $true
                AdditionalData  = $null
                PreflightFailed = $true
            }
        }

        try {
            $null = Set-OsdClientMacAddresses -DeployConfig $deployConfig -OnlyVMs $OnlyVMs
        }
        catch {
            Write-Log "[Phase 8] OSD computer-name precondition failed: $($_.Exception.Message)" -Failure
            return [PSCustomObject]@{
                Failed          = 1
                Success         = 0
                Jobs            = 0
                Applicable      = $true
                AdditionalData  = $null
                PreflightFailed = $true
            }
        }

        $netbios = $deployConfig.vmOptions.domainNetBiosName
        $domain = $deployConfig.vmOptions.domainName
        $siteServers = @($deployConfig.virtualMachines | Where-Object {
            ($_.role -eq 'CAS' -or $_.role -eq 'Primary') -and $_.remoteSQLVM -and
            (Test-MemLabsIncludeHiddenVmForPhase -Vm $_ -Phase 8) -and (-not $OnlyVMs -or $_.vmName -in $OnlyVMs)
        })
        $preflightFailures = New-Object System.Collections.Generic.List[string]
        $domainController = "$($deployConfig.parameters.ExistingDCName)"
        if ($siteServers.Count -gt 0) {
            if ([string]::IsNullOrWhiteSpace($domainController)) {
                $domainControllers = @($deployConfig.virtualMachines | Where-Object {
                        $_.role -eq 'DC' -and (-not $_.domain -or $_.domain -ieq $domain)
                    })
                if ($domainControllers.Count -eq 1) { $domainController = "$($domainControllers[0].vmName)" }
            }
            $controllerRecords = @($deployConfig.virtualMachines | Where-Object { $_.vmName -eq $domainController })
            $controllerNodes = @($ConfigurationData.AllNodes | Where-Object { $_.NodeName -eq $domainController })
            $controllerRole = if (@($controllerRecords | Where-Object Role -eq BDC).Count -gt 0 -or
                @($controllerNodes | Where-Object Role -eq BDC).Count -gt 0) { 'BDC' } else { 'DC' }
            if ([string]::IsNullOrWhiteSpace($domainController) -or [string]::IsNullOrWhiteSpace($domain) -or
                $Common.LocalAdmin -isnot [pscredential]) {
                $preflightFailures.Add('Could not resolve the domain controller and configured domain repair credentials.') | Out-Null
            }
            else {
                $repairUserName = Get-VmSessionCredentialUserName -VmName $domainController -VmDomainName $domain `
                    -AccountName $Common.LocalAdmin.UserName
                $repairCredential = [pscredential]::new($repairUserName, $Common.LocalAdmin.Password)
                $repairServer = if ($domainController.Contains('.')) { $domainController } else { "$domainController.$domain" }
                if (-not (Wait-MemLabsPhase8DomainController -VmName $domainController -DomainName $domain `
                            -Credential $repairCredential -Role $controllerRole)) {
                    $preflightFailures.Add("Domain controller $domainController is not ready for SQL-host trust preflight.") | Out-Null
                }
            }
            if ($preflightFailures.Count -gt 0) {
                foreach ($failure in $preflightFailures) { Write-Log "[Phase 8] Preflight FAILED: $failure" -Failure }
                return [pscustomobject]@{
                    Failed = $siteServers.Count; Success = 0; Jobs = 0
                    Applicable = $true; AdditionalData = $null; PreflightFailed = $true
                }
            }
            $sqlAdminProbe = Get-MemLabsPhase8SqlAdminPreflightProbe
        }

        foreach ($ss in $siteServers) {
            # Resolve SQL host set: the remoteSQLVM itself plus its OtherNode
            # when it's a SQLAO pair. CM Setup probes every replica, so all
            # nodes must have the site server's machine account in local
            # Administrators -- missing it on the secondary trips the same
            # prereq error whenever the AG happens to be mounted there.
            $sqlVm = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $ss.remoteSQLVM } | Select-Object -First 1
            $sqlHosts = @($ss.remoteSQLVM)
            if ($sqlVm -and $sqlVm.OtherNode) { $sqlHosts += $sqlVm.OtherNode }
            $sqlHosts = @($sqlHosts | Where-Object { $_ } | Select-Object -Unique)
            $account = "$netbios\$($ss.vmName)" + '$'

            foreach ($sqlHost in $sqlHosts) {
                $sqlDependency = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $sqlHost } | Select-Object -First 1
                if ($sqlDependency -and (Test-MemLabsContextOnlyVM -VM $sqlDependency)) {
                    try {
                        $siteNote = Get-VMNote -VMName $ss.vmName
                        $lastCompleted = 0
                        $newSiteAccount = $ss.ExistingVM -ne $true -and $siteNote -and
                            [int]::TryParse("$($siteNote.lastPhaseComplete)", [ref]$lastCompleted) -and
                            $lastCompleted -ge 1 -and $lastCompleted -lt 8
                        if ($newSiteAccount) {
                            Write-Log "[Deployment intent] ${sqlHost}: authorize only new requested site-server account '$account' if missing; existing services/trust and other memberships are not repaired."
                        }
                        Assert-MemLabsExistingSqlPrerequisite -VM $sqlDependency -Domain $domain -Account $account -ProvisionNewSiteAccount:$newSiteAccount
                    }
                    catch {
                        $preflightFailures.Add($_.Exception.Message)
                        Write-Log "[Phase 8] $($_.Exception.Message) No automatic SQL dependency repair was attempted." -Failure
                    }
                    continue
                }
                # Step 1: make sure the SQL host VM is Running and reachable
                # via PSDirect. If it's not, start it and wait briefly --
                # without a running, reachable VM there's no point trying
                # the ADSI add and Phase 8 will definitely fail.
                $hvm = Get-VM2 -Name $sqlHost -ErrorAction SilentlyContinue
                if (-not $hvm) {
                    $msg = "[$($ss.vmName) -> $sqlHost] SQL host VM not found on this Hyper-V host."
                    Write-Log "[Phase 8] $msg" -Failure
                    $preflightFailures.Add($msg) | Out-Null
                    continue
                }
                if ($hvm.State -ne 'Running') {
                    Write-Log "[Phase 8] $sqlHost is $($hvm.State); starting it for site-server $($ss.vmName) preflight." -Activity
                    try { Start-VM2 -Name $sqlHost -ErrorAction Stop } catch {
                        Write-Log "[Phase 8] $sqlHost`: Start-VM2 threw: $($_.Exception.Message)" -Warning
                    }
                    $ready = Wait-ForVm -VmName $sqlHost -PathToVerify 'C:\Users' -VmDomainName $domain -TimeoutMinutes 3 -SkipDiskTest -Quiet
                    if (-not $ready) {
                        $postState = (Get-VM2 -Name $sqlHost -ErrorAction SilentlyContinue).State
                        $msg = "[$($ss.vmName) -> $sqlHost] SQL host did not become reachable within 3 minutes (state=$postState)."
                        Write-Log "[Phase 8] $msg" -Failure
                        $preflightFailures.Add($msg) | Out-Null
                        continue
                    }
                }
                else {
                    # The VM reports 'Running', but that only means the Hyper-V
                    # worker process is up -- the guest OS / PSDirect VMBus can
                    # still be unreachable (mid-boot, hung integration services,
                    # or a passive SQLAO node that came up slowly). Probe PSDirect
                    # liveness with a BOUNDED, LOGGED check before the Step 2
                    # admin-add so an unreachable guest doesn't silently burn
                    # ~5 min/attempt in Get-VmSession credential-retry timeouts.
                    #
                    # Do NOT use Wait-ForVm here: its TimeoutMinutes is only
                    # re-checked between iterations, and a single in-flight
                    # Get-VmSession call burns ~5-6 min (4 creds x 30s x 3
                    # retries) with -Quiet producing zero feedback -- so a
                    # "3 minute" wait actually runs ~6 min silently (the
                    # regression that made this look hung). Probe via
                    # Invoke-VmCommand with -SkipDomainFallback (LocalOnly: only
                    # the primary domain cred + the VMNAME\local fallback, no
                    # domain-lookup/Administrator creds) + -SessionMaxRetries 1
                    # + -AsJob, so each probe is bounded to ~60s worst case and
                    # emits its own log line. A reachable guest answers in <5s.
                    $probe = {
                        param($vm, $dom, $label)
                        $r = Invoke-VmCommand -VmName $vm -VmDomainName $dom -DisplayName $label -SuppressLog -SkipDomainFallback -SessionMaxRetries 1 -AsJob -TimeoutSeconds 30 -ScriptBlock { $env:COMPUTERNAME }
                        return [bool]($r -and -not $r.ScriptBlockFailed -and "$($r.ScriptBlockOutput)".Trim())
                    }

                    $reachable = $false
                    for ($p = 1; $p -le 2 -and -not $reachable; $p++) {
                        Write-Progress2 "Preparing Phase $Phase" -Status "$sqlHost`: probing PowerShell Direct (attempt $p/2)" -PercentComplete $global:preparePhasePercent
                        Write-Log "[Phase 8] $sqlHost`: probing PowerShell Direct reachability (attempt $p/2) before admin-add for site server $($ss.vmName)." -LogOnly
                        $reachable = & $probe $sqlHost $domain "PSDirect liveness probe"
                        if (-not $reachable -and $p -lt 2) { Start-Sleep -Seconds 10 }
                    }

                    if (-not $reachable) {
                        Write-Log "[Phase 8] $sqlHost is Running but did not answer PowerShell Direct within ~2 min; restarting it once for site-server $($ss.vmName) preflight." -Warning
                        try { Stop-VM2 -Name $sqlHost -TurnOff } catch {
                            Write-Log "[Phase 8] $sqlHost`: Stop-VM2 threw: $($_.Exception.Message)" -Warning
                        }
                        try { Start-VM2 -Name $sqlHost -ErrorAction Stop } catch {
                            Write-Log "[Phase 8] $sqlHost`: Start-VM2 threw: $($_.Exception.Message)" -Warning
                        }
                        # Bounded wait for the guest to answer after the restart.
                        # Up to 8 probes (~60s each worst case) + 20s gaps = ~10
                        # min ceiling. Heartbeat goes to the in-place "Preparing
                        # Phase" progress bar (not a per-attempt banner) so the
                        # screen stays clean while still showing it's not frozen.
                        for ($p = 1; $p -le 8 -and -not $reachable; $p++) {
                            Write-Progress2 "Preparing Phase $Phase" -Status "$sqlHost`: waiting for PowerShell Direct after restart (attempt $p/8)" -PercentComplete $global:preparePhasePercent
                            Write-Log "[Phase 8] $sqlHost`: waiting for PowerShell Direct after restart (attempt $p/8)." -LogOnly
                            $reachable = & $probe $sqlHost $domain "PSDirect liveness probe (post-restart)"
                            if (-not $reachable -and $p -lt 8) { Start-Sleep -Seconds 20 }
                        }

                        if (-not $reachable) {
                            $postState = (Get-VM2 -Name $sqlHost -ErrorAction SilentlyContinue).State
                            $msg = "[$($ss.vmName) -> $sqlHost] SQL host is Running but never answered PowerShell Direct, even after a restart (state=$postState). The in-guest self-heal scriptblock cannot be delivered."
                            Write-Log "[Phase 8] $msg" -Failure
                            $preflightFailures.Add($msg) | Out-Null
                            continue
                        }
                        Write-Log "[Phase 8] $sqlHost`: PowerShell Direct recovered after restart."
                    }
                }

                # Step 2: idempotently add the site-server machine account to
                # local Administrators on this SQL host. Retry transient
                # Invoke-VmCommand / ADSI failures (PSDirect session not yet
                # warm right after Start-VM2, brief WinRM contention, etc.).
                # ADSI WinNT://NETBIOS/USER lookups need a working secure
                # channel (the principal resolve walks NetLogon to a DC);
                # if the snapshot we just restored predates an AD machine-
                # password rotation, the channel is broken and the add
                # throws "The trust relationship between this workstation
                # and the primary domain failed". The scriptblock below
                # repairs against the selected DC with explicit configured
                # domain credentials, then independently verifies trust.
                # PSDirect can be using a local or cached logon token.
                $attempts = 0
                $maxAttempts = 3
                $success = $false
                $lastError = $null
                while (-not $success -and $attempts -lt $maxAttempts) {
                    $attempts++
                    $result = Invoke-VmCommand -VmName $sqlHost -VmDomainName $domain `
                        -DisplayName "Ensure $account in local Administrators" `
                        -ArgumentList @($account, $repairCredential, $repairServer, $domain) `
                        -AsJob -TimeoutSeconds 90 -SessionMaxRetries 1 -SkipDomainFallback `
                        -FailOnRemoteError -SuppressLog -ScriptBlock $sqlAdminProbe
                    if ($result -and $result.ScriptBlockFailed -is [bool] -and -not $result.ScriptBlockFailed) {
                        $out = "$($result.ScriptBlockOutput)".Trim()
                        if ($out -like 'added*') {
                            $note = if ($attempts -gt 1) { " (attempt $attempts)" } else { '' }
                            Write-Log "[Phase 8] $sqlHost`: added $account to local Administrators (was missing) -- self-heal for site server $($ss.vmName)$note. $out" -Activity
                            $success = $true
                        }
                        elseif ($out -like 'already-member*') {
                            Write-Log "[Phase 8] $sqlHost`: $account already in local Administrators. $out" -LogOnly
                            $success = $true
                        }
                        else {
                            $lastError = $out
                            Write-Log "[Phase 8] $sqlHost`: self-heal attempt $attempts returned '$out'." -Warning
                        }
                    }
                    else {
                        # ChannelBroken means Get-VmSession could never open a
                        # PSDirect session (every credential attempt timed out --
                        # the guest is Running but its VMBus/PSDirect host is hung),
                        # so the in-guest secure-channel/admin-add scriptblock never
                        # ran. Surface that explicitly instead of the opaque
                        # "returned no result" -- it points the operator at a hung
                        # guest rather than at a membership/ADSI problem.
                        if ($result -and $result.ChannelBroken) {
                            $lastError = "PowerShell Direct channel to $sqlHost is hung (VM is Running but the guest is not responding); the in-guest secure-channel/admin-add scriptblock could not be delivered"
                        }
                        elseif ($result -and $result.ErrorDetails) {
                            $lastError = $result.ErrorDetails
                        }
                        else {
                            $lastError = 'Invoke-VmCommand returned no result'
                        }
                        Write-Log "[Phase 8] $sqlHost`: self-heal attempt $attempts failed ($lastError)." -Warning
                    }
                    if (-not $success -and $attempts -lt $maxAttempts) { Start-Sleep -Seconds 10 }
                }

                if (-not $success) {
                    $msg = "[$($ss.vmName) -> $sqlHost] Could not verify/add $account in local Administrators after $maxAttempts attempts. Last error: $lastError"
                    Write-Log "[Phase 8] $msg" -Failure
                    $preflightFailures.Add($msg) | Out-Null
                }
            }
        }

        # SQL engine health. CM Setup's database initialization spends ~40 minutes
        # building the site DB, and an instance that cannot complete a plain
        # CREATE INDEX kills it near the end of that with an opaque
        # "Contact your SQL administrator". Both checks below are seconds.
        $engineProbe = {
            $out = [ordered]@{ Dumps = @(); DumpNote = $null; IndexProbe = $null; ProbeError = $null }
            try {
                $instProps = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL' -ErrorAction Stop
                $instName = ($instProps.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } | Select-Object -First 1).Name
                $instId = [string]$instProps.$instName
                $params = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$instId\MSSQLServer\Parameters" -ErrorAction SilentlyContinue
                $logPath = $null
                if ($params) {
                    foreach ($p in $params.PSObject.Properties) {
                        if ($p.Name -like 'SQLArg*' -and ([string]$p.Value).StartsWith('-e')) { $logPath = ([string]$p.Value).Substring(2) }
                    }
                }

                # Has this instance ever produced a stack dump? Nothing in a healthy
                # memlabs build should. Every generation, because SQL starts a new
                # ERRORLOG on each service restart.
                if ($logPath) {
                    $folder = Split-Path -Parent $logPath
                    $rx = 'BEGIN STACK DUMP|SQL Server Assertion|Stack Signature for the dump|::\w+ - .*corruption'
                    $scanned = 0
                    foreach ($f in @(Get-ChildItem -LiteralPath $folder -Filter 'ERRORLOG*' -File -ErrorAction SilentlyContinue |
                                Where-Object { $_.Name -notlike '*.trc' })) {
                        $scanned++
                        try {
                            foreach ($h in @(Select-String -LiteralPath $f.FullName -Pattern $rx -ErrorAction SilentlyContinue | Select-Object -Last 5)) {
                                $out.Dumps += ('{0} | {1}' -f $f.Name, $h.Line.Trim())
                            }
                        }
                        catch { }
                    }
                    $out.DumpNote = "scanned $scanned ERRORLOG generation(s): $($out.Dumps.Count) assertion/dump line(s)"
                }
                else { $out.DumpNote = 'ERRORLOG path not resolvable from the registry; dump scan skipped' }

                # Exercise the operation CM Setup dies on: a bare CREATE INDEX with
                # an INCLUDE over an nvarchar key, which builds a statistics
                # histogram. tempdb, because no user database exists yet.
                $server = if ($instName -eq 'MSSQLSERVER') { 'localhost' } else { "localhost\$instName" }
                $cn = New-Object System.Data.SqlClient.SqlConnection "Server=$server;Database=tempdb;Integrated Security=SSPI;TrustServerCertificate=True;Connect Timeout=30"
                try {
                    $cn.Open()
                    $cmd = $cn.CreateCommand()
                    $cmd.CommandTimeout = 120
                    $cmd.CommandText = @'
SET NOCOUNT ON;
CREATE TABLE #memlabs_idxprobe (h nvarchar(64) NOT NULL, sid nvarchar(36) NULL);
INSERT #memlabs_idxprobe (h, sid)
    SELECT TOP (5000) CONVERT(nvarchar(64), HASHBYTES('SHA2_256', CONVERT(varchar(36), NEWID())), 2),
                      CONVERT(nvarchar(36), NEWID())
    FROM sys.all_objects a CROSS JOIN sys.all_objects b;
CREATE INDEX IX_memlabs_idxprobe ON #memlabs_idxprobe (h) INCLUDE (sid);
DROP TABLE #memlabs_idxprobe;
'@
                    $cmd.ExecuteNonQuery() | Out-Null
                    $out.IndexProbe = 'OK'
                }
                finally {
                    if ($cn.State -ne 'Closed') { $cn.Close() }
                    $cn.Dispose()
                }
            }
            catch {
                # Distinguish "the SQL statement failed" from "the probe could not run".
                if ($_.Exception -is [System.Data.SqlClient.SqlException]) { $out.IndexProbe = "SQL FAILED: $($_.Exception.Message)" }
                else { $out.ProbeError = $_.Exception.Message }
            }
            [pscustomobject]$out
        }

        # CAS/Primary with no remoteSQLVM hosts SQL locally, so probe those too.
        $engineHosts = New-Object System.Collections.Generic.List[string]
        foreach ($ss in @($deployConfig.virtualMachines | Where-Object { $_.role -in @('CAS', 'Primary') -and -not $_.hidden })) {
            if ($ss.remoteSQLVM) {
                $engineHosts.Add([string]$ss.remoteSQLVM) | Out-Null
                $svm = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $ss.remoteSQLVM } | Select-Object -First 1
                if ($svm -and $svm.OtherNode) { $engineHosts.Add([string]$svm.OtherNode) | Out-Null }
            }
            else { $engineHosts.Add([string]$ss.vmName) | Out-Null }
        }
        foreach ($sqlHost in @($engineHosts | Where-Object { $_ } | Select-Object -Unique)) {
            $probe = $null
            try {
                $probe = Invoke-VmCommand -VmName $sqlHost -VmDomainName $domain -SuppressLog -DisplayName "Phase 8 SQL engine preflight on $sqlHost" -ScriptBlock $engineProbe
            }
            catch {
                Write-Log "[Phase 8] SQL engine preflight on $sqlHost could not run (PSDirect threw: $($_.Exception.Message)); nothing was measured." -Warning
                continue
            }
            if (-not $probe -or $probe.ScriptBlockFailed -or -not $probe.ScriptBlockOutput) {
                Write-Log "[Phase 8] SQL engine preflight on $sqlHost returned nothing; nothing was measured." -Warning
                continue
            }
            $e = $probe.ScriptBlockOutput
            if ($e.DumpNote) { Write-Log "[Phase 8] $sqlHost`: $($e.DumpNote)" -LogOnly }
            foreach ($d in @($e.Dumps)) {
                Write-Log "[Phase 8] $sqlHost`: SQL engine has previously produced a stack dump -- $d" -Warning
            }
            if ($e.ProbeError) {
                Write-Log "[Phase 8] $sqlHost`: SQL engine preflight did not complete ($($e.ProbeError)); nothing was measured." -Warning
            }
            elseif ($e.IndexProbe -eq 'OK') {
                Write-Log "[Phase 8] $sqlHost`: SQL engine preflight OK (5000-row CREATE INDEX with INCLUDE succeeded)." -LogOnly
            }
            elseif ($e.IndexProbe) {
                $msg = "[$sqlHost] SQL engine cannot complete a plain CREATE INDEX: $($e.IndexProbe). CM Setup's database initialization will fail on the same operation after ~40 minutes."
                Write-Log "[Phase 8] $msg" -Failure
                $preflightFailures.Add($msg) | Out-Null
            }
        }

        # MP database-replica SQL hosts: the replicaSqlServerVM of each SiteSystem MP
        # that uses a database replica is (typically) a HIDDEN VM, so it is NOT a Phase 8
        # DSC node -- Invoke-SmartStartVMs never starts it, and the loop above only covers
        # site servers' remoteSQLVM. ConfigureMPReplica.ps1 runs on the site server and
        # connects to these hosts over SQL + WinRM, so bring them Running + reachable first
        # (otherwise every replica setup fails with "server was not found" / "WinRM cannot
        # complete the operation"). Best-effort: a host that never comes up is left to
        # ConfigureMPReplica's own readiness gate (it waits, then skips + reports), so this
        # does NOT add to $preflightFailures / abort Phase 8.
        $replicaSqlVMs = @($deployConfig.virtualMachines | Where-Object {
                $_.role -eq 'SiteSystem' -and $_.installMP -and $_.useDatabaseReplica -and $_.replicaSqlServerVM
            } | ForEach-Object { $_.replicaSqlServerVM } | Where-Object { $_ } | Select-Object -Unique)
        foreach ($replicaSqlVM in $replicaSqlVMs) {
            $rvm = Get-VM2 -Name $replicaSqlVM -ErrorAction SilentlyContinue
            if (-not $rvm) {
                Write-Log "[Phase 8] MP replica SQL host $replicaSqlVM not found on this Hyper-V host; ConfigureMPReplica will skip its replica(s)." -Warning
                continue
            }
            if ($rvm.State -ne 'Running') {
                Write-Log "[Phase 8] MP replica SQL host $replicaSqlVM is $($rvm.State); starting it for the MP database-replica setup." -Activity
                try { Start-VM2 -Name $replicaSqlVM -ErrorAction Stop } catch {
                    Write-Log "[Phase 8] $replicaSqlVM`: Start-VM2 threw: $($_.Exception.Message)" -Warning
                }
                $ready = Wait-ForVm -VmName $replicaSqlVM -PathToVerify 'C:\Users' -VmDomainName $domain -TimeoutMinutes 3 -SkipDiskTest -Quiet
                if (-not $ready) {
                    $postState = (Get-VM2 -Name $replicaSqlVM -ErrorAction SilentlyContinue).State
                    Write-Log "[Phase 8] MP replica SQL host $replicaSqlVM did not become reachable within 3 minutes (state=$postState); ConfigureMPReplica will wait for it and may skip it." -Warning
                }
                else {
                    Write-Log "[Phase 8] MP replica SQL host $replicaSqlVM is Running and reachable." -LogOnly
                }
            }
        }

        if ($preflightFailures.Count -gt 0) {
            Write-Log "[Phase 8] Preflight FAILED: $($preflightFailures.Count) site-server/SQL-host pair(s) could not be remediated. Aborting Phase 8 BEFORE dispatching CM Setup jobs -- otherwise dependent nodes (Primary waiting on CAS, secondary waiting on Primary) would block on multi-hour internal timeouts." -Failure
            foreach ($f in $preflightFailures) {
                Write-Log "[Phase 8]   $f" -Failure
            }
            Write-Log "[Phase 8] Remediation: verify the selected DC is serving AD DS, DNS and Netlogon, then check each SQL host's domain/DNS and secure channel using the configured domain repair credential. Re-run with -StartPhase 8 after readiness/trust is restored; local group membership alone does not prove a healthy trust." -Failure
            return [PSCustomObject]@{
                Failed          = $siteServers.Count
                Success         = 0
                Jobs            = 0
                Applicable      = $true
                AdditionalData  = $null
                PreflightFailed = $true
            }
        }
    }

    # Phase 1 preflight: the host's memlabs SSH keypair must be self-consistent
    # BEFORE any seed ISO is built. Phase 1 stamps the PUBLIC key into every
    # Linux VM's cloud-init and then authenticates with the PRIVATE key, so a
    # mismatched pair makes every Linux VM unreachable while looking exactly
    # like a slow guest boot -- burnin.sandwich.lab 2026-08-21 lost 5 VMs x 27min
    # to a pair left behind by the pre-mutex keygen race (247eaf3f fixed the
    # producer; the already-corrupted files in the cache survived it, because
    # the only check was "do both files exist").
    #
    # It has to run here rather than on first use: repairing after the ISOs are
    # built would leave the guests holding a public key the host cannot sign for.
    if ($Phase -eq 1) {
        $linuxVMs = @($deployConfig.virtualMachines | Where-Object { (Test-VmIsLinux -Vm $_) -and -not $_.hidden })
        if ($linuxVMs.Count -gt 0) {
            Write-Log "[Phase 1] Verifying the host SSH keypair before creating $($linuxVMs.Count) Linux VM(s)..." -Activity
            $keyPreflight = Repair-LinuxAdminSshKeyPair -DeployConfig $deployConfig

            if (-not $keyPreflight.Ok) {
                Write-Log "[Phase 1] Preflight FAILED: the memlabs SSH keypair is unusable and could not be repaired -- $($keyPreflight.Reason)." -Failure
                Write-Log "[Phase 1] Every Linux VM would be created, boot correctly, and then be unreachable for the full SSH-readiness budget. Aborting before any VM is created." -Failure
                Write-Log "[Phase 1] Remediation: delete both files in $(Join-Path $Common.CachePath 'ssh') and re-run, and confirm the Windows OpenSSH Client is installed." -Failure
                return [PSCustomObject]@{
                    Failed          = $linuxVMs.Count
                    Success         = 0
                    Jobs            = 0
                    Applicable      = $true
                    AdditionalData  = $null
                    PreflightFailed = $true
                }
            }

            if ($keyPreflight.Repaired) {
                Write-Log "[Phase 1] SSH keypair was broken and has been regenerated. New Linux VMs are fine." -Warning
                if ($keyPreflight.OrphanedVMs.Count -gt 0) {
                    # These hold the OLD public key. No key the host now has can
                    # reach them, so say so once here instead of letting each one
                    # discover it separately 27 minutes at a time.
                    Write-Log "[Phase 1] $($keyPreflight.OrphanedVMs.Count) existing Linux VM(s) were built with the old key and can no longer be reached: $($keyPreflight.OrphanedVMs -join ', '). Delete and re-create them." -Warning
                }
            }
            else {
                Write-Log "[Phase 1] SSH keypair verified ($($keyPreflight.Reason))." -LogOnly
            }
        }
    }

    # Per-run readiness token for the multi-node DSC handshake. Every VM_Config
    # job dispatched below captures this same GUID via $using:phaseRunGuid.
    # Members write it to C:\staging\DSC\RunGuid.txt as the LAST step of
    # DSC_ClearStatus (only after DSC is confirmed stopped and DSC_Status.txt
    # is cleared); the DC's node-ready loop treats a node as ready only when
    # RunGuid.txt equals THIS guid. A positive, per-run token can't be
    # satisfied by stale prior-run state or by self-recovery re-creating
    # DSC_Status.txt -- both of which defeated the old "DSC_Status.txt absent"
    # readiness signal and dead-waited the loop.
    $phaseRunGuid = [guid]::NewGuid().ToString()
    if ($PreparationRunId) {
        $generation = [guid]::Empty
        if (-not [guid]::TryParse($PreparationRunId, [ref]$generation) -or $generation -eq [guid]::Empty) {
            throw 'Requested recovery has no valid original DSC preparation generation.'
        }
        $phaseRunGuid = $generation.ToString()
    }
    if ($Phase -eq 8) {
        if ($OnlyVMs) {
            $retryRunId = Get-MemLabsScopedRoleRetryRunId -DeployConfig $deployConfig -VMNames $OnlyVMs
            if ($retryRunId) {
                if ($PreparationRunId -and $phaseRunGuid -ne $retryRunId) { throw 'Recovery generation conflicts with the outstanding scoped actor.' }
                $phaseRunGuid = $retryRunId
            }
        }
        else {
            Initialize-MemLabsScopedHierarchyActionRun -DeployConfig $deployConfig -Actions $scopedHierarchyActions -RunId $phaseRunGuid
        }
    }

    # Per-run MOF output folder, consumed as $using:mofFolderName by the DSC
    # compile/start/recover scriptblocks. It MUST be built here, not inside
    # VM_Config: Start-Job resolves every $using: in the whole scriptblock tree
    # -- nested blocks included -- against THIS scope, at dispatch time. Defining
    # it in VM_Config throws "the value of the using variable ... has not been
    # set in the local session" before the job ever starts. Same rule as
    # $devBranchValue above.
    $mofFolderName = "DSCConfiguration_$phaseRunGuid"

    $global:preparePhasePercent = 50
    Write-Progress2 "Preparing Phase $Phase" -Status "Updating VM List" -PercentComplete $global:preparePhasePercent

    $global:vm_remove_list = @()
    $maxVmNameLength = 0
    $maxRoleNameLength = 0
    $existingVMs = Get-List -Type VM

    # Phase 0 runs before every deployment and clears any set left by an earlier
    # New-Lab call in the same PowerShell process. Phase 1 captures its OSD work
    # before creating VMs; only these fresh blank placeholders may be powered off
    # by later phases while PXE policy is still being authored.
    if ($Phase -eq 0) {
        $global:OsdClientsCreatedThisRun = @()
    }
    elseif ($Phase -eq 1) {
        $freshOsdClients = @($deployConfig.virtualMachines | Where-Object {
                $_.role -eq 'OSDClient' -and -not $_.hidden -and $_.vmName -notin $existingVMs.vmName
            } | ForEach-Object { $_.vmName })
        $global:OsdClientsCreatedThisRun = @(@($global:OsdClientsCreatedThisRun) + $freshOsdClients | Select-Object -Unique)
        if ($global:OsdClientsCreatedThisRun.Count -gt 0) {
            Write-Log "[Phase 1] Fresh OSD placeholders to keep off until PXE policy is ready: $($global:OsdClientsCreatedThisRun -join ', ')" -LogOnly
        }
    }

    # Phase 10/11: start all required VMs in parallel before the per-VM job
    # dispatch loop.  Phases 2-9 use Invoke-SmartStartVMs via ConfigurationData,
    # but Phase 10/11 skip that path.  Doing it here in bulk avoids sequential
    # Get-VM2/Start-VM2 calls inside the loop (which took ~1-2s per VM).
    if ($Phase -ge 10) {
        $excludedRoles = @("OSDClient", "AADClient", "StandaloneRootCA")
        $vmsToStart = @()

        # Include all non-hidden VMs from deployConfig
        foreach ($vm in $deployConfig.virtualMachines) {
            if ($vm.Role -notin $excludedRoles -and -not $vm.hidden) {
                $vmsToStart += $vm.vmName
            }
        }

        # Include BDCs (and any other DCs) from the domain that may not be in deployConfig
        $allDomainVMs = Get-List -Type VM -DomainName $deployConfig.vmOptions.domainName -SmartUpdate
        foreach ($domVm in $allDomainVMs) {
            if (Test-MemLabsPreserveExistingHierarchy -DeployConfig $deployConfig) { continue }
            if ($domVm.Role -in @("DC", "BDC") -and $domVm.vmName -notin $vmsToStart) {
                $vmsToStart += $domVm.vmName
            }
        }

        # Boot ordering: start domain controllers FIRST and wait for AD DS / DNS /
        # Netlogon to be serving before starting the dependent VMs. On a cold start
        # every VM otherwise boots simultaneously, so SQLAO cluster nodes, domain
        # members, secure channels and SMS providers come up before the DC can
        # answer them -- producing a cascade of transient Phase 11 failures (broken
        # secure channel, dcdiag Replications, cluster not formed, provider not
        # loaded). Starting DCs first lets AD converge before its dependents arrive.
        # This is nearly a no-op when the DCs are already Running and healthy (a
        # single readiness probe per DC), and additionally self-heals an
        # already-running DC whose PowerShell Direct channel is wedged (see the
        # readiness/recovery loop below) before the per-VM jobs fan out.
        $dcRoleSet = @("DC", "BDC")
        $dcNames = @()
        foreach ($vmName in $vmsToStart) {
            $vmRole = ($existingVMs | Where-Object { $_.vmName -eq $vmName } | Select-Object -First 1).Role
            if (-not $vmRole) {
                $vmRole = ($allDomainVMs | Where-Object { $_.vmName -eq $vmName } | Select-Object -First 1).Role
            }
            if ($vmRole -in $dcRoleSet) { $dcNames += $vmName }
        }
        $otherNames = @($vmsToStart | Where-Object { $_ -notin $dcNames })

        $startedCount = 0

        # Start DCs first
        foreach ($vmName in $dcNames) {
            $vmObj = $existingVMs | Where-Object { $_.vmName -eq $vmName } | Select-Object -First 1
            if ($vmObj -and $vmObj.State -ne 'Running') {
                Write-Progress2 "Preparing Phase $Phase" -Status "Starting domain controller $vmName ($($vmObj.State))" -PercentComplete $global:preparePhasePercent
                Start-VM2 -Name $vmName -ErrorAction SilentlyContinue
                $startedCount++
            }
        }

        # Confirm EVERY domain controller is actually serving AD DS / Netlogon and
        # DNS where applicable. Exact-main BDCs were promoted with InstallDns=false;
        # a modern BDC that has DNS installed must still have it running.
        # over PowerShell Direct before releasing the dependent VMs and dispatching
        # the per-VM maintenance/validation jobs. This runs for ALL DCs -- not just
        # the ones we started above -- because an ALREADY-running DC can have a
        # wedged PSDirect/VMBus channel: the guest is up with a healthy heartbeat,
        # but New-PSSession -VMId times out. When that DC is the (only) DC, its
        # Phase 10/11 job fails with "Start-VMMaintenance returned no data" and,
        # being the DC, stops the entire phase. A healthy already-running DC passes
        # the first probe instantly, so the normal end-to-end case (Phase 11 right
        # after Phase 10, no reboot) adds negligible delay.
        if ($dcNames.Count -gt 0) {
            $dcWaitTimeoutSec = 300
            $dcReadinessProbe = Get-MemLabsDomainControllerReadinessProbe
            foreach ($dcName in $dcNames) {
                $dcInventory = $existingVMs | Where-Object { $_.vmName -eq $dcName } | Select-Object -First 1
                if (-not $dcInventory) {
                    $dcInventory = $allDomainVMs | Where-Object { $_.vmName -eq $dcName } | Select-Object -First 1
                }
                $dcRole = "$($dcInventory.Role)"
                Write-Progress2 "Preparing Phase $Phase" -Status "Waiting for domain controller $dcName (AD DS / Netlogon / applicable DNS)" -PercentComplete $global:preparePhasePercent
                $dcReady = $false
                $dcLastReadiness = $null
                $dcChannelBrokenCount = 0
                $dcChannelRebootDone = $false
                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                while ($sw.Elapsed.TotalSeconds -lt $dcWaitTimeoutSec) {
                    $probe = Invoke-VmCommand -VmName $dcName -VmDomainName $deployConfig.vmOptions.domainName `
                        -ScriptBlock $dcReadinessProbe -ArgumentList @($dcRole) `
                        -DisplayName "Phase$Phase-DCReady-$dcName" -SuppressLog -SessionMaxRetries 2
                    if ($probe -and -not $probe.ScriptBlockFailed) {
                        $dcLastReadiness = @($probe.ScriptBlockOutput | Where-Object { $_ -and $_.PSObject.Properties['Ready'] }) | Select-Object -Last 1
                    }
                    if ($dcLastReadiness -and $dcLastReadiness.Ready -eq $true) {
                        $dcReady = $true
                        break
                    }

                    # Probe did not succeed. If the DC is Running with a healthy
                    # heartbeat but PowerShell Direct is wedged (ChannelBroken),
                    # recover the VMBus with a single reboot -- the same recovery
                    # Wait-ForVm performs. One-shot per DC, and only after a few
                    # consecutive channel-broken probes so a transient timeout
                    # during boot doesn't trigger a needless reboot.
                    $vmCheck = Get-VM2 -Name $dcName -ErrorAction SilentlyContinue
                    $vmStateNow = if ($vmCheck) { "$($vmCheck.State)" } else { "NotFound" }
                    $hbNow = if ($vmCheck) { "$($vmCheck.Heartbeat)" } else { "N/A" }
                    $channelBroken = ($probe -and $probe.ChannelBroken)
                    $heartbeatAlive = ($hbNow -ne 'NoContact' -and $hbNow -ne 'N/A')
                    if ($vmStateNow -eq 'Running' -and $channelBroken -and $heartbeatAlive) {
                        $dcChannelBrokenCount++
                        if (-not $dcChannelRebootDone -and $dcChannelBrokenCount -ge 3 -and $sw.Elapsed.TotalSeconds -ge 45) {
                            $dcChannelRebootDone = $true
                            Write-Log "[Phase $Phase] Domain controller $dcName is Running with a healthy heartbeat ($hbNow) but its PowerShell Direct channel is wedged after $dcChannelBrokenCount probes. Rebooting to recover VMBus before dispatching jobs." -Warning
                            Write-Progress2 "Preparing Phase $Phase" -Status "Rebooting domain controller $dcName to recover PowerShell Direct channel" -PercentComplete $global:preparePhasePercent
                            Stop-VM2 -Name $dcName -TurnOff | Out-Null
                            Start-Sleep -Seconds 10
                            Start-VM2 -Name $dcName -ErrorAction SilentlyContinue | Out-Null
                            $dcChannelBrokenCount = 0
                        }
                    }
                    else {
                        $dcChannelBrokenCount = 0
                    }
                    Start-Sleep -Seconds 10
                }
                if ($dcReady) {
                    Write-Log "[Phase $Phase] Domain controller $dcName is ready ($([int]$sw.Elapsed.TotalSeconds)s): role=$($dcLastReadiness.Role), Netlogon=$($dcLastReadiness.Netlogon), NTDS=$($dcLastReadiness.NTDS), DNS=$($dcLastReadiness.DNS), DNSRequired=$($dcLastReadiness.DNSRequired)." -LogOnly
                }
                else {
                    $readinessDetail = if ($dcLastReadiness) {
                        "role=$($dcLastReadiness.Role), Netlogon=$($dcLastReadiness.Netlogon), NTDS=$($dcLastReadiness.NTDS), DNS=$($dcLastReadiness.DNS), DNSRequired=$($dcLastReadiness.DNSRequired)"
                    }
                    else {
                        $probeFailure = if ($probe -and $probe.PSObject.Properties['ScriptBlockFailed']) { "$($probe.ScriptBlockFailed)" } else { '<no probe result>' }
                        "service state unavailable, ScriptBlockFailed=$probeFailure"
                    }
                    Write-Log "[Phase $Phase] Domain controller $dcName not confirmed ready after ${dcWaitTimeoutSec}s ($readinessDetail); starting remaining VMs anyway." -Warning
                }
            }
        }

        # Start the remaining (non-DC) VMs.
        foreach ($vmName in $otherNames) {
            $vmObj = $existingVMs | Where-Object { $_.vmName -eq $vmName } | Select-Object -First 1
            if ($vmObj -and $vmObj.State -ne 'Running') {
                Write-Progress2 "Preparing Phase $Phase" -Status "Starting VM $vmName ($($vmObj.State))" -PercentComplete $global:preparePhasePercent
                Start-VM2 -Name $vmName -ErrorAction SilentlyContinue
                $startedCount++
            }
        }

        if ($startedCount -gt 0) {
            Write-Log "[Phase $Phase] Started $startedCount VMs." -LogOnly
        }
    }

    # Phase 10 pre-filter: bulk-read VM notes and skip VMs where every
    # applicable fix (AppliesToExisting=$true) is already recorded at the
    # current FixVersion. Phase 10's job is to bring the VM to 100%
    # up-to-date, so the eligibility set must match Start-VMMaintenance's
    # AppliesToExisting filter -- not a subset of NeededOnFreshDeploy, which
    # used to silently skip VMs missing existing-only hotfixes (e.g.
    # Fix-SQLAOBackupJobs). Skipping here just avoids spawning a job for
    # VMs that genuinely have nothing to do.
    #
    # Also skip VMs whose role is intentionally kept Off after the initial
    # deploy (StandaloneRootCA = offline root CA). Waking those just to
    # apply cosmetic Phase 10 fixes defeats the whole point of an offline
    # CA; they'll catch up the next time the user turns them on manually
    # for cert work.
    $phase10SkipSet = @{}
    $offByDesignRoles = @('StandaloneRootCA')
    if ($Phase -eq 10) {
        Write-VMMaintenanceHostDiagnostics -VMName 'Phase10-parent'
        $allFixDefs = Get-VMFixes -ReturnDummyList
        $relevantFixes = @($allFixDefs | Where-Object { $_.AppliesToExisting -eq $true })
        $vmNoteCache = @{}
        $vmStateCache = @{}
        try {
            foreach ($hvm in (Get-VM -ErrorAction SilentlyContinue)) {
                $vmStateCache[$hvm.Name] = $hvm.State
                if ($hvm.Notes -like "*appliedFixes*") {
                    try { $vmNoteCache[$hvm.Name] = $hvm.Notes | ConvertFrom-Json } catch {}
                }
            }
        } catch {}
        foreach ($vm in $deployConfig.virtualMachines) {
            if ($vm.hidden) { continue }

            # Off-by-design + currently Off -> skip without spawning a job.
            if ($vm.role -in $offByDesignRoles -and $vmStateCache[$vm.vmName] -eq 'Off') {
                $phase10SkipSet[$vm.vmName] = "$($vm.role) is Off (kept off post-deploy), skipping."
                continue
            }

            $note = $vmNoteCache[$vm.vmName]
            if ($note -and $note.appliedFixes) {
                $allApplied = $true
                foreach ($fix in $relevantFixes) {
                    # Per-VM role gating: skip fixes that don't apply to this VM's role.
                    $roleOk = $true
                    if ($fix.AppliesToRoles -and $fix.AppliesToRoles.Count -gt 0) {
                        $roleOk = ($note.role -in $fix.AppliesToRoles) -or
                                  (($fix.AppliesToRoles -contains 'CASorStandalonePrimary') -and
                                   ($note.role -eq 'CAS' -or ($note.role -eq 'Primary' -and -not $note.parentSiteCode)))
                    }
                    if ($fix.NotAppliesToRoles -and ($note.role -in $fix.NotAppliesToRoles)) { $roleOk = $false }
                    if (-not $roleOk) { continue }
                    if (-not (Test-VMFixApplied -VMNote $note -FixName $fix.FixName -FixVersion $fix.FixVersion)) {
                        $allApplied = $false
                        break
                    }
                }
                if ($allApplied) {
                    $phase10SkipSet[$vm.vmName] = "All fixes already applied, skipping."
                }
            }
        }
        if ($phase10SkipSet.Count -gt 0) {
            Write-Log "[Phase 10] $($phase10SkipSet.Count) VM(s) will skip maintenance (already up-to-date or kept Off by design)." -LogOnly
        }
    }

    # ---------------------------------------------------------------------
    # Phase 2 DC head start
    #
    # On a FRESH deploy every VM's Phase 2 (single-node) DSC job is dispatched
    # back-to-back, so the DC's promotion (Phase2DC) competes with every domain
    # member's config for host CPU/disk while the members sit idle in
    # WaitForDomainReady polling a DC that isn't up yet. Give the DC a head
    # start proportional to the number of members that will wait on it.
    # Client OS members take several minutes longer across their local reboot /
    # LCM-resume path, so stage the hold: DC first, then fresh client OS members
    # after their proportional share, then all remaining members at the original
    # full hold. This preserves the configured DC-to-server protection while
    # clients overlap their slow local work with the rest of the DC-only window.
    #
    # Gating: ONLY engages when the DC itself has never completed Phase 2. If the
    # DC has already completed Phase 2 (a re-run / -StartPhase 2 on an already-
    # promoted DC), $phase2HeadStartSeconds stays 0 and NO VM is delayed -- the
    # dispatch list and loop behave exactly as before. Members that already
    # completed Phase 2 don't count toward the 10s/member multiplier either.
    # ---------------------------------------------------------------------
    $phase2HeadStartSeconds = 0
    $phase2HeadStartDone = $false
    $phase2ClientReleaseDone = $false
    $phase2HeadStartElapsedSeconds = 0
    $phase2ClientReleaseSeconds = 0
    $phase2HeadStartCapSeconds = 180
    $phase2DcJob = $null
    $phase2DcDscWaitCapSeconds = 180
    $phase2FreshClientMembers = @{}
    $phase2NonDomainJoinedRoles = @('DC', 'OtherDC', 'WorkgroupMember', 'AADClient', 'InternetClient', 'StandaloneRootCA', 'OSDClient')
    if ($Phase -eq 2 -and -not $WhatIf) {
        $dcVm = $deployConfig.virtualMachines | Where-Object { $_.role -eq 'DC' -and -not $_.hidden } | Select-Object -First 1
        $dcFresh = $false
        if ($dcVm) {
            $dcNote = Get-VMNote -VMName $dcVm.vmName
            $dcFresh = (-not $dcNote -or -not $dcNote.lastPhaseComplete -or [int]$dcNote.lastPhaseComplete -lt 2)
        }
        if ($dcVm -and $dcFresh) {
            $freshMemberCount = 0
            $freshClientMemberCount = 0
            foreach ($mv in $deployConfig.virtualMachines) {
                if ($mv.hidden) { continue }
                if ($mv.role -in $phase2NonDomainJoinedRoles) { continue }
                if (Test-VmIsLinux -Vm $mv) { continue }
                $mNote = Get-VMNote -VMName $mv.vmName
                if (-not $mNote -or -not $mNote.lastPhaseComplete -or [int]$mNote.lastPhaseComplete -lt 2) {
                    $freshMemberCount++
                    if ($mv.operatingSystem -and $mv.operatingSystem -like 'Windows 1*' -and $mv.operatingSystem -notlike '*Server*') {
                        $freshClientMemberCount++
                        $phase2FreshClientMembers[[string]$mv.vmName] = $true
                    }
                }
            }
            $phase2HeadStartSeconds = [Math]::Min($freshMemberCount * 10, $phase2HeadStartCapSeconds)
            if ($phase2HeadStartSeconds -gt 0) {
                if ($freshClientMemberCount -gt 0) {
                    $phase2ClientReleaseSeconds = [int][Math]::Floor(([double]$phase2HeadStartSeconds * $freshClientMemberCount) / $freshMemberCount)
                }
                Write-Log "[Phase 2] DC head start: $($dcVm.vmName) is fresh; $freshMemberCount fresh domain-joined member(s), including $freshClientMemberCount client-OS member(s) -> client release at ${phase2ClientReleaseSeconds}s, remaining member release at ${phase2HeadStartSeconds}s (10s/member, capped ${phase2HeadStartCapSeconds}s)." -LogOnly
            }
        }
        else {
            Write-Log "[Phase 2] DC head start: skipped (DC already completed Phase 2 or not found); no VMs delayed." -LogOnly
        }
    }

    # Phase 2 head start active: dispatch the DC first, then non-domain-joined
    # VMs, fresh client OS members, and the remaining domain members. The staged
    # sleeps are injected at the first member in each of the last two groups.
    # Stable secondary sort preserves config order within each priority group.
    # Every other phase (and an inactive Phase 2 policy) uses the original list.
    $vmDispatchList = $deployConfig.virtualMachines
    if ($Phase -eq 2 -and $phase2HeadStartSeconds -gt 0) {
        $phase2Idx = 0
        $phase2Tagged = foreach ($v in $deployConfig.virtualMachines) {
            $pri = if ($v.role -eq 'DC') { 0 }
                   elseif (($v.role -in $phase2NonDomainJoinedRoles) -or (Test-VmIsLinux -Vm $v)) { 1 }
                     elseif ($phase2FreshClientMembers.ContainsKey([string]$v.vmName)) { 2 }
                     else { 3 }
            [PSCustomObject]@{ Vm = $v; Pri = $pri; Idx = $phase2Idx }
            $phase2Idx++
        }
        $vmDispatchList = @($phase2Tagged | Sort-Object Pri, Idx | ForEach-Object { $_.Vm })
    }

    # Phase 1: copy the client-OS VMs first, because their OOBE is the long pole.
    #
    # Base-image copy concurrency is now bounded (Invoke-WithVhdxCopySlot), which
    # staggers copy completion instead of letting all N finish together. That made
    # dispatch order matter for the first time: whoever copies last starts OOBE
    # last. Measured on two independent full builds, the client-OS VMs are the
    # slowest to finish Phase 1 -- and it is the OS, not the role:
    #
    #   cstest8b -- SAME role (DomainMember), different OS:
    #     W11CLIENT1 564.9s  W11CLIENT3 548.7s  W10CLIENT2 540.5s  W11CLIENT2 522.3s
    #     W19SERVER1 446.4s  W22SERVER1 433.8s          => clients +76..139s
    #   fabrikam -- matched reservation times, different OS:
    #     CS1SQLAO2 (Server) reserved 539s -> done 1107s
    #     W10CLIENT2 (Win10) reserved 544s -> done 1292s => +185s
    #
    # Copy start order cannot explain either: all 19 fabrikam copies began inside
    # 63s of each other. Sorting the long pole to the front costs nothing when the
    # copies are unthrottled (they all still overlap) and avoids the regression
    # where a client lands in the last copy wave and adds its OOBE on top.
    #
    # Within each group, smallest base image first. Shortest-processing-time
    # minimises mean completion, and mean completion here IS "how soon the DHCP
    # chain gets fed" -- the reservation mutex is a ~610s serial pipeline that
    # today only starts once the copies are basically done. Size is read from the
    # local file rather than the file list (which carries md5 but no size) or an
    # Azure HEAD: Get-FilesForConfiguration downloads and hash-verifies every
    # image before the phase loop and exits the script if it cannot, so the local
    # file is guaranteed present, is the exact bytes robocopy will move, and
    # costs no network call that could fail. Self-calibrating -- identical image
    # sizes make this a no-op, and the log line below reports the real spread.
    if ($Phase -eq 1) {
        $phase1SizeCache = @{}
        $phase1SizeOf = {
            param($vm)
            # Unknown sorts LAST within its group: an image we cannot stat might be
            # the biggest, and guessing 0 would promote it to the front.
            if (-not $vm.operatingSystem) { return [long]::MaxValue }
            if ($phase1SizeCache.ContainsKey($vm.operatingSystem)) { return $phase1SizeCache[$vm.operatingSystem] }
            $size = [long]::MaxValue
            try {
                $entry = $Common.AzureFileList.OS | Where-Object { $_.id -eq $vm.operatingSystem } | Select-Object -First 1
                if ($entry -and $entry.filename) {
                    $imgPath = Join-Path $Common.AzureFilesPath $entry.filename
                    if (Test-Path -LiteralPath $imgPath -PathType Leaf) {
                        $size = [long](Get-Item -LiteralPath $imgPath -ErrorAction Stop).Length
                    }
                }
            }
            catch { $size = [long]::MaxValue }
            $phase1SizeCache[$vm.operatingSystem] = $size
            return $size
        }

        $phase1Idx = 0
        $phase1Tagged = foreach ($v in $deployConfig.virtualMachines) {
            # AADClient defers its own creation on purpose (it waits for the host to
            # settle), so keep it last regardless of its OS.
            $pri = if ($v.role -eq 'AADClient') { 2 }
                   elseif ($v.operatingSystem -and $v.operatingSystem -like 'Windows 1*' -and $v.operatingSystem -notlike '*Server*') { 0 }
                   else { 1 }
            [PSCustomObject]@{ Vm = $v; Pri = $pri; Size = (& $phase1SizeOf $v); Idx = $phase1Idx }
            $phase1Idx++
        }

        $knownSizes = @($phase1Tagged | Where-Object { $_.Size -ne [long]::MaxValue } | ForEach-Object { $_.Size })
        $sizeSpread = if ($knownSizes.Count -gt 1) { ($knownSizes | Measure-Object -Maximum).Maximum - ($knownSizes | Measure-Object -Minimum).Minimum } else { 0 }
        $clientFirst = @($phase1Tagged | Where-Object { $_.Pri -eq 0 })

        if ($clientFirst.Count -gt 0 -or $sizeSpread -gt 0) {
            $vmDispatchList = @($phase1Tagged | Sort-Object Pri, Size, Idx | ForEach-Object { $_.Vm })
            $order = ($phase1Tagged | Sort-Object Pri, Size, Idx | ForEach-Object {
                    '{0}({1})' -f $_.Vm.vmName, $(if ($_.Size -eq [long]::MaxValue) { 'size?' } else { '{0:N1}GB' -f ($_.Size / 1GB) })
                }) -join ', '
            Write-Log ("[Phase 1] Dispatch order: {0} client-OS VM(s) first, then smallest base image first (spread {1:N1}GB across {2} known image size(s)): {3}" -f `
                    $clientFirst.Count, ($sizeSpread / 1GB), @($phase1SizeCache.Values | Where-Object { $_ -ne [long]::MaxValue } | Sort-Object -Unique).Count, $order) -LogOnly
        }
    }

    # Phase 2/3 hot path: seed one host-side snapshot of VM MACs and DHCP
    # reservations, then hand each VM_Config job a tiny per-VM hint object.
    # This avoids spawning isolated Hyper-V/DHCP runspaces per VM just to find
    # the same lookup data repeatedly.
    $phaseDhcpHintEnabled = ($Phase -in @(2, 3) -and -not $WhatIf)
    $phaseVmMacMap = @{}
    $phaseDhcpReservationMap = @{}
    if ($phaseDhcpHintEnabled) {
        $reservationRows = $null
        try {
            # Measured 23.5-36.6s on a 30-VM host, and Phase 3 was paying it a second time.
            # Nothing creates or re-NICs a VM between Phase 2 and Phase 3, so Phase 3 reuses
            # Phase 2's snapshot. Phase 2 always captures fresh, which also re-arms this for a
            # second deployment in the same process.
            if ($Phase -eq 3 -and $global:phaseVmMacSnapshot -and $global:phaseVmMacSnapshot.Count -gt 0) {
                $phaseVmMacMap = $global:phaseVmMacSnapshot
                Write-Log "[Phase $Phase] Reused Phase 2 VM MAC snapshot: $($phaseVmMacMap.Count)" -LogOnly
            }
            else {
                # Both lookups share one isolated runspace instead of paying two setups.
                $phaseScopeNames = @($deployConfig.virtualMachines | ForEach-Object { $_.vmName } | Where-Object { $_ })
                $phaseSnapshotSw = [System.Diagnostics.Stopwatch]::StartNew()
                $phaseSnapshot = Get-VMMacAndDhcpIsolated -ExcludeCluster -VmNames $phaseScopeNames
                $phaseVmMacMap = $phaseSnapshot.MacMap
                $reservationRows = $phaseSnapshot.Reservations
                $global:phaseVmMacSnapshot = $phaseVmMacMap
                Write-Log "[Phase $Phase] Pre-cached VM MACs: $($phaseVmMacMap.Count) (asked for $($phaseScopeNames.Count), scoped=$($phaseSnapshot.Scoped), mac=$($phaseSnapshot.MacMs)ms dhcp=$($phaseSnapshot.DhcpMs)ms total=$([math]::Round($phaseSnapshotSw.Elapsed.TotalSeconds,1))s)" -LogOnly
            }
        }
        catch {
            Write-Log "[Phase $Phase] Could not pre-cache VM MACs; VM jobs will fall back to per-VM lookup. $_" -LogOnly
            $phaseVmMacMap = @{}
        }

        try {
            # Null only when the combined call was skipped (Phase 3 reuse) or threw. Reservations
            # are never carried across phases -- Phase 2 creates them, so Phase 2's list is stale
            # by Phase 3.
            if ($null -eq $reservationRows) { $reservationRows = Get-AllDHCPReservationsIsolated }
            foreach ($r in $reservationRows) {
                $normMac = (([string]$r.Mac) -replace '[-:]', '').ToUpperInvariant()
                if ($normMac) {
                    $phaseDhcpReservationMap["$($r.ScopeId)|$normMac"] = [string]$r.Ip
                }
            }
            Write-Log "[Phase $Phase] Pre-cached DHCP reservations: $($phaseDhcpReservationMap.Count)" -LogOnly
        }
        catch {
            Write-Log "[Phase $Phase] Could not pre-cache DHCP reservations; VM jobs will fall back to per-VM lookup. $_" -LogOnly
            $phaseDhcpReservationMap = @{}
        }
    }

    # Phase 1: one batched snapshot of every DHCP reservation on the host, so each
    # VM job can answer two questions without spinning up its own isolated runspace
    # (each import of the DhcpServer CDXML module costs ~4s -- measured oddball
    # 2026-08-13, where the first DHCP call in a runspace took 4402ms and later ones
    # took 24-46ms):
    #   Macs        -- does this MAC hold a reservation anywhere? (skips the purge scan)
    #   ByScopeMac  -- what IP does it hold in THIS scope? (replaces Get-DHCPReservationIPForMac)
    # Declared unconditionally so $using:phase1ReservedMacs always resolves (see the
    # $reservation note below re: 418f5d9d).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Read in $global:VM_Config via $using:phase1ReservedMacs')]
    $phase1ReservedMacs = $null
    if ($Phase -eq 1 -and -not $WhatIf) {
        try {
            $macSet = @{}
            $byScopeMac = @{}
            foreach ($r in @(Get-AllDHCPReservationsIsolated)) {
                $nm = (([string]$r.Mac) -replace '[-:]', '').ToUpperInvariant()
                if (-not $nm) { continue }
                $macSet[$nm] = $true
                $byScopeMac["$($r.ScopeId)|$nm"] = [string]$r.Ip
            }
            $phase1ReservedMacs = @{ Macs = $macSet; ByScopeMac = $byScopeMac }
            Write-Log "[Phase 1] Pre-cached DHCP reservations: $($byScopeMac.Count) reservation(s) across $($macSet.Count) MAC(s); VM jobs skip both the per-VM reservation lookup and, when their MAC is absent, the by-MAC purge scan." -LogOnly
        }
        catch {
            # Unknown must never read as "nothing to purge" or "no reservation".
            $phase1ReservedMacs = $null
            Write-Log "[Phase 1] Could not pre-cache DHCP reservations; every VM will do its own lookup and full purge scan. $_" -LogOnly
        }
    }

    # Phases 10/11 dispatch every eligible VM at once, so a throttle below that count splits the
    # phase into waves -- which shows up as "the lab got slower", not as a limit being reached.
    # The fixed 16 already did that: phase 11 dispatched 19-24 VMs in four separate lab runs.
    if ($usePhaseThreadJob -and ($Phase -eq 10 -or $Phase -eq 11)) {
        $phaseDispatchCount = @($vmDispatchList | Where-Object { $null -ne $_ }).Count
        $phaseThreadJobThrottle = [Math]::Max($phaseThreadJobThrottle, $phaseDispatchCount)
        Write-Log "[Phase $Phase] ThreadJob throttle $phaseThreadJobThrottle for $phaseDispatchCount candidate VM(s)." -LogOnly
    }

    foreach ($currentItem in $vmDispatchList) {

        if ($OnlyVMs -and $currentItem.vmName -notin $OnlyVMs) { continue }
        $configurationDataForJob = if ($CoordinatorConfigurationData -and $currentItem.role -eq 'DC') { $CoordinatorConfigurationData } else { $ConfigurationData }

        $scopedHierarchyActionsForOwner = @($scopedHierarchyActions | Where-Object { $_.OwnerVMName -eq $currentItem.vmName })
        if ($Phase -eq 8 -and $scopedHierarchyActionsForOwner.Count -gt 0) {
            $enableVerbose = [bool]$Common.VerboseEnabled
            $jobName = "$($currentItem.vmName) [$($currentItem.role)] "
            try {
                $job = Start-Job -ScriptBlock $global:VM_ExistingHierarchyActions -Name $jobName -ErrorAction Stop
                if (-not $job) { throw 'Scoped action job creation returned no job.' }
                $jobs += $job
                $job_created_yes++
                $maxVmNameLength = [Math]::Max($maxVmNameLength, "$($currentItem.vmName)".Length)
                $maxRoleNameLength = [Math]::Max($maxRoleNameLength, "$($currentItem.role)".Length)
            }
            catch {
                Write-Log "[Phase 8] Could not dispatch scoped actions for '$($currentItem.vmName)': $($_.Exception.Message)" -Failure
                $failedDispatchVMNames.Add("$($currentItem.vmName)")
                $job_created_no++
            }
            continue
        }
        if ($hierarchyActionsOnly) { continue }

        $global:preparePhasePercent++
        Write-Progress2 "Preparing Phase $Phase" -Status "Evaluating virtual machine $($currentItem.vmName)" -PercentComplete $global:preparePhasePercent

        # Ordinary Phase 0 prepares hidden existing dependencies only. A
        # -StartPhase resume explicitly asks Phase 0 to prepare every retained
        # VM, including an originally non-hidden VM created before the failure.
        if ($Phase -eq 0 -and -not $currentItem.hidden) {
            $resumePreparation = [bool](
                $deployConfig.parameters -and
                $deployConfig.parameters.ResumePreparation -eq $true
            )
            if (-not $resumePreparation -or
                $currentItem.vmName -notin @($existingVMs.vmName)) {
                continue
            }
        }

        # Don't touch hidden VMs in Phase 1 or 10. Phase 11 is read-only, so include
        # explicitly requested upgrade/OSD validation targets without rebuilding them.
        if (-not (Test-MemLabsIncludeHiddenVmForPhase -Vm $currentItem -Phase $Phase)) {
            continue
            Write-Log "[Phase $Phase] $($currentItem.vmName): hidden, but pulled in for OSD -- validating it so the PXE chain this run configured is actually checked" -LogOnly
        }

        #Special Case for Cross Domain workflows
        $valid = $false
        Write-Log "Checking $($currentItem.vmname) $($currentItem.Role) in Phase $Phase, Domain $($currentItem.domain) Hidden: $($currentItem.hidden)" -LogOnly

        if ($Phase -ge 2 -and $currentItem.hidden -and ($currentItem.domain -and ($currentItem.domain -ne $deployConfig.vmOptions.domainName))) {
            if ($Phase -eq 2 -and ($currentItem.role -in ("OtherDC"))) {
                $valid = $true
            }

            if ($Phase -eq 9 -and ($currentItem.role -in ("Primary"))) {
                $valid = $true
            }           

            if ($valid -eq $false) {
                continue
            }
        }


        # Skip Phase 1 for machines that exist - should never hit this
        if ($Phase -eq 1 -and $currentItem.vmName -in $existingVMs.vmName) {
            continue
        }

        # OSD clients have no MemLabs phase work after VM creation. Keep only a
        # blank target created by this run's Phase 1 off until PXE policy is
        # ready; never change the power state of a pre-existing OSD client and
        # never run Phase 10 maintenance on it. Post-PXE customization belongs
        # in the task sequence or ConfigMgr policy.
        if ($Phase -gt 1 -and $currentItem.role -eq "OSDClient") {
            $osdPhaseAction = Get-OsdClientPhaseAction -Phase $Phase -VMName $currentItem.vmName
            if ($osdPhaseAction -eq 'StopFreshPlaceholder') {
                Stop-VM2 -Name $currentItem.vmName -TurnOff
                continue
            }
            Write-Log "[Phase $Phase] $($currentItem.vmName): OSDClient is externally managed; preserving its power state and skipping phase work" -LogOnly
            continue
        }

        # Linux VMs have no Windows DSC config. Phase 2 has a dedicated
        # dispatch branch ($global:Proxy_Install, Proxy role only) and
        # Phase 3 has another ($global:Linux_Configure, all Linux). Skip
        # every other Linux case so we don't queue a $global:VM_Config job
        # that would hang on "Waiting for VM to respond" (Invoke-VmCommand
        # is Windows-only). That means: Phase 4-10 for any Linux, AND Phase 2
        # for non-Proxy Linux roles (LinuxClient, LinuxServer).
        # EXCEPT Phase 11 (functional validation): Test-VmFunctionality has
        # dedicated Linux branches ($vmIsLinux -> ping/SSH/SMB health, proxy,
        # and the joinDomain AD-DNS/realm checks over SSH), so Linux VMs MUST
        # reach the Phase 11 dispatch. Skipping them here left every Linux VM
        # unvalidated (Phase 11 logged "No VMs need this step" on a Linux-only
        # add-to-existing).
        if ((Test-VmIsLinux -Vm $currentItem) -and
            (($Phase -gt 3 -and $Phase -ne 11) -or ($Phase -eq 2 -and $currentItem.role -ne 'Proxy'))) {
            Write-Log "[Phase $Phase] Skipping Linux VM $($currentItem.vmName) (no Windows DSC)" -LogOnly
            continue
        }

        # Linux-only fall-through: ConfigurationData was null (no Windows DSC
        # nodes this phase) but a Linux/Proxy VM still needs it. Dispatch ONLY
        # the Linux/Proxy targets and skip every other VM -- especially the DC,
        # which would otherwise fall through to a single-node Windows DSC job
        # and fail on a missing Phase3DC.ps1.
        if ($linuxDispatchOnly) {
            $isLinuxTarget = ($Phase -eq 3 -and (Test-VmIsLinux -Vm $currentItem))
            $isProxyTarget = ($Phase -eq 2 -and $currentItem.role -eq 'Proxy')
            if (-not ($isLinuxTarget -or $isProxyTarget)) {
                Write-Log "[Phase $Phase] Skipping $($currentItem.vmName) [$($currentItem.role)] (Linux-only dispatch: no Windows DSC work this phase)" -LogOnly
                continue
            }
        }

        # Skip multi-node DSC (& monitoring) for all machines except those in the ConfigurationData.AllNodes
        # Exception: Linux Proxy in Phase 2 — handled below by $global:Proxy_Install.
        # Exception: any Linux VM in Phase 3 — handled below by $global:Linux_Configure.
        $vmNamefull = "$($currentItem.vmName).$($currentItem.domain)"
        if ($multiNodeDsc -and ($currentItem.vmName -notin $ConfigurationData.AllNodes.NodeName) -and ($vmNamefull -notin $ConfigurationData.AllNodes.NodeName) -and -not ($Phase -eq 2 -and $currentItem.role -eq 'Proxy') -and -not ($Phase -eq 3 -and (Test-VmIsLinux -Vm $currentItem))) {
            Write-Log -Verbose "Skipping $($currentItem.vmName) because it does not exist in ConfigData"
            continue
        }

        $deployConfigCopy = $deployConfig | ConvertTo-Json -depth 5 | ConvertFrom-Json
        $deployConfigCopy.parameters.ThisMachineName = $currentItem.vmName

        if ($WhatIf) {
            Write-Log "[Phase $Phase] Will start a job for VM $($currentItem.vmName)"
            continue
        }

        $jobName = "$($currentItem.vmName) [$($currentItem.role)] "
        if ($currentItem.vmName.Length -gt $maxVmNameLength) {
            $maxVmNameLength = $currentItem.vmName.Length
        }
        if ($currentItem.role.Length -gt $maxRoleNameLength) {
            $maxRoleNameLength = $currentItem.role.Length
        }

        # Linux Proxy (Phase 2): dispatch a per-VM job that runs the Squid
        # install. This gives the Proxy VM the same Wait-Phase progress row
        # as the Windows DSC jobs, and bypasses the multi-node DSC skip
        # below (the Proxy has no DSC config so it isn't in
        # $ConfigurationData.AllNodes). The install bash short-circuits
        # quickly when squid is already healthy, so dispatching
        # unconditionally is cheap and keeps the progress UI consistent.
        if ($Phase -eq 2 -and $currentItem.role -eq 'Proxy') {
            $job = Start-Job -ScriptBlock $global:Proxy_Install -Name $jobName -ErrorAction Stop -ErrorVariable Err
            if (-not $job) {
                Write-Log "[Phase $Phase] Failed to create Proxy_Install job for VM $($currentItem.vmName). $Err" -Failure
                $job_created_no++
            }
            else {
                Write-Log "[Phase $Phase] Created job $($job.Id) for VM $($currentItem.vmName) (Proxy_Install)" -LogOnly
                $jobs += $job
                $job_created_yes++
            }
            continue
        }

        # Linux Phase 3: dispatch a per-VM job that applies role-driven
        # post-boot config (xrdp/xfce4/Firefox for enableRDP, realm-join for
        # joinDomain). Mirrors the Phase 2 Proxy_Install branch so Linux VMs
        # get the same Wait-Phase progress treatment and run in parallel with
        # the Windows DSC jobs instead of bloating cloud-init first boot.
        # No-op success (returns true) when the VM has no applicable flags.
        if ($Phase -eq 3 -and (Test-VmIsLinux -Vm $currentItem)) {
            $job = Start-Job -ScriptBlock $global:Linux_Configure -Name $jobName -ErrorAction Stop -ErrorVariable Err
            if (-not $job) {
                Write-Log "[Phase $Phase] Failed to create Linux_Configure job for VM $($currentItem.vmName). $Err" -Failure
                $job_created_no++
            }
            else {
                Write-Log "[Phase $Phase] Created job $($job.Id) for VM $($currentItem.vmName) (Linux_Configure)" -LogOnly
                $jobs += $job
                $job_created_yes++
            }
            continue
        }

        if ($Phase -eq 0 -or $Phase -eq 1 -or $Phase -eq 10 -or $Phase -eq 11) {

            if ($Phase -eq 11) {
                # Phase 11 = functional validation. Skip only roles that have no
                # PSDirect-reachable validation surface (OSDClient is the boot
                # task-sequence image, AADClient isn't in the domain so
                # Invoke-VmCommand's domain-cred path can't reach them reliably).
                # Client roles (DomainMember/WorkgroupMember/InternetClient) DO
                # run -- see Test-DomainMemberFunctionality et al.
                if ($currentItem.Role -in @("OSDClient", "AADClient")) {
                    continue
                }
                if ($usePhaseThreadJob) {
                    $job = Start-ThreadJob -ScriptBlock $global:Phase11Job -Name $jobName -ThrottleLimit $phaseThreadJobThrottle -ArgumentList $currentItem, (, @()), $true, $false, $PSScriptRoot -ErrorAction Stop -ErrorVariable Err
                }
                else {
                    $job = Start-Job -ScriptBlock $global:Phase11Job -Name $jobName -ArgumentList $currentItem, (, @()), $true, $false, $PSScriptRoot -ErrorAction Stop -ErrorVariable Err
                }
                if (-not $job) {
                    Write-Log "[Phase $Phase] Failed to create job for VM $($currentItem.vmName). $Err" -Failure
                    $job_created_no++
                }
            }
            elseif ($Phase -eq 10) {         
                if ($currentItem.Role -in @("OSDClient", "AADClient")) {
                    continue
                }
                if ($phase10SkipSet.ContainsKey($currentItem.vmName)) {
                    Write-Log "[Phase 10] $($currentItem.vmName): $($phase10SkipSet[$currentItem.vmName])" -LogOnly
                    continue
                }
                # -ArgumentList $currentItem, (, $argument1), $argument2, $argument3, $PSScriptRoot
                # 3rd arg ($FreshDeployOnly in Phase10Job) is $false. Phase 10
                # brings the VM to 100% up-to-date, so route through the
                # AppliesToExisting filter (which is a superset of
                # NeededOnFreshDeploy). Per-fix version check inside
                # Start-VMFixes still no-ops fixes already at version, so this
                # stays cheap on a fresh deploy.
                $maintenanceIdentity = Write-VMMaintenanceIdentityDiagnostics -Target $currentItem -Stage parent
                if ($usePhaseThreadJob) {
                    $job = Start-ThreadJob -ScriptBlock $global:Phase10Job -Name $jobName -ThrottleLimit $phaseThreadJobThrottle -ArgumentList $currentItem, (, @()), $false, $false, $PSScriptRoot, $maintenanceIdentity -ErrorAction Stop -ErrorVariable Err
                }
                else {
                    $job = Start-Job -ScriptBlock $global:Phase10Job -Name $jobName -ArgumentList $currentItem, (, @()), $false, $false, $PSScriptRoot, $maintenanceIdentity -ErrorAction Stop -ErrorVariable Err
                }
                if (-not $job) {
                    Write-Log "[Phase $Phase] Failed to create job for VM $($currentItem.vmName). $Err" -Failure
                    $job_created_no++
                }
            }
            else {
                # Create/Prepare VM
                $job = Start-Job -ScriptBlock $global:VM_Create -Name $jobName -ErrorAction Stop -ErrorVariable Err
                if (-not $job) {
                    Write-Log "[Phase $Phase] Failed to create job for VM $($currentItem.vmName). $Err" -Failure
                    $job_created_no++
                }
                else {
                    if ($Phase -eq 1) {
                        # Add VM's that started jobs in phase 1 (VM Creation) to global remove list.
                        #if (-not $Migrate) {
                        $global:vm_remove_list += ($jobName -split " ")[0]
                        #}
                    }
                }
            }
        }
        else {
            # NOTE: consumed inside $global:VM_Config via $using:reservation.
            # Static analysis can't see the cross-scriptblock $using: read, so
            # do NOT remove this as a "dead local" -- doing so re-breaks the
            # 418f5d9d "Fix using:reservation crash" (the first VM_Config job of
            # every Phase 2 deploy throws "the using variable '$using:reservation'
            # ... has not been set in the local session").
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Read in $global:VM_Config via $using:reservation')]
            $reservation = $null
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Read in $global:VM_Config via $using:phaseDhcpHint')]
            $phaseDhcpHint = $null

            if ($phaseDhcpHintEnabled -and -not (Test-VmIsLinux -Vm $currentItem) -and $currentItem.role -ne 'OSDClient') {
                $hintScopeId = if ($currentItem.role -in @('InternetClient', 'AADClient')) {
                    '172.31.250.0'
                }
                elseif ($currentItem.network) {
                    [string]$currentItem.network
                }
                else {
                    [string]$deployConfig.vmOptions.network
                }

                $hintMac = $null
                if ($phaseVmMacMap.ContainsKey($currentItem.vmName)) {
                    $hintMac = (([string]$phaseVmMacMap[$currentItem.vmName]) -replace '[-:]', '').ToUpperInvariant()
                }

                $hintReservationIp = $null
                if ($hintMac) {
                    $hintKey = "$hintScopeId|$hintMac"
                    if ($phaseDhcpReservationMap.ContainsKey($hintKey)) {
                        $hintReservationIp = [string]$phaseDhcpReservationMap[$hintKey]
                    }
                }

                $phaseDhcpHint = [pscustomobject]@{
                    ScopeId       = $hintScopeId
                    Mac           = $hintMac
                    ReservationIP = $hintReservationIp
                }
            }

            #Phase 5 is for SQL Always on.. So if we are in this phase, it is a SQLAO node
            $alreadyCopiedDSC = $false
            if (-not $global:DSC_Copied) {
                $global:DSC_Copied = @()
            }
            if ($currentitem.VmName -in $global:DSC_Copied) {
                write-log "[alreadyCopiedDSC] $($currentItem.VmName) was in $($global:DSC_Copied -join ','))" -verbose -logonly
                $alreadyCopiedDSC = $true
            }
            else {
                $global:DSC_Copied += $currentItem.VmName
                $global:DSC_CopiedTime = Get-Date
            }
            Write-Log -verbose "[Phase $Phase] $($currentItem.vmName) alreadyCopiedDSC = $alreadyCopiedDSC"

            # Quiet Windows Update once per run per VM (mirrors $global:DSC_Copied above).
            # The create-time WU service stop+disable only runs at VM-create (Phase 1).
            # A -StartPhase re-run skips Phase 1, and the PRIOR deploy's Phase 11 revert
            # re-enabled wuauserv/UsoSvc (by design, so the SUP can deploy updates after
            # the build) -- so a re-run would otherwise service Windows Updates mid-build,
            # holding the CBS/TrustedInstaller lock (slow Install-WindowsFeature) and
            # injecting reboots. Re-assert the stop+disable the FIRST time we touch each
            # VM in this run, for build phases only ($Phase -lt 11). Phase 11 validation
            # re-enables both services unconditionally at the end, exactly as today, so
            # this is self-cleaning and the post-build SUP behavior is unchanged.
            $quietWUThisRun = $false
            if (-not $global:WU_Quieted) {
                $global:WU_Quieted = @()
            }
            if ($Phase -lt 11 -and $currentItem.VmName -notin $global:WU_Quieted) {
                $quietWUThisRun = $true
                $global:WU_Quieted += $currentItem.VmName
            }
            Write-Log -verbose "[Phase $Phase] $($currentItem.vmName) quietWUThisRun = $quietWUThisRun"

            # Phase 2 DC head start: fresh client OS members are released partway
            # through the existing hold, then the remaining member herd at the
            # original full hold. The configured DC-to-server hold is unchanged.
            if ($Phase -eq 2 -and $phase2HeadStartSeconds -gt 0 -and
                ($currentItem.role -notin $phase2NonDomainJoinedRoles) -and -not (Test-VmIsLinux -Vm $currentItem)) {
                $phase2EarlyClient = $phase2FreshClientMembers.ContainsKey([string]$currentItem.vmName)
                if ($phase2EarlyClient -and -not $phase2ClientReleaseDone) {
                    $phase2ClientReleaseDone = $true
                    if ($phase2ClientReleaseSeconds -gt 0) {
                        Write-Log "[Phase 2] DC head start: holding fresh client-OS dispatch for ${phase2ClientReleaseSeconds}s, then releasing clients ahead of the remaining members (first client: $($currentItem.vmName))." -Activity
                        Write-Progress2 "Preparing Phase $Phase" -Status "DC head start: releasing client OS members after ${phase2ClientReleaseSeconds}s" -PercentComplete $global:preparePhasePercent
                        Start-Sleep -Seconds $phase2ClientReleaseSeconds
                        $phase2HeadStartElapsedSeconds = $phase2ClientReleaseSeconds
                    }
                }
                elseif (-not $phase2EarlyClient -and -not $phase2HeadStartDone) {
                    $phase2HeadStartDone = $true
                    $phase2RemainingHeadStartSeconds = $phase2HeadStartSeconds - $phase2HeadStartElapsedSeconds
                    if ($phase2RemainingHeadStartSeconds -gt 0) {
                        Write-Log "[Phase 2] DC head start: holding remaining member dispatch for another ${phase2RemainingHeadStartSeconds}s (${phase2HeadStartSeconds}s total; first remaining member: $($currentItem.vmName))." -Activity
                        Write-Progress2 "Preparing Phase $Phase" -Status "DC head start: releasing remaining members after ${phase2HeadStartSeconds}s total" -PercentComplete $global:preparePhasePercent
                        Start-Sleep -Seconds $phase2RemainingHeadStartSeconds
                        $phase2HeadStartElapsedSeconds = $phase2HeadStartSeconds
                    }
                    # The timer above is anchored to dispatch, not to promotion. Hold the
                    # herd until the DC is actually in DSC so the protected window covers
                    # the work it names. No-op when the DC got there during the sleep.
                    $dcDscWait = Wait-Phase2DcDscStart -DcJob $phase2DcJob -TimeoutSeconds $phase2DcDscWaitCapSeconds
                    $phase2HeadStartElapsedSeconds += $dcDscWait.Seconds
                    if (-not $dcDscWait.Reached) {
                        Write-Log "[Phase 2] DC head start: releasing the remaining members without confirming the DC started DSC -- $($dcDscWait.Reason) (waited an extra $($dcDscWait.Seconds)s)." -Warning
                    }
                    elseif ($dcDscWait.Seconds -gt 0) {
                        Write-Log "[Phase 2] DC head start: held the remaining members $($dcDscWait.Seconds)s past the ${phase2HeadStartSeconds}s timer -- $($dcDscWait.Reason)." -Activity
                    }
                    else {
                        Write-Log "[Phase 2] DC head start: no extra hold needed -- $($dcDscWait.Reason) before the timer expired." -LogOnly
                    }
                }
            }
            $job = Start-Job -ScriptBlock $global:VM_Config -Name $jobName -ErrorAction Stop -ErrorVariable Err
            if (-not $job) {
                Write-Log "[Phase $Phase] Failed to create job for VM $($currentItem.vmName). $Err" -Failure
                $job_created_no++
            }
        }

        if ($Err.Count -ne 0) {
            Write-Log "[Phase $Phase] Failed to start job for VM $($currentItem.vmName). $Err" -Failure
            $job_created_no++
        }
        else {
            $job | Add-Member -NotePropertyName MemLabsPreparationRunId -NotePropertyValue $phaseRunGuid -Force
            $job | Add-Member -NotePropertyName MemLabsUsesDscCoordinator -NotePropertyValue ($multiNodeDsc -and -not (Test-MemLabsPreserveExistingHierarchy -DeployConfig $deployConfig)) -Force
            if ($currentItem.role -eq 'DC' -and $multiNodeDsc) {
                $job | Add-Member -NotePropertyName MemLabsCoordinatorConfigurationData -NotePropertyValue $configurationDataForJob -Force
            }
            Write-Log "[Phase $Phase] Created job $($job.Id) for VM $($currentItem.vmName)" -LogOnly
            if ($Phase -eq 2 -and $phase2HeadStartSeconds -gt 0 -and $currentItem.role -eq 'DC' -and -not $phase2DcJob) {
                $phase2DcJob = $job
            }
            $jobs += $job
            $job_created_yes++
        }
    }

    $additionalData = [PSCustomObject]@{
        MaxVmNameLength   = $maxVmNameLength
        MaxRoleNameLength = $maxRoleNameLength + 2
        FailedVMNames     = $failedDispatchVMNames.ToArray()
    }

    # If no jobs were dispatched and none failed to dispatch, nothing in this
    # phase applied to any VM (e.g. Phase 10 where every VM is already up to
    # date / kept Off by design). Report Applicable=$false so the caller emits
    # the same "[Phase N] No VMs need this step. Skipping." line that the
    # earlier-phase Get-ConfigurationData short-circuit produces, instead of a
    # misleading "Created 0 jobs. Waiting for jobs."
    $applicable = -not ($job_created_yes -eq 0 -and $job_created_no -eq 0)

    # Create return object
    $return = [PSCustomObject]@{
        Failed         = $job_created_no
        Success        = $job_created_yes
        Jobs           = $jobs
        Applicable     = $applicable
        AdditionalData = $additionalData
    }

    Write-Progress2 "Preparing Phase $Phase" -Status "Created $job_created_yes jobs." -PercentComplete 100 -Completed

    if (-not $applicable) {
        Write-Log "[Phase $Phase] No VMs need this step." -LogOnly
    }
    elseif ($job_created_no -eq 0) {
        Write-Log "[Phase $Phase] Created $job_created_yes jobs. Waiting for jobs."
    }
    else {
        Write-Log "[Phase $Phase] Created $job_created_yes jobs. Failed to create $job_created_no jobs."
    }

    return $return

}

# The VM names a job's DSC status says it is blocked on, upper-cased. Two shapes:
# an explicit wait ("Waiting on X to Complete", "Waiting for X to finish adding
# passive site server role", "Waiting for Site Server X to finish configuration"),
# and a remote Write-DscStatus -MachineName stamp ("Setting up ConfigMgr. [X]: ..."),
# where X owns this job's progress and stranding it strands this job too -- PL-PICKLE
# held Phase 8 for 55m+ on "[PL-MELT]: ..." after PL-MELT had already failed, and in
# that shape its status never contains the word "Waiting".
function Get-WorkflowReceiptProgressKey {
    param([string]$StatusText)

    # A receipt's age is diagnostic output, not work advancing.
    return $StatusText -replace '(Waiting for ScriptWorkflow receipt on [A-Za-z0-9.\-]+ \()elapsed=[0-9]+(?:[.,][0-9]+)?m,\s*', '$1'
}

function Get-JobWaitTargets {
    param([string]$StatusText)

    # Emitted unwrapped -- every caller wraps in @(), which is the only form that
    # survives PowerShell unrolling a 0- or 1-element result.
    $targets = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($StatusText)) { return $targets.ToArray() }

    # [regex]::Match, not -match: a nested -match would clobber the caller's $Matches.
    # WaitFor is joined with ',' so one status can name several VMs.
    $waitMatch = [regex]::Match($StatusText, 'Waiting for Primary site [A-Za-z0-9]{3} \(([A-Za-z0-9\-]+)(?:\.[A-Za-z0-9.\-]+)?\)')
    if (-not $waitMatch.Success) {
        $waitMatch = [regex]::Match($StatusText, 'Waiting for ScriptWorkflow receipt on ([A-Za-z0-9\-]+)')
    }
    if (-not $waitMatch.Success) {
        $waitMatch = [regex]::Match($StatusText, 'Waiting (?:on|for)(?: Site Server)? ([A-Za-z0-9\-,]+)')
    }
    if ($waitMatch.Success) {
        foreach ($w in ($waitMatch.Groups[1].Value -split ',')) {
            $t = "$w".Trim().ToUpperInvariant()
            if ($t) { [void]$targets.Add($t) }
        }
    }
    $ownerMatch = [regex]::Match($StatusText, 'Setting up ConfigMgr\. \[([A-Za-z0-9\-]+)\]:')
    if ($ownerMatch.Success) {
        $t = "$($ownerMatch.Groups[1].Value)".Trim().ToUpperInvariant()
        if ($t) { [void]$targets.Add($t) }
    }
    return $targets.ToArray()
}

function Get-Phase8HostReliabilityEvents {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Since,
        [ValidateRange(1, 100)][int]$MaximumEvents = 50
    )

    $providers = @(
        'disk',
        'Ntfs',
        'storahci',
        'stornvme',
        'storport',
        'volmgr',
        'volsnap',
        'Microsoft-Windows-WHEA-Logger',
        'Microsoft-Windows-Resource-Exhaustion-Detector',
        'Microsoft-Windows-Hyper-V-StorageVSP',
        'Microsoft-Windows-Hyper-V-VMMS',
        'Microsoft-Windows-Hyper-V-Worker'
    )
    $events = @(Get-WinEvent -FilterHashtable @{
            LogName   = 'System'
            StartTime = $Since
            Level     = 1, 2, 3
        } -ErrorAction Stop |
        Where-Object { $_.ProviderName -in $providers } |
        Select-Object -First $MaximumEvents)

    return @($events | Sort-Object TimeCreated | ForEach-Object {
            $message = "$($_.Message)" -replace '\s+', ' '
            if ($message.Length -gt 1000) { $message = $message.Substring(0, 1000) }
            [ordered]@{
                TimeCreatedUtc = if ($_.TimeCreated) { ([datetime]$_.TimeCreated).ToUniversalTime().ToString('o') } else { $null }
                Provider       = "$($_.ProviderName)"
                EventId        = $_.Id
                Level          = "$($_.LevelDisplayName)"
                RecordId       = $_.RecordId
                Message        = $message
            }
        })
}

function Write-Phase8DiagnosticSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Jobs,
        [Parameter(Mandatory)][datetime]$PhaseStart,
        [Parameter(Mandatory)][string]$Trigger,
        [object]$DeployConfig,
        [switch]$IncludeHostMetrics
    )

    $now = Get-Date
    $jobRows = [System.Collections.Generic.List[object]]::new()
    foreach ($job in @($Jobs | Where-Object { $null -ne $_ } | Sort-Object Id)) {
        $vmName = ''
        $role = ''
        if ("$($job.Name)" -match '^(.+?)\s+\[(.+?)\]') {
            $vmName = $Matches[1]
            $role = $Matches[2]
        }
        $history = $null
        if ($global:JobProgressHistory) { $history = $global:JobProgressHistory[$job.Id] }
        $jobStart = if ($job.PSBeginTime) { [datetime]$job.PSBeginTime } else { $PhaseStart }
        $heldSeconds = $null
        if ($history -and $history.StatusSince) {
            $heldSeconds = [math]::Round(([DateTime]::UtcNow - [datetime]$history.StatusSince).TotalSeconds, 1)
        }
        $streamCounts = [ordered]@{ Output = 0; Error = 0; Warning = 0; Progress = 0 }
        try {
            $streamSource = Get-JobStreamSource -Job $job
            if ($streamSource) {
                foreach ($streamName in @('Output', 'Error', 'Warning', 'Progress')) {
                    if ($streamSource.PSObject.Properties.Name -contains $streamName -and $streamSource.$streamName) {
                        $streamCounts[$streamName] = $streamSource.$streamName.Count
                    }
                }
            }
        }
        catch {
            $streamCounts['ErrorReadingStreams'] = $_.Exception.Message
        }
        $jobRows.Add([ordered]@{
                Id              = $job.Id
                Name            = "$($job.Name)".Trim()
                VMName          = $vmName
                Role            = $role
                State           = "$($job.State)"
                ElapsedSeconds  = [math]::Round(($now - $jobStart).TotalSeconds, 1)
                Activity        = if ($history) { "$($history.Activity)" } else { '' }
                Status          = if ($history) { "$($history.Status)" } else { '' }
                StatusHeldSec   = $heldSeconds
                PercentComplete = if ($history) { $history.PercentComplete } else { $null }
                Streams         = $streamCounts
            })
    }

    $snapshot = [ordered]@{
        SchemaVersion       = 1
        CapturedAtUtc       = $now.ToUniversalTime().ToString('o')
        Trigger             = $Trigger
        Phase               = 8
        PhaseElapsedSeconds = [math]::Round(($now - $PhaseStart).TotalSeconds, 1)
        Jobs                = $jobRows.ToArray()
    }

    if ($IncludeHostMetrics) {
        $hostMetrics = [ordered]@{
            ComputerName = $env:COMPUTERNAME
            ProcessId    = $PID
        }
        try {
            $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
            $hostMetrics['Memory'] = [ordered]@{
                TotalVisibleMB = [math]::Round([double]$os.TotalVisibleMemorySize / 1KB, 1)
                AvailableMB    = [math]::Round([double]$os.FreePhysicalMemory / 1KB, 1)
                CommittedMB    = [math]::Round(([double]$os.TotalVirtualMemorySize - [double]$os.FreeVirtualMemory) / 1KB, 1)
            }
        }
        catch { $hostMetrics['MemoryError'] = $_.Exception.Message }
        try {
            $cpu = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)
            $hostMetrics['CpuLoadPercent'] = if ($cpu.Count -gt 0) {
                [math]::Round([double](($cpu | Measure-Object -Property LoadPercentage -Average).Average), 1)
            }
            else { $null }
        }
        catch { $hostMetrics['CpuError'] = $_.Exception.Message }
        try {
            $counterPaths = @(
                '\System\Processor Queue Length',
                '\Memory\Available MBytes',
                '\PhysicalDisk(_Total)\Avg. Disk sec/Read',
                '\PhysicalDisk(_Total)\Avg. Disk sec/Write',
                '\PhysicalDisk(_Total)\Current Disk Queue Length'
            )
            $counterValues = [ordered]@{}
            foreach ($sample in @((Get-Counter -Counter $counterPaths -MaxSamples 1 -ErrorAction Stop).CounterSamples)) {
                $counterValues[$sample.Path] = [math]::Round([double]$sample.CookedValue, 4)
            }
            $hostMetrics['Counters'] = $counterValues
        }
        catch { $hostMetrics['CounterError'] = $_.Exception.Message }
        try {
            $powershellProcesses = @(Get-Process -Name 'powershell', 'pwsh' -ErrorAction SilentlyContinue)
            $hostMetrics['PowerShell'] = [ordered]@{
                ProcessCount = $powershellProcesses.Count
                WorkingSetMB = [math]::Round([double](($powershellProcesses | Measure-Object -Property WorkingSet64 -Sum).Sum) / 1MB, 1)
            }
        }
        catch { $hostMetrics['PowerShellError'] = $_.Exception.Message }
        try {
            $wantedVmNames = @()
            if ($DeployConfig -and $DeployConfig.virtualMachines) {
                $wantedVmNames = @($DeployConfig.virtualMachines | Where-Object { -not $_.hidden -and $_.vmName } | ForEach-Object { "$($_.vmName)" })
            }
            $vmRows = [System.Collections.Generic.List[object]]::new()
            if (Get-Command Get-VM -ErrorAction SilentlyContinue) {
                foreach ($vm in @(Get-VM -ErrorAction Stop | Where-Object { $wantedVmNames.Count -eq 0 -or $_.Name -in $wantedVmNames })) {
                    $vmRows.Add([ordered]@{
                            Name             = "$($vm.Name)"
                            State            = "$($vm.State)"
                            Status           = "$($vm.Status)"
                            CpuUsagePercent  = $vm.CPUUsage
                            MemoryAssignedMB = [math]::Round([double]$vm.MemoryAssigned / 1MB, 1)
                            MemoryDemandMB   = [math]::Round([double]$vm.MemoryDemand / 1MB, 1)
                            UptimeSeconds    = if ($vm.Uptime) { [math]::Round($vm.Uptime.TotalSeconds, 1) } else { $null }
                            Heartbeat        = "$($vm.Heartbeat)"
                        })
                }
            }
            $hostMetrics['VMs'] = $vmRows.ToArray()
        }
        catch { $hostMetrics['VmError'] = $_.Exception.Message }
        try {
            $eventWindowStart = $now.AddMinutes(-6)
            if ($PhaseStart -gt $eventWindowStart) { $eventWindowStart = $PhaseStart }
            $hostMetrics['RecentReliabilityEvents'] = @(
                Get-Phase8HostReliabilityEvents -Since $eventWindowStart -MaximumEvents 50
            )
        }
        catch { $hostMetrics['ReliabilityEventError'] = $_.Exception.Message }

        $snapshot['Host'] = $hostMetrics
    }

    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -Path $parent -ItemType Directory -Force -ErrorAction Stop)
    }
    $line = $snapshot | ConvertTo-Json -Depth 9 -Compress -ErrorAction Stop -WarningAction SilentlyContinue
    Add-LogTextToFile -Path $Path -Text ($line + [Environment]::NewLine)
}

function Wait-Phase {

    param(
        [object]$Phase,
        $Jobs,
        $AdditionalData,
        [object]$DeployConfig
    )
    $OriginalProgressPreference = $Global:ProgressPreference
    $Global:ProgressPreference = 'SilentlyContinue'

    $esc = [char]27
    $hideCursor = "$esc[?25l"
    $showCursor = "$esc[?25h"

    $StartTime = $(get-date)

    # A DC/CAS job failure aborts the ENTIRE phase (Stop-Job on every in-flight
    # job) ONLY for the foundational deployment phases (2-9), where dependent VMs
    # genuinely cannot proceed without the DC/CAS. The per-VM fan-out passes --
    # phase 10 (deploy-time maintenance), the standalone "Maintenance" startup
    # pass, and phase 11 (validation) -- only apply idempotent per-VM fixes / run
    # checks, so a single VM's failure (e.g. one fix erroring on the CAS) must NOT
    # cut off every other VM. In those passes each VM stands on its own and is
    # marked failed individually.
    $phaseStr = "$Phase"
    $phaseStopsOnCritFailure = $false
    if ($phaseStr -ne "Maintenance" -and $phaseStr -ne "10" -and $phaseStr -ne "11") {
        $phaseNum = 0
        if ([int]::TryParse($phaseStr, [ref]$phaseNum) -and $phaseNum -ge 2) {
            $phaseStopsOnCritFailure = $true
        }
    }

    # Phase 1 (VM creation) aborts the ENTIRE phase on ANY VM-creation failure --
    # not just the DC/CAS. Every VM in the config is required for the deployment to
    # complete, so once one base-image copy / OOBE attempt fails there is nothing to
    # gain by finishing the other 20+ creates: it only burns time and leaves the
    # operator more half-built VMs to clean up (the corrupt-base-image case). Stop
    # as soon as the first VM job reports a failure and let the operator re-run.
    $phase1StopsOnAnyFailure = ($phaseStr -eq "1")

    try {

        Set-PS7ProgressWidth # Refresh progress bar width in case the terminal was resized
        Write-Host -NoNewline "$hideCursor" # Reduce flickering in Progress bars

        # Diagnostic (gated by $global:ProgressDiag): one-time environment snapshot.
        # Progress auto-render behavior differs by PSStyle.Progress.View (Minimal vs
        # Classic), so capture it along with host/version and the active prefs/switches.
        if ($global:ProgressDiag) {
            $pv = "n/a"; $pw = "n/a"
            try { $pv = $PSStyle.Progress.View } catch {}
            try { $pw = $PSStyle.Progress.MaxWidth } catch {}
            Write-ProgressDiagLog ("[Env] Phase={0} Host={1} HostVer={2} ProgressView={3} ProgressMaxWidth={4} GlobalPref={5} PS7={6} UseLocalPref={7}" -f $Phase, $Host.Name, $Host.Version, $pv, $pw, $Global:ProgressPreference, $Common.PS7, ($global:ProgressForceUseLocalPref -ne $false))
            $global:ProgressDiagJobVolume = @{}
        }

        # Create return object
        $return = [PSCustomObject]@{
            Failed  = 0
            Success = 0
            Warning = 0
            Elapsed = $null
            # VMs whose per-VM CHILD PROCESS exhausted its one immediate re-dispatch.
            Crashed = [System.Collections.ArrayList]@()
        }

        $global:JobProgressHistory = @{}

        $phase8TimelinePath = $null
        $phase8SeenJobs = @{}
        foreach ($phase8Job in @($Jobs)) { if ($phase8Job) { $phase8SeenJobs[$phase8Job.Id] = $phase8Job } }
        $phase8NextPeriodicUtc = [DateTime]::UtcNow
        $phase8CapturedFingerprint = ''
        $phase8LastChangeSnapshotUtc = [DateTime]::MinValue
        if ($phaseStr -eq '8') {
            try {
                $phase8LogDir = if ($Common -and $Common.LogPath) { Split-Path $Common.LogPath -Parent } else { $null }
                if (-not $phase8LogDir) { throw 'The host log directory is unavailable.' }
                $phase8TimelinePath = Join-Path $phase8LogDir ("Phase8-Timeline-{0}.jsonl" -f $StartTime.ToString('yyyyMMdd-HHmmss'))
                Write-Log "[Phase 8] Critical-path diagnostics will be written to $phase8TimelinePath" -LogOnly
            }
            catch {
                Write-Log "[Phase 8] Could not initialize critical-path diagnostics: $($_.Exception.Message)" -Warning
                $phase8TimelinePath = $null
            }
        }
        $writePhase8FinalSnapshot = {
            param([string]$Trigger)
            if ($phase8TimelinePath) {
                try {
                    foreach ($phase8Job in @($jobs)) {
                        if ($phase8Job) { $phase8SeenJobs[$phase8Job.Id] = $phase8Job }
                    }
                    $null = Write-Phase8DiagnosticSnapshot -Path $phase8TimelinePath -Jobs @($phase8SeenJobs.Values) `
                        -PhaseStart $StartTime -Trigger $Trigger -DeployConfig $DeployConfig -IncludeHostMetrics
                    Write-Log "[Phase 8] Critical-path diagnostics captured '$Trigger' -> $phase8TimelinePath" -LogOnly
                }
                catch {
                    Write-Log "[Phase 8] Final critical-path diagnostic snapshot failed: $($_.Exception.Message)" -Warning
                }
            }
        }

        # A VM blocked in DSC WaitForAll shows LCM=Busy, so none of the host's stall
        # recovery paths (which need Idle/PendingConfiguration) ever fire, and the
        # WaitForAll itself is RetryCount 7200 x 5s = 10 HOURS. Track VMs that have
        # DEFINITIVELY failed so a wait that can never be satisfied can be cut short.
        $failedVmNames = @{}
        if ($AdditionalData -and $AdditionalData.PSObject.Properties['FailedVMNames']) {
            foreach ($failedName in @($AdditionalData.FailedVMNames)) {
                if ($failedName) { $failedVmNames["$failedName".ToUpperInvariant()] = Get-Date }
            }
        }

        # A worker process can die from an unhandled engine callback without its VM
        # configuration failing. Re-dispatch it here, while dependent jobs are still
        # alive; deferring until Wait-Phase returned stranded those jobs behind a DSC
        # WaitForAll that could not finish without the crashed VM.
        $crashRedispatched = @{}

        # Track how many output objects we've already displayed per job so
        # warnings/errors from running jobs appear in real-time instead of
        # being deferred until the job completes.
        $outputDisplayed = @{}

        # DSC log diagnostics: after a job runs 30+ min, peek at the
        # guest's ConfigurationStatus folder for exceptions/failures and
        # log them. Purely informational -- never fails the phase.
        $dscDiagLastCheck = @{}   # VMName -> [datetime] last check
        $dscDiagInitialMinutes = 30
        $dscDiagIntervalMinutes = 15
        $dscDiagSkipRoles = @('Proxy', 'DHCPRelay', 'LinuxServer', 'LinuxClient', 'OSDClient', 'AADClient', 'InternetClient')

        # Nothing else in this loop logs on a schedule -- every other line is
        # event-driven -- so a worker wedged inside an unbounded call leaves the
        # build log completely silent while the loop keeps spinning. CS2-FS1 held
        # 'Invoking DSC_StartConfig' for 1792 minutes (Phase 2, 08-07) and produced
        # ZERO log lines; the only evidence was the on-screen progress bar, which
        # dies with the console. Write-JobProgress already records when each job's
        # status text last changed (JobProgressHistory.StatusSince) -- publish it.
        $stallHeartbeatLastUtc = [DateTime]::UtcNow
        $stallHeartbeatEverySec = 600
        $stallHeartbeatFileMinutes = 10
        $stallHeartbeatConsoleMinutes = 30
        # "held 'Waiting on X' for 68m" said every 10m is indistinguishable from progress,
        # and the follower of a cross-VM wait never has anything new to add. Console lines
        # are rationed: only the job nobody can explain, and then at a doubling interval.
        $stallHeartbeatConsoleNext = @{}   # "<jobId>|<status>" -> next held-minutes worth saying aloud

        $FailRetry = 0
        do {
            $null = Clear-MemLabsJobStopRequests
            # Begin synchronized output so Windows Terminal buffers all progress
            # bar redraws and paints them as a single frame (eliminates flicker).
            [Console]::Write("$esc[?2026h")

            $runningJobs = $jobs | Where-Object { $_.State -ne "Completed" -and $_.State -ne "Failed" } | Sort-Object -Property Id

            foreach ($job in $runningJobs) {
                # A job enters Blocked only when its host is being asked for input, and a
                # background job has no interactive host -- so it never leaves that state,
                # never reaches Completed/Failed, and would hold this loop's `until`
                # forever. A single bare Get-VM2 (missing a Mandatory parameter, which makes
                # PowerShell prompt) cost two builds 5h and 10h exactly this way. Measured:
                # Stop-Job clears a Blocked job in ~39ms, so tearing down inline is safe.
                if ($job.State -eq 'Blocked') {
                    # Plain -Failure, never -OutputStream: this runs on the HOST, so -OutputStream
                    # would Write-Output into Wait-Phase's own return value (see below).
                    Write-Log "[Phase $Phase]: $($job.Name): STOPPING this job -- it is BLOCKED waiting for host input, which never arrives in a background job. The usual cause is a call missing a Mandatory parameter, so PowerShell is prompting for it; the last thing this job logged names the code that did it." -Failure
                    try { $jobs.Remove($job) } catch { }
                    try { Stop-Job $job -ErrorAction SilentlyContinue } catch { }
                    try { Remove-Job $job -Force -ErrorAction SilentlyContinue } catch { }
                    $return.Failed++
                    continue
                }

                Write-JobProgress -Job $job -AdditionalData $AdditionalData

                # Diagnostic: record progress-stream volume/last-record for this job.
                Write-JobProgressDiag -Job $job

                # Is this job waiting on a VM that has already failed? The DSC status
                # names it verbatim ("Waiting on X to Complete", "Waiting for X to finish
                # adding passive site server role", "Waiting for Site Server X to finish
                # configuration"). $failedVmNames only ever holds DEFINITIVE failures
                # (LogLevel 3), so a dependency that is merely still installing is never
                # in it -- a slow CM install is recoverable and these waits legitimately
                # run 4h+. A wait on a FAILED dependency can never be satisfied: the
                # WaitForAll keeps the LCM Busy so no stall-recovery path fires, its own
                # budget is 10h, and Wait-Phase only aborts the phase for a DC/CAS
                # failure -- so a failed Primary would strand its secondary, passive and
                # SQLAO nodes for the rest of that 10h.
                if ($failedVmNames.Count -gt 0) {
                    $deadDep = $null
                    $deadStatus = ''
                    try {
                        $hist = $global:JobProgressHistory[$job.Id]
                        $statusText = if ($hist) { "$($hist.Status)" } else { '' }
                        $waitTargets = @(Get-JobWaitTargets -StatusText $statusText)
                        if ($Phase -eq 8 -and $DeployConfig -and $job.Name -match '^(.+?)\s+\[') {
                            $targetName = $Matches[1]
                            $targetVm = @($DeployConfig.virtualMachines | Where-Object { $_.vmName -eq $targetName })
                            if ($targetVm.Count -eq 1 -and $targetVm[0].phase8ScopedHierarchyAction.Kind -eq 'SiteRoles') {
                                $waitTargets += "$($targetVm[0].phase8ScopedHierarchyAction.OwnerVMName)".ToUpperInvariant()
                            }
                        }
                        foreach ($waitedOn in $waitTargets) {
                            if ($failedVmNames.ContainsKey($waitedOn)) {
                                $deadDep = $waitedOn
                                $deadStatus = $statusText
                                break
                            }
                        }
                    }
                    catch { }
                    if ($deadDep) {
                        # Stop ONLY this job, never the phase. It must also be removed from
                        # $jobs: the reaping below handles Failed/Completed only, so a
                        # Stopped job left in the list keeps $runningJobs non-empty and
                        # Wait-Phase's `until` never fires.
                        Write-Log "[Phase $Phase]: $($job.Name): STOPPING this job -- it is waiting on '$deadDep', which FAILED at $($failedVmNames[$deadDep].ToString('HH:mm:ss')). The prerequisite cannot complete in this phase; cancelling this waiter without holding the phase in remoting teardown. Status: '$deadStatus'" -Failure
                        $dependentName = ("$($job.Name)" -split ' ')[0].ToUpperInvariant()
                        if (-not $failedVmNames.ContainsKey($dependentName)) { $failedVmNames[$dependentName] = Get-Date }
                        try { $jobs.Remove($job) } catch { }
                        try { Request-MemLabsJobStop -Job $job }
                        catch { Write-Log "[Phase $Phase]: $($job.Name): asynchronous cancellation request failed: $($_.Exception.Message)" -Warning }
                        if ($job.State -in @('Completed', 'Failed', 'Stopped') -and
                            -not (Test-MemLabsJobStopPending -Job $job)) {
                            try { Remove-Job $job -Force -ErrorAction Stop }
                            catch { Write-Log "[Phase $Phase]: $($job.Name): cancelled-job cleanup failed: $($_.Exception.Message)" -Warning }
                        }
                        $return.Failed++
                        continue
                    }
                }

                # Surface warning/error output objects from running jobs immediately.
                $streamSource = Get-JobStreamSource -Job $job
                if ($streamSource -and $streamSource.Output) {
                    $shown = if ($outputDisplayed.ContainsKey($job.Id)) { $outputDisplayed[$job.Id] } else { 0 }
                    $total = $streamSource.Output.Count
                    for ($oi = $shown; $oi -lt $total; $oi++) {
                        $obj = $streamSource.Output[$oi]
                        if ($obj -and $obj.LogLevel -ge 2 -and $obj.Text) {
                            $line = $obj.Text.ToString().Trim()
                            if ($obj.LogLevel -eq 3) {
                                $failedName = ("$($job.Name)" -split ' ')[0].ToUpperInvariant()
                                if (-not $failedVmNames.ContainsKey($failedName)) {
                                    $failedVmNames[$failedName] = Get-Date
                                    Write-Log "[Phase $Phase]: ${failedName}: terminal failure is visible; dependent waits can stop while this worker retains failure diagnostics." -LogOnly
                                }
                                Write-RedX $line -ForegroundColor $obj.ForegroundColor
                            }
                            else {
                                Write-OrangePoint $line -ForegroundColor $obj.ForegroundColor
                            }
                        }
                    }
                    $outputDisplayed[$job.Id] = $total
                }
            }

            # Blanket-dismiss ActivityId 0 after each poll cycle. CIM cmdlets
            # (DHCP, Hyper-V) write progress at Id 0 in child processes. Even
            # with $Global:ProgressPreference = 'SilentlyContinue', PS7 can
            # auto-render these from the PSDataCollection before our poll picks
            # them up, producing blank/stray lines. Writing -Completed for Id 0
            # every 500ms ensures any such orphan is immediately cleared.
            Write-Progress2 -Activity "." -Id 0 -Status "Completed" -Completed -force

            $failedJobs = $jobs | Where-Object { $_.State -eq "Failed" } | Sort-Object -Property Id
            foreach ($job in $failedJobs) {
                # The job's State is Failed, but if its scriptblock actually ran to
                # completion (emitted its terminal "...completed successfully" line) and
                # only the post-scriptblock runspace Close timed out
                # (PSRemotingTransportException 2106), this is a FALSE failure -- the VM
                # was created. Score it by the scriptblock's own output the same way a
                # Completed job is scored, instead of failing the whole phase.
                if (Test-JobTransportCloseFalseFailure -Job $job) {
                    $streamSource = Get-JobStreamSource -Job $job
                    $jobName = $job | Select-Object -ExpandProperty Name
                    Write-Log "[Phase $Phase] Job $jobName ended State=Failed, but its scriptblock completed successfully; only the runspace Close/transport teardown timed out after the work finished (PSRemotingTransportException). Scoring by job output, not as a failure." -LogOnly
                    $jobOutput = @($streamSource | Select-Object -ExpandProperty Output)
                    $worstLogLevel = 0
                    $alreadyShown = if ($outputDisplayed.ContainsKey($job.Id)) { $outputDisplayed[$job.Id] } else { 0 }
                    $outputIndex = 0
                    foreach ($OutputObject in $jobOutput) {
                        $outputIndex++
                        $line = $OutputObject.text
                        if (-not $line) { continue }
                        $line = $line.ToString().Trim()
                        if ($OutputObject.LogLevel -gt $worstLogLevel) { $worstLogLevel = $OutputObject.LogLevel }
                        # Skip warning items already surfaced while the job was running.
                        if ($outputIndex -le $alreadyShown -and $OutputObject.LogLevel -ge 2) { continue }
                        if ($OutputObject.LogLevel -eq 2) {
                            Write-OrangePoint $line -ForegroundColor $OutputObject.ForegroundColor
                        }
                        else {
                            Write-GreenCheck $line -ForegroundColor $OutputObject.ForegroundColor
                        }
                    }
                    if ($worstLogLevel -ge 2) { $return.Warning++ } else { $return.Success++ }

                    # Per-VM timing: record as a successful (not failed) phase.
                    if ($global:BuildStats -and $job.Name -match '^(.+?)\s+\[(.+?)\]') {
                        $svmName = $Matches[1]
                        $sRole = $Matches[2]
                        $sStart = if ($job.PSBeginTime) { $job.PSBeginTime } else { $StartTime }
                        $sEnd = if ($job.PSEndTime) { $job.PSEndTime } else { Get-Date }
                        if (-not $global:BuildStats.VMs.ContainsKey($svmName)) {
                            $global:BuildStats.VMs[$svmName] = @{ Role = $sRole; Phases = @{} }
                        }
                        $global:BuildStats.VMs[$svmName].Phases[$Phase] = @{
                            Elapsed = ($sEnd - $sStart)
                            Start   = $sStart
                            End     = $sEnd
                        }
                    }

                    Write-Progress2 -Id $job.Id -Activity $job.Name -Completed -force
                    $jobs.Remove($job)
                    try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch {}
                    continue
                }

                $FailRetry = $FailRetry + 1
                if ($FailRetry -gt 30) {
                    try {
                        # ThreadJob has no ChildJobs -- read state/error from the job itself.
                        $streamSource = Get-JobStreamSource -Job $job
                        if ($job.Name) {
                            $jobOutput = $job.Name
                            $jobOutput += " "
                        }
                        else {
                            $jobOutput = ""
                        }
                        $joberror = $streamSource | Select-Object -ExpandProperty Error
                        if ($joberror -is [string]) {
                            $jobOutput += $joberror
                            $jobOutput += " "
                        }
                   
                        if ($streamSource.JobStateInfo.Reason.ErrorRecord.Exception) {
                            if ($streamSource.JobStateInfo.Reason.ErrorRecord.Exception.Message) {
                                $jobOutput += $streamSource.JobStateInfo.Reason.ErrorRecord.Exception.Message
                                $jobOutput += " "
                            }
                            else {
                                $jobOutput += $streamSource.JobStateInfo.Reason.ErrorRecord.Exception
                                $jobOutput += " "
                            }
                        }
                        if ($streamSource.JobStateInfo.Message) {
                            $jobOutput += $streamSource.JobStateInfo.Message
                            $jobOutput += " "
                        }
                    }
                    catch {
                        Write-Log "Job failed Error Gathering Job Output: : $_" -LogOnly
                        $jobOutput = "Error Gathering Job Output: " + $jobOutput
                    }
                                   
                    $jobJson = $job | convertTo-Json -depth 5 -WarningAction SilentlyContinue

                    # Attribute the failure to a VM in PLAIN TEXT before the JSON dump. Without
                    # this the only place the VM is named is inside $jobJson, so a failed re-run
                    # cannot be triaged without hand-parsing it. Mirrors the success line format.
                    # Capture the groups immediately -- $Matches is clobbered by any later -match.
                    $fvmName = $null
                    $fRole = $null
                    if ($job.Name -match '^(.+?)\s+\[(.+?)\]') {
                        $fvmName = $Matches[1]
                        $fRole = $Matches[2]
                    }
                    $fStart = if ($job.PSBeginTime) { $job.PSBeginTime } else { $StartTime }
                    $fEnd = if ($job.PSEndTime) { $job.PSEndTime } else { Get-Date }
                    if ($fvmName) {
                        Write-Log ("[Phase {0}]: {1} [{2}] : Failed after {3}" -f $Phase, $fvmName, $fRole, ($fEnd - $fStart).ToString('hh\:mm\:ss')) -Failure
                    }
                    else {
                        Write-Log "[Phase $Phase] Job '$($job.Name)' failed and could not be attributed to a VM (unexpected job name)." -Failure
                    }

                    Write-Log "[Phase $Phase] Job failed: $jobJson" -LogOnly
                    Write-RedX "[Phase $Phase] Job failed: $jobOutput" -ForegroundColor Red
                    Write-Progress2 -Id $job.Id -Activity $job.Name -Completed -force

                    # The WORKER PROCESS died, it did not report a configuration failure --
                    # an unhandled exception on a threadpool thread bypasses every try/catch
                    # and takes the process with it. Re-dispatch once immediately: another VM
                    # may already be waiting on this one inside a 10-hour DSC WaitForAll, so a
                    # retry deferred until Wait-Phase returns is unreachable recovery.
                    $contextFailure = @($DeployConfig.virtualMachines | Where-Object {
                            $_.vmName -eq $fvmName -and (Test-MemLabsContextOnlyVM -VM $_)
                        }).Count -gt 0
                    $workerCrashed = -not $contextFailure -and $fvmName -and $jobOutput -match 'background process reported an error|Unhandled exception'
                    $redispatchCrashedVm = $false
                    $fvmKey = if ($fvmName) { $fvmName.ToUpperInvariant() } else { $null }
                    if ($workerCrashed) {
                        if (-not $crashRedispatched.ContainsKey($fvmKey)) {
                            $crashRedispatched[$fvmKey] = $true
                            $redispatchCrashedVm = $true
                            Write-Log "[Phase $Phase]: ${fvmName}: worker process died rather than reporting a failure; re-dispatching it immediately once so phase dependencies can continue." -Warning
                        }
                        else {
                            [void]$return.Crashed.Add($fvmName)
                            $failedVmNames[$fvmKey] = Get-Date
                            Write-Log "[Phase $Phase]: ${fvmName}: replacement worker process also died; no further re-dispatch will be attempted." -Failure
                        }
                    }
                    elseif ($fvmKey -and -not $failedVmNames.ContainsKey($fvmKey)) {
                        $failedVmNames[$fvmKey] = Get-Date
                    }

                    # Capture per-VM timing for failed jobs too
                    if ($global:BuildStats -and $fvmName) {
                        if (-not $global:BuildStats.VMs.ContainsKey($fvmName)) {
                            $global:BuildStats.VMs[$fvmName] = @{ Role = $fRole; Phases = @{} }
                        }
                        $global:BuildStats.VMs[$fvmName].Phases[$Phase] = @{
                            Elapsed = ($fEnd - $fStart)
                            Start   = $fStart
                            End     = $fEnd
                            Failed  = $true
                        }
                    }

                    $jobs.Remove($job)
                    # Reap the failed job from the PS session job table. $jobs.Remove only
                    # drops it from this local tracking list; without Remove-Job the dead job
                    # lingers in the session until New-Lab's end-of-run sweep, so jobs from
                    # every phase pile up (e.g. 19+18+6+6 = 49 at "Removing N job(s)").
                    try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch {}

                    if ($redispatchCrashedVm) {
                        # These lists are stamped at DISPATCH time and therefore record
                        # intent, not completion. The replacement must re-prove both claims.
                        $global:DSC_Copied = @($global:DSC_Copied | Where-Object { $_ -and $_ -ne $fvmName })
                        $global:WU_Quieted = @($global:WU_Quieted | Where-Object { $_ -and $_ -ne $fvmName })

                        $replacement = $null
                        $replacementError = $null
                        try {
                            $retryParameters = @{ Phase = $Phase; deployConfig = $DeployConfig; OnlyVMs = @($fvmName) }
                            if ($job.MemLabsUsesDscCoordinator -and -not $job.MemLabsPreparationRunId) {
                                throw 'Original coordinator preparation generation is unavailable; restarting the hierarchy is not authorized.'
                            }
                            if ($fRole -eq 'DC' -and $job.MemLabsUsesDscCoordinator -and -not $job.MemLabsCoordinatorConfigurationData) {
                                throw 'Original coordinator cohort is unavailable; target-only coordinator replay cannot safely continue.'
                            }
                            if ($job.MemLabsPreparationRunId) { $retryParameters.PreparationRunId = "$($job.MemLabsPreparationRunId)" }
                            if ($job.MemLabsCoordinatorConfigurationData) { $retryParameters.CoordinatorConfigurationData = $job.MemLabsCoordinatorConfigurationData }
                            $replacement = Start-PhaseJobs @retryParameters
                            $replacementJobs = @($replacement.Jobs)
                            if ($replacement -and $replacement.Applicable -and $replacement.Failed -eq 0 -and $replacementJobs.Count -eq 1) {
                                [void]$jobs.Add($replacementJobs[0])
                                Write-Log "[Phase $Phase]: ${fvmName}: immediate re-dispatch created replacement job $($replacementJobs[0].Id)." -LogOnly
                                continue
                            }
                            $replacementError = "dispatch returned Applicable=$($replacement.Applicable), Failed=$($replacement.Failed), Jobs=$($replacementJobs.Count); expected exactly one job with no dispatch failure"
                        }
                        catch {
                            $replacementError = "$($_.Exception.GetType().FullName): $($_.Exception.Message)"
                        }

                        [void]$return.Crashed.Add($fvmName)
                        $failedVmNames[$fvmKey] = Get-Date
                        Write-Log "[Phase $Phase]: ${fvmName}: immediate worker re-dispatch failed: $replacementError" -Failure
                    }
                    $return.Failed++
                }
            }
            $completedJobs = $jobs | Where-Object { $_.State -eq "Completed" } | Sort-Object -Property Id
            foreach ($job in $completedJobs) {
                # Diagnostic: log unique progress activities to identify CIM cmdlet leaks
                $streamSource2 = Get-JobStreamSource -Job $job
                if ($streamSource2 -and $streamSource2.Progress -and $streamSource2.Progress.Count -gt 0) {
                    $acts = @{}
                    foreach ($pr in $streamSource2.Progress) {
                        $k = "$($pr.ActivityId)|$($pr.Activity)"
                        if (-not $acts.ContainsKey($k)) { $acts[$k] = 0 }
                        $acts[$k]++
                    }
                    $diagLines = $acts.GetEnumerator() | ForEach-Object { "$($_.Key) x$($_.Value)" }
                    Write-Log "[Diag] $($job.Name) progress: $($diagLines -join '; ')" -LogOnly
                }

                Write-Progress2 -Id $job.Id -Activity $job.Name -Completed -force
                #Write-JobProgress -Job $job -AdditionalData $AdditionalData
                $jobName = $job | Select-Object -ExpandProperty Name

                # Capture per-VM timing into $global:BuildStats
                if ($global:BuildStats) {
                    $parsedVmName = $null
                    $parsedRole = $null
                    if ($jobName -match '^(.+?)\s+\[(.+?)\]') {
                        $parsedVmName = $Matches[1]
                        $parsedRole = $Matches[2]
                    }
                    if ($parsedVmName) {
                        # Use PSBeginTime/PSEndTime when available (Start-Job); fall back to phase start/now (ThreadJob)
                        $jobStart = if ($job.PSBeginTime) { $job.PSBeginTime } else { $StartTime }
                        $jobEnd = if ($job.PSEndTime) { $job.PSEndTime } else { Get-Date }
                        $jobElapsed = $jobEnd - $jobStart

                        if (-not $global:BuildStats.VMs.ContainsKey($parsedVmName)) {
                            $global:BuildStats.VMs[$parsedVmName] = @{
                                Role   = $parsedRole
                                Phases = @{}
                            }
                        }
                        $global:BuildStats.VMs[$parsedVmName].Phases[$Phase] = @{
                            Elapsed = $jobElapsed
                            Start   = $jobStart
                            End     = $jobEnd
                        }
                    }
                }

                # Per-resource DSC timing diagnostic (LogOnly). After a DSC phase job
                # completes, pull the guest's last ConfigurationStatus record and log the
                # slowest resources, so a re-run that still spends minutes in a phase shows
                # exactly WHICH DSC resource consumed the time (SQL setup, cluster
                # formation, a download, etc.) AND how much of the wall-clock was actually
                # outside DSC resources (host push/copy + LCM warmup). Only for DSC phases,
                # only for roles that apply DSC, and only when the job ran a while -- so the
                # extra guest round-trip never touches fast/no-op phases (90s threshold).
                if ($Phase -ge 2 -and $Phase -le 9 -and $DeployConfig -and $jobName -match '^(.+?)\s+\[(.+?)\]') {
                    $dtVmName = $Matches[1]
                    $dtRole = $Matches[2]
                    $dtStart = if ($job.PSBeginTime) { $job.PSBeginTime } else { $StartTime }
                    $dtEnd = if ($job.PSEndTime) { $job.PSEndTime } else { Get-Date }
                    $dtElapsedSec = [int]($dtEnd - $dtStart).TotalSeconds
                    if ($dtRole -notin $dscDiagSkipRoles -and $dtElapsedSec -ge 90) {
                        try {
                            $dtResult = Invoke-VmCommand -VmName $dtVmName -VmDomainName $DeployConfig.vmOptions.domainName `
                                -SuppressLog -TimeoutSeconds 45 -SessionMaxRetries 1 -ScriptBlock {
                                param($topN)
                                # Canonical source first: Get-DscConfigurationStatus returns the LCM's
                                # last run with per-resource DurationInSeconds. It refuses while the LCM
                                # is mid-apply -- which it isn't, the job just finished -- but on the off
                                # chance it throws, fall back to parsing the newest ConfigurationStatus
                                # .json directly (same record the LCM persists).
                                $resAll = @()
                                $meta = @{ Source = 'Get-DscConfigurationStatus'; Reboot = $null; Start = $null }
                                $st = $null
                                try { $st = Get-DscConfigurationStatus -ErrorAction Stop | Select-Object -First 1 } catch { $st = $null }
                                if ($st) {
                                    $meta.Reboot = $st.RebootRequested
                                    $meta.Start = $st.StartDate
                                    foreach ($r in (@($st.ResourcesInDesiredState) + @($st.ResourcesNotInDesiredState))) {
                                        if ($null -eq $r) { continue }
                                        $resAll += [pscustomobject]@{ Id = $r.ResourceId; Dur = [double]$r.DurationInSeconds; Ok = $r.InDesiredState }
                                    }
                                }
                                if ($resAll.Count -eq 0) {
                                    $statusPath = "$env:SystemRoot\System32\Configuration\ConfigurationStatus"
                                    if (-not (Test-Path $statusPath)) { return $null }
                                    # '*.details.json' is a different shape (per-resource detail array) and
                                    # is often the newest file; parsing it yields 'Invalid JSON primitive'
                                    # and loses the whole timing record.
                                    $f = Get-ChildItem -Path $statusPath -Filter '*.json' -ErrorAction SilentlyContinue |
                                        Where-Object { $_.Name -notlike '*.details.json' } |
                                        Sort-Object LastWriteTime -Descending | Select-Object -First 1
                                    if (-not $f) { return $null }
                                    try {
                                        $obj = [System.IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json
                                    }
                                    catch {
                                        # Say WHAT failed to parse, not just that something did.
                                        $head = ''
                                        try {
                                            $raw = [System.IO.File]::ReadAllText($f.FullName)
                                            $head = ($raw.Substring(0, [Math]::Min(160, $raw.Length)) -replace '\s+', ' ')
                                        }
                                        catch { $head = '(unreadable)' }
                                        return @{ ErrorLine = "json parse failed on $($f.Name) ($([int]($f.Length / 1KB))KB): $($_.Exception.Message) | head: $head"; File = $f.Name }
                                    }
                                    $meta.Source = $f.Name
                                    $meta.Reboot = $obj.RebootRequested
                                    $meta.Start = $obj.StartDate
                                    foreach ($r in (@($obj.ResourcesInDesiredState) + @($obj.ResourcesNotInDesiredState))) {
                                        if ($null -eq $r) { continue }
                                        $resAll += [pscustomobject]@{ Id = $r.ResourceId; Dur = [double]$r.DurationInSeconds; Ok = $r.InDesiredState }
                                    }
                                }
                                if ($resAll.Count -eq 0) { return $null }
                                # Class-based resources execute inside WmiPrvSE. A provider host that
                                # started inside the config window means the resource running at that
                                # moment reloaded TemplateHelpDSC (443KB / 53 classes), so its recorded
                                # duration reflects the reload rather than its own work. Several
                                # unrelated WmiPrvSE hosts normally exist, so this reports rather than
                                # concludes.
                                $hostInfo = @()
                                $knownStart = 0
                                try {
                                    foreach ($p in @(Get-CimInstance -ClassName Win32_Process -Filter "Name='WmiPrvSE.exe'" -ErrorAction SilentlyContinue)) {
                                        $stamp = '?'
                                        $flag = ''
                                        if ($p.CreationDate) {
                                            $knownStart++
                                            $started = [datetime]$p.CreationDate
                                            $stamp = $started.ToString('HH:mm:ss')
                                            if ($meta.Start -and $started -gt $meta.Start) { $flag = ' <-started-during-config' }
                                        }
                                        $hostInfo += ('pid={0} started={1}{2}' -f $p.ProcessId, $stamp, $flag)
                                    }
                                }
                                catch { }
                                # Never let an unreadable start time look like "no respawn".
                                if ($hostInfo.Count -gt 0 -and $knownStart -eq 0) { $hostInfo += 'START-TIMES-UNAVAILABLE - cannot tell when hosts started' }
                                $top = $resAll | Sort-Object Dur -Descending | Select-Object -First $topN
                                $total = ($resAll | Measure-Object Dur -Sum).Sum
                                return @{
                                    Source          = $meta.Source
                                    Reboot          = $meta.Reboot
                                    ResourceCount   = $resAll.Count
                                    TotalSec        = [math]::Round([double]$total, 1)
                                    ConfigStart     = $(if ($meta.Start) { $meta.Start.ToString('HH:mm:ss') } else { '?' })
                                    WmiHosts        = @($hostInfo)
                                    Top             = @($top | ForEach-Object { '{0,7:N1}s  {1}  [InDesiredState={2}]' -f $_.Dur, $_.Id, $_.Ok })
                                }
                            } -ArgumentList 8
                            $dt = $dtResult.ScriptBlockOutput
                            if ($dt -and $dt.Top) {
                                $dtOutsideSec = [int]($dtElapsedSec - $dt.TotalSec)
                                if ($dtOutsideSec -lt 0) { $dtOutsideSec = 0 }
                                Write-Log "[DscTiming] $dtVmName [$dtRole] Phase $Phase job=${dtElapsedSec}s; record '$($dt.Source)': $($dt.ResourceCount) resources, applied-sum $($dt.TotalSec)s, ~${dtOutsideSec}s outside resources (host push/copy + LCM warmup), reboot=$($dt.Reboot). Slowest resources:" -LogOnly
                                Write-Log "[DscTiming]   $dtVmName - config started $($dt.ConfigStart); WmiPrvSE: $(if ($dt.WmiHosts -and $dt.WmiHosts.Count -gt 0) { @($dt.WmiHosts) -join ' | ' } else { 'none' })" -LogOnly
                                foreach ($tl in $dt.Top) {
                                    Write-Log "[DscTiming]   $dtVmName - $tl" -LogOnly
                                }
                            }
                            elseif ($dt -and $dt.ErrorLine) {
                                Write-Log "[DscTiming] $dtVmName [$dtRole] Phase ${Phase}: $($dt.ErrorLine)" -LogOnly
                            }
                        }
                        catch {
                            Write-Log "[DscTiming] ${dtVmName}: failed to read DSC timing - $_" -LogOnly -Verbose
                        }
                    }
                }

                # ThreadJob has no ChildJobs -- streams live directly on the job.
                $streamSource = Get-JobStreamSource -Job $job
                $jobOutput = $streamSource | Select-Object -ExpandProperty Output
                if (-not $jobOutput) {
                    $jobError = $streamSource | Select-Object -ExpandProperty Error

                    if ($jobError) {
                        Write-RedX "[Phase $Phase] Job $jobName completed with error: $jobError" -ForegroundColor Red
                    }
                    else {
                        Write-RedX "[Phase $Phase] Job $jobName completed with no output" -ForegroundColor Red
                    }
                    $jobJson = $job | ConvertTo-Json -Depth 5 -WarningAction SilentlyContinue
                    write-log -LogOnly $jobJson
                    $return.Failed++
                }
                #$logLevel = 1    # 0 = Verbose, 1 = Info, 2 = Warning, 3 = Error
                $worstLogLevel = 0
                # Items with LogLevel >= 2 that were already surfaced while the
                # job was running should not be printed again.
                $alreadyShown = if ($outputDisplayed.ContainsKey($job.Id)) { $outputDisplayed[$job.Id] } else { 0 }
                $outputIndex = 0
                foreach ($OutputObject in $jobOutput) {
                    $outputIndex++
                    $line = $OutputObject.text
                    if (-not $line) {
                        continue
                    }
                    $line = $line.ToString().Trim()
                    if ($OutputObject.LogLevel -gt $worstLogLevel) { $worstLogLevel = $OutputObject.LogLevel }

                    # Skip warning/error items already displayed while the job was running
                    if ($outputIndex -le $alreadyShown -and $OutputObject.LogLevel -ge 2) {
                        # DC/CAS failure still needs to stop the phase even if already displayed.
                        # Only for foundational deploy phases (2-9); maintenance (10 /
                        # "Maintenance") and validation (11) never abort their siblings.
                        if ($OutputObject.LogLevel -eq 3 -and (($phaseStopsOnCritFailure -and ($jobName.Contains("[DC]") -or $jobName.Contains("[CAS]"))) -or $phase1StopsOnAnyFailure)) {
                            $critRole = if ($jobName.Contains("[DC]")) { "DC" } elseif ($jobName.Contains("[CAS]")) { "CAS" } else { "VM creation" }
                            Write-RedX "$critRole failed. Stopping Phase." -ForegroundColor $OutputObject.ForegroundColor
                            try { $jobs | Stop-Job } catch {}
                            $return.Failed++
                            & $writePhase8FinalSnapshot 'critical-failure'
                            $return.Elapsed = $(get-date) - $StartTime
                            return $return
                        }
                        continue
                    }

                    if ($OutputObject.LogLevel -eq 3) {
                        Write-RedX $line -ForegroundColor $OutputObject.ForegroundColor
                        if (($phaseStopsOnCritFailure -and ($jobName.Contains("[DC]") -or $jobName.Contains("[CAS]"))) -or $phase1StopsOnAnyFailure) {
                            $critRole = if ($jobName.Contains("[DC]")) { "DC" } elseif ($jobName.Contains("[CAS]")) { "CAS" } else { "VM creation" }
                            Write-RedX "$critRole failed. Stopping Phase." -ForegroundColor $OutputObject.ForegroundColor
                            try {
                                $jobs | Stop-Job
                            }
                            catch {}
                            $return.Failed++
                            & $writePhase8FinalSnapshot 'critical-failure'
                            $return.Elapsed = $(get-date) - $StartTime
                            return $return
                        }
                    }
                    elseif ($OutputObject.LogLevel -eq 2) {
                        Write-OrangePoint $line -ForegroundColor $OutputObject.ForegroundColor
                    }
                    else {
                        Write-GreenCheck $line -ForegroundColor $OutputObject.ForegroundColor
                    }
                }

                # Count once per job based on worst severity seen
                if ($worstLogLevel -ge 3) {
                    $return.Failed++
                    try { $failedVmNames[("$jobName" -split ' ')[0].ToUpperInvariant()] = (Get-Date) } catch { }
                }
                elseif ($worstLogLevel -ge 2) { $return.Warning++ }
                elseif ($jobOutput) { $return.Success++ }

                #Write-Progress2 -Id $job.Id -Activity $job.Name -Completed
                $jobs.Remove($job)
                # Reap the completed job from the PS session job table. Its output/streams
                # were already drained above; $jobs.Remove only updates this local list, so
                # without Remove-Job the finished job survives in the session and accumulates
                # across phases until the end-of-run cleanup sweep.
                try { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } catch {}
            }

            # End synchronized output — terminal renders all progress updates as one frame.
            [Console]::Write("$esc[?2026l")

            # DSC log diagnostics for long-running jobs (phases 2-9 only).
            # Check one VM per loop iteration to keep progress display responsive.
            if ($Phase -ge 2 -and $Phase -le 9 -and $DeployConfig -and $runningJobs.Count -gt 0) {
                $phaseElapsedMin = ((Get-Date) - $StartTime).TotalMinutes
                if ($phaseElapsedMin -ge $dscDiagInitialMinutes) {
                    :dscDiag foreach ($dscJob in $runningJobs) {
                        if ($dscJob.Name -match '^(.+?)\s+\[(.+?)\]') {
                            $dscVmName = $Matches[1]
                            $dscVmRole = $Matches[2]
                            if ($dscVmRole -in $dscDiagSkipRoles) { continue }
                            # Skip VMs that have moved past DSC into ConfigMgr setup
                            $dscJobStream = Get-JobStreamSource -Job $dscJob
                            if ($dscJobStream -and $dscJobStream.Progress -and $dscJobStream.Progress.Count -gt 0) {
                                $dscLastProgress = $dscJobStream.Progress[$dscJobStream.Progress.Count - 1]
                                if ($dscLastProgress.StatusDescription -match 'ConfigMgrSetup\.log|Setting up ConfigMgr') {
                                    continue
                                }
                            }
                            $dscNow = Get-Date
                            $dscLast = $dscDiagLastCheck[$dscVmName]
                            if ($dscLast -and ($dscNow - $dscLast).TotalMinutes -lt $dscDiagIntervalMinutes) { continue }
                            $dscDiagLastCheck[$dscVmName] = $dscNow
                            try {
                                $dscDiagResult = Invoke-VmCommand -VmName $dscVmName `
                                    -VmDomainName $DeployConfig.vmOptions.domainName `
                                    -SuppressLog -TimeoutSeconds 30 -SessionMaxRetries 1 -ScriptBlock {
                                    $statusPath = "$env:SystemRoot\System32\Configuration\ConfigurationStatus"
                                    if (-not (Test-Path $statusPath)) { return $null }
                                    $files = Get-ChildItem -Path $statusPath -Filter "*.json" -ErrorAction SilentlyContinue |
                                        Sort-Object LastWriteTime -Descending | Select-Object -First 3
                                    $diag = @()
                                    foreach ($f in $files) {
                                        try {
                                            $tail = Get-Content -Path $f.FullName -Tail 10 -ErrorAction Stop
                                            $hits = @($tail | Where-Object {
                                                $_ -match 'exception|"Status"\s*:\s*"Failure"|"Error"\s*:\s*".+"' })
                                            if ($hits.Count -gt 0) {
                                                $snippet = ($hits | ForEach-Object { $_.Trim() }) -join ' | '
                                                if ($snippet.Length -gt 500) { $snippet = $snippet.Substring(0, 500) + '...' }
                                                $diag += "$($f.Name): $snippet"
                                            }
                                        }
                                        catch { <# file locked #> }
                                    }
                                    if ($diag.Count -gt 0) { return $diag }
                                    return $null
                                }
                                if ($dscDiagResult.ScriptBlockOutput) {
                                    $elapsed = [math]::Round($phaseElapsedMin, 0)
                                    Write-Log "[Phase $Phase] DSC diagnostics for ${dscVmName} (${elapsed}m elapsed):" -LogOnly
                                    foreach ($dscLine in $dscDiagResult.ScriptBlockOutput) {
                                        Write-Log "[Phase $Phase]   $dscVmName - $dscLine" -LogOnly
                                    }
                                }
                            }
                            catch {
                                Write-Log "[Phase $Phase] DSC diagnostics: failed to query $dscVmName - $_" -LogOnly -Verbose
                            }
                            break :dscDiag  # one VM per iteration
                        }
                    }
                }
            }

            # Periodic liveness record for jobs that are stuck on one step.
            if ($runningJobs.Count -gt 0 -and ([DateTime]::UtcNow - $stallHeartbeatLastUtc).TotalSeconds -ge $stallHeartbeatEverySec) {
                $stallHeartbeatLastUtc = [DateTime]::UtcNow
                $phaseHeldMin = [Math]::Floor(((Get-Date) - $StartTime).TotalMinutes)
                $hbRunningVms = @{}
                foreach ($rj in $runningJobs) { $hbRunningVms[(("$($rj.Name)" -split ' ')[0].Trim().ToUpperInvariant())] = $true }
                foreach ($hbJob in $runningJobs) {
                    $hbEntry = $global:JobProgressHistory[$hbJob.Id]
                    if (-not $hbEntry -or -not $hbEntry.StatusSince) { continue }
                    $hbHeldMin = [Math]::Floor(([DateTime]::UtcNow - $hbEntry.StatusSince).TotalMinutes)
                    if ($hbHeldMin -lt $stallHeartbeatFileMinutes) { continue }
                    $hbLine = "[Phase $Phase] STILL WAITING: $("$($hbEntry.JobName)".Trim()) has held '$("$($hbEntry.Status)".Trim())' for ${hbHeldMin}m (${phaseHeldMin}m into the phase)."

                    # A wait that names a VM still running in this phase is doing exactly what
                    # it was told to. That VM is the one that owes an explanation and it gets
                    # its own line here, so warning about its followers only crowds out the
                    # line that matters. (A wait on a VM that has FAILED is handled far above:
                    # the job is stopped outright, since it can never be satisfied.)
                    $hbVm = ("$($hbJob.Name)" -split ' ')[0].Trim().ToUpperInvariant()
                    $hbBlockedBy = $null
                    foreach ($hbTarget in @(Get-JobWaitTargets -StatusText "$($hbEntry.Status)")) {
                        if ($hbTarget -ne $hbVm -and $hbRunningVms.ContainsKey($hbTarget)) { $hbBlockedBy = $hbTarget; break }
                    }
                    if ($hbBlockedBy) {
                        Write-Log "$hbLine Blocked on $hbBlockedBy, which is still running -- expected." -LogOnly
                        continue
                    }

                    $hbKey = "$($hbJob.Id)|$("$($hbEntry.Status)".Trim())"
                    $hbSayAt = $stallHeartbeatConsoleNext[$hbKey]
                    if (-not $hbSayAt) { $hbSayAt = $stallHeartbeatConsoleMinutes }
                    if ($hbHeldMin -ge $hbSayAt) {
                        $stallHeartbeatConsoleNext[$hbKey] = $hbSayAt * 2
                        Write-Log $hbLine -Warning
                    }
                    else { Write-Log $hbLine -LogOnly }
                }
            }

            if ($phase8TimelinePath) {
                try {
                    foreach ($phase8Job in @($jobs)) {
                        if ($phase8Job) { $phase8SeenJobs[$phase8Job.Id] = $phase8Job }
                    }
                    $phase8FingerprintParts = foreach ($phase8Job in $runningJobs) {
                        $phase8History = $global:JobProgressHistory[$phase8Job.Id]
                        '{0}|{1}|{2}' -f $phase8Job.Id, $phase8Job.State,
                            $(if ($phase8History) { Get-WorkflowReceiptProgressKey -StatusText "$($phase8History.Status)" } else { '' })
                    }
                    $phase8Fingerprint = @($phase8FingerprintParts) -join "`n"
                    $phase8NowUtc = [DateTime]::UtcNow
                    if ($phase8NowUtc -ge $phase8NextPeriodicUtc) {
                        $null = Write-Phase8DiagnosticSnapshot -Path $phase8TimelinePath -Jobs @($phase8SeenJobs.Values) `
                            -PhaseStart $StartTime -Trigger 'periodic' -DeployConfig $DeployConfig -IncludeHostMetrics
                        $phase8NextPeriodicUtc = $phase8NowUtc.AddMinutes(5)
                        $phase8CapturedFingerprint = $phase8Fingerprint
                        $phase8LastChangeSnapshotUtc = $phase8NowUtc
                    }
                    elseif ($phase8Fingerprint -ne $phase8CapturedFingerprint -and
                        ((Get-Date) - $StartTime).TotalMinutes -ge 5 -and
                        ($phase8NowUtc - $phase8LastChangeSnapshotUtc).TotalSeconds -ge 30) {
                        $null = Write-Phase8DiagnosticSnapshot -Path $phase8TimelinePath -Jobs @($phase8SeenJobs.Values) `
                            -PhaseStart $StartTime -Trigger 'status-change' -DeployConfig $DeployConfig
                        $phase8CapturedFingerprint = $phase8Fingerprint
                        $phase8LastChangeSnapshotUtc = $phase8NowUtc
                    }
                }
                catch {
                    Write-Log "[Phase 8] Critical-path diagnostic snapshot failed; later and final captures remain enabled: $($_.Exception.Message)" -Warning
                    $phase8NextPeriodicUtc = [DateTime]::UtcNow.AddMinutes(5)
                    $phase8CapturedFingerprint = $phase8Fingerprint
                    $phase8LastChangeSnapshotUtc = [DateTime]::UtcNow
                }
            }

            # Sleep
            Start-Sleep -Milliseconds 500

        } until (($runningJobs.Count -eq 0) -and ($failedJobs.Count -eq 0))

        # ── PSDirect leak diagnostic (LogOnly) ────────────────────────────
        # Phase boundary: every worker job for this phase has finished. Count
        # the PSRemoting jobs + PSSessions still alive in THIS (parent/host)
        # process to learn whether abandoned timed-out Invoke-VmCommand jobs and
        # their leaked sessions actually escape the worker that created them.
        #   - ThreadJob workers run in child runspaces with their OWN job
        #     repositories, and Start-Job workers run in child PROCESSES, so the
        #     leaked Invoke-Command -AsJob jobs likely DON'T appear here -- a
        #     count of ~0 phase-over-phase means the leak is reaped at worker
        #     teardown and no cross-phase reaper is needed (the -LeakSession
        #     crash fix in Invoke-VmCommand is sufficient).
        #   - If the PSRemotingJob / PSSession counts CLIMB across phases, the
        #     leak is escaping to the parent and a reaper (hung off the next
        #     phase's Wait-ForVm, per the design discussion) is warranted.
        # PSJobTypeName disambiguates: 'RemoteJob' = the leaked PSDirect jobs;
        # 'BackgroundJob'/'ThreadJob' = the phase workers themselves.
        try {
            $allJobs = @(Get-Job -ErrorAction SilentlyContinue)
            $remoteJobs = @($allJobs | Where-Object { $_ -is [System.Management.Automation.PSRemotingJob] })
            $byState = (@($remoteJobs | Group-Object State | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' ')
            $byType = (@($allJobs | Group-Object PSJobTypeName | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' ')
            $sessions = @(Get-PSSession -ErrorAction SilentlyContinue)
            $sessByAvail = (@($sessions | Group-Object Availability | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' ')
            $cacheCount = if ($global:ps_cache) { $global:ps_cache.Count } else { 0 }
            $threadJobMode = [bool](Get-Command -Name Start-ThreadJob -ErrorAction SilentlyContinue)
            Write-Log "[Phase $Phase] PSDirect leak diag (pid $PID, ThreadJobMode=$threadJobMode): PSRemotingJobs=$($remoteJobs.Count) [$byState]; AllJobsByType [$byType]; PSSessions=$($sessions.Count) [$sessByAvail]; ps_cache=$cacheCount" -LogOnly
            # ps_cache=N alone cannot separate "one warm session per live VM, reused
            # every phase" from "created once, never touched again".
            if ($cacheCount -gt 0) { Write-Log "[Phase $Phase] $(Get-VmSessionCacheCensus)" -LogOnly }
        }
        catch { Write-Log "[Phase $Phase] PSDirect leak diag failed: $_" -LogOnly -Verbose }

        & $writePhase8FinalSnapshot 'phase-complete'

        $return.Elapsed = $(get-date) - $StartTime
        return $return
    }
    catch {
        throw
    }
    finally {
        $Global:ProgressPreference = $OriginalProgressPreference
        Write-Host -NoNewline "$showCursor" # Show cursor again
    }
}

# Take the Phase 8 pre-install rollback snapshot of the domain. Extracted from
# Get-ConfigurationData so the phase orchestrator can take it EARLY -- before the
# CM media is mounted and before Start-PhaseJobs dispatches the DSC workers --
# guaranteeing the checkpoint is ISO-free and the media can then be locked in and
# left untouched for the whole phase. Gating is unchanged from the old inline
# block: only snapshot when a CAS/Primary in the Phase 8 set has never finished
# Phase 8 (the risky first CM install), honoring $global:MemLabsNoSnapshot and an
# existing snapshot of the same name. Returns $false when a requested snapshot
# cannot be captured consistently across the domain.
function Invoke-Phase8PreInstallSnapshot {
    param([object]$deployConfig)

    if ($global:MemLabsNoSnapshot) { return $true }
    $cd = Get-Phase8ConfigurationData -deployConfig $deployConfig
    $cd = Select-MemLabsPhaseConfigurationData -ConfigurationData $cd -DeployConfig $deployConfig -Phase 8
    if (-not $cd) { return $true }

    $autoSnapshotName = "MemLabs Phase 8 AutoSnapshot " + $Global:ConfigurationShort
    $snapshotReady = Test-Phase8AutoSnapshotExists -DeployConfig $deployConfig `
        -SnapshotNamePattern "*$autoSnapshotName*"

    # Snapshot decision is based ONLY on CAS/Primary site servers in the Phase 8
    # set. They are the ones actually running CM setup; other Phase 8 VMs (DPMP,
    # PassiveSite, Secondary, etc.) are secondary work whose failure is
    # recoverable. Other roles (AAD-joined clients, etc.) don't even run in Phase 8.
    #
    # Snapshot only when there's a CAS/Primary in the set that has NOT yet finished
    # Phase 8 -- i.e. the risky first CM install is about to happen. If the
    # CAS/Primary in scope has already done Phase 8 once (re-run, validation pass,
    # adding a secondary), the install already succeeded and a new rollback point
    # is unnecessary. If there's no CAS/Primary in the Phase 8 set at all, no CM
    # site install is happening -- also skip. lastPhaseComplete is monotonic (see
    # Set-VMNote in Common.ps1), so '< 8' reliably means "this CAS/Primary has
    # never finished Phase 8" -- the only state where a pre-install rollback point
    # is useful. This covers both the happy first-deploy path AND a resume after an
    # earlier phase (e.g. Phase 4) failed, while skipping no-op re-runs on a lab
    # that already reached 8+.
    $phase8SiteServers = $cd.AllNodes | Where-Object {
        $_.NodeName -ne "*" -and ($_.Role -eq 'CAS' -or $_.Role -eq 'Primary')
    }
    $needsSnapshot = $false
    foreach ($node in $phase8SiteServers) {
        $vmNote = Get-VMNote -VMName $node.NodeName
        if (-not $vmNote -or -not $vmNote.lastPhaseComplete -or $vmNote.lastPhaseComplete -lt 8) {
            $needsSnapshot = $true
            break
        }
    }

    if (-not $needsSnapshot) {
        if (-not $phase8SiteServers) {
            Write-Log "[Phase 8] Skipping auto-snapshot: no CAS/Primary in Phase 8 set" -LogOnly
        }
        else {
            Write-Log "[Phase 8] Skipping auto-snapshot: CAS/Primary already completed Phase 8 (re-run)" -LogOnly
        }
        return $true
    }
    if ($snapshotReady) { return $true }

    $takeSnapshot = [bool]$global:MemLabsAutoSnapshot
    if (-not $takeSnapshot) {
        $response = Read-YesOrNoWithTimeout -timeout 30 -prompt "Automatically take snapshot of domain? (Y/n)" -HideHelp -Default "y"
        $takeSnapshot = $response -ne "n"
    }
    if (-not $takeSnapshot) { return $true }

    $snapshotSucceeded = Invoke-AutoSnapShotDomain -domain $deployConfig.vmOptions.DomainName -comment $autoSnapshotName
    if (-not $snapshotSucceeded) {
        Write-Log "[Phase 8] Pre-install rollback snapshot is incomplete. Refusing to launch ConfigMgr setup." -Failure
        return $false
    }
    write-log -HostOnly ""
    write-log "Auto Snapshot $autoSnapshotName completed."
    return $true
}

function Get-ConfigurationData {
    param (
        [int]$Phase,
        [object]$deployConfig,
        [object[]]$ScopedRoleActions = @(),
        [string[]]$OnlyVMs
    )

    #$netbiosName = $deployConfig.vmOptions.domainName.Split(".")[0]
    $netbiosName = $deployConfig.vmOptions.domainNetBiosName
    if (-not $netbiosName) {
        write-Log -Failure "[Phase $Phase] Could not get Netbios name from 'deployConfig.vmOptions.domainName' "
        return
    }

    switch ($Phase) {
        "2" { $cd = Get-Phase2ConfigurationData -deployConfig $deployConfig }
        "3" { $cd = Get-Phase3ConfigurationData -deployConfig $deployConfig }
        "4" { $cd = Get-Phase4ConfigurationData -deployConfig $deployConfig }
        "5" { $cd = Get-Phase5ConfigurationData -deployConfig $deployConfig }
        "6" { $cd = Get-Phase6ConfigurationData -deployConfig $deployConfig }
        "7" { $cd = Get-Phase7ConfigurationData -deployConfig $deployConfig }
        "8" {
            # The Phase 8 pre-install rollback snapshot is taken earlier now, by
            # Invoke-Phase8PreInstallSnapshot in the phase orchestrator -- BEFORE
            # the CM media is mounted and BEFORE Start-PhaseJobs dispatches the DSC
            # workers -- so the checkpoint stays ISO-free and the media can be
            # locked in up front. Here we only build the configuration data.
            $cd = Get-Phase8ConfigurationData -deployConfig $deployConfig -ScopedRoleActions $ScopedRoleActions
        }
        "9" { $cd = Get-Phase9ConfigurationData -deployConfig $deployConfig }
        Default { return }
    }
    $cd = Select-MemLabsPhaseConfigurationData -ConfigurationData $cd -DeployConfig $deployConfig -Phase $Phase
    if ($OnlyVMs -and $cd) {
        $cd.AllNodes = @($cd.AllNodes | Where-Object {
                $_.NodeName -in @('*', 'LOCALHOST') -or ("$($_.NodeName)" -split '\.')[0] -in $OnlyVMs
            })
        if (@($cd.AllNodes | Where-Object { $_.NodeName -ne '*' }).Count -eq 0) { return }
    }
    if ($global:Common.VerboseEnabled) {
        $cd | ConvertTo-Json -Depth 10 | out-host
    }

    if ($cd) {

        $global:preparePhasePercent++
        Start-Sleep -Milliseconds 251
        Write-Progress2 "Preparing Phase $Phase" -Status "Verifying all required VMs are running" -PercentComplete $global:preparePhasePercent

        # A blank name is not a VM: it reaches Get-VM2/Test-VmResponsive and burns the
        # hard-restart attempts before Get-MissingDscDispatchNodes gets to reject it.
        $nodes = $cd.AllNodes.NodeName | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne "*" -and ($_ -ne "LOCALHOST") }
        $critlist = $null
        $allDomainVMs = Get-List -Type VM -DomainName $deployConfig.vmOptions.domainName -SmartUpdate
        if ($nodes) {
            $criticalParameters = @{ domain = $deployConfig.vmOptions.domainName; vmNames = $nodes }
            if (Test-MemLabsPreserveExistingHierarchy -DeployConfig $deployConfig) {
                $criticalParameters.InputVMs = @($allDomainVMs | Where-Object { $_.vmName -in $nodes })
            }
            $critlist = Get-CriticalVMs @criticalParameters
        }

        # Start BDCs alongside the primary DC in every phase.  BDCs aren't in
        # ConfigurationData for phases 4-9 (no DSC work for them), but they
        # must be running for AD replication and DNS availability.
        # Use Get-List to discover all BDCs in the domain, since deployConfig
        # only contains VMs explicitly added to the current configuration.
        $bdcVMs = @($allDomainVMs | Where-Object { $_.Role -eq "BDC" })
        foreach ($bdc in $bdcVMs) {
            if ($OnlyVMs -and $bdc.vmName -notin $OnlyVMs) { continue }
            if (Test-MemLabsPreserveExistingHierarchy -DeployConfig $deployConfig) { continue }
            if ($bdc.State -ne 'Running') {
                Write-Log "[Phase $Phase] BDC [$($bdc.vmName)] is $($bdc.State). Starting..." -LogOnly
                Start-VM2 -Name $bdc.vmName -ErrorAction SilentlyContinue
            }
        }

        $global:preparePhasePercent++
        Start-Sleep -Milliseconds 251
        Write-Progress2 "Preparing Phase $Phase" -Status "Starting required VMs (if needed)" -PercentComplete $global:preparePhasePercent -log

        if ($critlist) {
            $failures = Invoke-SmartStartVMs -CritList $critlist
            if ($failures -ne 0) {
                write-log "$failures VM(s) could not be started" -Failure
            }
        }

        $dc = $cd.AllNodes | Where-Object { $_.Role -eq "DC" }
        if ($dc -and -not $global:MemLabsStartPhase) {

            $global:preparePhasePercent++
            Start-Sleep -Milliseconds 251
            Write-Progress2 "Preparing Phase $Phase" -Status "Testing net connection to 3389 on $($dc.NodeName)" -PercentComplete $global:preparePhasePercent -Log

            $OriginalProgressPreference = $Global:ProgressPreference
            try {
                $Global:ProgressPreference = 'SilentlyContinue'
    
                # Test if VM is responsive with multiple checks
                $isResponsive = Test-VmResponsive -VmName $dc.NodeName -TimeoutSeconds 15
    
                if (-not $isResponsive) {
                    Write-Log "[Phase $Phase]: $($dc.NodeName): VM is not responsive. Performing hard restart." -Warning
        
                    # Hard cycle the VM
                    $restarted = Restart-UnresponsiveVm -VmName $dc.NodeName -WaitTimeSeconds 90
        
                    if (-not $restarted) {
                        throw "$($dc.NodeName): VM failed to become responsive after restart"
                    }
                    else {
                        Write-Log "[Phase $Phase]: $($dc.NodeName): VM successfully restarted and is responsive"
                    }
                }
                else {
                    Write-Log "[Phase $Phase]: $($dc.NodeName): VM is responsive" -LogOnly
        
                    # RDP port probe with hard timeout + retry (Test-NetConnection can hang)
                    $testNet = Test-TcpPort -ComputerName $dc.NodeName -Port 3389 -TimeoutMs 3000 -Retries 3 -RetryDelayMs 1000
        
                    if (-not $testNet) {
                        Write-Log "[Phase $Phase]: $($dc.NodeName): RDP port not accessible after retries. Attempting soft restart." -Warning
                        Invoke-VmCommand -VmName $dc.NodeName -VmDomainName $deployConfig.vmOptions.domainName -ScriptBlock { Restart-Computer -Force } | Out-Null
                        Wait-ForHeartbeat -VmName $dc.NodeName | Out-Null
                    }
                }
            }
            catch {
                Write-Log "[Phase $Phase]: $($dc.NodeName): Error during VM connectivity test: $($_.Exception.Message)" -Failure
                throw
            }
            finally {
                Write-Progress2 "Preparing Phase $Phase" -Status "Done Testing net connection on $($dc.NodeName)" -PercentComplete $global:preparePhasePercent -Log
                $Global:ProgressPreference = $OriginalProgressPreference
            }
        }

    }

    return $cd
}

function Get-Phase2ConfigurationData {
    param (
        [object]$deployConfig
    )

    $cd = @{
        AllNodes = @(
            @{
                NodeName                    = 'LOCALHOST'
                PSDscAllowDomainUser        = $true
                PSDscAllowPlainTextPassword = $true
            }
        )
    }

    foreach ($vm in $deployConfig.virtualMachines) {

        $global:preparePhasePercent++

        # Filter out machines with an unconnectable OS, except AADClient, which has a special case to skip the DSC
        if ($vm.role -ne "OSDClient") {
            if (-not $vm.Hidden -or $vm.pkiReconfigure -eq $true) {
                $cd
                #Write-Host "xxxReturning $cd for $($vm.vmName)"
                return $cd
            }
        }
    }
    return $null
}

function Get-Phase3ConfigurationData {
    param (
        [object]$deployConfig
    )

    $cd = @{
        AllNodes = @(
            @{
                NodeName                    = '*'
                PSDscAllowDomainUser        = $true
                PSDscAllowPlainTextPassword = $true
            }
        )
    }

    $NumberOfNodesAdded = 0
    foreach ($vm in $deployConfig.virtualMachines) {

        $global:preparePhasePercent++

        # Filter out workgroup machines and Linux (Proxy/LinuxServer/LinuxClient) -- no DSC for Linux.
        if ($vm.role -in "WorkgroupMember", "InternetClient", "OSDClient", "OtherDC", "AADClient", "StandaloneRootCA", "Proxy", "DHCPRelay", "LinuxServer", "LinuxClient") {
            continue
        }

        if ($vm.hidden -and $vm.domain -and ($vm.domain -ne $deployConfig.vmoptions.domainName) ) {
            continue
        }
        $newItem = @{
            NodeName = $vm.vmName
            Role     = $vm.Role
        }
        $cd.AllNodes += $newItem
        if ($vm.Role -ne "DC") {
            $NumberOfNodesAdded = $NumberOfNodesAdded + 1
        }
    }


    if ($NumberOfNodesAdded -eq 0) {
        return
    }

    return $cd
}

function Get-Phase4ConfigurationData {
    param (
        [object]$deployConfig
    )

    $cd = @{
        AllNodes = @(
            @{
                NodeName                    = '*'
                PSDscAllowDomainUser        = $true
                PSDscAllowPlainTextPassword = $true
            }
        )
    }

    $NumberOfNodesAdded = 0
    #foreach ($vm in $deployConfig.virtualMachines | Where-Object { ($_.SqlVersion -and -not ($_.Hidden)) -or $_.Role -eq "DC" }) {
    # Include SQL VMs (they install SQL) plus site servers / site systems even when
    # they use REMOTE SQL: Phase 4 installs the SqlServer PS module on them (module
    # only, no SQL install) so Invoke-Sqlcmd is available for later phases/testing.
    foreach ($vm in $deployConfig.virtualMachines | Where-Object {
            $_.SqlVersion -or $_.Role -eq "DC" -or
            ($_.Role -in @("Primary", "CAS", "Secondary", "SiteSystem") -and (-not $_.Hidden -or $_.pkiReconfigure)) -or
            ($_.Role -eq 'PassiveSite' -and $_.pkiReconfigure)
        }) {

        $global:preparePhasePercent++

        # Filter out workgroup machines and Linux (Proxy/LinuxServer/LinuxClient) -- no DSC for Linux.
        if ($vm.role -in "WorkgroupMember", "AADClient", "InternetClient", "OSDClient" , "OtherDC", "StandaloneRootCA", "Proxy", "DHCPRelay", "LinuxServer", "LinuxClient") {
            continue
        }

        if ($vm.hidden -and $vm.domain -and ($vm.domain -ne $deployConfig.vmoptions.domainName) ) {
            continue
        }

        $newItem = @{
            NodeName = $vm.vmName
            Role     = $vm.Role
        }
        $cd.AllNodes += $newItem
        if ($vm.Role -ne "DC") {
            $NumberOfNodesAdded = $NumberOfNodesAdded + 1
        }
    }

    if ($NumberOfNodesAdded -eq 0) {
        return
    }

    return $cd
}

function Get-Phase5ConfigurationData {
    param (
        [object]$deployConfig
    )

    $primaryNodes = $deployConfig.virtualMachines | Where-Object { $_.role -eq "SQLAO" -and $_.OtherNode -and -not ($_.hidden) }
    $dc = $deployConfig.virtualMachines | Where-Object { $_.role -eq "DC" }


    $NumberOfNodesAdded = 0
    # Configuration Data
    # An add-to-existing config need not carry the DC; $dc.vmName on $null would emit a
    # node with an EMPTY NodeName, which reaches the VM responsiveness/restart path.
    $cd = @{ AllNodes = @() }
    if ($dc) {
        $cd.AllNodes += @{
            NodeName = $dc.vmName
            Role     = 'DC'
        }
    }

    $fileServersAdded = @()
    if ($primaryNodes) {

        foreach ($primaryNode in $primaryNodes) {


            if ($vm.hidden -and $vm.domain -and ($vm.domain -ne $deployConfig.vmoptions.domainName) ) {
                continue
            }

            $global:preparePhasePercent++

            $primary = @{
                # Replace with the name of the actual target node.
                NodeName = $primaryNode.vmName
                # This is used in the configuration to know which resource to compile.
                Role     = 'ClusterNode1'
            }

            $cd.AllNodes += $primary
            $secondary = @{
                # Replace with the name of the actual target node.
                NodeName = $primaryNode.OtherNode
                # This is used in the configuration to know which resource to compile.
                Role     = 'ClusterNode2'
            }
            $cd.AllNodes += $secondary
            #added Primary And Secondary

            if ($fileServersAdded -notcontains ( $primaryNode.fileServerVM)) {
                $fileServer = @{
                    # Replace with the name of the actual target node.
                    NodeName = $primaryNode.fileServerVM
                    # This is used in the configuration to know which resource to compile.
                    Role     = 'FileServer'
                }
                $cd.AllNodes += $fileServer
                $NumberOfNodesAdded = $NumberOfNodesAdded + 1
                $fileServersAdded += $primaryNode.fileServerVM
            }
            $NumberOfNodesAdded = $NumberOfNodesAdded + 2
        }

        $all = @{
            NodeName                    = "*"
            PSDscAllowDomainUser        = $true
            PSDscAllowPlainTextPassword = $true
        }
        $cd.AllNodes += $all

    }

    if ($NumberOfNodesAdded -eq 0) {
        return
    }
    return $cd
}

function Get-Phase6ConfigurationData {
    param (
        [object]$deployConfig
    )

    $dc = $deployConfig.virtualMachines | Where-Object { $_.role -eq "DC" }

    # Configuration Data
    # An add-to-existing config need not carry the DC; $dc.vmName on $null would emit a
    # node with an EMPTY NodeName, which reaches the VM responsiveness/restart path.
    $cd = @{ AllNodes = @() }
    if ($dc) {
        $cd.AllNodes += @{
            NodeName = $dc.vmName
            Role     = 'DC'
        }
    }

    $NumberOfNodesAdded = 0
    foreach ($vm in $deployConfig.virtualMachines | Where-Object { $_.Role -eq "WSUS" -or $_.installSUP -eq $true }) {

        $global:preparePhasePercent++

        # Filter out workgroup machines and Linux (Proxy/LinuxServer/LinuxClient) -- no DSC for Linux.
        if ($vm.role -in "WorkgroupMember", "AADClient", "InternetClient", "OSDClient" , "OtherDC", "StandaloneRootCA", "Proxy", "DHCPRelay", "LinuxServer", "LinuxClient") {
            continue
        }
        if ($vm.hidden -and $vm.domain -and ($vm.domain -ne $deployConfig.vmoptions.domainName) ) {
            continue
        }
        $newItem = @{
            NodeName = $vm.vmName
            Role     = "WSUS"
        }
        $cd.AllNodes += $newItem
        if ($vm.Role -ne "DC") {
            $NumberOfNodesAdded = $NumberOfNodesAdded + 1
        }
    }

    $requested = @(Get-MemLabsRequestedDeploymentVMs -DeployConfig $deployConfig)
    foreach ($primary in @($requested | Where-Object { $_.role -eq 'Primary' -and $_.parentSiteCode -and $_.installSUP -ne $true })) {
        $parent = @($deployConfig.virtualMachines | Where-Object { $_.role -eq 'CAS' -and $_.siteCode -eq $primary.parentSiteCode })
        $supSiteCodes = @($primary.siteCode) + @($requested | Where-Object { $_.role -eq 'Secondary' -and $_.parentSiteCode -eq $primary.siteCode } | ForEach-Object { $_.siteCode })
        if ($parent.Count -eq 1 -and (Test-MemLabsContextOnlyVM -VM $parent[0]) -and
            @($requested | Where-Object { $_.installSUP -eq $true -and $_.siteCode -in $supSiteCodes }).Count -gt 0) {
            $cd.AllNodes += @{ NodeName = $primary.vmName; Role = 'WSUSApiOnly' }
            $NumberOfNodesAdded++
        }
    }

    $all = @{
        NodeName                    = "*"
        PSDscAllowDomainUser        = $true
        PSDscAllowPlainTextPassword = $true
    }
    $cd.AllNodes += $all

    if ($NumberOfNodesAdded -eq 0) {
        return
    }

    return $cd
}

function Get-Phase7ConfigurationData {
    param (
        [object]$deployConfig
    )
    $dc = $deployConfig.virtualMachines | Where-Object { $_.role -eq "DC" }

    # Configuration Data
    # An add-to-existing config need not carry the DC; $dc.vmName on $null would emit a
    # node with an EMPTY NodeName, which reaches the VM responsiveness/restart path.
    $cd = @{ AllNodes = @() }
    if ($dc) {
        $cd.AllNodes += @{
            NodeName = $dc.vmName
            Role     = 'DC'
        }
    }

    $NumberOfNodesAdded = 0
    # Pull in any VM that needs either PBIRS install OR a WSUS early sync.
    # WSUS sync was previously fired at end of Phase 6, but on a dual-role VM
    # (installSUP + installRP), the Phase 7 PBIRS install can trigger a reboot
    # that kills the in-flight sync. Running the sync at the end of Phase 7
    # (after PBIRS install completes) puts all install reboots before the sync.
    foreach ($vm in $deployConfig.virtualMachines | Where-Object {
            $_.installRP -eq $true -or $_.installSUP -eq $true -or $_.role -eq 'WSUS'
        }) {

        $global:preparePhasePercent++

        # Filter out workgroup machines and Linux (Proxy/LinuxServer/LinuxClient) -- no DSC for Linux.
        if ($vm.role -in "WorkgroupMember", "AADClient", "InternetClient", "OSDClient" , "OtherDC", "StandaloneRootCA", "Proxy", "DHCPRelay", "LinuxServer", "LinuxClient") {
            continue
        }

        if ($vm.hidden -and $vm.domain -and ($vm.domain -ne $deployConfig.vmoptions.domainName) ) {
            continue
        }

        # PBIRS takes precedence -- if the VM also has WSUS, the PBIRS node
        # block adds the WSUSSync resource after InstallPBIRS completes.
        $synthRole = if ($vm.installRP -eq $true) { "PBIRS" } else { "WSUS" }
        $newItem = @{
            NodeName = $vm.vmName
            Role     = $synthRole
        }
        $cd.AllNodes += $newItem
        if ($vm.Role -ne "DC") {
            $NumberOfNodesAdded = $NumberOfNodesAdded + 1
        }
    }

    $all = @{
        NodeName                    = "*"
        PSDscAllowDomainUser        = $true
        PSDscAllowPlainTextPassword = $true
    }
    $cd.AllNodes += $all

    if ($NumberOfNodesAdded -eq 0) {
        return
    }

    return $cd
}
function Get-Phase8ConfigurationData {
    param (
        [object]$deployConfig,
        [object[]]$ScopedRoleActions = @()
    )

    $dc = $deployConfig.virtualMachines | Where-Object { $_.role -eq "DC" }
    $NumberOfNodesAdded = 0
    # Configuration Data
    # An add-to-existing config need not carry the DC; $dc.vmName on $null would emit a
    # node with an EMPTY NodeName, which reaches the VM responsiveness/restart path.
    $cd = @{ AllNodes = @() }
    if ($dc) {
        $cd.AllNodes += @{
            NodeName = $dc.vmName
            Role     = 'DC'
        }
    }

    $scopedTargets = @(
        @($ScopedRoleActions | Where-Object { $_.Kind -eq 'SiteRoles' } | ForEach-Object { $_.TargetVMNames }) +
        @($deployConfig.virtualMachines | Where-Object { $_.phase8ScopedHierarchyAction.Kind -eq 'SiteRoles' } | ForEach-Object { $_.vmName }) |
        Select-Object -Unique
    )
    $cmPhase8Vms = @($deployConfig.virtualMachines | Where-Object {
            if ($_.vmName -in $scopedTargets) { return $true }
            if ($_.role -notin @('Primary', 'CAS', 'PassiveSite', 'Secondary', 'SiteSystem', 'WSUS') -or $_.osdMetadataOnly) {
                return $false
            }
            $effectiveCmOptions = if ($_.cmOptions) { $_.cmOptions } else { $deployConfig.cmOptions }
            return $effectiveCmOptions -and ($effectiveCmOptions.Install -ne $false -or $_.pkiReconfigure -eq $true)
        })
    if ($cmPhase8Vms.Count -gt 0) {

        $fsVMsAdded = @()
        foreach ($vm in $cmPhase8Vms) {

            $global:preparePhasePercent++

            if ($vm.Role -eq "WSUS" -and -not $vm.InstallSUP) {
                continue
            }

            $MultiDomain = $false
            if ($vm.hidden -and $vm.domain -and ($vm.domain -ne $deployConfig.vmoptions.domainName) ) {
                continue
            }

            $newItem = @{
                NodeName = $vm.vmName
                Role     = $(if ($vm.vmName -in $scopedTargets -and $vm.role -notin @('SiteSystem', 'Secondary', 'PassiveSite', 'WSUS')) {
                        if ($vm.sqlVersion -or $vm.role -eq 'SQLAO') { 'SqlServer' } else { 'SiteSystem' }
                    } else { $vm.Role })
            }

            $cd.AllNodes += $newItem
            $NumberOfNodesAdded = $NumberOfNodesAdded + 1

            if (-not $MultiDomain) {
                if ($vm.Role -eq "PassiveSite" -and $vm.remoteContentLibVM) {
                    # Add-to-existing configurations can reference an existing
                    # remote content-library server without carrying that VM in
                    # virtualMachines. InstallPassiveSiteServer configures the
                    # content-library share remotely; only include the generic
                    # FileServer DSC node when this run can dispatch its worker.
                    $remoteContentLibVM = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $vm.remoteContentLibVM } | Select-Object -First 1
                    if ($remoteContentLibVM -and $fsVMsAdded -notcontains $vm.remoteContentLibVM) {
                        $newItem = @{
                            NodeName = $vm.remoteContentLibVM
                            Role     = "FileServer"
                        }
                        $fsVMsAdded += $vm.remoteContentLibVM
                        $cd.AllNodes += $newItem
                        $NumberOfNodesAdded = $NumberOfNodesAdded + 1
                    }
                }

                #if ($vm.PatchMyPCFileServer) {
                #    if ($fsVMsAdded -notcontains $vm.PatchMyPCFileServer) {
                #        $newItem = @{
                #            NodeName = $vm.PatchMyPCFileServer
                #            Role     = "FileServer"
                #        }
                #        $fsVMsAdded += $vm.PatchMyPCFileServer
                #        $cd.AllNodes += $newItem
                #        $NumberOfNodesAdded = $NumberOfNodesAdded + 1
                #    }
                #}

                if ($vm.RemoteSQLVM) {
                    $remoteSQL = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $vm.RemoteSQLVM }
                    $newItem = @{
                        NodeName = $remoteSQL.vmName
                        Role     = "SqlServer"
                    }
                    if ($cd.AllNodes.NodeName -notcontains $($newItem.NodeName)) {
                        $cd.AllNodes += $newItem
                        $NumberOfNodesAdded = $NumberOfNodesAdded + 1
                    }
                    if ($remoteSQL.OtherNode) {

                        if ($fsVMsAdded -notcontains $remoteSQL.fileServerVM) {
                            $newItem = @{
                                NodeName = $remoteSQL.fileServerVM
                                Role     = "FileServer"
                            }
                            $fsVMsAdded += $remoteSQL.fileServerVM
                            $cd.AllNodes += $newItem
                            $NumberOfNodesAdded = $NumberOfNodesAdded + 1
                        }

                        $newItem = @{
                            NodeName = $remoteSQL.OtherNode
                            Role     = "SqlServer"
                        }
                        if ($cd.AllNodes.NodeName -notcontains $($newItem.NodeName)) {
                            $cd.AllNodes += $newItem
                            $NumberOfNodesAdded = $NumberOfNodesAdded + 1
                        }
                    }
                }
            }
        }

    }

    # Even when cmOptions.Install is false (existing CM), include hidden Primary nodes
    # when new VMs need BLM membership, client push, or OSD content/PXE reconciliation.
    # This merge is independent of normal Install=true nodes: a new hierarchy
    # must not suppress maintenance work for an existing sibling hierarchy.
    $newBLMVMs = @($deployConfig.virtualMachines | Where-Object { $_.BitLocker -eq $true -and -not $_.hidden })
    $pushableRoles = @('DomainMember', 'Primary', 'CAS', 'Secondary', 'SiteSystem', 'PassiveSite')
    $newPushVMs = @($deployConfig.virtualMachines | Where-Object {
            $_.role -in $pushableRoles -and -not $_.hidden -and (Test-PushClientRequested -VM $_)
        })
    $newOsdVMs = @($deployConfig.virtualMachines | Where-Object { $_.role -eq 'OSDClient' -and -not $_.hidden })
    $cmOptionsTargets = @($deployConfig.virtualMachines | Where-Object {
            $_.role -eq 'Primary' -and $_.hidden -and $_.cmOptionsChanged -eq $true -and
            (-not $_.domain -or $_.domain -eq $deployConfig.vmOptions.domainName)
        })
    $blmHierarchyTargets = @($deployConfig.virtualMachines | Where-Object {
            $_.role -eq 'Primary' -and $_.hidden -and $_.blmHierarchyTarget -eq $true -and
            (-not $_.domain -or $_.domain -eq $deployConfig.vmOptions.domainName)
        })
    $clientPushTargets = @($deployConfig.virtualMachines | Where-Object {
            $_.role -eq 'Primary' -and $_.hidden -and $_.clientPushTarget -eq $true -and
            (-not $_.domain -or $_.domain -eq $deployConfig.vmOptions.domainName)
        })
    $workloadTargets = @($cmOptionsTargets) + @($blmHierarchyTargets) + @($clientPushTargets)
    if ($newBLMVMs.Count -gt 0 -or $newPushVMs.Count -gt 0 -or $newOsdVMs.Count -gt 0 -or $workloadTargets.Count -gt 0) {
        $hiddenPrimaries = @($deployConfig.virtualMachines | Where-Object {
                $_.role -eq "Primary" -and $_.hidden -and
                (-not $_.domain -or $_.domain -eq $deployConfig.vmOptions.domainName)
            })
        $requiredHiddenPrimaries = @()
        $workloadTargetNames = @($workloadTargets | ForEach-Object { $_.vmName } | Where-Object { $_ } | Select-Object -Unique)
        if ($workloadTargetNames.Count -gt 0) {
            $requiredHiddenPrimaries += @($hiddenPrimaries | Where-Object { $_.vmName -in $workloadTargetNames })
        }
        if ($newOsdVMs.Count -gt 0) {
            # An OSD target DP can belong to any child site, so every existing
            # Primary remains authoritative for its own content/PXE state.
            $requiredHiddenPrimaries += $hiddenPrimaries
        }
        else {
            $targetSiteCodes = @(($newPushVMs + $newBLMVMs) | ForEach-Object {
                    if ($_.pushClient -is [string] -and -not [string]::IsNullOrWhiteSpace($_.pushClient)) {
                        "$($_.pushClient)".Trim()
                    }
                } | Where-Object { $_ } | Select-Object -Unique)
            $needsLegacyPrimaryFallback = $targetSiteCodes.Count -eq 0 -and $workloadTargetNames.Count -eq 0
            foreach ($targetSiteCode in $targetSiteCodes) {
                $ownerSiteCode = $targetSiteCode
                $secondary = $deployConfig.virtualMachines | Where-Object {
                    $_.role -eq 'Secondary' -and "$($_.siteCode)" -eq $targetSiteCode
                } | Select-Object -First 1
                if ($secondary -and $secondary.parentSiteCode) {
                    $ownerSiteCode = "$($secondary.parentSiteCode)"
                }
                $ownerPrimary = $deployConfig.virtualMachines | Where-Object {
                    $_.role -eq 'Primary' -and "$($_.siteCode)" -eq $ownerSiteCode
                } | Select-Object -First 1
                if (-not $ownerPrimary) {
                    $needsLegacyPrimaryFallback = $true
                    continue
                }
                if ($ownerPrimary.hidden) {
                    $requiredHiddenPrimaries += @($hiddenPrimaries | Where-Object {
                            $_.vmName -eq $ownerPrimary.vmName
                        })
                }
            }
            if ($needsLegacyPrimaryFallback) {
                # Preserve the legacy single-hierarchy fallback for BLM work or
                # old configs whose client target cannot be resolved to a site.
                $requiredHiddenPrimaries += @($hiddenPrimaries | Select-Object -First 1)
            }
        }
        foreach ($hiddenPrimary in @($requiredHiddenPrimaries | Sort-Object vmName -Unique)) {
            if ($cd.AllNodes.NodeName -contains $hiddenPrimary.vmName) { continue }
            $cd.AllNodes += @{ NodeName = $hiddenPrimary.vmName; Role = $hiddenPrimary.Role }
            $NumberOfNodesAdded++
        }
    }

    if ($NumberOfNodesAdded -eq 0) {
        return
    }
    if ($cd.AllNodes.NodeName -notcontains '*') {
        $cd.AllNodes += @{ NodeName = "*"; PSDscAllowDomainUser = $true; PSDscAllowPlainTextPassword = $true }
    }
    return $cd
}

function Get-Phase9ConfigurationData {
    param (
        [object]$deployConfig
    )

    $dc = $deployConfig.virtualMachines | Where-Object { $_.role -eq "DC" }
    $NumberOfNodesAdded = 0
    # Configuration Data
    # An add-to-existing config need not carry the DC; $dc.vmName on $null would emit a
    # node with an EMPTY NodeName, which reaches the VM responsiveness/restart path.
    $cd = @{ AllNodes = @() }
    if ($dc) {
        $cd.AllNodes += @{
            NodeName = $dc.vmName
            Role     = 'DC'
        }
    }

    $MultiDomain = $false
    foreach ($vm in $deployConfig.virtualMachines | Where-Object { $_.role -in ("Primary") -and $_.hidden }) {
        if ($vm.hidden -and $vm.domain -and ($vm.domain -ne $deployConfig.vmoptions.domainName) ) {
            if ($vm.role -ne "Primary") {
                continue
            }
            $MultiDomain = $true
        }
        if ($MultiDomain) {
            $role = $vm.role
            
            if ($role -eq "DomainMember") {
                if ($vm.sqlVersion) {
                    $role = "SqlServer"
                }
            }
            $newItem = @{
                NodeName = "$($vm.vmName).$($vm.domain)"
                #NodeName = "$($vm.vmName)"
                Role     = $role
            }
        }
        #else {
        #    $newItem = @{
        #        NodeName = $vm.vmName
        #        Role     = $vm.Role
        #    }
        #}
        $cd.AllNodes += $newItem
        $NumberOfNodesAdded = $NumberOfNodesAdded + 1

    }

    if (-not $MultiDomain) {
        return
    }
    $all = @{
        NodeName                    = "*"
        PSDscAllowDomainUser        = $true
        PSDscAllowPlainTextPassword = $true
    }
    $cd.AllNodes += $all


    if ($NumberOfNodesAdded -eq 0) {
        return
    }
    return $cd

}

function Get-GuestTimingStats {
    param (
        [object]$deployConfig
    )

    if (-not $global:BuildStats) { return }

    foreach ($vm in $deployConfig.virtualMachines) {
        if ($vm.hidden) { continue }
        if (Test-VmIsLinux -Vm $vm) { continue }
        if ($vm.role -in @('OSDClient', 'AADClient')) { continue }

        # Skip VMs that aren't running (avoids session errors on partial-phase runs)
        $vmObj = Get-VM2 -Name $vm.vmName -ErrorAction SilentlyContinue
        if (-not $vmObj -or $vmObj.State -ne 'Running') { continue }

        try {
            $json = Invoke-VmCommand -VmName $vm.vmName -VmDomainName $deployConfig.vmOptions.domainName -SuppressLog -AsJob -TimeoutSeconds 30 -ScriptBlock {
                $path = "C:\staging\DSC\ScriptWorkflow.json"
                if (Test-Path $path) { Get-Content $path -Raw } else { $null }
            }

            if (-not $json -or -not $json.ScriptBlockOutput) { continue }
            $raw = $json.ScriptBlockOutput
            $wf = $raw | ConvertFrom-Json

            $components = @{}
            foreach ($prop in $wf.PSObject.Properties) {
                $comp = $prop.Value
                if (-not $comp.StartTime -or -not $comp.EndTime -or $comp.StartTime -eq '' -or $comp.EndTime -eq '') { continue }
                try {
                    $cStart = [datetime]::ParseExact($comp.StartTime, "yyyy-MM-dd HH:mm:ss", $null)
                    $cEnd = [datetime]::ParseExact($comp.EndTime, "yyyy-MM-dd HH:mm:ss", $null)
                    $components[$prop.Name] = @{
                        Elapsed = ($cEnd - $cStart)
                        Status  = $comp.Status
                    }
                }
                catch {
                    # Skip components with unparseable timestamps
                }
            }

            if ($components.Count -gt 0) {
                if (-not $global:BuildStats.ContainsKey('Components')) {
                    $global:BuildStats['Components'] = @{}
                }
                $global:BuildStats.Components[$vm.vmName] = $components
            }
        }
        catch {
            Write-Log "[BuildStats] Could not retrieve timing from $($vm.vmName): $_" -LogOnly
        }
    }
}

function Write-BuildSummary {

    if (-not $global:BuildStats) { return }

    $stats = $global:BuildStats
    $hasPhases = $stats.Phases.Count -gt 0
    $hasVMs = $stats.VMs.Count -gt 0
    $hasComponents = $stats.ContainsKey('Components') -and $stats.Components.Count -gt 0

    if (-not $hasPhases -and -not $hasVMs) { return }

    Write-Host
    Write-Log "============================== Build Summary ==============================" -Activity

    # --- Phase Summary ---
    if ($hasPhases -and $hasVMs) {
        Write-Log ""
        foreach ($phaseNum in $stats.Phases.Keys | Sort-Object) {
            $p = $stats.Phases[$phaseNum]
            $elapsed = if ($p.Elapsed) { $p.Elapsed.ToString("hh\:mm\:ss") } else { "N/A" }

            # Find the slowest VM in this phase
            $slowestName = $null
            $slowestTicks = [long]0
            foreach ($vmName in $stats.VMs.Keys) {
                $vmData = $stats.VMs[$vmName]
                if ($vmData.Phases.ContainsKey($phaseNum)) {
                    $pe = $vmData.Phases[$phaseNum]
                    $t = if ($pe.Elapsed) { $pe.Elapsed.Ticks } else { 0 }
                    if ($t -gt $slowestTicks) {
                        $slowestTicks = $t
                        $slowestName = $vmName
                        $slowestRole = $vmData.Role
                        $slowestElapsed = $pe.Elapsed
                    }
                }
            }

            $line = "  Phase $phaseNum`: $elapsed ($($p.VMCount) VMs)"
            if ($p.Failed -gt 0) { $line += ", $($p.Failed) failed" }
            if ($p.Warning -gt 0) { $line += ", $($p.Warning) warnings" }
            if ($slowestName -and $p.VMCount -gt 1) {
                $line += " - slowest: $slowestName [$slowestRole] $($slowestElapsed.ToString("hh\:mm\:ss"))"
            }
            Write-Log $line
        }
    }

    # --- Overall Slowest VM ---
    if ($hasVMs) {
        # Calculate total time per VM across all phases
        $vmTotals = @()
        foreach ($vmName in $stats.VMs.Keys) {
            $vmData = $stats.VMs[$vmName]
            $totalTicks = [long]0
            foreach ($phaseNum in $vmData.Phases.Keys) {
                $phaseEntry = $vmData.Phases[$phaseNum]
                if ($phaseEntry.Elapsed) { $totalTicks += $phaseEntry.Elapsed.Ticks }
            }
            $vmTotals += [PSCustomObject]@{
                Name       = $vmName
                Role       = $vmData.Role
                TotalTicks = $totalTicks
                Total      = [TimeSpan]::FromTicks($totalTicks)
            }
        }
        $vmTotals = $vmTotals | Sort-Object -Property TotalTicks -Descending

        if ($vmTotals.Count -gt 1) {
            $slowest = $vmTotals[0]
            Write-Log ""
            Write-Log "  Slowest VM overall: $($slowest.Name) [$($slowest.Role)] - $($slowest.Total.ToString("hh\:mm\:ss"))"
        }
    }

    # --- Slowest Component ---
    if ($hasComponents) {
        $globalSlowest = $null
        $globalSlowestTicks = [long]0
        foreach ($vmName in $stats.Components.Keys) {
            foreach ($entry in $stats.Components[$vmName].GetEnumerator()) {
                if ($entry.Value.Elapsed -and $entry.Value.Elapsed.Ticks -gt $globalSlowestTicks) {
                    $globalSlowestTicks = $entry.Value.Elapsed.Ticks
                    $globalSlowest = @{ VM = $vmName; Component = $entry.Key; Elapsed = $entry.Value.Elapsed }
                }
            }
        }
        if ($globalSlowest) {
            Write-Log "  Slowest component:  $($globalSlowest.Component) on $($globalSlowest.VM) - $($globalSlowest.Elapsed.ToString("hh\:mm\:ss"))"
        }
    }

    Write-Log ""
    Write-Log "===========================================================================" -Activity
    Write-Host
}

function Save-BuildStats {
    param (
        [string]$Configuration,
        [TimeSpan]$TotalElapsed,
        [bool]$Success
    )

    if (-not $global:BuildStats) { return }
    if (-not $Configuration) { return }

    $stats = $global:BuildStats

    try {
        # Build the stats directory under logs\stats
        $logsPath = Split-Path $Common.LogPath -Parent
        $statsDir = Join-Path $logsPath "stats"
        if (-not (Test-Path $statsDir)) {
            $null = New-Item -ItemType Directory -Path $statsDir -Force
        }

        # Gather metadata
        $configShort = Split-Path $Configuration -LeafBase
        $branch = try { Get-BranchName } catch { "unknown" }
        $timestamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"

        # Convert phase timing to serializable form
        $phasesOut = @{}
        foreach ($phaseNum in $stats.Phases.Keys) {
            $p = $stats.Phases[$phaseNum]
            $phasesOut["$phaseNum"] = @{
                ElapsedSeconds = if ($p.Elapsed) { [Math]::Round($p.Elapsed.TotalSeconds, 1) } else { $null }
                VMCount        = $p.VMCount
                Success        = $p.Success
                Warning        = $p.Warning
                Failed         = $p.Failed
            }
        }

        # Convert VM timing to serializable form
        $vmsOut = @{}
        foreach ($vmName in $stats.VMs.Keys) {
            $vmData = $stats.VMs[$vmName]
            $vmPhases = @{}
            $totalSeconds = [double]0
            foreach ($pNum in $vmData.Phases.Keys) {
                $pe = $vmData.Phases[$pNum]
                $elSec = if ($pe.Elapsed) { [Math]::Round($pe.Elapsed.TotalSeconds, 1) } else { 0 }
                $totalSeconds += $elSec
                $vmPhases["$pNum"] = @{
                    ElapsedSeconds = $elSec
                    Failed         = [bool]$pe.Failed
                }
            }
            $vmsOut[$vmName] = @{
                Role           = $vmData.Role
                TotalSeconds   = [Math]::Round($totalSeconds, 1)
                Phases         = $vmPhases
            }
        }

        # Convert component timing to serializable form
        $compsOut = @{}
        if ($stats.ContainsKey('Components') -and $stats.Components.Count -gt 0) {
            foreach ($vmName in $stats.Components.Keys) {
                $comps = $stats.Components[$vmName]
                $vmComps = @{}
                foreach ($compName in $comps.Keys) {
                    $c = $comps[$compName]
                    $vmComps[$compName] = @{
                        ElapsedSeconds = if ($c.Elapsed) { [Math]::Round($c.Elapsed.TotalSeconds, 1) } else { $null }
                        Status         = $c.Status
                    }
                }
                $compsOut[$vmName] = $vmComps
            }
        }

        $statsObj = [ordered]@{
            Timestamp       = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
            Configuration   = $configShort
            MemLabsVersion  = $Common.MemLabsVersion
            Branch          = $branch
            Success         = $Success
            TotalElapsed    = if ($TotalElapsed) { $TotalElapsed.ToString("hh\:mm\:ss") } else { $null }
            TotalSeconds    = if ($TotalElapsed) { [Math]::Round($TotalElapsed.TotalSeconds, 1) } else { $null }
            HostName        = $env:COMPUTERNAME
            Source          = $global:CurrentDeploymentSourceIdentity
            Phases          = $phasesOut
            VMs             = $vmsOut
            Components      = $compsOut
        }

        $fileName = "${configShort}_${timestamp}.json"
        $filePath = Join-Path $statsDir $fileName
        $statsObj | ConvertTo-Json -Depth 8 | Out-File -FilePath $filePath -Encoding utf8 -Force
        Write-Log "Build stats saved to: $filePath" -LogOnly
    }
    catch {
        Write-Log "[BuildStats] Failed to save stats: $_" -LogOnly
    }
}

function Assert-StaleAdCleanupSucceeded {
    param (
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.ICollection] $BlockingAdObjects,
        [Parameter(Mandatory)]
        [string] $DCName,
        [Parameter(Mandatory)]
        [int] $Phase
    )

    if ($BlockingAdObjects.Count -eq 0) { return }

    $message = "[Phase $Phase] $($BlockingAdObjects.Count) stale AD object(s) could NOT be removed and WILL block the rebuild: $($BlockingAdObjects -join ', '). Remove them on $DCName (clear ProtectedFromAccidentalDeletion first) before continuing."
    Write-Log $message -Failure
    throw $message
}