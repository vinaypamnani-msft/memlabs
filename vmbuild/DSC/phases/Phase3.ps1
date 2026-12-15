configuration Phase3
{
    param
    (
        [Parameter(Mandatory)]
        [string]$DeployConfigPath,
        [Parameter(Mandatory)]
        [System.Management.Automation.PSCredential]$Admincreds
    )

    Set-ExecutionPolicy -ExecutionPolicy Bypass -Force
    Import-DscResource -ModuleName 'TemplateHelpDSC'
    Import-DscResource -ModuleName 'PSDesiredStateConfiguration', 'ComputerManagementDsc'
    Import-DscResource -ModuleName 'LanguageDsc'
    Import-DscResource -ModuleName 'CertificateDsc'

    # Read deployConfig
    $deployConfig = Get-Content -Path $DeployConfigPath | ConvertFrom-Json
    $DomainName = $deployConfig.parameters.domainName
    $NetBiosDomainName = $deployConfig.vmoptions.domainNetBiosName

    # Log share + CM admin credential, used by the Phase 3 "ScriptWorkflow
    # Download" pre-warm task (RegisterTaskScheduler). Mirrors Phase8.ps1 so
    # the pre-warm runs ScriptWorkflow.ps1 with the same identity/args the real
    # Phase 8 workflow uses.
    $DomainAdminName = $deployConfig.vmOptions.adminName
    $LogFolder = "DSC"
    $LogPath = "c:\staging\$LogFolder"
    $AdminUserName = $Admincreds.UserName
    if ($AdminUserName -match '\\') { $AdminUserName = ($AdminUserName -split '\\', 2)[1] }
    [System.Management.Automation.PSCredential]$CMAdmin = New-Object System.Management.Automation.PSCredential ("${DomainName}\$DomainAdminName", $Admincreds.Password)

    $legacyLocaleSettings = $ConfigurationData.LocaleSettings

    Node $AllNodes.NodeName
    {
        $ThisVM = $deployConfig.virtualMachines | Where-Object { $_.vmName -eq $node.NodeName }
        $languageTag = if ($ThisVM.locale) { $ThisVM.locale } elseif ($deployConfig.domainDefaults.DefaultLocale) { $deployConfig.domainDefaults.DefaultLocale } elseif ($deployConfig.vmOptions.locale) { $deployConfig.vmOptions.locale } else { 'en-US' }
        $l = $ThisVM.localeSettings
        if (-not $l -and $legacyLocaleSettings.LanguageTag -eq $languageTag) { $l = $legacyLocaleSettings }
        $localeAcquisition = if ($ThisVM.localeAcquisition) { $ThisVM.localeAcquisition } else { 'Media' }

        # Install Language Packs
        if ($l -and $languageTag -ne "en-US") {
            $languageTagForNode = $languageTag
            WriteStatus ApplyingLocale {
                Status = "Applying $languageTag locale: language pack"
            }
            $localeStatusDependency = '[WriteStatus]ApplyingLocale'
            $languageDependency = '[LanguagePack]InstallLanguagePack'
            if ($localeAcquisition -eq 'WindowsUpdate') {
                Script InstallLanguagePackOnline {
                    DependsOn = $localeStatusDependency
                    GetScript  = {
                        $installed = @((Get-CimInstance -ClassName Win32_OperatingSystem -Property MUILanguages).MUILanguages)
                        @{ Result = ($installed -join ',') }
                    }
                    TestScript = {
                        $installed = @((Get-CimInstance -ClassName Win32_OperatingSystem -Property MUILanguages).MUILanguages)
                        return ($installed -icontains $using:languageTagForNode)
                    }
                    SetScript  = {
                        $language = $using:languageTagForNode
                        if (-not (Get-Command -Name Install-Language -ErrorAction SilentlyContinue)) {
                            throw "Install-Language is unavailable on this operating system."
                        }

                        $wuPath = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
                        $auPath = "$wuPath\AU"
                        $policyState = @(
                            [pscustomobject]@{ Path = $wuPath; Name = 'DoNotConnectToWindowsUpdateInternetLocations'; Exists = $false; Value = $null }
                            [pscustomobject]@{ Path = $wuPath; Name = 'DisableWindowsUpdateAccess'; Exists = $false; Value = $null }
                            [pscustomobject]@{ Path = $auPath; Name = 'UseWUServer'; Exists = $false; Value = $null }
                        )
                        foreach ($policy in $policyState) {
                            $existing = Get-ItemProperty -Path $policy.Path -Name $policy.Name -ErrorAction SilentlyContinue
                            if ($null -ne $existing) {
                                $policy.Exists = $true
                                $policy.Value = $existing.($policy.Name)
                            }
                        }

                        $serviceState = @{}
                        foreach ($serviceName in @('wuauserv', 'UsoSvc')) {
                            $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
                            if ($service) {
                                $serviceState[$serviceName] = [pscustomobject]@{ StartType = $service.StartType; Status = $service.Status }
                            }
                        }

                        try {
                            New-Item -Path $auPath -Force | Out-Null
                            Remove-ItemProperty -Path $wuPath -Name 'DoNotConnectToWindowsUpdateInternetLocations' -Force -ErrorAction SilentlyContinue
                            Remove-ItemProperty -Path $wuPath -Name 'DisableWindowsUpdateAccess' -Force -ErrorAction SilentlyContinue
                            New-ItemProperty -Path $auPath -Name 'UseWUServer' -PropertyType DWord -Value 0 -Force | Out-Null
                            foreach ($serviceName in @('wuauserv', 'UsoSvc')) {
                                $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
                                if ($service -and $service.StartType -eq 'Disabled') {
                                    Set-Service -Name $serviceName -StartupType Manual -ErrorAction Stop
                                }
                                if ($service) { Start-Service -Name $serviceName -ErrorAction SilentlyContinue }
                            }

                            Install-Language -Language $language -ErrorAction Stop | Out-Null
                            $global:DSCMachineStatus = 1
                        }
                        finally {
                            foreach ($policy in $policyState) {
                                if ($policy.Exists) {
                                    New-Item -Path $policy.Path -Force | Out-Null
                                    New-ItemProperty -Path $policy.Path -Name $policy.Name -PropertyType DWord -Value $policy.Value -Force | Out-Null
                                }
                                else {
                                    Remove-ItemProperty -Path $policy.Path -Name $policy.Name -Force -ErrorAction SilentlyContinue
                                }
                            }
                            foreach ($serviceName in @('wuauserv', 'UsoSvc')) {
                                $savedService = $serviceState[$serviceName]
                                if (-not $savedService) { continue }
                                if ($savedService.Status -ne 'Running') {
                                    Stop-Service -Name $serviceName -Force -ErrorAction SilentlyContinue
                                }
                                Set-Service -Name $serviceName -StartupType $savedService.StartType -ErrorAction SilentlyContinue
                                if ($savedService.Status -eq 'Running') {
                                    Start-Service -Name $serviceName -ErrorAction SilentlyContinue
                                }
                            }
                        }
                    }
                }
                $languageDependency = '[Script]InstallLanguagePackOnline'
            }
            else {
                LanguagePack InstallLanguagePack {
                    LanguagePackName     = $languageTag
                    LanguagePackLocation = "C:\LanguagePacks"
                    DependsOn            = $localeStatusDependency
                }

                $languageCapabilitiesForNode = @($l.LanguageCapabilities | Where-Object { $_ })
                if ($languageCapabilitiesForNode.Count -gt 0) {
                    WriteStatus ApplyingLanguageFeatures {
                        DependsOn = '[LanguagePack]InstallLanguagePack'
                        Status    = "Applying $languageTag locale: language capabilities"
                    }

                    Script InstallLanguageFeaturesOffline {
                        DependsOn  = '[WriteStatus]ApplyingLanguageFeatures'
                        GetScript  = { @{ Result = 'Language capabilities' } }
                        TestScript = {
                            foreach ($capability in $using:languageCapabilitiesForNode) {
                                $name = "Language.$capability~~~$using:languageTagForNode~0.0.1.0"
                                $state = Get-WindowsCapability -Online -Name $name -ErrorAction SilentlyContinue
                                if (-not $state -or $state.State -ne 'Installed') { return $false }
                            }
                            return $true
                        }
                        SetScript  = {
                            foreach ($capability in $using:languageCapabilitiesForNode) {
                                $name = "Language.$capability~~~$using:languageTagForNode~0.0.1.0"
                                $state = Get-WindowsCapability -Online -Name $name -ErrorAction Stop
                                if ($state.State -eq 'Installed') { continue }
                                $result = Add-WindowsCapability -Online -Name $name -Source 'C:\LanguagePacks' -LimitAccess -ErrorAction Stop
                                if ($result.RestartNeeded) { $global:DSCMachineStatus = 1 }
                            }
                        }
                    }
                    $languageDependency = '[Script]InstallLanguageFeaturesOffline'
                }
            }

            WriteStatus ConfiguringLocale {
                DependsOn = $languageDependency
                Status    = "Applying $languageTag locale: regional settings"
            }

            Language ConfigureLanguage {
                IsSingleInstance     = "Yes"
                LocationID           = $l.LocationID
                MUILanguage          = $l.MUILanguage
                MUIFallbackLanguage  = $l.MUIFallbackLanguage
                SystemLocale         = $l.SystemLocale
                AddInputLanguages    = $l.AddInputLanguages
                RemoveInputLanguages = $l.RemoveInputLanguages
                UserLocale           = $l.UserLocale
                CopySystem           = $true
                CopyNewUser          = $true
                DependsOn            = '[WriteStatus]ConfiguringLocale'
            }
        }

        LocalConfigurationManager {
            RebootNodeIfNeeded = $false
            ActionAfterReboot  = "ContinueConfiguration"
            ConfigurationMode  = "ApplyAndAutoCorrect"
        }

        # Install feature roles. (The PKI IIS web-server cert request that used
        # to be gated off $AddIISCert here was relocated to Phase 8 -- the
        # Enterprise CA is now published by the post-Phase-3 PKI orchestrator, so
        # requesting it in Phase 3 dead-locked with "No Certificate Authority
        # could be found". See the per-node "PKI IIS web-server certificate"
        # blocks in Phase8.ps1.)
        $featureRoles = @($ThisVM.role)
        if ($ThisVM.role -in "CAS", "Primary", "Secondary", "PassiveSite") {
            $featureRoles += "Site Server"
        }
        if ($ThisVM.role -in "CAS", "Primary", "Secondary") {
            $featureRoles += @("Distribution point", "Management point")
        }

        if ($ThisVM.installDP -eq $true -or $ThisVM.enablePullDP -eq $true) {
            $featureRoles += "Distribution point"
        }

        if ($ThisVM.installMP -eq $true) {
            $featureRoles += "Management point"
        }

        if ($ThisVM.installSUP -eq $true -and $ThisVM.role -ne "WSUS") {
            $featureRoles += "WSUS"
        }

        $featureRoles = @($featureRoles | Select-Object -Unique)

        # Per-VM cmOptions (multi-hierarchy safe); $cmo is reused below for the
        # CM source-folder ($CM) selection.
        $cmo = if ($ThisVM.cmOptions) { $ThisVM.cmOptions } else { $deployConfig.cmOptions }

        WriteStatus AddLocalAdmin {
            Status = "Adding required accounts [$($ThisVM.thisParams.LocalAdminAccounts -join ',')] to Administrators group"
        }

        $addUserDependency = @('[WriteStatus]AddLocalAdmin')
        $i = 0
        foreach ($user in $ThisVM.thisParams.LocalAdminAccounts) {
            $i++
            $DscNodeName = "AddADUserToLocalAdminGroup$($i)"
            AddUserToLocalAdminGroup "$DscNodeName" {
                Name              = $user
                NetbiosDomainName = $NetBiosDomainName
            }
            $addUserDependency += "[AddUserToLocalAdminGroup]$DscNodeName"
        }

        # Phase 2 DSC (SetWindowsProxy resource) configures WinHTTP, machine.config
        # <defaultProxy>, and registry. However, .NET reads machine.config once per
        # AppDomain — if the Phase 3 WmiPrvSE process reuses a cached AppDomain,
        # DefaultWebProxy may still be empty. Read WinHTTP (guaranteed set by Phase 2)
        # and stamp DefaultWebProxy in this AppDomain so all download resources
        # (InstallVCRedist, InstallOleDb, InstallADK, etc.) inherit the proxy.
        Script EnsureProcessProxy {
            DependsOn  = $addUserDependency
            GetScript  = { @{ Result = "$([System.Net.WebRequest]::DefaultWebProxy)" } }
            TestScript = {
                try { $null = TemplateHelpDSC\Save-DscProxyContext -Resource 'EnsureProcessProxy' -Stage Test }
                catch { Write-Verbose 'EnsureProcessProxy: process proxy evidence could not be saved.' }
                try {
                    $proxyMatches = {
                        param([Uri]$Actual, [Uri]$Expected)
                        return ($Actual -and $Expected -and
                            [string]::Equals($Actual.Scheme, $Expected.Scheme, [StringComparison]::OrdinalIgnoreCase) -and
                            [string]::Equals($Actual.Host, $Expected.Host, [StringComparison]::OrdinalIgnoreCase) -and
                            $Actual.Port -eq $Expected.Port)
                    }
                    $proxyUri = [Environment]::GetEnvironmentVariable('HTTPS_PROXY', 'Machine')
                    if (-not $proxyUri) { return $true }
                    $expected = [Uri]$proxyUri
                    $current = [System.Net.WebRequest]::DefaultWebProxy
                    if ($current) {
                        $resolved = $current.GetProxy([System.Uri]"https://aka.ms")
                        if (& $proxyMatches $resolved $expected) { return $true }
                    }
                    return $false
                }
                catch { Write-Verbose 'EnsureProcessProxy: process proxy could not be verified.' }
                return $false
            }
            SetScript  = {
                try {
                    $proxyUri = [Environment]::GetEnvironmentVariable('HTTPS_PROXY', 'Machine')
                    if ($proxyUri) {
                        $bypass = [Environment]::GetEnvironmentVariable('NO_PROXY', 'Machine')
                        $wp = New-Object System.Net.WebProxy($proxyUri, $true)
                        if ($bypass -and $bypass -ne '(none)') {
                            $wp.BypassList = @($bypass -split ';' | ForEach-Object {
                                $e = $_.Trim()
                                if ($e -and $e -ne '<local>') { '^' + ([Regex]::Escape($e) -replace '\\\*','.*') + '$' }
                            } | Where-Object { $_ })
                            $wp.BypassProxyOnLocal = $true
                        }
                        [System.Net.WebRequest]::DefaultWebProxy = $wp
                        Write-Verbose 'EnsureProcessProxy: applied the configured machine proxy.'
                    }
                }
                finally {
                    try { $null = TemplateHelpDSC\Save-DscProxyContext -Resource 'EnsureProcessProxy' -Stage Set }
                    catch { Write-Verbose 'EnsureProcessProxy: process proxy evidence could not be saved.' }
                }
            }
        }

        WriteStatus InstallFeature {
            DependsOn = '[Script]EnsureProcessProxy'
            Status    = "Installing required windows features for role $featureRoles"
        }

        InstallFeatureForSCCM InstallFeature {
            Name      = "DummyName"
            Role      = $featureRoles
            InstallCA = [bool]$ThisVM.InstallCA
            DependsOn = "[WriteStatus]InstallFeature"
        }

        $featureDependency = '[InstallFeatureForSCCM]InstallFeature'
        $isWindows11DP = $ThisVM.role -eq 'SiteSystem' -and $ThisVM.installDP -eq $true -and "$($ThisVM.operatingSystem)" -like 'Windows 11*'
        if ($isWindows11DP) {
            Script ClientDpWindowsFeatures {
                GetScript  = { @{ Result = 'N/A' } }
                TestScript = {
                    $requiredFeatures = @(
                        'IIS-WebServerRole', 'IIS-WebServer', 'IIS-CommonHttpFeatures', 'IIS-StaticContent',
                        'IIS-DefaultDocument', 'IIS-DirectoryBrowsing', 'IIS-HttpErrors', 'IIS-HttpRedirect',
                        'IIS-WebServerManagementTools', 'IIS-IIS6ManagementCompatibility', 'IIS-Metabase',
                        'IIS-WindowsAuthentication', 'IIS-WMICompatibility', 'IIS-ISAPIExtensions',
                        'IIS-ManagementScriptingTools', 'MSRDC-Infrastructure', 'IIS-ManagementService'
                    )
                    foreach ($featureName in $requiredFeatures) {
                        $feature = Get-WindowsOptionalFeature -Online -FeatureName $featureName -ErrorAction SilentlyContinue
                        if (-not $feature -or $feature.State -ne 'Enabled') { return $false }
                    }
                    return $true
                }
                SetScript  = {
                    $requiredFeatures = @(
                        'IIS-WebServerRole', 'IIS-WebServer', 'IIS-CommonHttpFeatures', 'IIS-StaticContent',
                        'IIS-DefaultDocument', 'IIS-DirectoryBrowsing', 'IIS-HttpErrors', 'IIS-HttpRedirect',
                        'IIS-WebServerManagementTools', 'IIS-IIS6ManagementCompatibility', 'IIS-Metabase',
                        'IIS-WindowsAuthentication', 'IIS-WMICompatibility', 'IIS-ISAPIExtensions',
                        'IIS-ManagementScriptingTools', 'MSRDC-Infrastructure', 'IIS-ManagementService'
                    )
                    $restartRequired = $false
                    foreach ($featureName in $requiredFeatures) {
                        $feature = Get-WindowsOptionalFeature -Online -FeatureName $featureName -ErrorAction Stop
                        if (-not $feature) { throw "Windows optional feature '$featureName' was not found." }
                        if ($feature.State -eq 'Enabled') { continue }
                        if ("$($feature.State)" -like '*Pending') {
                            $restartRequired = $true
                            continue
                        }

                        try {
                            $result = Enable-WindowsOptionalFeature -Online -FeatureName $featureName -All -NoRestart -ErrorAction Stop
                        }
                        catch {
                            throw "Failed to enable Windows 11 DP prerequisite '$featureName': $($_.Exception.Message)"
                        }
                        if ($result.RestartNeeded) { $restartRequired = $true }
                    }
                    if ($restartRequired) {
                        $global:DSCMachineStatus = 1
                    }
                }
                DependsOn  = '[InstallFeatureForSCCM]InstallFeature'
            }

            Service ClientDpWAS {
                Name        = 'WAS'
                StartupType = 'Automatic'
                State       = 'Running'
                DependsOn   = '[Script]ClientDpWindowsFeatures'
            }

            Service ClientDpW3SVC {
                Name        = 'W3SVC'
                StartupType = 'Automatic'
                State       = 'Running'
                DependsOn   = '[Service]ClientDpWAS'
            }
            $featureDependency = '[Service]ClientDpW3SVC'
        }

        WriteStatus InstallDotNet {
            DependsOn = $featureDependency
            Status    = "Installing .NET 4.8"
        }

        InstallDotNet4 DotNet {
            DownloadUrl = $deployConfig.URLS.DotNet
            FileName    = "ndp48-x86-x64-allos-enu.exe"
            NetVersion  = "528040"
            Ensure      = "Present"
            DependsOn   = "[WriteStatus]InstallDotNet"
        }

        $nextDepend = @("[InstallDotNet4]DotNet")
        if ($l -and $languageTag -ne "en-US") {
            $nextDepend += "[Language]ConfigureLanguage"
        }
        if ($ThisVM.installSSMS -eq $true -or (($null -eq $ThisVM.installSSMS) -and $ThisVM.SQLVersion)) {
            # Check if false, for older configs that didn't have this prop

            $ssmsDownloadUrl = $deployConfig.URLS.SSMS
            if ($l -and $l.LanguageTag -and $l.LanguageTag -ne "en-US" -and $l.LanguageID) {
                # Use & when the URL already has a query string (e.g. go.microsoft.com/fwlink/?linkid=...),
                # otherwise ? (e.g. a bare aka.ms link). Appending a 2nd ? would corrupt the fwlink.
                $clcidSep = if ($ssmsDownloadUrl -like "*`?*") { "&" } else { "?" }
                $ssmsDownloadUrl = $ssmsDownloadUrl + $clcidSep + "clcid=" + $l.LanguageID
            }

            WriteStatus SSMS {
                DependsOn = $nextDepend
                Status    = "Downloading and installing SQL Management Studio"
            }

            InstallSSMS SSMS {
                DownloadUrl = $ssmsDownloadUrl
                Ensure      = "Present"
                DependsOn   = "[WriteStatus]SSMS"
            }

            $nextDepend = "[InstallSSMS]SSMS"
        }

        GpUpdate GpUpdate {
            Run       = "True"
            DependsOn = $nextDepend
        }
        $nextDepend = "[GpUpdate]GpUpdate"

        if ($ThisVM.role -eq 'CAS' -or $ThisVM.role -eq "Primary" -or $ThisVM.role -eq "PassiveSite" -or $ThisVM.InstallSMSProv) {

            $prevDepend = $nextDepend

            WriteStatus ADKInstall {
                DependsOn = $nextDepend
                Status    = "Downloading and installing ADK"
            }

            InstallADK ADKInstall {
                ADKPath              = "C:\temp\adksetup.exe"
                ADKWinPEPath         = "c:\temp\adksetupwinpe.exe"
                ADKDownloadPath      = $deployConfig.URLS.ADK
                ADKWinPEDownloadPath = $deployConfig.URLS.ADKPE              
                Ensure               = "Present"
                DependsOn            = "[WriteStatus]ADKInstall"
            }
            

            $nextDepend = "[InstallADK]ADKInstall"
            #Find the toplevel site server that is newly being deployed
            if (-not $ThisVM.thisParams.ParentSiteServer -and -not $ThisVM.hidden -and $ThisVM.Role -in ("CAS", "Primary")) {

                $CM = if ($cmo.version -eq "tech-preview") { "CMTP" } else { "CMCB" }
                $CMDownloadStatus = "Downloading Configuration Manager current branch (required baseline version)"
                if ($CM -eq "CMTP") {
                    $CMDownloadStatus = "Downloading Configuration Manager technical preview"
                }

               

                # URL-download CM versions extract to C:\CMCB (DownloadSCCM) and
                # share C:\CMCB for schema extension. ISO CM versions are mounted
                # on-demand by the host right before Phase 8 (Mount-CmIsoForPhase
                # in Common.Phases.ps1), which also creates the CMCB share pointing
                # at the DVD and installs directly from it -- so there is nothing to
                # download, pre-warm, or share here for the ISO case.
                if ($ThisVM.thisParams.cmDownloadVersion.downloadUrl) {

                    WriteStatus DownLoadSCCM {
                        DependsOn = $prevDepend
                        Status    = $CMDownloadStatus
                    }

                    DownloadSCCM DownLoadSCCM {
                        CM            = $CM
                        CMDownloadUrl = $ThisVM.thisParams.cmDownloadVersion.downloadUrl
                        Ensure        = "Present"
                        DependsOn     = $prevDepend
                    }
                    $prevDepend = "[DownLoadSCCM]DownLoadSCCM"

                    FileReadAccessShare CMSourceSMBShare {
                        Name      = $CM
                        Path      = "c:\$CM"
                        DependsOn = $prevDepend
                    }
                    $nextDepend = @($nextDepend, "[FileReadAccessShare]CMSourceSMBShare")
                }
            }
        }

        #add depend stuff
        #   if ($ThisVM.role -eq 'CAS' -or $ThisVM.role -eq "Primary" -or $ThisVM.role -eq "Secondary") {
        WriteStatus VCInstall {
            DependsOn = $nextDepend
            Status    = "Downloading and installing VC redist"
        }

        InstallVCRedist VCInstall {
            DependsOn = "[WriteStatus]VCInstall"
            Path      = "C:\temp\vc_redist.x64.exe"
            URL       = $deployConfig.URLS.VCredist
            Ensure    = "Present"
        }

        InstallVCRedist VCInstallx86 {
            DependsOn = "[InstallVCRedist]VCInstall"
            Path      = "C:\temp\vc_redist.x86.exe"
            URL       = $deployConfig.URLS.VCredistx86
            Ensure    = "Present"
        }

        WriteStatus SQLClientInstall {
            DependsOn = "[InstallVCRedist]VCInstallx86"
            Status    = "Downloading and installing SQL Client"
        }

        InstallSQLClient SQLClientInstall {
            DependsOn = "[WriteStatus]SQLClientInstall"
            URL       = $deployConfig.URLS.SQLClient
            Path      = "C:\Windows\Temp\sqlncli.msi"
            Ensure    = "Present"
        }

        $nextDepend = "[InstallSQLClient]SQLClientInstall"
        $cmServerRoles = @('CAS', 'Primary', 'Secondary', 'SiteSystem', 'PassiveSite', 'DPMP')
        $odbcRequired = $ThisVM.role -in $cmServerRoles -or
            $ThisVM.role -eq 'WSUS' -or
            -not [string]::IsNullOrWhiteSpace("$($ThisVM.sqlVersion)")
        if ($odbcRequired) {
            WriteStatus ODBCDriverInstall {
                DependsOn = $nextDepend
                Status    = "Downloading and installing ODBC driver"
            }

            InstallODBCDriver ODBCDriverInstall {
                DependsOn = "[WriteStatus]ODBCDriverInstall"
                URL       = $deployConfig.URLS.ODBC
                ODBCPath  = "C:\temp\msodbcsql.msi"
                Ensure    = "Present"
            }
            $nextDepend = "[InstallODBCDriver]ODBCDriverInstall"
        }

        WriteStatus OleDbDriverInstall {
            DependsOn = $nextDepend
            Status    = "Downloading and installing OleDB driver"
        }

        InstallOleDbDriver InstallOleDbDriver {
            DependsOn = "[WriteStatus]OleDbDriverInstall"
            URL       = $deployConfig.URLS.OleDB
            Path      = "C:\temp\msoledbsql.msi"
            Ensure    = "Present"
        }


        $nextDepend = "[InstallOleDbDriver]InstallOleDbDriver"


        if ($ThisVM.installDP) {
            Registry RAMDiskTFTPWIndowSize {
                DependsOn = $nextDepend
                Ensure    = "Present"
                Key       = "HKLM:\SOFTWARE\Microsoft\SMS\DP"
                ValueName = "RamDiskTFTPWindowSize"
                ValueData = "16"
                ValueType = "DWord"
            }

            Registry RAMDiskTFTPBlockSize {
                DependsOn = $nextDepend
                Ensure    = "Present"
                Key       = "HKLM:\SOFTWARE\Microsoft\SMS\DP"
                ValueName = "RamDiskTFTPBlockSize"
                # 1456 + 4-byte TFTP + 8-byte UDP + 20-byte IPv4 = 1488,
                # safely below Ethernet MTU 1500. The old 4096 cap allowed a
                # UEFI client's 1482-byte request, producing fragmented 1514-
                # byte datagrams. Cross-subnet capture proved one tail fragment
                # disappeared per four-block window, stranding ACK at block 290.
                ValueData = "1456"
                ValueType = "DWord"
            }

            $nextDepend = "[Registry]RAMDiskTFTPBlockSize"
        }

        # PKI IIS web-server cert request relocated to Phase 8 (per site-server
        # node). It ran here in Phase 3 previously, but the Enterprise CA is now
        # published by the post-Phase-3 PKI orchestrator, so requesting a cert in
        # Phase 3 dead-locked ("No Certificate Authority could be found"). See the
        # "PKI IIS web-server certificate" blocks in Phase8.ps1.

        WriteStatus Complete {
            DependsOn = $nextDepend
            Status    = "Complete!"
        }

    }
}