# ScriptFunctions.ps1
$global:StatusFile = "C:\staging\DSC\DSC_Status.txt"
$global:StatusLog = "C:\staging\DSC\InstallCMLog.log"

function Test-MemLabsWorkflowContextOnlyVM {
    param([Parameter(Mandatory)]$VM)

    return $VM.hidden -eq $true -and $VM.ExistingVM -ne $true -and
        $VM.cmOptionsChanged -ne $true -and $VM.pkiReconfigure -ne $true
}

function Get-MemLabsWorkflowRequestedVMs {
    param([Parameter(Mandatory)]$DeployConfig)

    $DeployConfig.virtualMachines | Where-Object { $null -ne $_ -and -not (Test-MemLabsWorkflowContextOnlyVM -VM $_) }
}

function Get-MemLabsRetainedCasContext {
    param([Parameter(Mandatory)]$DeployConfig, [Parameter(Mandatory)]$ChildPrimaryVM)

    if ($ChildPrimaryVM.role -ne 'Primary' -or -not $ChildPrimaryVM.parentSiteCode) { return }
    $parents = @($DeployConfig.virtualMachines | Where-Object {
            $_.role -eq 'CAS' -and $_.siteCode -eq $ChildPrimaryVM.parentSiteCode
        })
    if ($parents.Count -ne 1) { throw "New child Primary '$($ChildPrimaryVM.vmName)' has no unique CAS dependency." }
    $parent = $parents[0]
    $domain = if ($parent.domain) { "$($parent.domain)" } else { "$($DeployConfig.vmOptions.domainName)" }
    $fqdn = if ("$($parent.vmName)" -like '*.*') { "$($parent.vmName)" } else { "$($parent.vmName).$domain" }
    $declared = "$($ChildPrimaryVM.thisParams.ParentSiteServer)"
    if ($declared -and $declared -ne $parent.vmName -and $declared -ne $fqdn) {
        throw "Child Primary '$($ChildPrimaryVM.vmName)' declares a conflicting CAS '$declared'."
    }
    if (-not (Test-MemLabsWorkflowContextOnlyVM -VM $parent)) { return }
    [pscustomobject]@{
        VM = $parent; Fqdn = $fqdn; SiteCode = "$($parent.siteCode)"
        ChildSiteCode = "$($ChildPrimaryVM.siteCode)"; ChildVMName = "$($ChildPrimaryVM.vmName)"
        SqlDataSource = Get-VmSqlConnectionTarget -SiteVm $parent -DeployConfig $DeployConfig -DomainFullName $domain
        Database = "CM_$($parent.siteCode)"
    }
}

function Get-MemLabsRetainedCasSqlState {
    param([Parameter(Mandatory)]$CasContext)

    $connectionString = [Data.SqlClient.SqlConnectionStringBuilder]::new()
    $connectionString.DataSource = $CasContext.SqlDataSource
    $connectionString.InitialCatalog = $CasContext.Database
    $connectionString.IntegratedSecurity = $true
    $connectionString.ConnectTimeout = 15
    $connectionString.Encrypt = $false
    $connectionString.TrustServerCertificate = $true
    $connection = [Data.SqlClient.SqlConnection]::new($connectionString.ConnectionString)
    $command = $null
    $adapter = $null
    $data = [Data.DataSet]::new()
    try {
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandTimeout = 30
        $command.CommandText = @'
SELECT IS_SRVROLEMEMBER('sysadmin') AS IsSysadmin;
SELECT SiteCode FROM dbo.v_Site WHERE SiteCode = @site;
SELECT es.PackageGuid AS SelectedPackageGuid, p.PackageGuid AS CatalogPackageGuid,
       ISNULL(p.Flag,0) AS PrereqFlag, s.PackageGuid AS CasStatusPackageGuid,
       s.State AS CasLocalState
FROM dbo.EasySetupSettings AS es
LEFT JOIN dbo.CM_UpdatePackages AS p ON p.PackageGuid = es.PackageGuid
LEFT JOIN dbo.CM_UpdatePackageSiteStatus AS s
    ON s.PackageGuid = es.PackageGuid AND s.SiteNumber = dbo.fnGetSiteNumber();
'@
        [void]$command.Parameters.AddWithValue('@site', $CasContext.SiteCode)
        $adapter = [Data.SqlClient.SqlDataAdapter]::new($command)
        [void]$adapter.Fill($data)
        if ($data.Tables.Count -ne 3 -or $data.Tables[0].Rows.Count -ne 1 -or $data.Tables[1].Rows.Count -ne 1) {
            throw 'Existing CAS SQL identity/installation-account access could not be verified.'
        }
        $updates = @(
            foreach ($row in $data.Tables[2].Rows) {
                $record = [ordered]@{}
                foreach ($name in @('SelectedPackageGuid', 'CatalogPackageGuid', 'PrereqFlag', 'CasStatusPackageGuid', 'CasLocalState')) {
                    $record[$name] = if ($row[$name] -is [DBNull]) { $null } else { $row[$name] }
                }
                [pscustomobject]$record
            }
        )
        [pscustomobject]@{
            IsSysadmin = $data.Tables[0].Rows[0].IsSysadmin
            SiteCode = "$($data.Tables[1].Rows[0].SiteCode)"
            Updates = $updates
        }
    }
    finally {
        if ($adapter) { $adapter.Dispose() }
        if ($command) { $command.Dispose() }
        $data.Dispose()
        $connection.Dispose()
    }
}

function Assert-MemLabsRetainedCasNativePrerequisites {
    param([Parameter(Mandatory)]$CasContext)

    $proof = Invoke-Command -ComputerName $CasContext.Fqdn -ArgumentList @($CasContext.SiteCode) -ErrorAction Stop -ScriptBlock {
        param($ExpectedSiteCode)
        $ErrorActionPreference = 'Stop'
        $identity = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -Name 'Site Code'
        $setup = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Setup'
        if ($identity -ne $ExpectedSiteCode -or ([int]$setup.Phase -band 0x80) -eq 0) {
            throw 'Required existing CAS installation identity/installed phase is not valid.'
        }
        foreach ($name in @('SMS_EXECUTIVE', 'SMS_SITE_COMPONENT_MANAGER')) {
            if ((Get-Service -Name $name).Status -ne 'Running') { throw "Required existing CAS service '$name' is not running." }
        }
        $directory = "$($setup.'Installation Directory')"
        $siteSetup = @(Get-Process -Name setup, setupwpf -ErrorAction SilentlyContinue | Where-Object {
                $_.Path -and $_.Path.StartsWith($directory.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
            })
        if ($siteSetup.Count -gt 0) {
            throw 'Required existing CAS currently has site setup running.'
        }
        $fullVersion = [version]::new("$($setup.'Full Version')")
        $source = Join-Path $directory 'cd.latest'
        foreach ($relative in @('SMSSETUP\BIN\X64\setup.exe', 'SMSSETUP\install.map', 'redist\ConfigMgr.Manifest.cab')) {
            $path = Join-Path $source $relative
            if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -le 0) {
                throw "Required existing CAS source '$path' is missing/unreadable; it will not be repaired."
            }
        }
        $fileVersion = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $source 'SMSSETUP\BIN\X64\setup.exe'))
        $sourceVersion = [version]::new($fileVersion.FileMajorPart, $fileVersion.FileMinorPart,
            $fileVersion.FileBuildPart, ([int][math]::Floor($fileVersion.FilePrivatePart / 1000) * 1000))
        if ($sourceVersion -ne $fullVersion) { throw 'Existing CAS cd.latest setup source does not match the installed parent version.' }
        $shares = @(Get-SmbShare -Name "SMS_$ExpectedSiteCode" -ErrorAction Stop)
        if ($shares.Count -ne 1 -or
            [IO.Path]::GetFullPath("$($shares[0].Path)").TrimEnd('\') -ne [IO.Path]::GetFullPath($directory).TrimEnd('\')) {
            throw 'Required existing CAS site source share does not map to the installed site directory; it will not be recreated.'
        }
        [pscustomobject]@{ SiteCode = $identity; FullVersion = "$fullVersion"; InstallDir = $directory; SourceShare = "$($shares[0].Name)" }
    }
    if (@($proof).Count -ne 1 -or $proof.SiteCode -ne $CasContext.SiteCode -or $proof.SourceShare -ne "SMS_$($CasContext.SiteCode)") {
        throw 'Existing CAS native prerequisite probe returned an invalid identity/source share.'
    }
    $providers = @(Get-WmiObject -ComputerName $CasContext.Fqdn -Namespace 'root\SMS' -Class SMS_ProviderLocation -ErrorAction Stop |
        Where-Object { $_.ProviderForLocalSite -eq $true -and $_.SiteCode -eq $CasContext.SiteCode -and $_.Machine })
    $verifiedProvider = $null
    $providerErrors = [Collections.Generic.List[string]]::new()
    foreach ($provider in $providers) {
        try {
            $machine = "$($provider.Machine)".TrimStart('\')
            $sites = @(Get-WmiObject -ComputerName $machine -Namespace "root\SMS\site_$($CasContext.SiteCode)" `
                -Class SMS_Site -Filter "SiteCode='$($CasContext.SiteCode)'" -ErrorAction Stop)
            if ($sites.Count -ne 1 -or $sites[0].Type -ne 4 -or $sites[0].Status -ne 1 -or
                ("$($sites[0].ServerName)" -split '\.')[0] -ne ("$($CasContext.VM.vmName)" -split '\.')[0] -or
                [version]"$($sites[0].Version)" -ne [version]"$($proof.FullVersion)") {
                throw 'Existing CAS provider/site type, identity, status or version does not match.'
            }
            $verifiedProvider = $machine
            break
        }
        catch { $providerErrors.Add($_.Exception.Message) }
    }
    if (-not $verifiedProvider) { throw "Required existing CAS provider/site could not be verified: $($providerErrors -join '; ')" }
    $sql = Get-MemLabsRetainedCasSqlState -CasContext $CasContext
    if ($sql.SiteCode -ne $CasContext.SiteCode -or $sql.IsSysadmin -ne 1) { throw 'Current installation identity lacks required existing CAS SQL/site access.' }
    $updates = @($sql.Updates)
    if ($updates.Count -gt 1) { throw 'Existing CAS has ambiguous selected update state; it was not changed.' }
    if ($updates.Count -eq 1 -and $null -ne $updates[0].SelectedPackageGuid) {
        $update = $updates[0]
        if ($null -eq $update.CatalogPackageGuid -or $null -eq $update.CasStatusPackageGuid -or $null -eq $update.CasLocalState) {
            throw 'Existing CAS selected update lacks attributable CAS-local state; no update/repair was attempted.'
        }
        $accepted = $update.CasLocalState -eq 196612 -or
            ($update.CasLocalState -in @(131074, 131075) -and ([int]$update.PrereqFlag -band 1) -eq 1)
        if (-not $accepted) { throw "Existing CAS selected local update state '$($update.CasLocalState)' blocks new setup; no upgrade/recovery was attempted." }
    }
    $CasContext | Add-Member -NotePropertyName ProviderMachine -NotePropertyValue $verifiedProvider -Force
    $CasContext | Add-Member -NotePropertyName SourcePath -NotePropertyValue "\\$($CasContext.Fqdn)\$($proof.SourceShare)\cd.latest" -Force
    Write-DscStatus "Existing CAS '$($CasContext.VM.vmName)' native prerequisites verified for this new child; no old workflow receipt or repair was used."
}

function Assert-MemLabsSelectedSupPrerequisite {
    param([Parameter(Mandatory)]$SiteContext)

    $getProperty = {
        param($Properties, [string]$Name, [string]$Field)
        $propertyRows = @($Properties | Where-Object { $_.PropertyName -eq $Name })
        if ($propertyRows.Count -ne 1) { throw "Required existing CAS SUP property '$Name' is missing/ambiguous." }
        return $propertyRows[0].$Field
    }
    $sameServer = {
        param([string]$Left, [string]$Right)
        $leftName = $Left.TrimStart('\').TrimEnd('.')
        $rightName = $Right.TrimStart('\').TrimEnd('.')
        return $leftName -eq $rightName -or (($leftName -notlike '*.*' -or $rightName -notlike '*.*') -and
            ($leftName -split '\.')[0] -eq ($rightName -split '\.')[0])
    }
    $providers = @(Get-WmiObject -ComputerName $SiteContext.Fqdn -Namespace 'root\SMS' -Class SMS_ProviderLocation -ErrorAction Stop |
        Where-Object { $_.ProviderForLocalSite -eq $true -and $_.SiteCode -eq $SiteContext.SiteCode -and $_.Machine })
    $endpoint = $null
    $errors = [Collections.Generic.List[string]]::new()
    foreach ($provider in $providers) {
        try {
            $machine = "$($provider.Machine)".TrimStart('\')
            $namespace = "root\SMS\site_$($SiteContext.SiteCode)"
            $components = @(Get-WmiObject -ComputerName $machine -Namespace $namespace -Class SMS_SCI_Component `
                -Filter "SiteCode='$($SiteContext.SiteCode)' AND ComponentName='SMS_WSUS_CONFIGURATION_MANAGER' AND Name='SMS Site Server'" -ErrorAction Stop)
            if ($components.Count -ne 1 -or $components[0].ItemName -ne 'SMS_WSUS_CONFIGURATION_MANAGER|SMS Site Server') {
                throw 'Required existing CAS logical WCM configuration could not be resolved uniquely.'
            }
            $default = & $getProperty $components[0].Props 'DefaultWSUS' 'Value2'
            if ($default -isnot [string] -or [string]::IsNullOrWhiteSpace($default)) { throw 'Required existing CAS has no selected upstream SUP.' }
            $roles = @(Get-WmiObject -ComputerName $machine -Namespace $namespace -Class SMS_SCI_SysResUse `
                -Filter "SiteCode='$($SiteContext.SiteCode)' AND RoleName='SMS Software Update Point'" -ErrorAction Stop | Where-Object {
                    $server = "$($_.NetworkOSPath)".Trim('\')
                    if (-not $server) {
                        $address = [regex]::Match("$($_.NALPath)", '\\\\(?<Server>[^\\]+)\\?$')
                        if ($address.Success) { $server = $address.Groups['Server'].Value }
                    }
                    $server -and (& $sameServer $server $default)
                })
            if ($roles.Count -ne 1) { throw 'The selected existing CAS SUP is missing/ambiguous; other SUPs were not substituted.' }
            $props = $roles[0].Props
            if ((& $getProperty $props 'Enabled' 'Value') -ne 1) { throw 'The selected existing CAS SUP is disabled.' }
            $ssl = & $getProperty $props 'SSLWSUS' 'Value'
            if ($ssl -notin @(0, 1)) { throw 'The selected existing CAS SUP has unknown SSL configuration.' }
            $portName = if ($ssl -eq 1) { 'WSUSIISSSLPort' } else { 'WSUSIISPort' }
            $portValue = & $getProperty $props $portName 'Value'
            $port = 0
            if (-not [int]::TryParse("$portValue", [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
                throw 'The selected existing CAS SUP has an invalid endpoint port.'
            }
            $vip = & $getProperty $props 'NLBVIP' 'Value2'
            if ($null -ne $vip -and $vip -isnot [string]) { throw 'The selected existing CAS SUP has an invalid endpoint name.' }
            $endpoint = [pscustomobject]@{ Server = $(if ([string]::IsNullOrWhiteSpace($vip)) { $default.TrimStart('\') } else { $vip }); SSL = $ssl -eq 1; Port = $port }
            break
        }
        catch { $errors.Add($_.Exception.Message) }
    }
    if (-not $endpoint) { throw "Required selected SUP for site '$($SiteContext.SiteCode)' cannot be verified: $($errors -join '; '). No SUP was installed or repaired." }
    $probe = @(Invoke-CMRoleTargetCommand -ComputerName $env:COMPUTERNAME -ArgumentList @($endpoint.Server, $endpoint.SSL, $endpoint.Port) -ScriptBlock {
            param([string]$ServerName, [bool]$UseSSL, [int]$Port)
            $assembly = [Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
            if (-not $assembly) { throw 'The requested child site needs the WSUS administration API prerequisite before probing its existing CAS upstream.' }
            $server = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer($ServerName, $UseSSL, $Port)
            $configuration = $server.GetConfiguration()
            [pscustomobject]@{ State = "$($configuration.GetUpdateServerConfigurationState())" }
        })
    if ($probe.Count -ne 1 -or $probe[0].State -isnot [string] -or $probe[0].State -ne 'Ready') {
        throw "Required selected SUP '$($endpoint.Server):$($endpoint.Port)' is not verified ready; no configuration or synchronization was changed."
    }
    Write-DscStatus "Selected upstream '$($endpoint.Server):$($endpoint.Port)' is accessible from this action's site owner; unrelated SUPs and old workflow receipts were not used."
}

function Get-MemLabsEnabledTaskSequenceApplications {
    param([AllowNull()][object[]]$Steps, [bool]$AncestorEnabled = $true)

    foreach ($step in @($Steps | Where-Object { $null -ne $_ })) {
        if ($step.Enabled -isnot [bool]) { throw 'Task sequence step has unreadable Enabled metadata.' }
        if (-not $AncestorEnabled -or -not $step.Enabled) { continue }
        if ($step.__CLASS -eq 'SMS_TaskSequence_Group') {
            Get-MemLabsEnabledTaskSequenceApplications -Steps $step.Steps -AncestorEnabled $true
        }
        elseif ($step.__CLASS -eq 'SMS_TaskSequence_InstallApplicationAction' -and $step.Name -notlike 'MEMLABS install Office: *') {
            if (-not [string]::IsNullOrWhiteSpace("$($step.BaseVariableName)")) {
                throw 'Enabled inherited dynamic application variables require explicit resolved inputs; no application content was assumed.'
            }
            foreach ($model in @("$($step.ApplicationName)" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) { $model }
        }
    }
}

function Get-MemLabsApplicationContentSnapshot {
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Models, [Parameter(Mandatory)][object[]]$Paths,
        [Parameter(Mandatory)][string]$Namespace)

    $applications = @{}
    $deploymentTypes = @{}
    $packages = @{}
    $contentSnapshots = @{}
    $pending = [Collections.Generic.Queue[object]]::new()
    foreach ($model in @($Models | Sort-Object -Unique)) {
        if ($model -notmatch '^ScopeId_[a-zA-Z0-9-]+/Application_[a-zA-Z0-9-]+$') { throw "Unreadable inherited application identity '$model'." }
        $rows = @(Get-WmiObject -Namespace $Namespace -Class SMS_ApplicationLatest -Filter "ModelName='$model'" -ErrorAction Stop)
        if ($rows.Count -ne 1 -or $rows[0].ModelName -ne $model -or $rows[0].IsExpired -eq $true) {
            throw "Required inherited application '$model' is missing/ambiguous/expired; it was not repaired."
        }
        $pending.Enqueue($rows[0])
    }
    while ($pending.Count) {
        $app = $pending.Dequeue()
        $null = $app.Get()
        $id = 0
        if (-not [int]::TryParse("$($app.CI_ID)", [ref]$id) -or $id -le 0 -or
            -not $app.CI_UniqueID -or [int]$app.CIVersion -le 0) { throw 'Inherited application revision cannot be verified.' }
        if ($applications.ContainsKey("$id")) { continue }
        $applications["$id"] = [pscustomobject]@{ CI_ID = $id; UniqueID = "$($app.CI_UniqueID)"; Version = [int]$app.CIVersion; Model = "$($app.ModelName)" }
        $relations = @(Get-WmiObject -Namespace $Namespace -Class SMS_CIRelation -Filter "FromCIID=$id AND RelationType=9" -ErrorAction Stop)
        if ($relations.Count -eq 0 -or @($relations | Where-Object IsBroken).Count) { throw "Inherited application '$($app.ModelName)' has missing/broken deployment-type relationships." }
        foreach ($relation in $relations) {
            $dtId = 0
            if (-not [int]::TryParse("$($relation.ToCIID)", [ref]$dtId) -or $dtId -le 0) { throw 'Inherited application has an invalid deployment-type identity.' }
            if ($deploymentTypes.ContainsKey("$dtId")) { continue }
            $rows = @(Get-WmiObject -Namespace $Namespace -Class SMS_DeploymentType -Filter "CI_ID=$dtId" -ErrorAction Stop)
            if ($rows.Count -ne 1) { throw "Required exact deployment type '$dtId' is missing/ambiguous." }
            $dt = $rows[0]
            $null = $dt.Get()
            if ($dt.CI_ID -ne $dtId -or -not $dt.CI_UniqueID -or [int]$dt.CIVersion -le 0) { throw "Deployment type '$dtId' has no exact readable revision." }
            $deploymentTypes["$dtId"] = [pscustomobject]@{ CI_ID = $dtId; UniqueID = "$($dt.CI_UniqueID)"; Version = [int]$dt.CIVersion }
            $rawDependencies = @(Get-WmiObject -Namespace $Namespace -Class SMS_CIRelation -Filter "FromCIID=$dtId AND RelationType=10" -ErrorAction Stop)
            $dependencies = @(Get-WmiObject -Namespace $Namespace -Class SMS_AppDependenceRelation -Filter "FromDeploymentTypeCIID=$dtId" -ErrorAction Stop)
            if (@($rawDependencies | Where-Object IsBroken).Count -or
                (@($rawDependencies.ToCIID | Sort-Object -Unique) -join ',') -ne (@($dependencies.ToDeploymentTypeCIID | Sort-Object -Unique) -join ',')) {
                throw "Deployment type '$dtId' has broken/unresolved dependency metadata."
            }
            foreach ($dependency in $dependencies) {
                $dependencyAppId = 0
                if (-not [int]::TryParse("$($dependency.ToApplicationCIID)", [ref]$dependencyAppId) -or $dependencyAppId -le 0) { throw 'Inherited application dependency has no exact application CI.' }
                $dependencyApps = @(Get-WmiObject -Namespace $Namespace -Class SMS_Application -Filter "CI_ID=$dependencyAppId" -ErrorAction Stop)
                if ($dependencyApps.Count -ne 1 -or $dependencyApps[0].CI_ID -ne $dependencyAppId -or $dependencyApps[0].IsExpired -eq $true) { throw 'Required exact inherited dependency application is missing/ambiguous/expired.' }
                $pending.Enqueue($dependencyApps[0])
            }
            $contents = @(Get-WmiObject -Namespace $Namespace -Class SMS_CIToContent -Filter "CI_ID=$dtId" -ErrorAction Stop)
            if ($contents.Count -eq 0) {
                if (-not $app.SDMPackageXML) { throw "Contentless deployment type '$dtId' has no positive application definition." }
                $serializer = @([AppDomain]::CurrentDomain.GetAssemblies() | ForEach-Object {
                        $_.GetType('Microsoft.ConfigurationManagement.ApplicationManagement.Serialization.SccmSerializer', $false)
                    } | Where-Object { $_ })
                if ($serializer.Count -ne 1) { throw "Contentless deployment type '$dtId' cannot be verified with the existing application serializer." }
                $method = $serializer[0].GetMethod('DeserializeFromString', [type[]]@([string]))
                if (-not $method -or -not $method.IsPublic -or -not $method.IsStatic) { throw 'Existing public application deserializer is unavailable.' }
                $definition = $method.Invoke($null, [object[]]@("$($app.SDMPackageXML)"))
                $definitions = @($definition.DeploymentTypes | Where-Object {
                        $_.Id -and (("$($_.Id)" -split ':') -join '/').Equals("$($dt.CI_UniqueID)", [StringComparison]::OrdinalIgnoreCase)
                    })
                if ($definitions.Count -ne 1 -or
                    -not $definitions[0].Installer.PSObject.Properties['Contents'] -or -not $definitions[0].Installer.PSObject.Properties['InstallContent'] -or
                    @($definitions[0].Installer.Contents).Count -gt 0 -or $null -ne $definitions[0].Installer.InstallContent) {
                    throw "Deployment type '$dtId' has no exact-revision contentless definition; missing content was not treated as success."
                }
            }
            foreach ($content in $contents) {
                $contentId = 0
                if (-not [int]::TryParse("$($content.ContentID)", [ref]$contentId) -or $contentId -le 0 -or
                    -not $content.ContentUniqueID -or [int]$content.ContentVersion -le 0) { throw "Deployment type '$dtId' has invalid content identity/version." }
                $mappings = @(Get-WmiObject -Namespace $Namespace -Class SMS_PackageToContent -Filter "ContentID=$contentId" -ErrorAction Stop |
                    Where-Object { $_.PackageID -eq $app.PackageID -and $_.ContentID -eq $contentId -and $_.ContentUniqueID -eq $content.ContentUniqueID -and $_.ContentVersionInPkg -eq $content.ContentVersion })
                if ($mappings.Count -ne 1 -or [int]$mappings[0].MinPackageVersion -le 0) { throw "Inherited application content '$contentId' has no exact application-package coverage." }
                $packageId = "$($mappings[0].PackageID)"
                if ($packageId -notmatch '^[a-zA-Z0-9]{8}$') { throw 'Inherited application has no physical content PackageID.' }
                $packageRows = @(Get-WmiObject -Namespace $Namespace -Class SMS_ContentPackage -Filter "PackageID='$packageId'" -ErrorAction Stop)
                if ($packageRows.Count -ne 1) { throw "Inherited application package '$packageId' is missing/ambiguous." }
                $package = $packageRows[0]
                $null = $package.Get()
                $version = [int]$package.SourceVersion
                if ($version -lt [int]$mappings[0].MinPackageVersion) { throw "Inherited application package '$packageId' does not contain the required content revision." }
                foreach ($path in @($Paths | Sort-Object DPFqdn, DPSiteCode -Unique)) {
                    $dpRows = @(Get-WmiObject -Namespace $Namespace -Class SMS_DistributionPointInfo -Filter "SiteCode='$($path.DPSiteCode)'" -ErrorAction Stop |
                        Where-Object { "$($_.ServerName)".TrimStart('\') -eq $path.DPFqdn -or "$($_.NetworkOSPath)".TrimStart('\') -eq $path.DPFqdn })
                    if ($dpRows.Count -ne 1 -or -not $dpRows[0].NALPath -or $dpRows[0].ServiceType -ne 0) { throw 'Required application DP identity is missing/ambiguous/cloud.' }
                    $nal = "$($dpRows[0].NALPath)" -replace '\\', '\\' -replace "'", "\'"
                    $status = @(Get-WmiObject -Namespace $Namespace -Class SMS_PackageStatusDistPointsSummarizer `
                        -Filter "PackageID='$packageId' AND SiteCode='$($path.DPSiteCode)' AND ServerNALPath='$nal'" -ErrorAction Stop)
                    # SourceVersion correlates the current package snapshot; State is the native DP completion report.
                    if ($status.Count -ne 1 -or $status[0].State -ne 0 -or [int]$status[0].SourceVersion -ne $version) {
                        throw "Required inherited application package '$packageId' is not reported Installed on exact DP '$($path.DPFqdn)'."
                    }
                }
                $packages[$packageId] = $version
                $contentSnapshots["$dtId|$contentId"] = [pscustomobject]@{
                    DeploymentTypeCIID = $dtId; ContentID = $contentId; UniqueID = "$($content.ContentUniqueID)"
                    Version = [int]$content.ContentVersion; PackageID = $packageId; MinimumPackageVersion = [int]$mappings[0].MinPackageVersion
                }
            }
        }
    }
    [pscustomobject]@{
        Applications = @($applications.Values | Sort-Object CI_ID)
        DeploymentTypes = @($deploymentTypes.Values | Sort-Object CI_ID)
        Packages = @($packages.Keys | Sort-Object | ForEach-Object { [pscustomobject]@{ PackageID = $_; SourceVersion = $packages[$_] } })
        Contents = @($contentSnapshots.Values | Sort-Object DeploymentTypeCIID, ContentID)
    }
}

function Wait-MemLabsNewChildReplicationNative {
    param([Parameter(Mandatory)]$CasContext, [ValidateRange(1, 240)][int]$TimeoutMinutes = 120)

    $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMinutes)
    do {
        $rows = @(Get-WmiObject -ComputerName $CasContext.ProviderMachine -Namespace "root\SMS\site_$($CasContext.SiteCode)" `
            -Class SMS_ReplicationLinkSummary -Filter "Site1='$($CasContext.SiteCode)' AND Site2='$($CasContext.ChildSiteCode)'" -ErrorAction Stop)
        if ($rows.Count -gt 1) { throw 'New child/CAS replication link is ambiguous; no replication repair was attempted.' }
        if ($rows.Count -eq 1) {
            $link = $rows[0]
            if ($link.Site1 -ne $CasContext.SiteCode -or $link.Site2 -ne $CasContext.ChildSiteCode) {
                throw 'Replication provider returned a different link than the requested new child/CAS pair.'
            }
            foreach ($name in @('SiteType1', 'SiteType2', 'LinkStatus', 'Site1ToSite2GlobalState', 'Site2ToSite1GlobalState', 'Site2ToSite1SiteState')) {
                if (-not $link.PSObject.Properties[$name] -or $null -eq $link.$name) { throw "New child/CAS replication evidence has no '$name'." }
            }
            if ($link.SiteType1 -ne 4 -or $link.SiteType2 -ne 2) { throw 'Replication evidence does not describe the requested CAS/Primary pair.' }
            if ($link.LinkStatus -eq 2 -and $link.Site1ToSite2GlobalState -eq 2 -and
                $link.Site2ToSite1GlobalState -eq 2 -and $link.Site2ToSite1SiteState -eq 2) {
                Write-DscStatus "New child '$($CasContext.ChildVMName)' native CAS replication is Active in both global directions and child-to-CAS site data."
                return
            }
            if ($link.LinkStatus -in @(0, 1, 6, 9)) { throw "Required new child/CAS link is failed/deleted (LinkStatus=$($link.LinkStatus)); it was not repaired." }
        }
        if ([DateTime]::UtcNow -ge $deadline) { throw 'New child/CAS native replication did not become ready before its bounded deadline; no force-send or reinitialization was attempted.' }
        Write-DscStatus "Waiting on $($CasContext.VM.vmName) for native replication of only new child $($CasContext.ChildVMName); no hierarchy recovery." -RetrySeconds 30
        Start-Sleep -Seconds 30
    } while ($true)
}

function Invoke-MemLabsDrsGroupSend {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SqlServer,
        [Parameter(Mandatory)][string]$DatabaseName,
        [Parameter(Mandatory)][string]$ReplicationGroup,
        [Parameter(Mandatory)][string]$StatusTag
    )

    try {
        if ([string]::IsNullOrWhiteSpace($SqlServer) -or [string]::IsNullOrWhiteSpace($DatabaseName) -or
            [string]::IsNullOrWhiteSpace($ReplicationGroup)) {
            throw 'The DRS SQL target, database, and replication group must be nonempty.'
        }
        $connectionString = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
        $connectionString['Data Source'] = $SqlServer
        $connectionString['Initial Catalog'] = $DatabaseName
        $connectionString['Integrated Security'] = $true
        $connectionString['Connect Timeout'] = 20
        $connectionString['Encrypt'] = $false
        $connectionString['TrustServerCertificate'] = $true
    }
    catch {
        Write-DscStatus "$StatusTag DRS send could not initialize its SQL target: $($_.Exception.Message). Normal DRS scheduling and the client-package coverage gate remain authoritative." -Warning
        return $false
    }

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $connection = $null; $command = $null
        $retry = $false
        try {
            $connection = New-Object System.Data.SqlClient.SqlConnection $connectionString.ConnectionString
            $connection.Open()
            $command = $connection.CreateCommand()
            $command.CommandText = 'EXEC dbo.spDRSSendChangesForGroup @ReplicationGroup = @rg'
            $command.CommandTimeout = 120
            [void]$command.Parameters.AddWithValue('@rg', $ReplicationGroup)
            [void]$command.ExecuteNonQuery()
            Write-DscStatus "$StatusTag ran spDRSSendChangesForGroup '$ReplicationGroup' on $DatabaseName (attempt $attempt/3)."
            return $true
        }
        catch {
            $failure = $_
            $transient = $false
            $exception = $failure.Exception
            for ($depth = 0; $exception -and $depth -lt 8; $depth++) {
                if ($exception.PSObject.Properties['Number'] -and
                    $exception.Number -in @(1205, 1222, 3960, 3961)) { $transient = $true }
                if ($exception -is [System.Data.SqlClient.SqlException] -and
                    @($exception.Errors | Where-Object { $_.Number -in @(1205, 1222, 3960, 3961) }).Count) {
                    $transient = $true
                }
                if ($exception.Message -match '(?i)\b(?:ERROR|SQLStatus|SQL Error)\s*[:=]?\s*(1205|1222|3960|3961)\b') {
                    $transient = $true
                }
                $exception = $exception.InnerException
            }
            $retry = $transient -and $attempt -lt 3
            if ($retry) {
                Write-DscStatus "$StatusTag transient DRS send failure for '$ReplicationGroup' on attempt $attempt/3: $($failure.Exception.Message). Retrying in 5 seconds with a new SQL connection." -Warning
            }
            else {
                Write-DscStatus "$StatusTag DRS send for '$ReplicationGroup' failed on attempt $attempt/3: $($failure.Exception.Message). Normal DRS scheduling and the client-package coverage gate remain authoritative." -Warning
                return $false
            }
        }
        finally {
            if ($command) { $command.Dispose() }
            if ($connection) { $connection.Dispose() }
        }
        if ($retry) { Start-Sleep -Seconds 5 }
    }
}

function New-SqlAoNodeConnectionString {
    param([string]$Server, [string]$Port, [string]$TemplateConnectionString)

    $target = $Server
    if ($Port -and $Port -ne '1433') { $target = "$Server,$Port" }
    if ($TemplateConnectionString) {
        $builder = [Data.Odbc.OdbcConnectionStringBuilder]::new($TemplateConnectionString)
        $builder['Server'] = $target
        $builder['Database'] = 'master'
        $builder['Connection Timeout'] = 10
        return $builder.ConnectionString
    }
    return "Driver={SQL Server};AutoTranslate=no;Server=$target;Database=master;Trusted_Connection=yes;Encrypt=no;TrustServerCertificate=yes;Connection Timeout=10"
}

function Invoke-SqlAoCommand {
    param(
        [Parameter(Mandatory)][string]$ConnectionString,
        [Parameter(Mandatory)][string]$CommandText,
        [int]$TimeoutSeconds = 120,
        [switch]$Scalar,
        [hashtable]$TestHooks
    )

    if ($TestHooks -and $TestHooks.Command) {
        return (& $TestHooks.Command $ConnectionString $CommandText $TimeoutSeconds $Scalar.IsPresent)
    }
    $connection = New-Object System.Data.Odbc.OdbcConnection $ConnectionString
    try {
        $connection.Open()
        $command = $connection.CreateCommand()
        try {
            $command.CommandTimeout = $TimeoutSeconds
            $command.CommandText = $CommandText
            if ($Scalar) { return $command.ExecuteScalar() }
            $null = $command.ExecuteNonQuery()
        }
        finally { $command.Dispose() }
    }
    finally {
        $connection.Close()
        $connection.Dispose()
    }
}

function Get-SqlAoCanaryErrorEvidence {
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $chain = [Collections.Generic.List[object]]::new()
    $exception = $ErrorRecord.Exception
    while ($exception -and $chain.Count -lt 8) {
        $native = [Collections.Generic.List[object]]::new()
        if ($exception -is [System.Data.Odbc.OdbcException]) {
            foreach ($errorItem in @($exception.Errors | Select-Object -First 8)) {
                $message = "$($errorItem.Message)"
                $native.Add([pscustomobject]@{
                        SQLState = $errorItem.SQLState
                        NativeError = $errorItem.NativeError
                        Message = $message.Substring(0, [Math]::Min(2048, $message.Length))
                        MessageTruncated = $message.Length -gt 2048
                    })
            }
        }
        elseif ($exception -is [System.Data.SqlClient.SqlException]) {
            foreach ($errorItem in @($exception.Errors | Select-Object -First 8)) {
                $message = "$($errorItem.Message)"
                $native.Add([pscustomobject]@{
                        NativeError = $errorItem.Number; State = $errorItem.State; Class = $errorItem.Class
                        Server = $errorItem.Server; Procedure = $errorItem.Procedure; LineNumber = $errorItem.LineNumber
                        Message = $message.Substring(0, [Math]::Min(2048, $message.Length))
                        MessageTruncated = $message.Length -gt 2048
                    })
            }
        }
        $message = "$($exception.Message)"
        $chain.Add([pscustomobject]@{
                Type = $exception.GetType().FullName
                HResult = $exception.HResult
                Message = $message.Substring(0, [Math]::Min(2048, $message.Length))
                MessageTruncated = $message.Length -gt 2048
                NativeErrors = $native.ToArray()
                NativeErrorsTruncated = ($exception -is [System.Data.Odbc.OdbcException] -or
                    $exception -is [System.Data.SqlClient.SqlException]) -and $exception.Errors.Count -gt 8
            })
        $exception = $exception.InnerException
    }
    $summary = Get-MemLabsExceptionSummary -Exception $ErrorRecord.Exception
    $stack = "$($ErrorRecord.ScriptStackTrace)"
    [pscustomobject]@{
        Summary = $summary.Substring(0, [Math]::Min(8192, $summary.Length))
        SummaryTruncated = $summary.Length -gt 8192
        FullyQualifiedErrorId = $ErrorRecord.FullyQualifiedErrorId
        ScriptStackTrace = $stack.Substring(0, [Math]::Min(8192, $stack.Length))
        ScriptStackTraceTruncated = $stack.Length -gt 8192
        Exceptions = $chain.ToArray()
        ExceptionChainTruncated = $null -ne $exception
    }
}

function Test-SqlAoCanaryTransientFailure {
    param([Parameter(Mandatory)][psobject]$Evidence)

    if ($Evidence.ExceptionChainTruncated) { return $false }
    $hasTransientError = $false
    foreach ($exception in $Evidence.Exceptions) {
        if ($exception.NativeErrorsTruncated) { return $false }
        foreach ($nativeError in $exception.NativeErrors) {
            if ($nativeError.PSObject.Properties['Class'] -and $nativeError.Class -ge 20) { return $false }
            if ($nativeError.NativeError -in @(1205, 1222)) {
                $hasTransientError = $true
            }
            elseif ($nativeError.NativeError -eq 3621 -or
                ($nativeError.NativeError -eq 0 -and $nativeError.SQLState -like '01*')) {
                continue
            }
            else { return $false }
        }
    }
    return $hasTransientError
}

function Set-SqlAoLabMaxDop {
    param(
        [Parameter(Mandatory)][string]$Node1,
        [string]$Node2,
        [Parameter(Mandatory)][string]$Node1Port,
        [string]$Node2Port,
        [hashtable]$TestHooks
    )

    if ($Node2 -and -not $Node2Port) {
        Write-DscStatus "SQLAO MAXDOP policy failed: physical SQL port is missing for [$Node2]." -Failure
        return $false
    }
    $replicas = @(@{ Name = $Node1; Port = $Node1Port })
    if ($Node2) { $replicas += @{ Name = $Node2; Port = $Node2Port } }
    $failures = [Collections.Generic.List[string]]::new()
    foreach ($replica in $replicas) {
        try {
            $connectionString = New-SqlAoNodeConnectionString -Server $replica.Name -Port $replica.Port
            $effectiveMaxDop = Invoke-SqlAoCommand -ConnectionString $connectionString -TimeoutSeconds 60 `
                -Scalar -TestHooks $TestHooks -CommandText @"
SET NOCOUNT ON;
IF NOT EXISTS
(
    SELECT 1 FROM sys.configurations
    WHERE name = N'max degree of parallelism'
      AND CONVERT(int, value) = 1 AND CONVERT(int, value_in_use) = 1
)
BEGIN
    DECLARE @advanced int =
        (SELECT CONVERT(int, value_in_use) FROM sys.configurations WHERE name = N'show advanced options');
    BEGIN TRY
        IF @advanced = 0
        BEGIN
            EXEC sys.sp_configure N'show advanced options', 1;
            RECONFIGURE;
        END;
        EXEC sys.sp_configure N'max degree of parallelism', 1;
        RECONFIGURE;
    END TRY
    BEGIN CATCH
        DECLARE @originalError nvarchar(2048) = ERROR_MESSAGE();
        IF @advanced = 0
        BEGIN
            BEGIN TRY
                EXEC sys.sp_configure N'show advanced options', 0;
                RECONFIGURE;
            END TRY
            BEGIN CATCH
                DECLARE @combinedError nvarchar(2048) =
                    LEFT(@originalError + N'; restoring show advanced options also failed: ' + ERROR_MESSAGE(), 2048);
                THROW 51002, @combinedError, 1;
            END CATCH;
        END;
        THROW;
    END CATCH;
    IF @advanced = 0
    BEGIN
        EXEC sys.sp_configure N'show advanced options', 0;
        RECONFIGURE;
    END;
END;
IF NOT EXISTS
(
    SELECT 1 FROM sys.configurations
    WHERE name = N'max degree of parallelism'
      AND CONVERT(int, value) = 1 AND CONVERT(int, value_in_use) = 1
)
    THROW 51003, 'SQLAO lab policy requires configured and effective MAXDOP = 1.', 1;
SELECT CONVERT(int, value_in_use) FROM sys.configurations WHERE name = N'max degree of parallelism';
"@
            if ($null -eq $effectiveMaxDop -or [int]$effectiveMaxDop -ne 1) {
                throw "MAXDOP verification returned '$effectiveMaxDop', expected 1."
            }
            Write-DscStatus "SQLAO MAXDOP: [$($replica.Name),$($replica.Port)] configured=1; effective=1."
        }
        catch {
            $failures.Add("[$($replica.Name),$($replica.Port)]: $($_.Exception.Message)")
        }
    }
    if ($failures.Count -gt 0) {
        Write-DscStatus "SQLAO MAXDOP policy failed: $($failures -join ' | '). Refusing to continue without serial execution on all configured replicas." -Failure
        return $false
    }
    return $true
}

function Test-PushClientRequested {
    param([object]$VM)

    if ($null -eq $VM -or -not ($VM.PSObject.Properties.Name -contains 'pushClient')) {
        return $false
    }
    if ($VM.pushClient -is [bool]) {
        return [bool]$VM.pushClient
    }
    if ($VM.pushClient -is [string]) {
        return -not [string]::IsNullOrWhiteSpace($VM.pushClient)
    }
    return $false
}

function Disable-MemLabsAutomaticClientPush {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SiteCode)

    try {
        Write-DscStatus "Disabling automatic client push at site $SiteCode; client push uses explicit per-VM targets."
        Set-CMClientPushInstallation -SiteCode $SiteCode -EnableAutomaticClientPushInstallation $false -ErrorAction Stop |
            Write-StatusLogEntry
        return $true
    }
    catch {
        Write-DscStatus "Cannot enforce per-VM client-push opt-outs at site ${SiteCode}: $($_.Exception.Message). Refusing discovery/client push." -Failure
        return $false
    }
}


function Test-TcpPortFast {
    # Hard-timeout TCP probe using TcpClient + WaitHandle. Never use Test-NetConnection:
    # it can hang well past its own timeouts on DNS reverse lookups and ICMP fallbacks,
    # and in-guest that stalls a DSC phase with no way to bound it.
    # In-guest twin of Test-TcpPort in Common.HyperV.ps1, which the guest cannot reach.
    param(
        [Parameter(Mandatory)] [string]$ComputerName,
        [Parameter(Mandatory)] [int]$Port,
        [int]$TimeoutMs = 3000,
        [int]$Retries = 3,
        [int]$RetryDelayMs = 1000
    )
    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        $client = $null
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $iar = $client.BeginConnect($ComputerName, $Port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
                try {
                    $client.EndConnect($iar)
                    if ($client.Connected) { return $true }
                }
                catch { }
            }
        }
        catch { }
        finally {
            if ($client) { try { $client.Close() } catch { } }
        }
        if ($attempt -lt $Retries) { Start-Sleep -Milliseconds $RetryDelayMs }
    }
    return $false
}

function Write-StatusLogEntry {
    # Pipeline-friendly writer that emits CMTrace-format entries to $global:StatusLog.
    # Drop-in replacement for `Write-StatusLogEntry` so the log can
    # be opened cleanly in CMTrace / OneTrace / the memlabs log viewer.
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = $true)]
        [object]$InputObject,
        [string]$Component,
        [int]$Type = 1,   # 1=Info, 2=Warning, 3=Error
        [switch]$AllowBlank  # emit blank CMTrace entries instead of filtering them out
    )
    begin {
        if (-not $Component) {
            try {
                $cs = Get-PSCallStack
                $cmd = $cs[1].Command
                if ($cmd -and $cmd -like '*.ps1') { $cmd = $cmd -replace '\.ps1$', '' }
                if (-not $cmd -or $cmd -eq '<ScriptBlock>') { $cmd = '<Script>' }
                $Component = $cmd
            }
            catch { $Component = '<Script>' }
        }
        $date = Get-Date -Format 'MM-dd-yyyy'
        # Bias = minutes to ADD to this stamp to reach UTC (ConfigMgr's own convention).
        # This log is written in the GUEST's timezone, which need not match the host's.
        # Offset comes from the INSTANT: GetUtcOffset(localDateTime) returns the STANDARD
        # offset for an ambiguous wall clock, i.e. 60 min wrong through a DST fall-back.
        # Guarded -- this runs in begin{}, so an escape would take out every status line
        # this guest writes. Bias is optional, the log is not.
        $tzBias = ''
        try {
            $biasMin = [int](-[DateTimeOffset]::Now.Offset.TotalMinutes)
            $tzBias = $(if ($biasMin -ge 0) { "+$biasMin" } else { "$biasMin" })
        }
        catch { }
        $buffer = New-Object System.Collections.Generic.List[string]
    }
    process {
        if ($null -eq $InputObject) {
            if (-not $AllowBlank) { return }
            $text = ''
        }
        else {
            $text = if ($InputObject -is [string]) { $InputObject } else { ($InputObject | Out-String) }
            $text = $text.TrimEnd("`r", "`n")
        }
        if ([string]::IsNullOrWhiteSpace($text)) {
            if (-not $AllowBlank) { return }
            $time = (Get-Date -Format 'HH:mm:ss.fff') + $tzBias
            $tid = [System.Threading.Thread]::CurrentThread.ManagedThreadId
            $buffer.Add("<![LOG[]LOG]!><time=`"$time`" date=`"$date`" component=`"$Component`" context=`"`" type=`"$Type`" thread=`"$tid`" file=`"`">")
            return
        }
        $tid = [System.Threading.Thread]::CurrentThread.ManagedThreadId
        foreach ($line in ($text -split "`r?`n")) {
            if ([string]::IsNullOrWhiteSpace($line)) {
                if ($AllowBlank) {
                    $time = (Get-Date -Format 'HH:mm:ss.fff') + $tzBias
                    $buffer.Add("<![LOG[]LOG]!><time=`"$time`" date=`"$date`" component=`"$Component`" context=`"`" type=`"$Type`" thread=`"$tid`" file=`"`">")
                }
                continue
            }
            $clean = [System.Text.RegularExpressions.Regex]::Replace($line, '[^\x09\x20-\x7E]', '')
            $clean = [System.Text.RegularExpressions.Regex]::Replace($clean, '\?{2,}', '')
            $clean = $clean.TrimEnd()
            if ([string]::IsNullOrWhiteSpace($clean)) {
                if ($AllowBlank) {
                    $time = (Get-Date -Format 'HH:mm:ss.fff') + $tzBias
                    $buffer.Add("<![LOG[]LOG]!><time=`"$time`" date=`"$date`" component=`"$Component`" context=`"`" type=`"$Type`" thread=`"$tid`" file=`"`">")
                }
                continue
            }
            $time = (Get-Date -Format 'HH:mm:ss.fff') + $tzBias
            $buffer.Add("<![LOG[$clean]LOG]!><time=`"$time`" date=`"$date`" component=`"$Component`" context=`"`" type=`"$Type`" thread=`"$tid`" file=`"`">")
        }
    }
    end {
        if ($buffer.Count -gt 0) {
            try {
                Add-Content -Path $global:StatusLog -Value $buffer -Encoding utf8 -ErrorAction Stop
            }
            catch {
                # Best-effort: retry once. Concurrent writers from parallel DSC scripts
                # can briefly collide; one retry is plenty in practice.
                Start-Sleep -Milliseconds 50
                try { Add-Content -Path $global:StatusLog -Value $buffer -Encoding utf8 -ErrorAction SilentlyContinue } catch { }
            }
        }
    }
}

function Get-MemLabsExceptionSummary {
    param([Parameter(Mandatory = $true)][System.Exception]$Exception)

    $messages = [System.Collections.Generic.List[string]]::new()
    while ($Exception) {
        # Keep the root cause ahead of wrappers when host status/receipt fields are bounded.
        $messages.Insert(0, "$($Exception.GetType().FullName): $(($Exception.Message -replace '\s+', ' ').Trim())")
        $Exception = $Exception.InnerException
    }
    return $messages -join ' <-- '
}

function Write-MemLabsExceptionDetails {
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.ErrorRecord]$ErrorRecord,
        [Parameter(Mandatory = $true)][string]$Component,
        [ValidateSet(2, 3)][int]$Type = 3
    )

    @(
        "Error ID: $($ErrorRecord.FullyQualifiedErrorId)"
        "Category: $($ErrorRecord.CategoryInfo)"
        $ErrorRecord.Exception.ToString()
        "Position: $($ErrorRecord.InvocationInfo.PositionMessage)"
        "PowerShell stack: $($ErrorRecord.ScriptStackTrace)"
    ) -join [Environment]::NewLine | Write-StatusLogEntry -Component $Component -Type $Type
}

function Get-CmSslStateNote {
    # Short "  [ssl=63]" tag for the Invoke-DotSource boundary lines, so a revert of
    # IISSSLState can be attributed to the script whose window it happened in.
    # Reads SCM's registry mirror (sitecomp.cpp CSiteComponentManager::WriteToRegistry),
    # NOT the site control file: this runs in the LOGGING path under ScriptWorkflow's
    # top-level trap, and an SMS-provider WMI query has no timeout and can hang there.
    # Cost of that choice: the value lags the SCF by SCM's detection interval.
    $note = ''
    try {
        $v = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Components\SMS_SITE_COMPONENT_MANAGER' -Name 'IISSSLState' -ErrorAction Stop
        if ($null -ne $v) { $note = "  [ssl=$v]" }
    }
    catch { $note = '' }
    return $note
}

function Invoke-MemLabsGuestMemoryReclaim {
    param([string]$Context = 'guest workflow boundary')

    $process = $null
    $workingBeforeMb = -1
    $privateBeforeMb = -1
    $managedBeforeMb = [math]::Round([GC]::GetTotalMemory($false) / 1MB, 1)
    try {
        $process = Get-Process -Id $PID -ErrorAction Stop
        $workingBeforeMb = [math]::Round($process.WorkingSet64 / 1MB, 1)
        $privateBeforeMb = [math]::Round($process.PrivateMemorySize64 / 1MB, 1)
    }
    catch { }
    finally {
        if ($process) { $process.Dispose() }
    }

    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()

    $managedAfterMb = [math]::Round([GC]::GetTotalMemory($false) / 1MB, 1)
    Write-DscStatus "[MemoryReclaim] $Context`: pid=$PID working=${workingBeforeMb}MB private=${privateBeforeMb}MB managed=${managedBeforeMb}MB->$managedAfterMb MB." -NoStatus
    return [pscustomobject]@{
        Context         = $Context
        WorkingBeforeMb = $workingBeforeMb
        PrivateBeforeMb = $privateBeforeMb
        ManagedBeforeMb = $managedBeforeMb
        ManagedAfterMb  = $managedAfterMb
    }
}

function Assert-MemLabsPerfloadingContract {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Script)

    $hash = (Get-FileHash -LiteralPath $Script -Algorithm SHA256 -ErrorAction Stop).Hash
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile(
        $Script, [ref]$tokens, [ref]$parseErrors)
    $identity = "path=$Script; sha256=$hash; PowerShell=$($PSVersionTable.PSVersion)"
    if ($parseErrors.Count -gt 0) {
        throw "Perfloading contract invalid: $identity; parse errors=$($parseErrors -join '; ')"
    }

    $required = @('Get-WsusDiagnostics', 'Write-WsusDiagnostics', 'Repair-WsusSync',
        'Invoke-FullSync', 'Get-WsusSyncLiveness', 'Wait-WsusSyncCompletion',
        'Confirm-MemLabsWsusSyncHealth', 'Repair-DownstreamWsusReplicaSync')
    $definitions = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
            }, $true))
    $invalid = @()
    $locations = foreach ($name in $required) {
        $helperDefinitions = @($definitions | Where-Object Name -eq $name)
        $atScriptScope = @($helperDefinitions | Where-Object { $_.Parent -eq $ast.EndBlock })
        if ($helperDefinitions.Count -ne 1 -or $atScriptScope.Count -ne 1) {
            $invalid += $name
        }
        $lines = @($helperDefinitions | ForEach-Object { $_.Extent.StartLineNumber }) -join ','
        "$name(lines=$lines,scriptScope=$($atScriptScope.Count),total=$($helperDefinitions.Count))"
    }
    $evidence = "$identity; helpers=$($locations -join '; ')"
    if ($invalid.Count -gt 0) {
        throw "Perfloading contract invalid: required helpers must each have exactly one script-scope definition: $($invalid -join ', '); $evidence"
    }
    Write-DscStatus "[PerfloadingContract] PASS: $evidence" -NoStatus
}

function Invoke-DotSource {
    # Wrapper for dot-sourcing scripts with error handling.
    # Catches parse errors, execution policy blocks, and other failures
    # that would otherwise be silently swallowed by the caller.
    param(
        [Parameter(Mandatory)]
        [string]$Script,
        [object[]]$Arguments,
        # By default a runtime exception in the dot-sourced script is logged as a
        # WARNING and swallowed (see the catch note below). Set -Rethrow when the
        # caller must observe the exception. Set -CallerOwnsRetry with -Rethrow
        # when the caller will retry or downgrade exhaustion: the exception is
        # logged as a warning before it is re-thrown, rather than publishing a
        # premature JOBFAILURE. An explicit Write-DscStatus -Failure is always
        # preserved and re-thrown regardless of these switches.
        [switch]$Rethrow,
        [switch]$CallerOwnsRetry
    )

    if ($CallerOwnsRetry -and -not $Rethrow) {
        throw 'Invoke-DotSource -CallerOwnsRetry requires -Rethrow.'
    }

    # HARDENING: `. $Script` runs the script in THIS function's scope, so any
    # variable the dot-sourced script assigns clobbers a like-named local here.
    # That is not theoretical: perfloading.ps1 sets $ScriptName in its CM-script
    # import loop, which used to overwrite our $scriptName and made the END /
    # exception log line show the wrong name (e.g. "MEMLABS-CheckFilesToBe-
    # CleanedUp" instead of "Perfloading.ps1") -- and a script that happened to
    # assign $Rethrow or $sw could flip the rethrow decision or break the
    # finally. Capture everything the catch / finally / rethrow decision need
    # into collision-proof $__ids* locals up front; a dot-sourced script won't
    # define those. ($Script / $Arguments are consumed by the dot-source call
    # itself before the script body runs, so they can't be clobbered in flight.)
    $__idsScriptName = Split-Path $Script -Leaf
    $__idsRethrow = [bool]$Rethrow
    $__idsCallerOwnsRetry = [bool]$CallerOwnsRetry

    # Pre-flight: verify the file exists
    if (-not (Test-Path $Script)) {
        $__idsMissingMessage = "FAILED to dot-source $__idsScriptName -- file not found: $Script"
        Write-DscStatus $__idsMissingMessage -Failure
        if ($__idsRethrow) { throw $__idsMissingMessage }
        return
    }

    # Pre-flight: verify the file parses without errors
    $__idsTokens = $null
    $__idsParseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$__idsTokens, [ref]$__idsParseErrors)
    if ($__idsParseErrors -and $__idsParseErrors.Count -gt 0) {
        $__idsFirstErr = $__idsParseErrors[0]
        $__idsParseMessage = "FAILED to dot-source $__idsScriptName -- parse error at line $($__idsFirstErr.Extent.StartLineNumber): $($__idsFirstErr.Message)"
        Write-DscStatus $__idsParseMessage -Failure
        if ($__idsRethrow) { throw $__idsParseMessage }
        return
    }

    # Run with error handling.
    # We use the CALL operator (&), not dot-source (.), so the script runs in its
    # OWN child scope: it can still READ ambient state up the scope chain
    # ($deployConfig, $SiteCode, Write-DscStatus, etc.) but its variable WRITES
    # are isolated and cannot clobber this wrapper's bookkeeping. Audited safe:
    # no phase script communicates via $script: scope (which is the only construct
    # that behaves differently under & vs .), and none relies on writing a plain
    # variable back to the caller (the function boundary already blocked that).
    # The collision-proof $__ids* locals below are now belt-and-suspenders.
    # The catch logs runtime errors from within the script for diagnostics but
    # does NOT mark them as -Failure (unless the caller passed -Rethrow). The
    # pre-flight checks above catch the real infrastructure failures (missing
    # file, parse errors). Runtime errors from CM cmdlets are otherwise transient
    # and the scripts have their own retry logic; marking them as JOBFAILURE
    # would abort the phase prematurely.
    $__idsStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $__idsOutOfMemory = $false
    $__idsReportedFailure = $false
    $__idsFailureSequenceBefore = [int]$global:MemLabsFailureSequence
    Write-DscStatus "[Invoke-DotSource] START $__idsScriptName$(Get-CmSslStateNote)" -NoStatus
    try {
        & $Script @Arguments
        if ([int]$global:MemLabsFailureSequence -gt $__idsFailureSequenceBefore) {
            $__idsReportedFailure = $true
            throw "Critical guest script reported a failure without throwing: $global:MemLabsLastFailureStatus"
        }
    }
    catch {
        $__idsErrorRecord = $_
        if ([int]$global:MemLabsFailureSequence -gt $__idsFailureSequenceBefore) {
            $__idsReportedFailure = $true
        }
        $__idsOutOfMemory = Test-MemLabsOutOfMemoryError -ErrorRecord $__idsErrorRecord
        $__idsStack = (($__idsErrorRecord.ScriptStackTrace -replace '\s+', ' ').Trim())
        if ($__idsStack.Length -gt 1200) { $__idsStack = $__idsStack.Substring(0, 1200) + '...' }
        $__idsFailure = "exception in ${__idsScriptName}: $(Get-MemLabsExceptionSummary -Exception $__idsErrorRecord.Exception); stack=$__idsStack"
        $__idsDetailType = if ($__idsReportedFailure -or ($__idsRethrow -and -not $__idsCallerOwnsRetry)) { 3 } else { 2 }
        Write-MemLabsExceptionDetails -ErrorRecord $__idsErrorRecord -Component 'Invoke-DotSource' -Type $__idsDetailType
        if ($__idsReportedFailure) {
            Write-DscStatus "FAILED: $__idsFailure" -NoStatus -Warning
            throw
        }
        if ($__idsRethrow) {
            if ($__idsCallerOwnsRetry) {
                Write-DscStatus "WARNING: $__idsFailure" -Warning
            }
            else {
                Write-DscStatus "FAILED: $__idsFailure" -Failure
            }
            throw
        }
        Write-DscStatus "WARNING: $__idsFailure" -Warning
    }
    finally {
        $__idsStopwatch.Stop()
        $__idsElapsed = $__idsStopwatch.Elapsed.ToString('hh\:mm\:ss')
        Write-DscStatus "[Invoke-DotSource] END   $__idsScriptName  ($__idsElapsed elapsed)$(Get-CmSslStateNote)" -NoStatus
        if ($__idsOutOfMemory -or $__idsStopwatch.Elapsed.TotalMinutes -ge 15) {
            try {
                $reason = if ($__idsOutOfMemory) { 'out-of-memory recovery' } else { 'long-running script boundary' }
                $null = Invoke-MemLabsGuestMemoryReclaim -Context "$__idsScriptName $reason"
            }
            catch { }
        }
    }
}

function Write-CmSslStateForensics {
    # Called when IISSSLState is found reverted. Names WHO rewrote the site control
    # file. Everything lands via Write-DscStatus so it reaches the HOST jsonl and
    # survives lab deletion. Read-only; never throws.
    param([string]$Tag = '[SSLState]', [int]$TailLines = 4000)

    try {
        $sc = ''
        try { $sc = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Identification' -Name 'Site Code' -ErrorAction Stop } catch { }

        # Full site-control picture first: which components carry which value.
        if ($sc) {
            try {
                $rows = @(Get-WmiObject -Namespace "root\SMS\site_$sc" -Class SMS_SCI_Component -Filter "FileType=2 AND SiteCode='$sc'" -ErrorAction Stop)
                $withSsl = @($rows | Where-Object { $_.Props | Where-Object { $_.PropertyName -eq 'IISSSLState' } })
                Write-DscStatus "$Tag $($withSsl.Count) of $($rows.Count) site-control component(s) carry IISSSLState:"
                foreach ($r in $withSsl) {
                    $v = $r.Props | Where-Object { $_.PropertyName -eq 'IISSSLState' } | Select-Object -First 1
                    Write-DscStatus "$Tag   $($r.ComponentName) [$($r.ItemName)] IISSSLState=$($v.Value)"
                }
            }
            catch {
                Write-DscStatus "$Tag site control read FAILED ($($_.Exception.Message)) -- the component values are UNKNOWN, not unchanged."
            }
        }
        else {
            Write-DscStatus "$Tag no 'Site Code' under HKLM:\SOFTWARE\Microsoft\SMS\Identification -- cannot read the site control file."
        }

        $logDir = ''
        foreach ($k in @('HKLM:\SOFTWARE\Microsoft\SMS\Setup', 'HKLM:\SOFTWARE\Microsoft\SMS\Identification')) {
            $d = $null
            try { $d = (Get-ItemProperty -Path $k -Name 'Installation Directory' -ErrorAction Stop).'Installation Directory' } catch { }
            if ($d) { $logDir = Join-Path $d 'Logs'; break }
        }
        if (-not $logDir -or -not (Test-Path $logDir)) {
            Write-DscStatus "$Tag ConfigMgr log directory not found -- no log evidence collected."
            return
        }

        # SMSProv.log is the only log that names the CALLER of a site-control write.
        # sitecomp.cpp logs the literal string 'Detected change in SSLState' when SCM
        # notices the new value, which brackets the write from the consumer side.
        $probes = @(
            @{ Log = 'SMSProv.log'; Pattern = 'IISSSLState'; Keep = 25 },
            @{ Log = 'sitecomp.log'; Pattern = 'SSLState|site control file'; Keep = 20 },
            @{ Log = 'hman.log'; Pattern = 'site control|SSLState'; Keep = 15 }
        )
        foreach ($p in $probes) {
            $found = $false
            foreach ($name in @($p.Log, ($p.Log -replace '\.log$', '.lo_'))) {
                $path = Join-Path $logDir $name
                if (-not (Test-Path $path)) { continue }
                $found = $true
                try {
                    $tail = @(Get-Content -LiteralPath $path -Tail $TailLines -ErrorAction Stop)
                    $hits = @($tail | Select-String -Pattern $p.Pattern)
                    if ($hits.Count -eq 0) {
                        Write-DscStatus "$Tag $name : 0 of the last $($tail.Count) line(s) match '$($p.Pattern)'. That is a measured ABSENCE over that window only."
                        continue
                    }
                    Write-DscStatus "$Tag $name : $($hits.Count) match(es) in the last $($tail.Count) line(s); newest $([Math]::Min($hits.Count, $p.Keep)):"
                    foreach ($h in ($hits | Select-Object -Last $p.Keep)) {
                        $line = ($h.Line -replace '^<!\[LOG\[', '' -replace '\]LOG\]!>', ' @ ')
                        $line = ($line -replace '\s+', ' ').Trim()
                        if ($line.Length -gt 400) { $line = $line.Substring(0, 400) + '...' }
                        Write-DscStatus "$Tag   $line"
                    }
                }
                catch {
                    Write-DscStatus "$Tag $name : read FAILED ($($_.Exception.Message)) -- UNKNOWN, not absent."
                }
            }
            if (-not $found) { Write-DscStatus "$Tag $($p.Log) : NOT FOUND in $logDir -- this component may not run on this server." }
        }
    }
    catch {
        Write-DscStatus "$Tag forensics collection failed: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# ScriptWorkflow.json concurrency helpers
# ---------------------------------------------------------------------------
# Phase 8 can run a long-poller step (e.g. the secondary-site install monitor,
# or InstallPassiveSiteServer) in a BACKGROUND JOB so it overlaps the rest of
# the workflow instead of blocking it. Start-Job spawns a child process; both
# it and the main ScriptWorkflow process update DIFFERENT properties of the
# SAME ScriptWorkflow.json with a read-whole / modify / write-whole cycle.
# Without serialization one writer's update silently clobbers the other's
# (last-writer-wins on the entire file), so e.g. the background job stamping
# InstallPassive=Completed could wipe out the main thread's InstallSecondary
# progress, or vice-versa. A machine-wide named mutex makes each update atomic.
#
# PS5.1-safe (no ternary / null-conditional). Mirrors the Global\MemLabs_DHCP
# pattern in Common.ps1, but self-contained because this file is dot-sourced
# in-guest where Common.ps1 isn't present. The mutex is per-machine and each
# site server VM owns exactly one ScriptWorkflow.json, so a single global name
# is correctly scoped.
function Invoke-WithScriptWorkflowJsonMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock]$ScriptBlock,
        [object[]]$ArgumentList,
        [int]$TimeoutSeconds = 60
    )

    $mutexName = 'Global\MemLabs_ScriptWorkflowJson'
    $mutex = $null
    $owned = $false
    try {
        try { $mutex = New-Object System.Threading.Mutex($false, $mutexName) }
        catch { $mutex = $null }

        if ($mutex) {
            try { $owned = $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds)) }
            catch [System.Threading.AbandonedMutexException] {
                # A prior holder died without releasing; ownership transfers to
                # us and the wait is considered satisfied.
                $owned = $true
            }
            catch { $owned = $false }
        }

        # Run the update whether or not the mutex was acquired -- a failed/timed
        # out acquisition must never deadlock the deploy; worst case is the
        # (rare) unsynchronized write the mutex was meant to prevent.
        return (& $ScriptBlock @ArgumentList)
    }
    finally {
        if ($mutex) {
            if ($owned) { try { [void]$mutex.ReleaseMutex() } catch { } }
            try { $mutex.Dispose() } catch { }
        }
    }
}

function Write-ScriptWorkflowJsonAtomic {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Configuration,
        [Parameter(Mandatory)]
        [string]$ConfigurationFile,
        [int]$MaximumAttempts = 5,
        [int]$RetryMilliseconds = 200
    )

    $fullPath = [System.IO.Path]::GetFullPath($ConfigurationFile)
    $directory = [System.IO.Path]::GetDirectoryName($fullPath)
    if (-not [System.IO.Directory]::Exists($directory)) {
        throw "ScriptWorkflow directory does not exist: $directory"
    }

    $tempPath = Join-Path $directory (".$([System.IO.Path]::GetFileName($fullPath)).$([guid]::NewGuid().ToString('N')).tmp")
    $backupPath = "$tempPath.bak"
    try {
        $json = $Configuration | ConvertTo-Json -Depth 20 -ErrorAction Stop
        $json | Out-File -LiteralPath $tempPath -Encoding utf8 -ErrorAction Stop
        $null = Get-Content -LiteralPath $tempPath -Raw -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop

        $lastError = $null
        for ($attempt = 1; $attempt -le $MaximumAttempts; $attempt++) {
            try {
                if ([System.IO.File]::Exists($fullPath)) {
                    [System.IO.File]::Replace($tempPath, $fullPath, $backupPath)
                }
                else {
                    [System.IO.File]::Move($tempPath, $fullPath)
                }
                return
            }
            catch {
                $lastError = $_
                if ($attempt -lt $MaximumAttempts) {
                    Start-Sleep -Milliseconds ($RetryMilliseconds * $attempt)
                }
            }
        }

        throw "Could not atomically persist ScriptWorkflow state to '$fullPath' after $MaximumAttempts attempts: $($lastError.Exception.Message)"
    }
    finally {
        if ([System.IO.File]::Exists($tempPath)) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
        if ([System.IO.File]::Exists($backupPath)) {
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Write-ScriptWorkflowFailureReceipt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$RunId,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Message,
        [string]$Root = 'C:\staging\DSC'
    )

    $expected = (Get-Content -LiteralPath (Join-Path $Root 'ScriptWorkflow.expected.runid') -Raw -ErrorAction Stop).Trim()
    if (-not $RunId.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Cannot publish failure for superseded ScriptWorkflow RunId '$RunId' (expected '$expected')."
    }
    $detail = ($Message -replace '\s+', ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($detail)) { throw 'ScriptWorkflow failure message must not be empty.' }
    if ($detail.Length -gt 4000) { $detail = $detail.Substring(0, 4000) }
    $receipt = [ordered]@{
        SchemaVersion = 1
        RunId = $RunId
        Status = 'Failed'
        Message = $detail
        FailedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    Write-ScriptWorkflowJsonAtomic -Configuration $receipt -ConfigurationFile (Join-Path $Root 'ScriptWorkflow.failed.json')
}

function Assert-ScriptWorkflowDependencyCanContinue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$MachineName,
        [Parameter(Mandatory)][string]$Root
    )

    $expectedPath = Join-Path $Root 'ScriptWorkflow.expected.runid'
    $failedPath = Join-Path $Root 'ScriptWorkflow.failed.json'
    if (-not (Test-Path -LiteralPath $expectedPath -PathType Leaf -ErrorAction Stop)) { return }
    if (-not (Test-Path -LiteralPath $failedPath -PathType Leaf -ErrorAction Stop)) { return }
    $expected = (Get-Content -LiteralPath $expectedPath -Raw -ErrorAction Stop).Trim()
    if ([string]::IsNullOrWhiteSpace($expected)) {
        throw "Cannot verify workflow dependency '$MachineName': '$expectedPath' is empty while a failure receipt exists."
    }
    $failure = Get-Content -LiteralPath $failedPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ($failure.RunId -isnot [string] -or [string]::IsNullOrWhiteSpace($failure.RunId)) {
        throw "Invalid ScriptWorkflow failure RunId for dependency '$MachineName' in '$failedPath'."
    }
    if (-not $expected.Equals($failure.RunId, [StringComparison]::OrdinalIgnoreCase)) { return }
    if ($failure.SchemaVersion -ne 1 -or $failure.Status -cne 'Failed' -or
        $failure.Message -isnot [string] -or [string]::IsNullOrWhiteSpace($failure.Message)) {
        throw "Invalid ScriptWorkflow failure receipt for dependency '$MachineName' in '$failedPath'."
    }
    throw "Workflow dependency '$MachineName' failed for current RunId '$expected': $($failure.Message). Evidence: $failedPath"
}

function Read-ScriptWorkflowData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ConfigurationFile,
        [string[]]$RequiredSteps = @(),
        [int]$MaximumAttempts = 5,
        [int]$RetryMilliseconds = 500
    )

    $lastError = $null
    for ($attempt = 1; $attempt -le $MaximumAttempts; $attempt++) {
        try {
            $raw = Get-Content -LiteralPath $ConfigurationFile -Raw -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace($raw)) {
                throw "file is empty"
            }
            $configuration = $raw | ConvertFrom-Json -ErrorAction Stop
            foreach ($step in $RequiredSteps) {
                if ($configuration.PSObject.Properties.Name -notcontains $step) {
                    throw "required step '$step' is absent"
                }
            }
            return $configuration
        }
        catch {
            $lastError = $_
            if ($attempt -lt $MaximumAttempts) {
                Write-DscStatus "[ScriptWorkflow] Read attempt $attempt/$MaximumAttempts failed for '$ConfigurationFile': $($_.Exception.Message). Retrying." -NoStatus
                Start-Sleep -Milliseconds ($RetryMilliseconds * $attempt)
            }
        }
    }

    throw "Could not read valid ScriptWorkflow state from '$ConfigurationFile' after $MaximumAttempts attempts: $($lastError.Exception.Message)"
}

# Atomically update one step's fields in ScriptWorkflow.json under the mutex.
# This is the safe replacement for the scattered
#   $c = Get-Content $ConfigurationFile | ConvertFrom-Json
#   $c.<Step>.Status = '...'; $c | ConvertTo-Json | Out-File $ConfigurationFile
# read-modify-write blocks. Returns the refreshed configuration object so the
# caller can keep using $Configuration with no stale-state surprises.
function Set-ScriptWorkflowStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ConfigurationFile,
        [Parameter(Mandatory)]
        [string]$Step,
        [string]$Status,
        [switch]$StampStartTime,
        [switch]$StampEndTime,
        [switch]$ClearEndTime
    )

    $now = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $hasStatus = $PSBoundParameters.ContainsKey('Status')

    return (Invoke-WithScriptWorkflowJsonMutex -ArgumentList $ConfigurationFile, $Step, $Status, $hasStatus, ([bool]$StampStartTime), ([bool]$StampEndTime), ([bool]$ClearEndTime), $now -ScriptBlock {
            param($file, $step, $status, $hasStatus, $stampStart, $stampEnd, $clearEnd, $now)

            $cfg = Get-Content -Path $file -Raw | ConvertFrom-Json
            if (-not $cfg.$step) {
                $cfg | Add-Member -MemberType NoteProperty -Name $step -Value ([pscustomobject]@{ Status = 'NotStart'; StartTime = ''; EndTime = '' }) -Force
            }
            if ($hasStatus) { $cfg.$step.Status = $status }
            if ($stampStart) { $cfg.$step.StartTime = $now }
            if ($stampEnd) { $cfg.$step.EndTime = $now }
            elseif ($clearEnd) { $cfg.$step.EndTime = '' }
            Write-ScriptWorkflowJsonAtomic -Configuration $cfg -ConfigurationFile $file
            return $cfg
        })
}

function Reset-CMSiteProviderConnection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SiteCode,
        [Parameter(Mandatory)]
        [string]$ProviderFqdn
    )

    try {
        Set-Location "$($env:SystemDrive)\"
        if (Get-PSDrive -Name $SiteCode -ErrorAction SilentlyContinue) {
            Remove-PSDrive -Name $SiteCode -Force -ErrorAction Stop
        }
        $null = New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $ProviderFqdn `
            -Scope Global -ErrorAction Stop
        Set-Location "$($SiteCode):\" -ErrorAction Stop
        if ((Get-Location).Drive.Name -ne $SiteCode) {
            throw "current drive is '$((Get-Location).Drive.Name)', not '$SiteCode'"
        }
        return [pscustomobject]@{ Succeeded = $true; Error = '' }
    }
    catch {
        return [pscustomobject]@{ Succeeded = $false; Error = $_.Exception.Message }
    }
}

function Get-SecondarySiteInstallMonitorSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SecondarySiteCode,
        [Parameter(Mandatory)]
        [string]$ProviderFqdn,
        [Parameter(Mandatory)]
        [string]$ProviderNamespacePath
    )

    try {
        $siteStatus = Get-CMSite -SiteCode $SecondarySiteCode -ErrorAction Stop
    }
    catch {
        throw "Get-CMSite failed for secondary site '$SecondarySiteCode': $($_.Exception.Message)"
    }
    if (-not $siteStatus) {
        throw "Get-CMSite returned no row for secondary site '$SecondarySiteCode'"
    }

    $statusHistory = @()
    if ([int]$siteStatus.Status -eq 2) {
        try {
            $statusHistory = @(Get-WmiObject -ComputerName $ProviderFqdn -Namespace $ProviderNamespacePath `
                    -Class SMS_SecondarySiteStatus -Filter "SiteCode = '$SecondarySiteCode'" -ErrorAction Stop |
                    Sort-Object MessageTime)
        }
        catch {
            throw "SMS_SecondarySiteStatus query failed for secondary site '$SecondarySiteCode': $($_.Exception.Message)"
        }
    }

    return [pscustomobject]@{
        SiteStatus    = $siteStatus
        StatusHistory = @($statusHistory)
    }
}

function Test-SecondarySiteReplicationActive {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$ReplicationStatus
    )

    return $null -ne $ReplicationStatus -and
        [int]$ReplicationStatus.LinkStatus -eq 2 -and
        [int]$ReplicationStatus.Site1ToSite2GlobalState -eq 2 -and
        [int]$ReplicationStatus.Site2ToSite1GlobalState -eq 2
}

function Test-DrsLinkHealthyViaSql {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SqlDataSource,
        [Parameter(Mandatory)]
        [string]$DatabaseName,
        [Parameter(Mandatory)]
        [string]$ParentSiteCode,
        [Parameter(Mandatory)]
        [string]$ChildSiteCode
    )

    $result = [pscustomobject]@{
        Healthy       = $false
        ParentStatus  = $null
        ChildStatus   = $null
        NegativeSends = $null
        Error         = $null
    }
    $connection = $null
    try {
        $connectionString = "Data Source=$SqlDataSource;Initial Catalog=$DatabaseName;Integrated Security=True;Connect Timeout=15;Encrypt=False;TrustServerCertificate=True"
        $connection = New-Object System.Data.SqlClient.SqlConnection $connectionString
        $connection.Open()

        $siteCommand = $connection.CreateCommand()
        $siteCommand.CommandText = 'SELECT SiteCode, SiteStatus FROM ServerData WHERE SiteCode IN (@parent, @child)'
        $siteCommand.CommandTimeout = 30
        [void]$siteCommand.Parameters.AddWithValue('@parent', $ParentSiteCode)
        [void]$siteCommand.Parameters.AddWithValue('@child', $ChildSiteCode)
        $reader = $siteCommand.ExecuteReader()
        try {
            while ($reader.Read()) {
                $siteCode = [string]$reader['SiteCode']
                $siteStatus = [int]$reader['SiteStatus']
                if ($siteCode -eq $ParentSiteCode) { $result.ParentStatus = $siteStatus }
                elseif ($siteCode -eq $ChildSiteCode) { $result.ChildStatus = $siteStatus }
            }
        }
        finally {
            $reader.Close()
        }

        $sendCommand = $connection.CreateCommand()
        $sendCommand.CommandText = 'SELECT COUNT(*) FROM DRS_MessageActivity_Send WHERE SiteCode = @child AND LastSendResult < 0'
        $sendCommand.CommandTimeout = 30
        [void]$sendCommand.Parameters.AddWithValue('@child', $ChildSiteCode)
        $result.NegativeSends = [int]$sendCommand.ExecuteScalar()

        $activeStatuses = @(125, 225)
        $result.Healthy = $result.ParentStatus -in $activeStatuses -and
            $result.ChildStatus -in $activeStatuses -and
            $result.NegativeSends -eq 0
    }
    catch {
        $result.Error = $_.Exception.Message
    }
    finally {
        if ($connection) { $connection.Dispose() }
    }

    return $result
}

function Receive-SecondarySiteInstallJobResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.Job]$Job,
        [int]$TimeoutSeconds = 6 * 60 * 60
    )

    if (-not (Wait-Job -Job $Job -Timeout $TimeoutSeconds)) {
        Stop-Job -Job $Job -ErrorAction SilentlyContinue
        return [pscustomobject]@{
            Succeeded = $false
            State     = "$($Job.State)"
            Reason    = "job did not finish within $TimeoutSeconds seconds and was stopped"
            Marker    = $null
        }
    }

    $receiveErrors = @()
    $jobOutput = @(Receive-Job -Job $Job -ErrorAction SilentlyContinue -ErrorVariable receiveErrors)
    $resultMarker = @($jobOutput | Where-Object {
            $_ -and $_.PSObject.Properties['MemLabsSecondaryInstallResult'] -and
            $_.MemLabsSecondaryInstallResult -eq $true
        } | Select-Object -Last 1)
    $resultMarker = if ($resultMarker.Count -gt 0) { $resultMarker[0] } else { $null }

    $succeeded = "$($Job.State)" -eq 'Completed' -and
        $resultMarker -and $resultMarker.Succeeded -eq $true
    $reasonParts = New-Object System.Collections.Generic.List[string]
    if ("$($Job.State)" -ne 'Completed') {
        $reasonParts.Add("job state is $($Job.State)")
        $stateReason = $Job.JobStateInfo.Reason
        if (-not $stateReason -and $Job.ChildJobs.Count -gt 0) {
            $stateReason = $Job.ChildJobs[0].JobStateInfo.Reason
        }
        if ($stateReason) { $reasonParts.Add("$($stateReason.Message)") }
    }
    if (-not $resultMarker) {
        $reasonParts.Add('the job did not return its completion marker')
    }
    elseif ($resultMarker.Succeeded -ne $true) {
        $markerReason = "the secondary was not verified ready"
        if ($resultMarker.LastStep) { $markerReason += " (last step $($resultMarker.LastStep))" }
        if ($resultMarker.LastStatus) { $markerReason += ": $($resultMarker.LastStatus)" }
        $reasonParts.Add($markerReason)
    }
    foreach ($receiveError in @($receiveErrors)) {
        $message = "$($receiveError.Exception.Message)"
        if ($message -and -not $reasonParts.Contains($message)) { $reasonParts.Add($message) }
    }

    return [pscustomobject]@{
        Succeeded = [bool]$succeeded
        State     = "$($Job.State)"
        Reason    = ($reasonParts -join '; ')
        Marker    = $resultMarker
    }
}

# Launch InstallPassiveSiteServer.ps1 in a BACKGROUND JOB so the passive-site
# install overlaps the rest of the site server's single workflow thread -- the
# secondary-site install when there is one, otherwise InstallRoles /
# ConfigureMPReplica / ConfigureCMProxy / InstallBoundaryGroups. Measured on a
# child primary: secondary ~1h08 + passive ~56m ran strictly back-to-back, so the
# passive was pure serial tail on the Phase 8 critical path; overlapping removes
# ~the shorter one. Same shape without a secondary: 2026-08-22 CS6-PS1SITE ran
# InstallBoundaryGroups 864s and then passive 971s back-to-back.
#
# Runspace isolation is what makes this safe: the job's Set-CMSiteProvider imports
# its OWN ConfigurationManager module + CMSite PSDrive (scope = the JOB's global),
# so it never touches the main thread's CM drive. The job runs the passive script
# with -SkipStatusFileUpdate, so it NEVER writes ScriptWorkflow.json -- the main
# thread owns the InstallPassive status (Running stamped here before launch;
# Completed stamped after the join, gated on the role actually being present).
# That leaves the main thread as the SOLE writer of the file for the whole overlap
# window, so there is no concurrent-writer race with InstallRoles / BoundaryGroups.
# Dot-sources ScriptFunctions.ps1 for Write-DscStatus / CM helpers, matching the
# existing InstallProvider background-job pattern. Returns the job, or $null when
# the passive is already installed (caller falls back to the inline path).
function Start-ParallelPassiveJob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ConfigFilePath,
        [Parameter(Mandatory)][string]$LogPath,
        [Parameter(Mandatory)][string]$ScriptRoot,
        [Parameter(Mandatory)][string]$ConfigurationFile
    )

    # Already installed (re-run / -StartPhase)? Don't launch a job; let the caller
    # fall through to the inline path which logs the skip.
    try {
        $cfg = Get-Content -Path $ConfigurationFile -Raw | ConvertFrom-Json
        if ($cfg.InstallPassive -and $cfg.InstallPassive.Status -eq 'Completed') {
            return $null
        }
    }
    catch { }

    # Stamp Running now (single-threaded, before the overlapped work starts).
    $null = Set-ScriptWorkflowStep -ConfigurationFile $ConfigurationFile -Step 'InstallPassive' -Status 'Running' -StampStartTime

    Write-DscStatus "Parallel passive: launching InstallPassiveSiteServer.ps1 in a background job to overlap the rest of the Phase 8 workflow."
    $passiveJobHandle = Start-Job -Name "InstallPassive" -ScriptBlock {
        param($jobConfigFilePath, $jobLogPath, $jobScriptRoot)
        . (Join-Path -Path $jobScriptRoot -ChildPath "ScriptFunctions.ps1")
        Set-Location $jobLogPath
        & (Join-Path -Path $jobScriptRoot -ChildPath "InstallPassiveSiteServer.ps1") -ConfigFilePath $jobConfigFilePath -LogPath $jobLogPath -SkipStatusFileUpdate
    } -ArgumentList $ConfigFilePath, $LogPath, $ScriptRoot

    # In parallel mode the script runs under Start-Job, not Invoke-DotSource, so it
    # emits no START/END elapsed pair. The join reads this to report what the
    # overlap actually hid.
    try { Add-Member -InputObject $passiveJobHandle -NotePropertyName 'MemlabsStartedAt' -NotePropertyValue (Get-Date) -Force } catch {}
    return $passiveJobHandle
}

function Write-DscStatusSetup {
    $StatusPrefix = "Setting up ConfigMgr. See ConfigMgrSetup.log"
    $StatusPrefix | Out-File $global:StatusFile -Force
    start-sleep -seconds 5
    $StatusPrefix | Write-StatusLogEntry -Component 'Write-DscStatusSetup'
}

function Write-DscStatus {
    # -Warning must stay DECLARED: this is a simple function, so an undeclared switch is
    # silently collected into $args instead of erroring, and every caller that passed it
    # had its warning written as Informational.
    param($status, [switch]$NoLog, [switch]$NoStatus, [int]$RetrySeconds, [switch]$Failure, [switch]$Warning, [string]$MachineName)

    $RemoteStatusFile = $null
    if ($MachineName -and ($MachineName -ne $Env:ComputerName)) {
        $RemoteStatusFile = "FileSystem::\\$($MachineName)\c$\staging\DSC\DSC_Status.txt"
    }

    if ($RetrySeconds) {
        $status = "$status; checking again in $RetrySeconds seconds"
    }

    if ($Failure.IsPresent) {
        $global:MemLabsFailureSequence = [int]$global:MemLabsFailureSequence + 1
        $global:MemLabsLastFailureStatus = "$status"
        # Add prefix that host job can use to acknowledge failure
        $status = "JOBFAILURE: $status"
    }

    if ($script:MemLabsCoverageProgressPath -and $script:MemLabsCoverageProgressState) {
        Set-MemLabsClientPackageProgress -Message "$status"
    }

    if (-not $NoStatus.IsPresent) {
        $StatusPrefix = "Setting up ConfigMgr."
        try {
            if ($RemoteStatusFile) {
                $contents = Get-Content $RemoteStatusFile
                if ($contents -and $contents.EndsWith("Complete!")) {
                    #Remote Contents end with Complete!.  Write to local file to prevent overwriting this event.
                    "$StatusPrefix Status: $status" | Out-File $global:StatusFile -Force
                }
                else {
                    #Remote Contents Are fine to overwrite
                    "$StatusPrefix [$($Env:ComputerName)]: $status" | Out-File -FilePath $RemoteStatusFile -Force
                }
            }
            else {
                #Write Status Locally, since RemoteStatusFile was not set.
                "$StatusPrefix Status: $status" | Out-File $global:StatusFile -Force
            }

        }
        catch {
            if ($RemoteStatusFile) {
                #If we are writing remote, and we had an exception.. Log the Status Locally
                "Exception: $_ $StatusPrefix Status: $status" | Out-File $global:StatusFile -Force
            }
        }
    }

    if (-not $NoLog.IsPresent) {
        $logType = if ($Failure.IsPresent) { 3 } elseif ($Warning.IsPresent) { 2 } else { 1 }
        $status | Write-StatusLogEntry -Component 'Write-DscStatus' -Type $logType
    }

    write-host $Status
    if ($Failure.IsPresent) {
        # Add a sleep so host VM has had time to poll for this entry
        Start-Sleep -Seconds 10
    }
}

function Invoke-CMSetupPrereqDownload {
    # Runs Setupdl.exe (/NOUI) to populate the ConfigMgr prerequisite redist
    # folder. Idempotent: setupdl only (re)downloads missing files and we
    # require two consecutive "Setup downloader ... FINISHED" passes before
    # declaring success.
    #
    # Single-sourced so the real Phase 8 InstallAndUpdateSCCM path AND the
    # Phase 3 "ScriptWorkflow Download" pre-warm (ScriptWorkflow.ps1
    # -DownloadOnly) run the EXACT same robust loop: per-attempt 30-min hard
    # cap, 5-min log-stall early-kill, 90s fast-kill on a known-bad wedge
    # marker, and straggler-process cleanup.
    #
    # Returns $true on success, $false after $MaxTries failed attempts. The
    # caller owns any state-file / status bookkeeping on failure.
    param(
        [Parameter(Mandatory)] [string] $CMSetupDL,
        [Parameter(Mandatory)] [string] $CMRedist,
        [Parameter(Mandatory)] [string] $CMLog,
        [int] $MaxTries = 20
    )

    $success = 0
    $fail = 0
    $redistPurged = 0

    # --- Single-instance guard -------------------------------------------------
    # Only ONE setupdl download may run against $CMRedist at a time. Two setupdl.exe
    # processes writing the same redist folder corrupt each other's partial files --
    # a source of the deterministic "Manifest verification failed" wedge. A system
    # mutex serializes callers (Phase 3 pre-warm vs Phase 8 vs a DSC re-apply); we
    # also kill any stray setupdl.exe immediately before each launch below.
    $setupdlMutex = $null; $haveSetupdlMutex = $false
    try { $setupdlMutex = New-Object System.Threading.Mutex($false, 'Global\MemLabs_CMSetupPrereqDownload') } catch { $setupdlMutex = $null }
    if ($setupdlMutex) {
        try { $haveSetupdlMutex = $setupdlMutex.WaitOne([TimeSpan]::FromMinutes(90)) }
        catch [System.Threading.AbandonedMutexException] { $haveSetupdlMutex = $true }  # prior holder died; we own it now
        if (-not $haveSetupdlMutex) { Write-DscStatus "CM pre-req download: could not acquire the setupdl lock within 90 min; proceeding best-effort." }
    }

    try {

    # Per-attempt timeout for setupdl.exe. Historically we called
    # Start-Process -Wait with no cap; if setupdl wedged on a single CDN
    # fetch we'd hang for hours with no progress in the DSC status stream.
    # Now we cap each attempt at $setupDlTimeoutSec, surface the tail of
    # ConfigMgrSetup.log every $setupDlPollSec while it runs, and kill+retry
    # if the cap is hit.
    $setupDlTimeoutSec = 1800   # 30 min hard cap per attempt
    $setupDlStallSec = 300      # kill early if log hasn't advanced for 5 min
    $setupDlFastKillSec = 90    # kill in 90s if log is parked on a known-bad marker
    $setupDlPollSec = 30        # status cadence while running
    $lastReportedTail = ''

    # Log lines that immediately precede a known setupdl hang. When the log
    # is parked on one of these AND stops advancing, we don't need to wait
    # the full $setupDlStallSec -- kill quickly and let the retry path
    # re-launch. Pattern is matched case-insensitively as a substring of the
    # latest log line.
    $setupDlBadMarkers = @(
        # MSODBCSQL18 download wedge (observed on CS2-CS1SITE 05/25).
        # setupdl probes for the driver, finds it missing ("Error = 2"),
        # then hangs on the Microsoft CDN fetch.
        'MSODBCSQL18'
    )

    # We require 2 success entries in a row
    while ($success -le 1) {

        # Single-instance: kill any stray setupdl.exe (a leftover pre-warm, a prior
        # killed attempt, or a racing caller) so OURS is the only one writing the
        # redist folder / setup log this pass.
        Get-Process -Name 'setupdl' -ErrorAction SilentlyContinue | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }

        # Remember the setup-log size before this attempt so the failure handler can
        # inspect ONLY the lines this attempt writes (offset-based slice), and a
        # stale failure line from an earlier attempt can't re-trigger a purge.
        $logPosBefore = 0
        try { if (Test-Path $CMLog) { $logPosBefore = (Get-Item $CMLog -ErrorAction SilentlyContinue).Length } } catch { }

        # Start Setupdl.exe asynchronously so we can poll its log for progress
        # and enforce a per-attempt timeout. Do not append /ProxyUri here:
        # setupdl source makes any explicit proxy argument select EasyUpdate
        # mode, whose manifest validation also requires the update-specific
        # /RedistVersion (and normally /RedistUrl + /LnManifestUrl) supplied by
        # DmpDownloader. Baseline setup's supported path is normal mode, where
        # setupdl calls WinHttpGetIEProxyConfigForCurrentUser; Phase 2 writes
        # that LocalSystem connection blob before applying the direct-egress
        # deny ACL.
        $dlProc = Start-Process -Filepath ($CMSetupDL) -ArgumentList ('/NOUI ' + $CMRedist) -PassThru
        $dlStart = Get-Date
        $lastLogAdvanceAt = Get-Date
        $dlTimedOut = $false
        $dlStalled = $false
        while (-not $dlProc.HasExited) {
            Start-Sleep -Seconds $setupDlPollSec
            $elapsedSec = [int]((Get-Date) - $dlStart).TotalSeconds
            $stalledSec = [int]((Get-Date) - $lastLogAdvanceAt).TotalSeconds

            # Tail the setup log and surface the latest activity so the
            # operator can see whether setupdl is making progress or stuck on
            # a specific file.
            $tail = $null
            try { $tail = Get-Content -Path $CMLog -Tail 1 -ErrorAction SilentlyContinue } catch { }
            if ($tail -and $tail -ne $lastReportedTail) {
                $lastReportedTail = $tail
                $lastLogAdvanceAt = Get-Date
                $stalledSec = 0
                Write-DscStatus ("Pre-Req download in progress ({0}s elapsed): {1}" -f $elapsedSec, $tail.Trim())
            }
            elseif ($tail) {
                Write-DscStatus ("Pre-Req download still running ({0}s elapsed, no new log activity for {1}s): {2}" -f $elapsedSec, $stalledSec, $tail.Trim())
            }
            else {
                Write-DscStatus ("Pre-Req download still running ({0}s elapsed; setup log not yet readable)" -f $elapsedSec)
            }

            # Early-kill: if the setup log has been completely silent for
            # $setupDlStallSec, setupdl is wedged on a single fetch (CDN
            # stall, TLS hang, etc.). Kill now rather than waiting the full
            # 30-min hard cap; the outer retry will relaunch and setupdl is
            # idempotent (only re-downloads missing files). Faster-kill: if
            # the latest log line matches a known-bad wedge marker (e.g.
            # MSODBCSQL18 download), use the shorter $setupDlFastKillSec
            # threshold so we recover in ~90s instead of 5 min.
            $matchedBadMarker = $null
            if ($tail) {
                foreach ($marker in $setupDlBadMarkers) {
                    if ($tail -match [Regex]::Escape($marker)) { $matchedBadMarker = $marker; break }
                }
            }
            $effectiveStallLimit = if ($matchedBadMarker) { $setupDlFastKillSec } else { $setupDlStallSec }

            if ($stalledSec -ge $effectiveStallLimit) {
                $dlStalled = $true
                if ($matchedBadMarker) {
                    Write-DscStatus ("Pre-Req download parked on known-bad marker '{0}' for {1}s (fast-kill threshold {2}s); killing setupdl.exe (PID {3}) and retrying" -f $matchedBadMarker, $stalledSec, $effectiveStallLimit, $dlProc.Id)
                }
                else {
                    Write-DscStatus ("Pre-Req download log stalled for {0}s (threshold {1}s); killing setupdl.exe (PID {2}) and retrying" -f $stalledSec, $effectiveStallLimit, $dlProc.Id)
                }
                try { Stop-Process -Id $dlProc.Id -Force -ErrorAction SilentlyContinue } catch { }
                Get-Process -Name 'setupdl' -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $dlProc.Id } | ForEach-Object {
                    try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { }
                }
                break
            }

            if ($elapsedSec -ge $setupDlTimeoutSec) {
                $dlTimedOut = $true
                Write-DscStatus ("Pre-Req download exceeded {0}s; killing setupdl.exe (PID {1}) and retrying" -f $setupDlTimeoutSec, $dlProc.Id)
                try { Stop-Process -Id $dlProc.Id -Force -ErrorAction SilentlyContinue } catch { }
                # Also kill any straggler setupdl/Setupdl children spawned by the bootstrap copy
                Get-Process -Name 'setupdl' -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $dlProc.Id } | ForEach-Object {
                    try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { }
                }
                break
            }
        }

        # Just to make sure the log is flushed.
        start-sleep -seconds 5

        # Get the last line of the log. Assumption: No other components are writing to the log at this time.
        $LogLine = Get-Content -Path $CMLog -Tail 1

        if ($dlStalled) {
            $LogLine = "STALLED: setupdl log idle for $setupDlStallSec seconds. Last log line: $LogLine"
        }
        elseif ($dlTimedOut) {
            # Treat as a failed attempt and let the retry/fail counter logic below handle it.
            $LogLine = "TIMEOUT: setupdl exceeded $setupDlTimeoutSec seconds. Last log line: $LogLine"
        }

        # Check for success indicator.
        if (-not $dlTimedOut -and -not $dlStalled -and $LogLine -and $LogLine.Contains("INFO: Setup downloader") -and $LogLine.Contains("FINISHED")) {
            $success++
            Write-DscStatus "Pre-Req downloading complete Success Count $success out of 2."
        }
        else {
            # If we didn't find it, increment fail count, and bail after $MaxTries fails
            Clear-DnsClientCache -ErrorAction SilentlyContinue
            $success = 0
            $fail++

            # DETERMINISTIC-corruption recovery. setupdl is idempotent -- it never
            # re-downloads a file that already exists on disk -- so a stale or corrupt
            # file in $CMRedist (classically carried over from an OLDER CM build across
            # lab re-runs) fails hash/manifest verification IDENTICALLY on every retry,
            # burning all $MaxTries. When THIS attempt's setup-log slice shows a
            # manifest/hash failure, delete the prereq redist content so the next
            # setupdl re-fetches a clean, media-matching set. We inspect ONLY the log
            # written during this attempt (offset $logPosBefore) so a stale failure
            # line from an earlier attempt can't re-trigger a purge. Purge at most
            # twice: if a FRESH redist still fails verification it's a real media/CDN
            # problem, not staleness, so let the normal retry/fail path handle it.
            $attemptLog = ''
            try {
                if (Test-Path $CMLog) {
                    $fsChk = [System.IO.File]::Open($CMLog, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        if ($fsChk.Length -gt $logPosBefore) {
                            $fsChk.Seek($logPosBefore, [System.IO.SeekOrigin]::Begin) | Out-Null
                            $srChk = New-Object System.IO.StreamReader($fsChk)
                            $attemptLog = $srChk.ReadToEnd()
                            $srChk.Dispose()
                        }
                    }
                    finally { $fsChk.Dispose() }
                }
            }
            catch { }

            if ($attemptLog -match 'Manifest verification failed|File hash check failed' -and $redistPurged -lt 2) {
                Write-DscStatus "Pre-Req: manifest/hash verification FAILED -- deleting the prereq redist content under '$CMRedist' and re-downloading fresh (stale/corrupt files setupdl would otherwise never re-fetch)."
                try { Remove-Item -Path (Join-Path $CMRedist '*') -Recurse -Force -ErrorAction SilentlyContinue } catch { }
                $redistPurged++
                # A purge-and-refetch is a recovery, not a transient flake -- don't
                # let it consume the retry budget meant for network hiccups.
                $fail = [Math]::Max(0, $fail - 1)
            }

            if ($fail -ge $MaxTries) {
                Write-DscStatus "Pre-Req Downloading failed after $MaxTries tries. see $CMLog"
                return $false
            }
            Write-DscStatus "Pre-Req downloading Failed. Try $fail out of $MaxTries See $CMLog for progress"
            start-sleep -Seconds 30
        }
    }

    return $true
    }
    finally {
        if ($setupdlMutex) {
            if ($haveSetupdlMutex) { try { $setupdlMutex.ReleaseMutex() } catch { } }
            try { $setupdlMutex.Dispose() } catch { }
        }
    }
}

function Stop-CMSetupPrereqPrewarm {
    # Stop + unregister the Phase 3 "ScriptWorkflow Download" pre-warm task and
    # kill any setupdl.exe it left running, so the real Phase 8 download is the
    # only setupdl writing to the redist folder / ConfigMgrSetup.log. The
    # pre-warm only populates REdist (idempotent); whatever it finished persists
    # on disk and the Phase 8 download just verifies it fast.
    #
    # Task name MUST match the RegisterTaskScheduler instance in Phase3.ps1.
    $taskName = "ScriptWorkflow Download"
    try {
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        if ($task) {
            Write-DscStatus "Pre-warm task '$taskName' present (state=$($task.State)); stopping and unregistering before Phase 8 download."
            if ($task.State -eq 'Running') {
                Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            }
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
    catch {
        Write-DscStatus "Pre-warm task cleanup warning: $($_.Exception.Message)"
    }

    # Kill any setupdl.exe left running by the pre-warm (or a prior attempt) so
    # it can't race the Phase 8 download against the same REdist / log.
    try {
        $procs = @(Get-Process -Name 'setupdl' -ErrorAction SilentlyContinue)
        if ($procs.Count -gt 0) {
            Write-DscStatus "Killing $($procs.Count) orphaned setupdl.exe process(es) before Phase 8 download."
            $procs | ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { } }
            Start-Sleep -Seconds 3
        }
    }
    catch { }
}

function Get-VmSqlConnectionTarget {
    # The one place that turns a deployConfig VM into a SQL "Data Source" / -ServerInstance
    # string. A DEFAULT instance on a non-default port is the case that keeps being missed:
    # it has no instance name to hang the port on, so omitting the port aims the connection
    # at 1433 -- which is not listening, because ChangeSqlInstancePort moves IPAll\TcpPort.
    # CT3-CS1SQL (MSSQLSERVER on 5422) failed an 83-minute Phase 8 that way; 13 of 62 lab
    # configs use a non-1433 port, so this is the normal case, not an edge case.
    param(
        [Parameter(Mandatory)]$SiteVm,
        [Parameter(Mandatory)]$DeployConfig,
        [Parameter(Mandatory)][string]$DomainFullName
    )

    $sqlVmName = if ($SiteVm.remoteSQLVM) { "$($SiteVm.remoteSQLVM)" } else { "$($SiteVm.vmName)" }
    $sqlVm = $DeployConfig.virtualMachines | Where-Object { $_.vmName -eq $sqlVmName } | Select-Object -First 1
    $sqlServer = $sqlVmName
    $sqlInstance = if ($sqlVm) { "$($sqlVm.sqlInstanceName)" } else { '' }
    $sqlPort = if ($sqlVm -and $sqlVm.sqlPort) { $sqlVm.sqlPort } else { $null }

    if ($sqlVm -and $sqlVm.AlwaysOnListenerName) {
        $sqlServer = "$($sqlVm.AlwaysOnListenerName)"
        $sqlInstance = ''
        # The listener has its own port; a node's sqlPort does not reach it.
        $sqlPort = if ($sqlVm.thisParams -and $sqlVm.thisParams.SQLAO -and $sqlVm.thisParams.SQLAO.SQLAOPort) { $sqlVm.thisParams.SQLAO.SQLAOPort } else { $null }
    }

    $target = if ($sqlServer -like '*.*') { $sqlServer } else { "$sqlServer.$DomainFullName" }
    if ($sqlInstance -and $sqlInstance -ine 'MSSQLSERVER') { $target = "$target\$sqlInstance" }
    if ($sqlPort -and "$sqlPort" -ne '1433') { $target = "$target,$sqlPort" }
    return $target
}

function Initialize-CMConsoleAssemblyResolver {
    param([Parameter(Mandatory = $true)][string]$ModulePath)

    if ($PSVersionTable.PSEdition -ne 'Desktop') { return }

    $consoleDirectory = Split-Path -Parent $ModulePath
    $configurationPath = Join-Path $consoleDirectory 'Microsoft.ConfigurationManagement.exe.config'
    if (-not (Test-Path -LiteralPath $configurationPath -PathType Leaf)) {
        Write-DscStatus "ConfigMgr console binding policy not found at '$configurationPath'; retaining normal CLR assembly resolution." -NoStatus -Warning
        return
    }

    # CLR callbacks can run without a PowerShell runspace.
    if (-not ('MemLabs.ConfigMgrConsoleAssemblyResolver' -as [type])) {
        Add-Type -ReferencedAssemblies 'System.dll', 'System.Xml.dll' -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Xml;

namespace MemLabs {
    public static class ConfigMgrConsoleAssemblyResolver {
        private sealed class Redirect {
            public string Name, Token, Culture, Directory, FilePath;
            public Version Minimum, Maximum, Target;

            public bool SameIdentity(AssemblyName identity) {
                return String.Equals(Name, identity.Name, StringComparison.OrdinalIgnoreCase)
                    && String.Equals(Token, PublicKeyToken(identity), StringComparison.OrdinalIgnoreCase)
                    && String.Equals(Culture, NormalizeCulture(identity.CultureName), StringComparison.OrdinalIgnoreCase);
            }
        }

        private static readonly object Gate = new object();
        private static readonly Dictionary<string, List<Redirect>> Policies =
            new Dictionary<string, List<Redirect>>(StringComparer.OrdinalIgnoreCase);
        private static bool registered;

        private static string PublicKeyToken(AssemblyName identity) {
            byte[] token = identity.GetPublicKeyToken();
            return token == null ? "" : BitConverter.ToString(token).Replace("-", "").ToLowerInvariant();
        }

        private static string NormalizeCulture(string culture) {
            return String.IsNullOrEmpty(culture) || culture == "neutral" ? "" : culture;
        }

        private static string Attribute(XmlNode node, string name, string fallback) {
            XmlAttribute value = node.Attributes[name];
            if (value != null) return value.Value;
            if (fallback != null) return fallback;
            throw new FormatException("Missing '" + name + "' in ConfigMgr console binding policy.");
        }

        public static int Register(string directory, string configurationPath) {
            string root = Path.GetFullPath(directory).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
            var document = new XmlDocument();
            var settings = new XmlReaderSettings { DtdProcessing = DtdProcessing.Prohibit, XmlResolver = null };
            using (XmlReader reader = XmlReader.Create(configurationPath, settings)) {
                document.Load(reader);
            }
            var namespaces = new XmlNamespaceManager(document.NameTable);
            namespaces.AddNamespace("asm", "urn:schemas-microsoft-com:asm.v1");
            var redirects = new List<Redirect>();
            foreach (XmlNode entry in document.SelectNodes(
                    "/configuration/runtime/asm:assemblyBinding/asm:dependentAssembly[asm:bindingRedirect]", namespaces)) {
                XmlNode identity = entry.SelectSingleNode("asm:assemblyIdentity", namespaces);
                XmlNode binding = entry.SelectSingleNode("asm:bindingRedirect", namespaces);
                if (identity == null) throw new FormatException("Missing assemblyIdentity in ConfigMgr console binding policy.");
                string name = Attribute(identity, "name", null);
                if (name.Length == 0 || name != Path.GetFileName(name)) {
                    throw new FormatException("Invalid assembly name in ConfigMgr console binding policy: " + name);
                }
                string[] range = Attribute(binding, "oldVersion", null).Split('-');
                if (range.Length < 1 || range.Length > 2) {
                    throw new FormatException("Invalid version range in ConfigMgr console binding policy: " + name);
                }
                var redirect = new Redirect {
                    Name = name,
                    Token = Attribute(identity, "publicKeyToken", "").Replace("null", "").ToLowerInvariant(),
                    Culture = NormalizeCulture(Attribute(identity, "culture", "")),
                    Minimum = new Version(range[0]),
                    Maximum = new Version(range[range.Length - 1]),
                    Target = new Version(Attribute(binding, "newVersion", null)),
                    Directory = root,
                    FilePath = Path.Combine(root, name + ".dll")
                };
                if (redirect.Minimum.CompareTo(redirect.Maximum) > 0) {
                    throw new FormatException("Reversed version range in ConfigMgr console binding policy: " + name);
                }
                redirects.Add(redirect);
            }
            lock (Gate) {
                Policies[root] = redirects;
                if (!registered) {
                    AppDomain.CurrentDomain.AssemblyResolve += Resolve;
                    registered = true;
                }
            }
            return redirects.Count;
        }

        private static void AddOrigin(List<string> origins, Assembly assembly) {
            if (assembly != null && !assembly.IsDynamic && !String.IsNullOrEmpty(assembly.Location)) {
                origins.Add(Path.GetFullPath(assembly.Location));
            }
        }

        private static List<string> RequestOrigins(Assembly requester) {
            var origins = new List<string>();
            if (requester != null) {
                AddOrigin(origins, requester);
            } else {
                // PowerShell can reissue a bind without RequestingAssembly; require a console call frame.
                foreach (StackFrame frame in new StackTrace().GetFrames() ?? new StackFrame[0]) {
                    MethodBase method = frame.GetMethod();
                    if (method != null) AddOrigin(origins, method.Module.Assembly);
                }
            }
            return origins;
        }

        private static Assembly Resolve(object sender, ResolveEventArgs args) {
            var requested = new AssemblyName(args.Name);
            var candidates = new List<Redirect>();
            lock (Gate) {
                foreach (var policy in Policies) {
                    foreach (Redirect redirect in policy.Value) {
                        if (redirect.SameIdentity(requested) && requested.Version != null
                                && requested.Version.CompareTo(redirect.Minimum) >= 0
                                && requested.Version.CompareTo(redirect.Maximum) <= 0) {
                            candidates.Add(redirect);
                        }
                    }
                }
            }
            if (candidates.Count == 0) return null;
            Redirect match = null;
            List<string> origins = RequestOrigins(args.RequestingAssembly);
            foreach (Redirect redirect in candidates) {
                foreach (string origin in origins) {
                    if (origin.StartsWith(redirect.Directory, StringComparison.OrdinalIgnoreCase)) {
                        match = redirect;
                        break;
                    }
                }
                if (match != null) break;
            }
            if (match == null) return null;
            if (!File.Exists(match.FilePath)) {
                throw new FileNotFoundException("ConfigMgr console binding redirect target is missing: "
                    + match.Name + ", Version=" + match.Target, match.FilePath);
            }
            AssemblyName target = AssemblyName.GetAssemblyName(match.FilePath);
            if (!match.SameIdentity(target) || !match.Target.Equals(target.Version)) {
                throw new FileLoadException("ConfigMgr console binding redirect target identity mismatch. Expected "
                    + match.Name + ", Version=" + match.Target + "; found " + target.FullName, match.FilePath);
            }
            return Assembly.LoadFrom(match.FilePath);
        }
    }
}
'@
    }

    $redirectCount = [MemLabs.ConfigMgrConsoleAssemblyResolver]::Register($consoleDirectory, $configurationPath)
    Write-DscStatus "Registered $redirectCount ConfigMgr console binding redirect(s) from '$configurationPath' for Windows PowerShell." -NoStatus
}

function Set-CMSiteProvider {
    param($SiteCode, $ProviderFQDN)

    # Get CM module path
    $key = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry32)
    $subKey = $key.OpenSubKey("SOFTWARE\Microsoft\ConfigMgr10\Setup")
    $uiInstallPath = $subKey.GetValue("UI Installation Directory")
    $modulePath = $uiInstallPath + "bin\ConfigurationManager.psd1"
    $initParams = @{}

    Initialize-CMConsoleAssemblyResolver -ModulePath $modulePath

    # Import the ConfigurationManager.psd1 module
    if ($null -eq (Get-Module ConfigurationManager)) {
        Import-Module $modulePath
    }

    # Connect to the site's drive if it is not already present
    Write-DscStatus "Setting PS Drive" -NoStatus
    New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $ProviderFQDN -scope global @initParams -ErrorAction SilentlyContinue | Out-Null

    $psDriveFailcount = 0
    while ($null -eq (Get-PSDrive -Name $SiteCode -PSProvider CMSite -ErrorAction SilentlyContinue)) {
        $psDriveFailcount++
        if ($psDriveFailcount -gt 20) {
            Write-DscStatus "Failed to get the PS Drive for site $SiteCode. Install may have failed. Check C:\ConfigMgrSetup.log" -Failure
            return $false
        }
        Write-DscStatus "Retry in 10s to Set PS Drive for site $SiteCode on $ProviderFQDN" -NoStatus
        Start-Sleep -Seconds 10
        New-PSDrive -Name $SiteCode -PSProvider CMSite -Root $ProviderFQDN -scope global @initParams | Out-Null
    }

    Write-DscStatus "Successfully set PS Drive for site $SiteCode on $ProviderFQDN" -NoStatus
    return $true
}

function Get-SMSProvider {
    param($SiteCode)

    $return = [PSCustomObject]@{
        FQDN          = $null
        NamespacePath = $null
    }

    $retry = 0

    while ($retry -lt 4) {
        # try local provider first
        $localTest = Get-CimInstance -Namespace "root\SMS\Site_$SiteCode" -Class "SMS_Site" -ErrorVariable WmiErr
        if ($localTest -and $WmiErr.Count -eq 0) {
            $return.FQDN = "$($env:COMPUTERNAME).$($env:USERDNSDOMAIN)"
            $return.NamespacePath = "root\SMS\Site_$SiteCode"
            return $return
        }

        # loop through providers
        $providers = Get-CimInstance -class "SMS_ProviderLocation" -Namespace "root\SMS"
        foreach ($provider in $providers) {

            # Test provider Fix me \\server
            Get-CimInstance -Namespace $provider.NamespacePath -Class SMS_Site -ErrorVariable WmiErr | Out-Null
            if ($WmiErr.Count -gt 0) {
                continue
            }
            else {
                $return.FQDN = $provider.Machine
                $return.NamespacePath = "root\SMS\Site_$SiteCode"
                return $return
            }
        }
        $retry++
        $seconds = $retry * 45
        start-sleep -seconds $seconds
    }

    return $return
}

function Wait-CMRoleRegistered {
    # Replaces the blind post-add Start-Sleep in the role installers with a poll on
    # the SAME predicate the caller's do/until already exits on, so the wait ends when
    # the role appears instead of when a hardcoded timer expires. Worst case equals the
    # sleep it replaces, so this can only ever finish earlier.
    #
    # It also records how long registration actually took, which no log has ever
    # carried: measured DP 72s / MP 72s / SUP 71s against a 70s floor and Reporting
    # Point 43s against a 40s floor, i.e. every role landed 1-3s past its own sleep and
    # the true latency was never observable.
    param (
        [Parameter(Mandatory = $true)]
        [scriptblock]$Probe,
        [Parameter(Mandatory = $true)]
        [string]$RoleName,
        [Parameter(Mandatory = $true)]
        [string]$ServerFQDN,
        [int]$TimeoutSeconds = 60,
        [int]$PollSeconds = 5,
        [ValidateRange(1, 10)]
        [int]$ConsecutiveSuccesses = 1
    )

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $result = $null
    $probeError = $null
    $successCount = 0

    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        Start-Sleep -Seconds $PollSeconds
        try {
            $result = & $Probe
            $probeError = $null
        }
        catch {
            # A provider hiccup is not the same answer as "role absent", so keep
            # polling -- but keep the reason so a timeout can name it.
            $result = $null
            $probeError = $_.Exception.Message
        }
        if ($result) {
            $successCount++
            if ($successCount -ge $ConsecutiveSuccesses) { break }
        }
        else {
            $successCount = 0
        }
    }

    $sw.Stop()
    $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)

    if ($result) {
        # Wording keeps the existing "<Role> Role detected on <FQDN>" marker so log
        # analysis that pairs it with "Role not detected ... Adding" still works.
        Write-DscStatus "$RoleName Role detected on $ServerFQDN after ${secs}s ($successCount/$ConsecutiveSuccesses consecutive ready observation(s); polled every ${PollSeconds}s, budget ${TimeoutSeconds}s)"
    }
    elseif ($probeError) {
        Write-DscStatus "$RoleName Role not registered on $ServerFQDN within ${secs}s; last probe error: $probeError. Retrying."
    }
    else {
        Write-DscStatus "$RoleName Role not registered on $ServerFQDN within ${secs}s. Retrying."
    }

    return $result
}

function Test-ClientDpProvisioningTarget {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerFQDN,
        [object]$DeployConfig
    )

    if (-not $DeployConfig -or $DeployConfig.PSObject.Properties.Name -notcontains 'virtualMachines') {
        return $false
    }
    $serverName = $ServerFQDN.Split('.')[0]
    $target = $DeployConfig.virtualMachines | Where-Object { $_.vmName -eq $serverName } | Select-Object -First 1
    if (-not $target -or $target.PSObject.Properties.Name -notcontains 'operatingSystem') {
        return $false
    }
    return ($target.role -eq 'SiteSystem' -and "$($target.operatingSystem)" -like 'Windows 11*')
}

function Confirm-DpInstallationAdminAccess {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerFQDN,
        [Parameter(Mandatory = $true)]
        [string]$ServerSiteCode,
        [object]$DeployConfig
    )

    if (-not $DeployConfig -or $DeployConfig.PSObject.Properties.Name -notcontains 'virtualMachines') {
        Write-DscStatus "DP install-account preflight for $ServerFQDN could not inspect deployConfig; site-server local Administrator membership is UNKNOWN." -Warning
        return $false
    }

    $targetName = $ServerFQDN.Split('.')[0]
    if ($targetName -eq $env:COMPUTERNAME) { return $true }

    $requiredServerNames = New-Object System.Collections.Generic.List[string]
    $target = $DeployConfig.virtualMachines | Where-Object { $_.vmName -eq $targetName } | Select-Object -First 1
    if ($target -and $target.PSObject.Properties.Name -contains 'thisParams') {
        foreach ($propertyName in @('SiteServer', 'SiteServerPassive', 'PrimarySiteServer', 'PrimarySiteServerPassive')) {
            if ($target.thisParams -and $target.thisParams.PSObject.Properties.Name -contains $propertyName) {
                $candidate = "$($target.thisParams.$propertyName)"
                if (-not [string]::IsNullOrWhiteSpace($candidate) -and -not $requiredServerNames.Contains($candidate)) {
                    [void]$requiredServerNames.Add($candidate)
                }
            }
        }
    }

    # Derive the same principals directly from topology as an independent fallback.
    # Bug 29726666 / incident 5046770 requires the primary site-server computer
    # account even when an alternate site-system installation account is configured.
    $directSiteServer = $DeployConfig.virtualMachines | Where-Object {
        $_.siteCode -eq $ServerSiteCode -and $_.role -in 'Primary', 'Secondary'
    } | Select-Object -First 1
    if ($directSiteServer -and -not $requiredServerNames.Contains("$($directSiteServer.vmName)")) {
        [void]$requiredServerNames.Add("$($directSiteServer.vmName)")
    }
    if ($directSiteServer -and $directSiteServer.role -eq 'Secondary' -and $directSiteServer.parentSiteCode) {
        $parentPrimary = $DeployConfig.virtualMachines | Where-Object {
            $_.siteCode -eq $directSiteServer.parentSiteCode -and $_.role -eq 'Primary'
        } | Select-Object -First 1
        if ($parentPrimary -and -not $requiredServerNames.Contains("$($parentPrimary.vmName)")) {
            [void]$requiredServerNames.Add("$($parentPrimary.vmName)")
        }
    }

    if ($requiredServerNames.Count -eq 0) {
        Write-DscStatus "DP install-account preflight for $ServerFQDN found no owning site-server computer account for site $ServerSiteCode. Refusing to rely on an alternate installation account alone (ConfigMgr 2403 known issue 29726666/5046770)." -Failure
        return $false
    }

    $domainNetBiosName = "$($DeployConfig.vmOptions.domainNetBiosName)"
    if ([string]::IsNullOrWhiteSpace($domainNetBiosName)) {
        $domainNetBiosName = "$($DeployConfig.parameters.domainName)"
    }
    $requiredAccounts = @($requiredServerNames | ForEach-Object { "$domainNetBiosName\$_`$" })

    try {
        $preflightResults = @(Invoke-Command -ComputerName $ServerFQDN -ArgumentList (, $requiredAccounts) -ErrorAction Stop -ScriptBlock {
            param([string[]]$RequiredAccounts)

            $administratorsSid = 'S-1-5-32-544'
            $details = New-Object System.Collections.Generic.List[string]
            $prerequisiteFailures = New-Object System.Collections.Generic.List[string]
            try {
                Set-Service -Name 'RemoteRegistry' -StartupType Automatic -ErrorAction Stop
                Start-Service -Name 'RemoteRegistry' -ErrorAction Stop
                $remoteRegistry = Get-Service -Name 'RemoteRegistry' -ErrorAction Stop
                if ($remoteRegistry.Status -ne 'Running') { throw "state=$($remoteRegistry.Status)" }
                [void]$details.Add('RemoteRegistry=Running/Automatic')
            }
            catch {
                [void]$prerequisiteFailures.Add("RemoteRegistry: $($_.Exception.Message)")
            }
            try {
                $policyPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
                New-ItemProperty -Path $policyPath -Name 'LocalAccountTokenFilterPolicy' -PropertyType DWord -Value 1 -Force -ErrorAction Stop | Out-Null
                $tokenPolicy = (Get-ItemProperty -Path $policyPath -Name 'LocalAccountTokenFilterPolicy' -ErrorAction Stop).LocalAccountTokenFilterPolicy
                if ([int]$tokenPolicy -ne 1) { throw "value=$tokenPolicy" }
                [void]$details.Add('LocalAccountTokenFilterPolicy=1')
            }
            catch {
                [void]$prerequisiteFailures.Add("LocalAccountTokenFilterPolicy: $($_.Exception.Message)")
            }

            $beforeMembers = @(Get-LocalGroupMember -SID $administratorsSid -ErrorAction Stop)
            foreach ($account in $RequiredAccounts) {
                try {
                    $accountSid = ([System.Security.Principal.NTAccount]$account).Translate([System.Security.Principal.SecurityIdentifier]).Value
                    $present = @($beforeMembers | Where-Object { $_.SID.Value -eq $accountSid }).Count -gt 0
                    if (-not $present) {
                        Add-LocalGroupMember -SID $administratorsSid -Member $account -ErrorAction Stop
                        [void]$details.Add("added $account ($accountSid)")
                    }
                    else {
                        [void]$details.Add("present $account ($accountSid)")
                    }
                }
                catch {
                    [void]$details.Add("ERROR ${account}: $($_.Exception.Message)")
                }
            }

            $afterMembers = @(Get-LocalGroupMember -SID $administratorsSid -ErrorAction Stop)
            $missing = New-Object System.Collections.Generic.List[string]
            foreach ($account in $RequiredAccounts) {
                try {
                    $accountSid = ([System.Security.Principal.NTAccount]$account).Translate([System.Security.Principal.SecurityIdentifier]).Value
                    if (@($afterMembers | Where-Object { $_.SID.Value -eq $accountSid }).Count -eq 0) {
                        [void]$missing.Add($account)
                    }
                }
                catch { [void]$missing.Add($account) }
            }
            [pscustomobject]@{
                Success  = ($missing.Count -eq 0 -and $prerequisiteFailures.Count -eq 0)
                Detail   = $details -join '; '
                Missing  = $missing -join ', '
                Failures = $prerequisiteFailures -join '; '
            }
        })
        $preflight = $preflightResults | Select-Object -Last 1
        if ($preflight -and $preflight.Success) {
            Write-DscStatus "DP install-account preflight passed on ${ServerFQDN}: $($preflight.Detail)"
            return $true
        }
        $detail = 'remote preflight returned no result'
        if ($preflight) { $detail = "$($preflight.Detail); missing=$($preflight.Missing); failures=$($preflight.Failures)" }
        Write-DscStatus "DP install-account preflight FAILED on ${ServerFQDN} for required account(s) $($requiredAccounts -join ', '): $detail. ConfigMgr 2403 alternate-account installs can fail with 0x800706be/0x80070005 unless the primary site-server computer account is a local Administrator." -Failure
        return $false
    }
    catch {
        Write-DscStatus "DP install-account preflight FAILED on $ServerFQDN for required account(s) $($requiredAccounts -join ', '): $($_.Exception.Message). ConfigMgr 2403 alternate-account installs can fail with 0x800706be/0x80070005 unless the primary site-server computer account is a local Administrator." -Failure
        return $false
    }
}

function Get-ClientDpProvisioningState {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerFQDN
    )

    try {
        $states = @(Invoke-Command -ComputerName $ServerFQDN -ErrorAction Stop -ScriptBlock {
            $providerReady = $false
            try {
                Get-CimClass -Namespace 'root\SCCMDP' -ClassName 'SMS_DistributionPoint' -ErrorAction Stop | Out-Null
                $providerReady = $true
            }
            catch {}

            $shareReady = [bool](Get-SmbShare -Name 'SMS_DP$' -ErrorAction SilentlyContinue)
            $iisAppReady = $false
            $applicationHostPath = Join-Path $env:windir 'system32\inetsrv\config\applicationHost.config'
            try {
                $applicationHost = [xml](Get-Content -LiteralPath $applicationHostPath -Raw -ErrorAction Stop)
                $defaultSite = $applicationHost.configuration.'system.applicationHost'.sites.site |
                    Where-Object { $_.name -eq 'Default Web Site' } | Select-Object -First 1
                $iisAppReady = [bool]($defaultSite.application | Where-Object { $_.path -eq '/SMS_DP_SMSPKG$' } | Select-Object -First 1)
            }
            catch {}

            $w3svc = Get-Service -Name 'W3SVC' -ErrorAction SilentlyContinue
            $w3svcReady = [bool]($w3svc -and $w3svc.Status -eq 'Running')
            [pscustomobject]@{
                Ready   = [bool]($providerReady -and $shareReady -and $iisAppReady -and $w3svcReady)
                Summary = "provider=$providerReady share=$shareReady iisApp=$iisAppReady W3SVC=$w3svcReady"
            }
        })
        if ($states.Count -gt 0) { return $states[-1] }
        return [pscustomobject]@{ Ready = $false; Summary = 'remote probe returned no state' }
    }
    catch {
        return [pscustomobject]@{ Ready = $false; Summary = "remote probe failed: $($_.Exception.Message)" }
    }
}

function Write-ClientDpProvisioningDiagnostics {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerFQDN
    )

    $serverName = $ServerFQDN.Split('.')[0]
    $diagnostics = New-Object System.Collections.Generic.List[string]
    [void]$diagnostics.Add("Client DP provisioning diagnostics for $ServerFQDN at $([datetime]::UtcNow.ToString('o'))")

    try {
        $remoteLines = @(Invoke-Command -ComputerName $ServerFQDN -ErrorAction Stop -ScriptBlock {
            $lines = New-Object System.Collections.Generic.List[string]
            $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
            [void]$lines.Add("OS: $($os.Caption) $($os.Version) build=$($os.BuildNumber) productType=$($os.ProductType)")

            $isAdministrator = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
                [Security.Principal.WindowsBuiltInRole]::Administrator)
            $tokenPolicy = $null
            try { $tokenPolicy = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name LocalAccountTokenFilterPolicy -ErrorAction Stop).LocalAccountTokenFilterPolicy } catch {}
            [void]$lines.Add("Remote admin: identity=$([Security.Principal.WindowsIdentity]::GetCurrent().Name) elevated=$isAdministrator LocalAccountTokenFilterPolicy=$(if ($null -eq $tokenPolicy) { 'ABSENT' } else { $tokenPolicy })")
            try {
                $localAdministrators = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { "$($_.Name)" })
                [void]$lines.Add("Local Administrators: $($localAdministrators -join ', ')")
            }
            catch { [void]$lines.Add("Local Administrators: ERROR $($_.Exception.Message)") }

            foreach ($serviceName in @('RemoteRegistry', 'RpcSs', 'Winmgmt', 'WAS', 'W3SVC')) {
                $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'" -ErrorAction SilentlyContinue
                if ($service) {
                    [void]$lines.Add("Service ${serviceName}: state=$($service.State) startMode=$($service.StartMode) exitCode=$($service.ExitCode)")
                }
                else {
                    [void]$lines.Add("Service ${serviceName}: ABSENT")
                }
            }

            $requiredFeatures = @(
                'IIS-WebServerRole', 'IIS-WebServer', 'IIS-CommonHttpFeatures', 'IIS-StaticContent',
                'IIS-DefaultDocument', 'IIS-DirectoryBrowsing', 'IIS-HttpErrors', 'IIS-HttpRedirect',
                'IIS-WebServerManagementTools', 'IIS-IIS6ManagementCompatibility', 'IIS-Metabase',
                'IIS-WindowsAuthentication', 'IIS-WMICompatibility', 'IIS-ISAPIExtensions',
                'IIS-ManagementScriptingTools', 'MSRDC-Infrastructure', 'IIS-ManagementService'
            )
            $featureStates = New-Object System.Collections.Generic.List[string]
            foreach ($featureName in $requiredFeatures) {
                try {
                    $feature = Get-WindowsOptionalFeature -Online -FeatureName $featureName -ErrorAction Stop
                    [void]$featureStates.Add("$featureName=$($feature.State)")
                }
                catch { [void]$featureStates.Add("$featureName=ERROR:$($_.Exception.Message)") }
            }
            [void]$lines.Add("Optional features: $($featureStates -join '; ')")

            $profiles = Get-NetFirewallProfile -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name)=$($_.Enabled)" }
            [void]$lines.Add("Firewall profiles: $($profiles -join ', ')")
            foreach ($ruleName in @(
                    'MemLabs ConfigMgr DP RPC Endpoint Mapper TCP',
                    'MemLabs ConfigMgr DP RPC Endpoint Mapper UDP',
                    'MemLabs ConfigMgr DP Dynamic RPC',
                    'MemLabs ConfigMgr DP WMI',
                    'MemLabs ConfigMgr DP SMB')) {
                $rule = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($rule) {
                    $ports = @($rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Protocol)/$($_.LocalPort)" })
                    [void]$lines.Add("Firewall ${ruleName}: enabled=$($rule.Enabled) action=$($rule.Action) direction=$($rule.Direction) ports=$($ports -join ',')")
                }
                else { [void]$lines.Add("Firewall ${ruleName}: ABSENT") }
            }
            $wmiRules = @(Get-NetFirewallRule -DisplayGroup 'Windows Management Instrumentation (WMI)' -ErrorAction SilentlyContinue)
            [void]$lines.Add("Built-in WMI firewall rules: total=$($wmiRules.Count) enabled=$(@($wmiRules | Where-Object Enabled -eq 'True').Count)")

            try {
                $providerClass = Get-CimClass -Namespace 'root\SCCMDP' -ClassName 'SMS_DistributionPoint' -ErrorAction Stop
                [void]$lines.Add("root\SCCMDP SMS_DistributionPoint: present methods=$($providerClass.CimClassMethods.Name -join ',')")
            }
            catch { [void]$lines.Add("root\SCCMDP SMS_DistributionPoint: ERROR $($_.Exception.Message)") }
            try {
                $provider = Get-CimInstance -Namespace 'root\SCCMDP' -ClassName '__Win32Provider' -Filter "Name='SMSDPProvider'" -ErrorAction Stop
                [void]$lines.Add("SMSDPProvider registration: CLSID=$($provider.CLSID) hostingModel=$($provider.HostingModel)")
            }
            catch { [void]$lines.Add("SMSDPProvider registration: ERROR $($_.Exception.Message)") }
            try {
                $providerKey = Get-Item 'Registry::HKEY_CLASSES_ROOT\CLSID\{1798F365-5C8D-47e7-80E3-EAF234320077}\InprocServer32' -ErrorAction Stop
                $providerPath = [Environment]::ExpandEnvironmentVariables("$($providerKey.GetValue(''))")
                $providerFile = Get-Item -LiteralPath $providerPath -ErrorAction SilentlyContinue
                [void]$lines.Add("SMSDPProvider DLL: path=$providerPath exists=$([bool]$providerFile) version=$($providerFile.VersionInfo.FileVersion)")
            }
            catch { [void]$lines.Add("SMSDPProvider DLL: ERROR $($_.Exception.Message)") }

            $appcmd = Join-Path $env:windir 'system32\inetsrv\appcmd.exe'
            if (Test-Path -LiteralPath $appcmd) {
                $previousPreference = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    $appcmdOutput = @(& $appcmd list app 'Default Web Site/SMS_DP_SMSPKG$' 2>&1)
                    $appcmdExitCode = $LASTEXITCODE
                }
                finally { $ErrorActionPreference = $previousPreference }
                [void]$lines.Add("appcmd SMS_DP_SMSPKG`$: exit=$appcmdExitCode output=$((($appcmdOutput -join ' ') -replace '\s+', ' ').Trim())")
            }
            else { [void]$lines.Add("appcmd: ABSENT at $appcmd") }
            $share = Get-SmbShare -Name 'SMS_DP$' -ErrorAction SilentlyContinue
            $shareDetail = 'ABSENT'
            if ($share) { $shareDetail = "path=$($share.Path)" }
            [void]$lines.Add("SMS_DP`$ share: $shareDetail")

            $dpLog = $null
            foreach ($drive in @('E:', 'F:', 'D:', 'G:', 'C:')) {
                $candidate = "$drive\SMS_DP`$\sms\logs\smsdpprov.log"
                if (Test-Path -LiteralPath $candidate) { $dpLog = $candidate; break }
            }
            if ($dpLog) {
                [void]$lines.Add("smsdpprov.log: $dpLog")
                foreach ($line in @(Get-Content -LiteralPath $dpLog -Tail 30 -ErrorAction SilentlyContinue)) {
                    [void]$lines.Add("smsdpprov: $(("$line" -replace '\s+', ' ').Trim())")
                }
            }
            else { [void]$lines.Add('smsdpprov.log: NOT FOUND') }

            $since = (Get-Date).AddHours(-2)
            try {
                $applicationEvents = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $since; Id = @(1000, 1001, 1026) } -ErrorAction Stop |
                    Where-Object { $_.Message -match 'WmiPrvSE|SMSDP|smsdpprov|appcmd|IIS' } | Select-Object -First 10
                foreach ($eventRecord in $applicationEvents) {
                    $message = (("$($eventRecord.Message)" -replace '\s+', ' ').Trim())
                    [void]$lines.Add("Application event $($eventRecord.Id) $($eventRecord.TimeCreated.ToString('o')): $message")
                }
                if (-not $applicationEvents) { [void]$lines.Add('Application crash events: none matched in last 2h') }
            }
            catch { [void]$lines.Add("Application crash events: ERROR $($_.Exception.Message)") }
            try {
                $wmiEvents = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-WMI-Activity/Operational'; StartTime = $since; Level = 2 } -ErrorAction Stop |
                    Select-Object -First 10
                foreach ($eventRecord in $wmiEvents) {
                    $message = (("$($eventRecord.Message)" -replace '\s+', ' ').Trim())
                    [void]$lines.Add("WMI event $($eventRecord.Id) $($eventRecord.TimeCreated.ToString('o')): $message")
                }
                if (-not $wmiEvents) { [void]$lines.Add('WMI error events: none in last 2h') }
            }
            catch { [void]$lines.Add("WMI error events: ERROR $($_.Exception.Message)") }

            return @($lines)
        })
        foreach ($line in $remoteLines) { [void]$diagnostics.Add("[$serverName] $line") }
    }
    catch {
        [void]$diagnostics.Add("[$serverName] remote diagnostic collection failed: $($_.Exception.Message)")
    }

    try {
        $smsInstallDir = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\SMS\Setup' -Name 'Installation Directory' -ErrorAction Stop).'Installation Directory'
        $distmgrLog = Join-Path $smsInstallDir 'Logs\distmgr.log'
        $distmgrLines = Get-Content -LiteralPath $distmgrLog -Tail 1000 -ErrorAction Stop |
            Where-Object { $_ -match [regex]::Escape($serverName) -or $_ -match 'CreateVirtualDirectory' } | Select-Object -Last 40
        [void]$diagnostics.Add("[site] distmgr.log: $distmgrLog")
        foreach ($line in $distmgrLines) { [void]$diagnostics.Add("[site] distmgr: $(("$line" -replace '\s+', ' ').Trim())") }
    }
    catch { [void]$diagnostics.Add("[site] distmgr collection failed: $($_.Exception.Message)") }

    $diagnosticFolder = $LogPath
    if ([string]::IsNullOrWhiteSpace($diagnosticFolder)) { $diagnosticFolder = 'C:\staging\DSC' }
    $diagnosticPath = Join-Path $diagnosticFolder "ClientDP-$serverName-Provisioning.txt"
    try { $diagnostics | Out-File -LiteralPath $diagnosticPath -Force -Encoding utf8 } catch {}
    foreach ($line in $diagnostics) { Write-DscStatus "Client DP diag: $line" -Warning }
    Write-DscStatus "Client DP diagnostic report: $diagnosticPath" -Warning
}

function Wait-ClientDpProvisioningReady {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ServerFQDN,
        [int]$TimeoutSeconds = 600,
        [int]$PollSeconds = 15
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $nextReportSeconds = 60
    $lastState = $null
    while ($stopwatch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $lastState = Get-ClientDpProvisioningState -ServerFQDN $ServerFQDN
        if ($lastState.Ready) {
            $elapsedSeconds = [math]::Round($stopwatch.Elapsed.TotalSeconds, 1)
            Write-DscStatus "Client DP provisioning ready on $ServerFQDN after ${elapsedSeconds}s ($($lastState.Summary))"
            return $true
        }
        if ($stopwatch.Elapsed.TotalSeconds -ge $nextReportSeconds) {
            Write-DscStatus "Client DP provisioning still pending on $ServerFQDN after $([int]$stopwatch.Elapsed.TotalSeconds)s ($($lastState.Summary))" -Warning
            $nextReportSeconds += 60
        }
        Start-Sleep -Seconds $PollSeconds
    }

    $stopwatch.Stop()
    $lastSummary = 'no probe completed'
    if ($lastState) { $lastSummary = $lastState.Summary }
    Write-DscStatus "Client DP provisioning did not become usable on $ServerFQDN within ${TimeoutSeconds}s ($lastSummary)." -Warning
    Write-ClientDpProvisioningDiagnostics -ServerFQDN $ServerFQDN
    return $false
}

function Invoke-CMRoleTargetCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ComputerName,
        [Parameter(Mandatory = $true)]
        [scriptblock] $ScriptBlock,
        [object[]] $ArgumentList = @(),
        [ValidateRange(1000, 300000)]
        [int] $OpenTimeoutMs = 10000,
        [ValidateRange(1000, 300000)]
        [int] $OperationTimeoutMs = 45000
    )

    $shortName = ($ComputerName -split '\.')[0]
    if ($shortName -ieq $env:COMPUTERNAME) {
        return & $ScriptBlock @ArgumentList
    }

    $sessionOption = New-PSSessionOption -OpenTimeout $OpenTimeoutMs `
        -OperationTimeout $OperationTimeoutMs -CancelTimeout 5000
    return Invoke-Command -ComputerName $ComputerName -ScriptBlock $ScriptBlock `
        -ArgumentList $ArgumentList -SessionOption $sessionOption -ErrorAction Stop
}

function Test-MemLabsOutOfMemoryError {
    param([Parameter(Mandatory = $true)] [System.Management.Automation.ErrorRecord] $ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($exception) {
        if ($exception -is [System.OutOfMemoryException] -or
            $exception.HResult -in @(-2147024882, -2147217402) -or
            $exception.Message -match '(?i)out\s*of\s*memory|0x8007000E|0x80041006|not enough (storage|memory)') {
            return $true
        }
        $exception = $exception.InnerException
    }
    return $false
}

function Test-MemLabsProviderDisabledError {
    param([Parameter(Mandatory = $true)] [System.Management.Automation.ErrorRecord] $ErrorRecord)

    $pattern = '(?i)\b(0x8004108A|WBEM_E_PROVIDER_DISABLED)\b'
    if ($ErrorRecord.FullyQualifiedErrorId -match $pattern) { return $true }
    $exception = $ErrorRecord.Exception
    while ($exception) {
        if ($exception.HResult -eq -2147217270 -or $exception.Message -match $pattern) {
            return $true
        }
        $exception = $exception.InnerException
    }
    return $false
}

function Request-MemLabsGuestMemoryRecovery {
    param(
        [Parameter(Mandatory = $true)] [string] $Context,
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $root = 'C:\staging\DSC'
    $expectedPath = Join-Path $root 'ScriptWorkflow.expected.runid'
    if (-not (Test-Path -LiteralPath $expectedPath)) {
        Write-DscStatus "Cannot request host memory recovery for ${Context}: no deployment RunId is available." -Warning -NoStatus
        return
    }
    $runId = (Get-Content -LiteralPath $expectedPath -Raw -ErrorAction Stop).Trim()
    if (-not $runId) { throw 'Cannot request host memory recovery: deployment RunId is empty.' }
    $requestPath = Join-Path $root 'ScriptWorkflow.memory-recovery.json'
    $request = [ordered]@{
        RunId = $runId
        Reason = 'OutOfMemory'
        Context = $Context
        RequestedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    $originProcess = $null
    try {
        $originProcess = [Diagnostics.Process]::GetCurrentProcess()
        $request['Origin'] = [ordered]@{
            ProcessId = $PID
            Is64BitProcess = [Environment]::Is64BitProcess
            PrivateMB = [math]::Round($originProcess.PrivateMemorySize64 / 1MB, 1)
            WorkingSetMB = [math]::Round($originProcess.WorkingSet64 / 1MB, 1)
            VirtualMB = [math]::Round($originProcess.VirtualMemorySize64 / 1MB, 1)
            ManagedMB = [math]::Round([GC]::GetTotalMemory($false) / 1MB, 1)
            Handles = $originProcess.HandleCount
            Error = if ($ErrorRecord) { $ErrorRecord.Exception.Message } else { $null }
            HResult = if ($ErrorRecord) { $ErrorRecord.Exception.HResult } else { $null }
        }
    }
    catch {
        $request['OriginCaptureError'] = $_.Exception.Message
        Write-DscStatus "Memory recovery origin snapshot failed: $($_.Exception.Message)" -Warning -NoStatus
    }
    finally {
        if ($originProcess) { $originProcess.Dispose() }
    }
    $request | ConvertTo-Json -Compress |
        Set-Content -LiteralPath "$requestPath.tmp" -Encoding UTF8 -ErrorAction Stop
    Move-Item -LiteralPath "$requestPath.tmp" -Destination $requestPath -Force -ErrorAction Stop
    Write-DscStatus "CIM memory retries exhausted for ${Context}; requested a host-managed reboot and workflow retry (RunId=$runId)." -Failure
}

function Get-MemLabsProjectedCimRows {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Namespace,
        [Parameter(Mandatory = $true)]
        [string] $ClassName,
        [string] $Filter,
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string[]] $Property,
        [ValidateRange(1, 10)]
        [int] $Attempts = 3,
        [ValidateRange(0, 60)]
        [int] $RetrySeconds = 5,
        [ValidateRange(1, 300)]
        [int] $OperationTimeoutSeconds = 30,
        [ValidateRange(0, 300)]
        [int] $ProviderRetryTimeoutSeconds = 120
    )

    $providerRetryDeadlineUtc = $null
    $providerRetryError = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $instances = @()
        $queryTimeoutSeconds = $OperationTimeoutSeconds
        if ($providerRetryError) {
            $remainingSeconds = [int][math]::Ceiling(($providerRetryDeadlineUtc - (Get-Date).ToUniversalTime()).TotalSeconds)
            if ($remainingSeconds -le 0) {
                Write-DscStatus "CIM query $Namespace/$ClassName remained disabled (WBEM_E_PROVIDER_DISABLED, 0x8004108A) after the ${ProviderRetryTimeoutSeconds}-second provider retry budget. ErrorId=$($providerRetryError.FullyQualifiedErrorId)" -Warning
                $PSCmdlet.ThrowTerminatingError($providerRetryError)
            }
            $queryTimeoutSeconds = [math]::Min($queryTimeoutSeconds, $remainingSeconds)
        }
        try {
            $query = @{
                Namespace           = $Namespace
                ClassName           = $ClassName
                Property            = $Property
                OperationTimeoutSec = $queryTimeoutSeconds
                ErrorAction         = 'Stop'
            }
            if (-not [string]::IsNullOrWhiteSpace($Filter)) {
                $query.Filter = $Filter
            }
            $instances = @(Get-CimInstance @query | Where-Object { $null -ne $_ })
            return @($instances | ForEach-Object {
                    $projected = [ordered]@{}
                    foreach ($propertyName in $Property) {
                        $projected[$propertyName] = $_.$propertyName
                    }
                    [pscustomobject]$projected
                })
        }
        catch {
            $isOutOfMemory = Test-MemLabsOutOfMemoryError -ErrorRecord $_
            if (-not $isOutOfMemory -and (Test-MemLabsProviderDisabledError -ErrorRecord $_)) {
                $providerRetryError = $_
                if (-not $providerRetryDeadlineUtc) {
                    $providerRetryDeadlineUtc = (Get-Date).ToUniversalTime().AddSeconds($ProviderRetryTimeoutSeconds)
                }
                $remainingSeconds = [int][math]::Ceiling(($providerRetryDeadlineUtc - (Get-Date).ToUniversalTime()).TotalSeconds)
                if ($remainingSeconds -le 0) {
                    Write-DscStatus "CIM query $Namespace/$ClassName remained disabled (WBEM_E_PROVIDER_DISABLED, 0x8004108A) after the ${ProviderRetryTimeoutSeconds}-second provider retry budget. ErrorId=$($_.FullyQualifiedErrorId)" -Warning
                    throw
                }
                $delaySeconds = [math]::Min($RetrySeconds, $remainingSeconds)
                Write-DscStatus "CIM query $Namespace/$ClassName hit an unloaded SMS Provider (WBEM_E_PROVIDER_DISABLED, 0x8004108A). Retrying in $delaySeconds second(s), provider budget remaining=${remainingSeconds}s; no memory reboot requested. ErrorId=$($_.FullyQualifiedErrorId)" -Warning
                if ($delaySeconds -gt 0) { Start-Sleep -Seconds $delaySeconds }
                $attempt--
                continue
            }
            $providerRetryError = $null
            if (-not $isOutOfMemory) {
                throw
            }
            if ($attempt -ge $Attempts) {
                Request-MemLabsGuestMemoryRecovery -Context "$Namespace/$ClassName" -ErrorRecord $_
                throw
            }
            foreach ($instance in $instances) {
                if ($instance -is [System.IDisposable]) { $instance.Dispose() }
            }
            $instances = @()
            Write-DscStatus "CIM query $Namespace/$ClassName hit an out-of-memory boundary on attempt $attempt/$Attempts. Disposing projected rows, forcing finalizers, and retrying in $RetrySeconds second(s)." -Warning
            [GC]::Collect()
            [GC]::WaitForPendingFinalizers()
            [GC]::Collect()
            if ($RetrySeconds -gt 0) { Start-Sleep -Seconds $RetrySeconds }
        }
        finally {
            foreach ($instance in @($instances)) {
                if ($instance -is [System.IDisposable]) {
                    try { $instance.Dispose() } catch { }
                }
            }
        }
    }
}

function Get-CMRoleRequiredWindowsFeatures {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('DP', 'MP', 'SUP', 'RP')]
        [string] $RoleName
    )

    switch ($RoleName) {
        'DP' {
            return @(
                'Web-Server', 'Web-WebServer', 'Web-Common-Http', 'Web-Static-Content',
                'Web-Default-Doc', 'Web-Dir-Browsing', 'Web-Http-Errors', 'Web-Http-Redirect',
                'Web-Mgmt-Tools', 'Web-Mgmt-Compat', 'Web-Metabase', 'Web-Windows-Auth',
                'Web-WMI', 'Web-ISAPI-Ext', 'Web-Scripting-Tools', 'Rdc',
                'Web-Mgmt-Service', 'Web-Net-Ext', 'Web-Net-Ext45'
            )
        }
        'MP' {
            return @(
                'BITS', 'BITS-IIS-Ext', 'Web-WMI', 'Web-Metabase',
                'Web-Asp-Net45', 'Web-Net-Ext', 'Web-Net-Ext45'
            )
        }
        default {
            return @()
        }
    }
}

function Get-CMRoleTargetPrerequisiteState {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [Parameter(Mandatory = $true)]
        [ValidateSet('DP', 'MP', 'SUP', 'RP')]
        [string] $RoleName
    )

    $errors = @()
    $warnings = @()
    $shortName = ($ServerFQDN -split '\.')[0]
    $isLocal = $shortName -ieq $env:COMPUTERNAME
    $dnsAddresses = @()
    $dnsReady = $false
    $rpcReady = $false
    $smbReady = $false
    $winRmReady = $false
    $adminShareWriteReady = $false
    $wmiReady = $false
    $guestProbeReady = $false
    $identityReady = $false
    $siteServerAdmin = $false
    $missingFeatures = @()
    $featureEvidence = 'not measured'
    $pendingReboot = @()
    $roleSurfaceReady = $false
    $roleSurfaceDetail = 'not measured'

    try {
        $dnsAddresses = @([Net.Dns]::GetHostAddresses($ServerFQDN) |
                ForEach-Object { $_.IPAddressToString } |
                Where-Object { $_ } |
                Select-Object -Unique)
        $dnsReady = $dnsAddresses.Count -gt 0
    }
    catch {
        $errors += "DNS: $($_.Exception.Message)"
    }

    if ($isLocal) {
        $rpcReady = $true
        $smbReady = $true
        $winRmReady = $true
    }
    else {
        $rpcReady = Test-TcpPortFast -ComputerName $ServerFQDN -Port 135 -TimeoutMs 3000 -Retries 2
        $smbReady = Test-TcpPortFast -ComputerName $ServerFQDN -Port 445 -TimeoutMs 3000 -Retries 2
        $winRmReady = Test-TcpPortFast -ComputerName $ServerFQDN -Port 5985 -TimeoutMs 3000 -Retries 2
    }

    $adminProbePath = if ($isLocal) {
        Join-Path $env:windir "Temp\MemLabs-CMRolePrereq-$([guid]::NewGuid().ToString('N')).tmp"
    }
    else {
        "\\$ServerFQDN\ADMIN`$\Temp\MemLabs-CMRolePrereq-$([guid]::NewGuid().ToString('N')).tmp"
    }
    $adminProbeJob = $null
    try {
        $adminProbeJob = Start-Job -ScriptBlock {
            param($Path)
            $ready = $false
            $probeError = $null
            $cleanupError = $null
            try {
                [IO.File]::WriteAllText($Path, 'MemLabs ConfigMgr role prerequisite probe')
                $ready = [bool][IO.File]::Exists($Path)
            }
            catch {
                $probeError = $_.Exception.Message
            }
            finally {
                try {
                    if ([IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }
                }
                catch { $cleanupError = $_.Exception.Message }
            }
            [pscustomobject]@{
                Ready        = $ready
                Error        = $probeError
                CleanupError = $cleanupError
            }
        } -ArgumentList $adminProbePath
        if (-not (Wait-Job -Job $adminProbeJob -Timeout 20)) {
            Stop-Job -Job $adminProbeJob -ErrorAction SilentlyContinue
            $errors += "ADMIN`$ write: timed out after 20 seconds"
        }
        else {
            $adminProbe = @(Receive-Job -Job $adminProbeJob -ErrorAction Stop) | Select-Object -Last 1
            $adminShareWriteReady = [bool]($adminProbe -and $adminProbe.Ready)
            if (-not $adminShareWriteReady -and $adminProbe.Error) {
                $errors += "ADMIN`$ write: $($adminProbe.Error)"
            }
            if ($adminProbe.CleanupError) {
                $warnings += "ADMIN`$ cleanup: $($adminProbe.CleanupError)"
            }
        }
    }
    catch {
        $errors += "ADMIN`$ write: $($_.Exception.Message)"
    }
    finally {
        if ($adminProbeJob) {
            if ($adminProbeJob.State -eq 'Running') {
                Stop-Job -Job $adminProbeJob -ErrorAction SilentlyContinue
            }
            Remove-Job -Job $adminProbeJob -ErrorAction SilentlyContinue
        }
    }

    try {
        $scopePath = if ($isLocal) { '\\.\root\cimv2' } else { "\\$ServerFQDN\root\cimv2" }
        $scope = [System.Management.ManagementScope]::new([string]$scopePath)
        $scope.Options.Timeout = [TimeSpan]::FromSeconds(15)
        $scope.Connect()
        $query = [System.Management.ObjectQuery]::new('SELECT Caption, Version FROM Win32_OperatingSystem')
        $options = [System.Management.EnumerationOptions]::new()
        $options.Timeout = [TimeSpan]::FromSeconds(15)
        $searcher = [System.Management.ManagementObjectSearcher]::new($scope, $query, $options)
        try {
            $results = $searcher.Get()
            try {
                $wmiReady = [bool]($results | Select-Object -First 1)
            }
            finally {
                if ($results) { $results.Dispose() }
            }
        }
        finally {
            $searcher.Dispose()
        }
    }
    catch {
        $errors += "WMI: $($_.Exception.Message)"
    }

    $requirements = [pscustomobject]@{
        RoleName                  = $RoleName
        RequiredFeatures          = @(Get-CMRoleRequiredWindowsFeatures -RoleName $RoleName)
        ExpectedSiteServerAccount = "$env:COMPUTERNAME`$"
        ExpectedComputerName       = $shortName
        CheckSiteServerAdmin      = -not $isLocal
        ExpectedFqdn              = $ServerFQDN
    }
    $guestProbe = {
        param($Requirements)

        $probeErrors = @()
        $probeWarnings = @()
        $missing = @()
        $featureEvidence = 'not required'
        if (@($Requirements.RequiredFeatures).Count -gt 0) {
            try {
                $featureEvidence = 'no matching Phase 3 receipt'
                $bestUnverified = @($Requirements.RequiredFeatures)
                $markers = @(Get-ChildItem -Path 'C:\staging\InstallFeatureStatus*.txt' -File `
                        -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending)
                foreach ($marker in $markers) {
                    try {
                        $receipt = @(Get-Content -LiteralPath $marker.FullName -TotalCount 2 -ErrorAction Stop)
                        if ($receipt.Count -ne 2 -or ([string]$receipt[1]).Trim() -ne 'MemLabsFeatureStateVerified=1') {
                            $probeWarnings += "Unverified Phase 3 feature receipt '$($marker.FullName)'; rerun Phase 3 to verify installed feature state."
                            continue
                        }
                        $recorded = @(([string]$receipt[0]) -split ',' |
                                ForEach-Object { "$_".Trim() } |
                                Where-Object { $_ })
                        $unverified = @($Requirements.RequiredFeatures | Where-Object { $recorded -notcontains $_ })
                        if ($unverified.Count -lt $bestUnverified.Count) {
                            $bestUnverified = @($unverified)
                        }
                        if ($unverified.Count -eq 0) {
                            $featureEvidence = $marker.FullName
                            $missing = @()
                            break
                        }
                    }
                    catch {
                        $probeWarnings += "feature receipt $($marker.FullName): $($_.Exception.Message)"
                    }
                }
                if ($featureEvidence -eq 'no matching Phase 3 receipt') {
                    $missing = @($bestUnverified)
                    $probeErrors += "Phase 3 feature-compliance receipt does not prove the $($Requirements.RoleName) feature set"
                }

                $appHostPath = Join-Path $env:windir 'system32\inetsrv\config\applicationHost.config'
                if (-not (Test-Path -LiteralPath $appHostPath)) {
                    $probeErrors += "IIS physical state: $appHostPath is missing"
                }
                else {
                    $appHost = [xml](Get-Content -LiteralPath $appHostPath -Raw -ErrorAction Stop)
                    $missingModules = @()
                    foreach ($module in @($appHost.configuration.'system.webServer'.globalModules.add)) {
                        $moduleImage = [Environment]::ExpandEnvironmentVariables("$($module.image)")
                        if ($moduleImage -and -not (Test-Path -LiteralPath $moduleImage)) {
                            $missingModules += "$($module.name)=$moduleImage"
                        }
                    }
                    if ($missingModules.Count -gt 0) {
                        $probeErrors += "IIS global modules missing files: $($missingModules -join ', ')"
                    }
                }
                if (-not (Get-Service -Name W3SVC -ErrorAction SilentlyContinue)) {
                    $probeErrors += 'IIS physical state: W3SVC is absent'
                }
            }
            catch {
                $probeErrors += "Phase 3 feature receipt: $($_.Exception.Message)"
            }
        }

        $pending = @()
        try {
            if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
                $pending += 'CBS'
            }
            if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
                $pending += 'WindowsUpdate'
            }
        }
        catch {
            $probeErrors += "pending reboot: $($_.Exception.Message)"
        }

        $adminReady = -not [bool]$Requirements.CheckSiteServerAdmin
        if ($Requirements.CheckSiteServerAdmin) {
            try {
                $administrators = ([Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate(
                    [Security.Principal.NTAccount]).Value.Split('\')[-1]
                $group = [ADSI]"WinNT://./$administrators,group"
                $memberNames = @($group.psbase.Invoke('Members') | ForEach-Object {
                        $_.GetType().InvokeMember('Name', 'GetProperty', $null, $_, $null)
                    })
                $adminReady = $memberNames -icontains "$($Requirements.ExpectedSiteServerAccount)"
            }
            catch {
                $probeErrors += "local Administrators: $($_.Exception.Message)"
            }
        }

        $surfaceReady = $true
        $surfaceDetail = 'not applicable'
        if ($Requirements.RoleName -eq 'SUP') {
            $serviceReady = [bool]((Get-Service -Name WsusService -ErrorAction SilentlyContinue).Status -eq 'Running')
            $poolReady = $false
            try {
                Import-Module WebAdministration -ErrorAction Stop
                $poolReady = [bool]((Get-WebAppPoolState -Name WsusPool -ErrorAction Stop).Value -eq 'Started')
            }
            catch {
                $probeErrors += "WSUS IIS: $($_.Exception.Message)"
            }
            $portReady = [bool](Get-NetTCPConnection -State Listen -LocalPort 8530, 8531 -ErrorAction SilentlyContinue |
                    Select-Object -First 1)
            $apiReady = $false
            try {
                [void][Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
                $apiReady = [bool]([Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer())
            }
            catch {
                $probeErrors += "WSUS API: $($_.Exception.Message)"
            }
            $surfaceReady = [bool]($serviceReady -and $poolReady -and $portReady -and $apiReady)
            $surfaceDetail = "WsusService=$serviceReady, WsusPool=$poolReady, listener=$portReady, API=$apiReady"
        }
        elseif ($Requirements.RoleName -eq 'RP') {
            $service = @('PowerBIReportServer', 'SQLServerReportingServices', 'ReportServer') |
                ForEach-Object { Get-Service -Name $_ -ErrorAction SilentlyContinue } |
                Where-Object { $_ } |
                Select-Object -First 1
            $serviceReady = [bool]($service -and $service.Status -eq 'Running')
            $endpointReady = $false
            $endpointErrors = @()
            $oldCallback = [Net.ServicePointManager]::ServerCertificateValidationCallback
            try {
                [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
                foreach ($url in @(
                        "https://$($Requirements.ExpectedFqdn)/ReportServer/ReportService2005.asmx",
                        "http://$($Requirements.ExpectedFqdn)/ReportServer/ReportService2005.asmx",
                        'http://localhost/ReportServer/ReportService2005.asmx'
                    )) {
                    try {
                        $response = Invoke-WebRequest -Uri $url -UseDefaultCredentials -UseBasicParsing `
                            -TimeoutSec 10 -ErrorAction Stop
                        if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 500) {
                            $endpointReady = $true
                            break
                        }
                    }
                    catch {
                        $endpointErrors += "$url`: $($_.Exception.Message)"
                    }
                }
            }
            finally {
                [Net.ServicePointManager]::ServerCertificateValidationCallback = $oldCallback
            }
            if (-not $endpointReady -and $endpointErrors.Count -gt 0) {
                $probeErrors += "ReportServer endpoints: $($endpointErrors -join ' | ')"
            }
            $surfaceReady = [bool]($serviceReady -and $endpointReady)
            $surfaceDetail = "reportService=$serviceReady, ReportServer endpoint=$endpointReady"
        }

        [pscustomobject]@{
            ProbeCompleted  = $true
            ComputerName    = "$env:COMPUTERNAME"
            IdentityReady   = [bool]("$env:COMPUTERNAME" -ieq "$($Requirements.ExpectedComputerName)")
            MissingFeatures = @($missing)
            FeatureEvidence = $featureEvidence
            PendingReboot   = @($pending)
            SiteServerAdmin = [bool]$adminReady
            SurfaceReady    = [bool]$surfaceReady
            SurfaceDetail   = $surfaceDetail
            Errors          = @($probeErrors)
            Warnings        = @($probeWarnings)
        }
    }

    try {
        if ($isLocal) {
            $guestState = & $guestProbe $requirements
        }
        else {
            $guestState = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN -ScriptBlock $guestProbe `
                -ArgumentList @($requirements) -OperationTimeoutMs 90000
        }
        $guestProbeReady = [bool]($guestState -and $guestState.ProbeCompleted)
        $identityReady = [bool]($guestState -and $guestState.IdentityReady)
        if ($guestState -and -not $identityReady) {
            $errors += "target identity: expected $shortName, reached $($guestState.ComputerName)"
        }
        $missingFeatures = @($guestState.MissingFeatures)
        $featureEvidence = "$($guestState.FeatureEvidence)"
        $pendingReboot = @($guestState.PendingReboot)
        $siteServerAdmin = [bool]($guestState.SiteServerAdmin)
        $roleSurfaceReady = [bool]($guestState.SurfaceReady)
        $roleSurfaceDetail = "$($guestState.SurfaceDetail)"
        $errors += @($guestState.Errors | Where-Object { $_ })
        $warnings += @($guestState.Warnings | Where-Object { $_ })
    }
    catch {
        $errors += "guest probe: $($_.Exception.Message)"
    }

    $ready = [bool](
        $dnsReady -and $rpcReady -and $smbReady -and $winRmReady -and
        $adminShareWriteReady -and $wmiReady -and $guestProbeReady -and
        $identityReady -and $siteServerAdmin -and $missingFeatures.Count -eq 0 -and
        $pendingReboot.Count -eq 0 -and $roleSurfaceReady -and
        $errors.Count -eq 0
    )
    $detail = "dns=$dnsReady [$($dnsAddresses -join ',')], RPC135=$rpcReady, SMB445=$smbReady, " +
        "WinRM5985=$winRmReady, ADMIN`$Write=$adminShareWriteReady, WMI=$wmiReady, " +
        "identity=$identityReady, siteServerAdmin=$siteServerAdmin, featureEvidence=[$featureEvidence], " +
        "unverifiedFeatures=[$($missingFeatures -join ',')], " +
        "pendingReboot=[$($pendingReboot -join ',')], roleSurface=[$roleSurfaceDetail]"
    if ($errors.Count -gt 0) {
        $detail += "; errors=$($errors -join ' | ')"
    }
    if ($warnings.Count -gt 0) {
        $detail += "; warnings=$($warnings -join ' | ')"
    }

    [pscustomobject]@{
        Ready                = $ready
        RoleName             = $RoleName
        ServerFQDN           = $ServerFQDN
        DnsReady             = $dnsReady
        DnsAddresses         = @($dnsAddresses)
        RpcReady             = $rpcReady
        SmbReady             = $smbReady
        WinRmReady           = $winRmReady
        AdminShareWriteReady = $adminShareWriteReady
        WmiReady             = $wmiReady
        GuestProbeReady      = $guestProbeReady
        IdentityReady        = $identityReady
        SiteServerAdmin      = $siteServerAdmin
        MissingFeatures      = @($missingFeatures)
        FeatureEvidence      = $featureEvidence
        PendingReboot        = @($pendingReboot)
        RoleSurfaceReady     = $roleSurfaceReady
        RoleSurfaceDetail    = $roleSurfaceDetail
        Errors               = @($errors)
        Warnings             = @($warnings)
        Detail               = $detail
    }
}

function Confirm-CMRoleTargetPrerequisites {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [Parameter(Mandatory = $true)]
        [ValidateSet('DP', 'MP', 'SUP', 'RP')]
        [string] $RoleName
    )

    $state = $null
    foreach ($attempt in 1..2) {
        $state = Get-CMRoleTargetPrerequisiteState -ServerFQDN $ServerFQDN -RoleName $RoleName
        if ($state.Ready) {
            Write-DscStatus "$RoleName producer prerequisites verified on $ServerFQDN ($($state.Detail))."
            return $true
        }
        if ($attempt -lt 2) {
            Write-DscStatus "$RoleName producer prerequisites are not ready on $ServerFQDN ($($state.Detail)). Retrying once in 10 seconds." -Warning
            Start-Sleep -Seconds 10
        }
    }

    Write-CMRoleProvisioningDiagnostics -RoleName "$RoleName prerequisite" -ServerFQDN $ServerFQDN
    $nextAction = 'rerun from Phase 3 after correcting the target.'
    if (@($state.PendingReboot | Where-Object { $_ }).Count -gt 0) {
        $nextAction = 'complete producer preparation and the target''s required Windows servicing reboot, correct any other reported prerequisite failures, then retry Phase 8. Do not clear reboot flags.'
        if (@($state.MissingFeatures | Where-Object { $_ }).Count -gt 0) {
            $nextAction += ' Rerun Phase 3 to repair the missing prerequisite features.'
        }
    }
    Write-DscStatus "$RoleName producer prerequisites failed on $ServerFQDN after 2 bounded attempts ($($state.Detail)). Role configuration was not requested; $nextAction" -Failure
    return $false
}

function Get-CMDistributionPointShareAccess {
    param([Parameter(Mandatory = $true)][string]$ServerFQDN, [switch]$ReadOnly)

    $job = $null
    try {
        $job = Start-Job -ArgumentList @($ServerFQDN, [bool]$ReadOnly) -ScriptBlock {
            param($Server, [bool]$OnlyRead)
            $path = "\\$Server\SMS_DP`$"
            try {
                if (($Server -split '\.')[0] -ieq $env:COMPUTERNAME) {
                    $path = (Get-SmbShare -Name 'SMS_DP$' -ErrorAction Stop).Path
                }
                $null = Get-Item -LiteralPath $path -Force -ErrorAction Stop
                $null = Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop | Select-Object -First 1
                if ($OnlyRead) { return [pscustomobject]@{ Ready = $true; Category = ''; Error = '' } }
                $probePath = Join-Path $path ".MemLabsDpAccess-$([guid]::NewGuid().ToString('N')).tmp"
                try {
                    Set-Content -LiteralPath $probePath -Value 'MemLabs DP producer access probe' -NoNewline -Encoding ASCII -ErrorAction Stop
                    Remove-Item -LiteralPath $probePath -Force -ErrorAction Stop
                    [pscustomobject]@{ Ready = $true; Category = ''; Error = '' }
                }
                catch {
                    try { Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue } catch {}
                    throw
                }
            }
            catch {
                $denied = $_.CategoryInfo.Category -eq 'PermissionDenied'
                for ($exception = $_.Exception; $exception; $exception = $exception.InnerException) {
                    if ($exception -is [UnauthorizedAccessException] -or ($exception.HResult -band 0xFFFF) -eq 5) { $denied = $true }
                }
                $category = if ($denied) { 'AccessDenied' } else { 'Unreadable' }
                [pscustomobject]@{ Ready = $false; Category = $category; Error = "$path : $($_.Exception.Message)" }
            }
        }
        if (-not (Wait-Job -Job $job -Timeout 20)) {
            return [pscustomobject]@{ Ready = $false; Category = 'TimedOut'; Error = 'SMS_DP$ access probe timed out after 20 seconds.' }
        }
        $result = @(Receive-Job -Job $job -ErrorAction Stop) | Select-Object -Last 1
        if (-not $result -or $result.Ready -isnot [bool]) { throw 'SMS_DP$ access probe returned no structured readiness result.' }
        return $result
    }
    catch {
        return [pscustomobject]@{ Ready = $false; Category = 'Unreadable'; Error = "SMS_DP$ access probe failed: $($_.Exception.Message)" }
    }
    finally {
        if ($job) {
            if ($job.State -eq 'Running') { Stop-Job -Job $job -ErrorAction SilentlyContinue }
            Remove-Job -Job $job -ErrorAction SilentlyContinue
        }
    }
}

function Repair-CMDistributionPointAccess {
    param([Parameter(Mandatory = $true)][string]$ServerFQDN)

    $repairScript = {
        param([string]$SiteAccount, [string]$SiteAccountSid)

        $changes = [System.Collections.Generic.List[string]]::new()
        $aclEvidence = [System.Collections.Generic.List[object]]::new()
        $getAclEvidence = {
            param([string]$Path, [string]$Stage)
            $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
            $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
            $owner = "$($acl.Owner)"
            if (-not $owner) {
                try { $owner = "$($acl.GetOwner([Security.Principal.SecurityIdentifier]))" } catch {}
            }
            $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                    ForEach-Object {
                        [pscustomobject]@{
                            IdentityReference = "$($_.IdentityReference)"
                            Rights            = "$($_.FileSystemRights)"
                            Access            = "$($_.AccessControlType)"
                            Inherited         = [bool]$_.IsInherited
                            InheritanceFlags  = "$($_.InheritanceFlags)"
                            PropagationFlags  = "$($_.PropagationFlags)"
                        }
                    })
            [pscustomobject]@{
                Stage = $Stage; Path = $Path; CreatedUtc = $item.CreationTimeUtc.ToString('o')
                ModifiedUtc = $item.LastWriteTimeUtc.ToString('o')
                Owner = $owner; AccessRulesProtected = [bool]$acl.AreAccessRulesProtected
                Sddl = $acl.GetSecurityDescriptorSddlForm([Security.AccessControl.AccessControlSections]::All)
                Rules = $rules
            }
        }
        $securityEvidence = @()
        try {
            $since = (Get-Date).AddDays(-7)
            $securityEvents = @(Get-WinEvent -FilterHashtable @{
                    LogName = 'Security'; StartTime = $since; Id = 4670, 4907, 4732, 4733
                } -MaxEvents 2000 -ErrorAction Stop)
            foreach ($securityEvent in $securityEvents) {
                $xml = [xml]$securityEvent.ToXml()
                $data = @{}
                foreach ($field in @($xml.Event.EventData.Data)) { $data["$($field.Name)"] = "$($field.'#text')" }
                $summary = @(
                    $data['SubjectUserName'], $data['ObjectName'], $data['TargetUserName'],
                    $data['MemberName'], $data['ProcessName'], $data['OldSd'], $data['NewSd']
                ) | Where-Object { $_ } | ForEach-Object { "$_" }
                $line = "$($securityEvent.Id) $($securityEvent.TimeCreated.ToUniversalTime().ToString('o')) $($summary -join ' ')"
                if ($line -match 'SMS_DP|Administrators|S-1-5-32-544|ADA-PS1SITE') {
                    $securityEvidence += $line
                }
            }
        }
        catch {
            $securityEvidence += "Security ACL/group audit query unavailable: $($_.Exception.Message)"
        }
        try {
            if ($SiteAccount -notmatch '\\[^\\]+\$$' -or $SiteAccountSid -notmatch '^S-1-5-21-(\d+-){3}\d+$') {
                throw 'The owning site computer account was not resolved to a domain SID.'
            }
            $administrators = Get-LocalGroup -SID ([Security.Principal.SecurityIdentifier]'S-1-5-32-544') -ErrorAction Stop
            $members = @(Get-LocalGroupMember -Group $administrators.Name -ErrorAction Stop)
            $share = Get-SmbShare -Name 'SMS_DP$' -ErrorAction Stop
            $root = [IO.Path]::GetFullPath("$($share.Path)").TrimEnd('\')
            if ($root -notmatch '^[A-Za-z]:\\SMS_DP\$$') { throw "Refusing automatic ACL repair outside a local drive's SMS_DP$ root: '$root'." }
            $shareAccess = @(Get-SmbShareAccess -Name 'SMS_DP$' -ErrorAction Stop)
            if (@($shareAccess | Where-Object { "$($_.AccessControlType)" -eq 'Deny' }).Count) {
                throw 'SMS_DP$ has an explicit share deny. Review the policy instead of overriding it.'
            }
            $paths = @($root)
            if (-not (Get-Service -Name 'SMS_EXECUTIVE' -ErrorAction SilentlyContinue)) {
                $paths += @((Join-Path $root 'sms'), (Join-Path $root 'sms\bin'))
            }
            $acls = @{}
            foreach ($path in $paths) {
                $acls[$path] = Get-Acl -LiteralPath $path -ErrorAction Stop
                $aclEvidence.Add((& $getAclEvidence -Path $path -Stage 'Before'))
                if (@($acls[$path].GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                            Where-Object { $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Deny }).Count) {
                    throw "'$path' has a deny ACE. Review the policy instead of resetting permissions."
                }
            }

            $siteComputerName = ($SiteAccount -split '\\')[-1].TrimEnd('$')
            if ($siteComputerName -ine $env:COMPUTERNAME -and
                @($members | Where-Object { "$($_.SID)" -eq $SiteAccountSid }).Count -eq 0) {
                Add-LocalGroupMember -Group $administrators.Name -Member $SiteAccountSid -ErrorAction Stop
                if (@(Get-LocalGroupMember -Group $administrators.Name -ErrorAction Stop |
                            Where-Object { "$($_.SID)" -eq $SiteAccountSid }).Count -eq 0) {
                    throw "Could not verify '$SiteAccount' in local Administrators."
                }
                $changes.Add("added owning site computer '$SiteAccount' ($SiteAccountSid) to local Administrators")
            }
            $adminAccount = ([Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value
            if (@($shareAccess | Where-Object {
                        "$($_.AccountName)" -in @($adminAccount, 'S-1-5-32-544') -and
                        "$($_.AccessControlType)" -eq 'Allow' -and "$($_.AccessRight)" -eq 'Full'
                    }).Count -eq 0) {
                $null = Grant-SmbShareAccess -Name 'SMS_DP$' -AccountName $adminAccount -AccessRight Full -Force -ErrorAction Stop
                $verifiedShare = @(Get-SmbShareAccess -Name 'SMS_DP$' -ErrorAction Stop | Where-Object {
                        "$($_.AccountName)" -in @($adminAccount, 'S-1-5-32-544') -and
                        "$($_.AccessControlType)" -eq 'Allow' -and "$($_.AccessRight)" -eq 'Full'
                    })
                if ($verifiedShare.Count -eq 0) { throw 'Could not verify the Administrators Full grant on SMS_DP$.' }
                $changes.Add('restored Administrators Full on the SMS_DP$ share')
            }
            foreach ($path in $paths) {
                $changed = $false
                foreach ($sidValue in @('S-1-5-18', 'S-1-5-32-544')) {
                    $rules = @($acls[$path].GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                            Where-Object {
                                $_.IdentityReference.Value -eq $sidValue -and
                                $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
                                ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -eq [Security.AccessControl.FileSystemRights]::FullControl -and
                                ($_.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -eq 0
                            })
                    if ($rules.Count) { continue }
                    $rule = [Security.AccessControl.FileSystemAccessRule]::new(
                        ([Security.Principal.SecurityIdentifier]$sidValue),
                        [Security.AccessControl.FileSystemRights]::FullControl,
                        ([Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [Security.AccessControl.InheritanceFlags]::ObjectInherit),
                        [Security.AccessControl.PropagationFlags]::None, [Security.AccessControl.AccessControlType]::Allow)
                    $acls[$path].SetAccessRule($rule)
                    $changed = $true
                }
                if (-not $changed) { continue }
                Set-Acl -LiteralPath $path -AclObject $acls[$path] -ErrorAction Stop
                $aclEvidence.Add((& $getAclEvidence -Path $path -Stage 'After'))
                $verifiedAcl = Get-Acl -LiteralPath $path -ErrorAction Stop
                foreach ($sidValue in @('S-1-5-18', 'S-1-5-32-544')) {
                    $verifiedRules = @($verifiedAcl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                            Where-Object {
                                $_.IdentityReference.Value -eq $sidValue -and
                                $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
                                ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -eq [Security.AccessControl.FileSystemRights]::FullControl -and
                                ($_.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -eq 0
                            })
                    if ($verifiedRules.Count -eq 0) { throw "Could not verify the required '$sidValue' grant on '$path'." }
                }
                $changes.Add("restored SYSTEM/Administrators Full on '$path' without an ACL reset")
            }
            [pscustomobject]@{
                Succeeded = $true; Changes = $changes.ToArray(); Error = ''
                AclEvidence = $aclEvidence.ToArray(); SecurityEvidence = @($securityEvidence)
            }
        }
        catch {
            [pscustomobject]@{
                Succeeded = $false; Changes = $changes.ToArray(); Error = $_.Exception.Message
                AclEvidence = $aclEvidence.ToArray(); SecurityEvidence = @($securityEvidence)
            }
        }
    }
    try {
        $computer = Get-CimInstance -ClassName Win32_ComputerSystem -OperationTimeoutSec 10 -ErrorAction Stop
        if (-not $computer.PartOfDomain -or -not $computer.Domain -or -not $computer.Name) {
            throw 'The owning site server domain identity could not be established.'
        }
        $account = [Security.Principal.NTAccount]::new("$($computer.Domain)", "$($computer.Name)`$")
        $sid = $account.Translate([Security.Principal.SecurityIdentifier]).Value
        $result = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN -ScriptBlock $repairScript `
            -ArgumentList @($account.Value, $sid) -OperationTimeoutMs 90000
        if (-not $result -or $result.Succeeded -isnot [bool]) { throw 'DP access repair returned no structured result.' }
        return $result
    }
    catch {
        return [pscustomobject]@{ Succeeded = $false; Changes = @(); Error = $_.Exception.Message }
    }
}

function Confirm-CMDistributionPointAccess {
    param(
        [Parameter(Mandatory = $true)][string]$ServerFQDN,
        [Parameter(Mandatory = $true)][string]$SiteCode,
        [Parameter(Mandatory = $true)][object]$Readiness
    )

    if ($Readiness.AccessErrorCategory -ne 'AccessDenied') { return $true }
    Write-DscStatus "DP '$ServerFQDN' is registered but required SMS_DP$ access is denied. Checking the owning site computer and standard DP permissions." -Warning
    $repair = Repair-CMDistributionPointAccess -ServerFQDN $ServerFQDN
    foreach ($change in @($repair.Changes)) { Write-DscStatus "DP access repair on $ServerFQDN`: $change" }
    foreach ($acl in @($repair.AclEvidence)) {
        Write-DscStatus "DP ACL evidence on $ServerFQDN`: stage=$($acl.Stage) path=$($acl.Path) owner=$($acl.Owner) protected=$($acl.AccessRulesProtected) createdUtc=$($acl.CreatedUtc) modifiedUtc=$($acl.ModifiedUtc) sddl=$($acl.Sddl) rules=$(@($acl.Rules | ForEach-Object { "$($_.IdentityReference):$($_.Rights):$($_.Access):inherited=$($_.Inherited)" }) -join ';')"
    }
    foreach ($security in @($repair.SecurityEvidence | Select-Object -Last 50)) {
        Write-DscStatus "DP ACL-origin security evidence on $ServerFQDN`: $security"
    }
    if (-not $repair.Succeeded) {
        Write-DscStatus "DP access repair on $ServerFQDN failed: $($repair.Error). No content-library ACL reset or deny-policy override is attempted." -Failure
        return $false
    }
    $verified = Get-CMDistributionPointReadiness -ServerFQDN $ServerFQDN -SiteCode $SiteCode
    if (-not $verified.AccessReady) {
        Write-DscStatus "DP access remains unverified on $ServerFQDN after checking required grants ($($verified.Detail)). Check authentication, share/NTFS denies and the site-system installation account; refusing another blind content wait." -Failure
        return $false
    }
    return $true
}

function Get-CMDistributionPointReadiness {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [Parameter(Mandatory = $true)]
        [string] $SiteCode,
        [switch] $ReadOnly
    )

    $shortName = ($ServerFQDN -split '\.')[0]
    $configuration = $null
    $providerInfo = $null
    $shareReady = $false
    $siteServerAdmin = $false
    $access = [pscustomobject]@{ Ready = $false; Category = 'NotMeasured'; Error = '' }
    $errors = @()
    try {
        $configuration = Get-CMDistributionPoint -SiteSystemServerName $ServerFQDN -SiteCode $SiteCode -ErrorAction Stop
    }
    catch { $errors += "configuration: $($_.Exception.Message)" }
    try {
        $providerInfo = Get-WmiObject -Namespace "root\SMS\site_$SiteCode" -Class SMS_DistributionPointInfo `
            -ErrorAction Stop | Where-Object {
                $serverName = "$($_.ServerName)".TrimStart('\')
                $networkPath = "$($_.NetworkOSPath)".TrimStart('\')
                $serverName -ieq $ServerFQDN -or $serverName -ieq $shortName -or
                $networkPath -ieq $ServerFQDN -or $networkPath -ieq $shortName
            } | Select-Object -First 1
    }
    catch { $errors += "provider: $($_.Exception.Message)" }
    try {
        $computer = Get-CimInstance -ClassName Win32_ComputerSystem -OperationTimeoutSec 10 -ErrorAction Stop
        $guest = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN `
            -ArgumentList @("$env:COMPUTERNAME", "$($computer.Domain)") -ScriptBlock {
                param([string]$SiteComputer, [string]$SiteDomain)
                $share = Get-SmbShare -Name 'SMS_DP$' -ErrorAction SilentlyContinue
                $adminReady = $SiteComputer -ieq $env:COMPUTERNAME
                if ($share -and -not $adminReady) {
                    $account = [Security.Principal.NTAccount]::new($SiteDomain, "$SiteComputer`$")
                    $sid = $account.Translate([Security.Principal.SecurityIdentifier]).Value
                    $administrators = Get-LocalGroup -SID ([Security.Principal.SecurityIdentifier]'S-1-5-32-544') -ErrorAction Stop
                    $adminReady = @(Get-LocalGroupMember -Group $administrators.Name -ErrorAction Stop |
                            Where-Object { "$($_.SID)" -eq $sid }).Count -gt 0
                }
                [pscustomobject]@{ ShareReady = [bool]$share; SiteServerAdmin = $adminReady }
            }
        $shareReady = [bool]($guest -and $guest.ShareReady)
        $siteServerAdmin = [bool]($guest -and $guest.SiteServerAdmin)
    }
    catch { $errors += "SMS_DP`$: $($_.Exception.Message)" }
    if ($configuration -and $providerInfo -and $shareReady) {
        if ($siteServerAdmin) { $access = Get-CMDistributionPointShareAccess -ServerFQDN $ServerFQDN -ReadOnly:$ReadOnly }
        else {
            $access = [pscustomobject]@{ Ready = $false; Category = 'AccessDenied'; Error = "Owning site computer '$env:COMPUTERNAME`$' is not a local Administrator on the DP." }
        }
        if (-not $access.Ready) { $errors += "SMS_DP`$ content access: $($access.Error)" }
    }

    [pscustomobject]@{
        Ready                = [bool]($configuration -and $providerInfo -and $shareReady -and $access.Ready)
        ConfigurationVisible = [bool]$configuration
        ProviderVisible      = [bool]$providerInfo
        ShareReady           = [bool]$shareReady
        SiteServerAdmin      = $siteServerAdmin
        AccessReady          = [bool]$access.Ready
        AccessErrorCategory  = "$($access.Category)"
        Detail               = "configuration=$([bool]$configuration), providerInfo=$([bool]$providerInfo), SMS_DP`$=$([bool]$shareReady), contentAccess=$([bool]$access.Ready)$(if ($errors.Count) { "; errors=$($errors -join ' | ')" })"
    }
}

function Get-CMManagementPointReadiness {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [Parameter(Mandatory = $true)]
        [string] $SiteCode
    )

    $configuration = $null
    $guestState = $null
    $errors = @()
    try {
        $configuration = Get-CMManagementPoint -SiteSystemServerName $ServerFQDN -SiteCode $SiteCode -ErrorAction Stop
    }
    catch { $errors += "configuration: $($_.Exception.Message)" }
    try {
        $guestState = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN -ScriptBlock {
            $registryReady = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\SMS\MP'
            $iisReady = $false
            $probeErrors = @()
            try {
                Import-Module WebAdministration -ErrorAction Stop
                $iisReady = Test-Path -LiteralPath 'IIS:\Sites\Default Web Site\SMS_MP' -ErrorAction Stop
            }
            catch { $probeErrors += "IIS: $($_.Exception.Message)" }
            [pscustomobject]@{
                RegistryReady = [bool]$registryReady
                IisReady      = [bool]$iisReady
                W3SvcRunning  = [bool]((Get-Service -Name W3SVC -ErrorAction SilentlyContinue).Status -eq 'Running')
                Errors        = @($probeErrors)
            }
        }
        $errors += @($guestState.Errors | Where-Object { $_ })
    }
    catch { $errors += "guest: $($_.Exception.Message)" }

    $registryReady = [bool]($guestState -and $guestState.RegistryReady)
    $iisReady = [bool]($guestState -and $guestState.IisReady)
    $w3SvcRunning = [bool]($guestState -and $guestState.W3SvcRunning)
    [pscustomobject]@{
        Ready                = [bool]($configuration -and $registryReady -and $iisReady -and $w3SvcRunning)
        ConfigurationVisible = [bool]$configuration
        RegistryReady        = $registryReady
        IisReady             = $iisReady
        W3SvcRunning         = $w3SvcRunning
        Detail               = "configuration=$([bool]$configuration), registry=$registryReady, SMS_MP=$iisReady, W3SVC=$w3SvcRunning$(if ($errors.Count) { "; errors=$($errors -join ' | ')" })"
    }
}

function Get-CMSoftwareUpdatePointReadiness {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [Parameter(Mandatory = $true)]
        [string] $SiteCode
    )

    $configuration = $null
    $guestState = $null
    $errors = @()
    try {
        $configuration = Get-CMSoftwareUpdatePoint -SiteCode $SiteCode -SiteSystemServerName $ServerFQDN -ErrorAction Stop
    }
    catch { $errors += "configuration: $($_.Exception.Message)" }
    try {
        $guestState = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN -ScriptBlock {
            $serviceReady = [bool]((Get-Service -Name WsusService -ErrorAction SilentlyContinue).Status -eq 'Running')
            $poolReady = $false
            try {
                Import-Module WebAdministration -ErrorAction Stop
                $poolReady = [bool]((Get-WebAppPoolState -Name WsusPool -ErrorAction Stop).Value -eq 'Started')
            }
            catch {}
            $portReady = [bool](Get-NetTCPConnection -State Listen -LocalPort 8530, 8531 -ErrorAction SilentlyContinue |
                    Select-Object -First 1)
            $apiReady = $false
            try {
                [void][Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
                $apiReady = [bool]([Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer())
            }
            catch {}
            [pscustomobject]@{
                ServiceReady = $serviceReady
                PoolReady    = $poolReady
                PortReady    = $portReady
                ApiReady     = $apiReady
            }
        }
    }
    catch { $errors += "guest: $($_.Exception.Message)" }

    $serviceReady = [bool]($guestState -and $guestState.ServiceReady)
    $poolReady = [bool]($guestState -and $guestState.PoolReady)
    $portReady = [bool]($guestState -and $guestState.PortReady)
    $apiReady = [bool]($guestState -and $guestState.ApiReady)
    [pscustomobject]@{
        Ready                = [bool]($configuration -and $serviceReady -and $poolReady -and $portReady -and $apiReady)
        ConfigurationVisible = [bool]$configuration
        ServiceReady         = $serviceReady
        PoolReady            = $poolReady
        PortReady            = $portReady
        ApiReady             = $apiReady
        Detail               = "configuration=$([bool]$configuration), WsusService=$serviceReady, WsusPool=$poolReady, port=$portReady, API=$apiReady$(if ($errors.Count) { "; errors=$($errors -join ' | ')" })"
    }
}

function Confirm-CMWsusPoolHardening {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN
    )

    $probe = {
        function Get-WsusPoolPropertyValue {
            param(
                [Parameter(Mandatory = $true)][string] $Path,
                [Parameter(Mandatory = $true)][string] $Name
            )

            $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop
            $namedProperty = $item.PSObject.Properties[$Name]
            if ($namedProperty) { return $namedProperty.Value }
            $valueProperty = $item.PSObject.Properties['Value']
            if ($valueProperty) { return $valueProperty.Value }
            return $null
        }

        $result = [ordered]@{
            Ready   = $false
            Changed = $false
            Detail  = ''
            Error   = $null
        }
        try {
            Import-Module WebAdministration -ErrorAction Stop
            $poolPath = 'IIS:\AppPools\WsusPool'
            if (-not (Test-Path -LiteralPath $poolPath)) {
                throw "WsusPool was not found at $poolPath"
            }
            $settings = @(
                @{ Name = 'recycling.periodicRestart.privateMemory'; Value = 0 }
                @{ Name = 'recycling.periodicRestart.requests'; Value = 0 }
                @{ Name = 'recycling.periodicRestart.time'; Value = [TimeSpan]::Zero }
                @{ Name = 'queueLength'; Value = 25000 }
                @{ Name = 'processModel.idleTimeout'; Value = [TimeSpan]::Zero }
                @{ Name = 'failure.rapidFailProtection'; Value = $false }
            )
            # ConfigureWSUS also sets startMode=AlwaysRunning. Do not hard-gate it
            # here: on Server 2022 WebAdministration returns no value for that
            # attribute through Get-ItemProperty even while appcmd reports
            # AlwaysRunning. Pool state plus the recycle/queue settings above are
            # the portable convergence surface.
            foreach ($setting in $settings) {
                $current = Get-WsusPoolPropertyValue -Path $poolPath -Name $setting.Name
                if ("$current" -ne "$($setting.Value)") {
                    Set-ItemProperty -Path $poolPath -Name $setting.Name -Value $setting.Value -ErrorAction Stop
                    $result.Changed = $true
                }
            }
            if ($result.Changed) {
                Restart-WebAppPool -Name WsusPool -ErrorAction Stop
                Start-Sleep -Seconds 2
            }

            $privateMemory = [long](Get-WsusPoolPropertyValue -Path $poolPath `
                    -Name recycling.periodicRestart.privateMemory)
            $requests = [long](Get-WsusPoolPropertyValue -Path $poolPath `
                    -Name recycling.periodicRestart.requests)
            $periodicRestart = [TimeSpan](Get-WsusPoolPropertyValue -Path $poolPath `
                    -Name recycling.periodicRestart.time)
            $queueLength = [long](Get-WsusPoolPropertyValue -Path $poolPath -Name queueLength)
            $idleTimeout = [TimeSpan](Get-WsusPoolPropertyValue -Path $poolPath `
                    -Name processModel.idleTimeout)
            $rapidFailProtection = [bool](Get-WsusPoolPropertyValue -Path $poolPath `
                    -Name failure.rapidFailProtection)
            $state = "$((Get-WebAppPoolState -Name WsusPool -ErrorAction Stop).Value)"
            $result.Ready = $privateMemory -eq 0 -and $requests -eq 0 -and
                $periodicRestart -eq [TimeSpan]::Zero -and $queueLength -ge 25000 -and
                $idleTimeout -eq [TimeSpan]::Zero -and -not $rapidFailProtection -and
                $state -eq 'Started'
            $result.Detail = "privateMemory=$privateMemory, requests=$requests, periodicRestart=$periodicRestart, queueLength=$queueLength, idleTimeout=$idleTimeout, rapidFailProtection=$rapidFailProtection, state=$state"
        }
        catch {
            $result.Error = $_.Exception.Message
        }
        [pscustomobject]$result
    }

    $lastState = $null
    foreach ($attempt in 1..2) {
        try {
            $lastState = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN `
                -ScriptBlock $probe -OperationTimeoutMs 60000
        }
        catch {
            $lastState = [pscustomobject]@{
                Ready = $false; Changed = $false; Detail = ''; Error = $_.Exception.Message
            }
        }
        if ($lastState.Ready) {
            $action = if ($lastState.Changed) { 'repaired and verified' } else { 'verified' }
            Write-DscStatus "WsusPool on $ServerFQDN was $action ($($lastState.Detail))."
            return $true
        }
        if ($attempt -lt 2) {
            Write-DscStatus "WsusPool on $ServerFQDN is not hardened ($($lastState.Detail); error=$($lastState.Error)). Retrying once in 5 seconds." -Warning
            Start-Sleep -Seconds 5
        }
    }

    Write-DscStatus "WsusPool on $ServerFQDN could not be hardened after 2 attempts ($($lastState.Detail); error=$($lastState.Error))." -Warning
    return $false
}

function Test-CMWsusReplicaContractMismatch {
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $ErrorText
    )

    return [bool]($ErrorText -match
        "(?is)spGetUpdatesForBulkHideInReplicaSync.+expects parameter\s+'?@xmlAllUpdateIds'?.+not supplied")
}

function Get-CMWsusPostinstallArguments {
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $SqlServerName,
        [Parameter(Mandatory = $true)]
        [string] $ContentPath
    )

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('postinstall')
    if (-not [string]::IsNullOrWhiteSpace($SqlServerName) -and
        $SqlServerName -notmatch '(?i)(MICROSOFT##WID|##WID|\\pipe\\MICROSOFT##WID)') {
        $arguments.Add("SQL_INSTANCE_NAME=$SqlServerName")
    }
    $arguments.Add("CONTENT_DIR=$ContentPath")
    return [string[]]$arguments.ToArray()
}

function Wait-CMWsusPostinstallProgress {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Diagnostics.Process] $Process,
        [Parameter(Mandatory = $true)]
        [string[]] $OutputPaths,
        [ValidateRange(100, 60000)]
        [int] $PollMilliseconds = 10000,
        [ValidateRange(1000, 86400000)]
        [int] $StallMilliseconds = 1800000
    )

    $startedUtc = [DateTime]::UtcNow
    $lastProgressUtc = $startedUtc
    $progressEvents = 0
    $lastFingerprint = ''

    $getProgressFingerprint = {
        $signals = [System.Collections.Generic.List[string]]::new()
        $trackedPaths = [System.Collections.Generic.List[string]]::new()
        foreach ($path in @($OutputPaths)) {
            if (-not [string]::IsNullOrWhiteSpace($path)) { $trackedPaths.Add($path) }
        }
        foreach ($tempRoot in @($env:TEMP, (Join-Path $env:windir 'Temp'))) {
            if ([string]::IsNullOrWhiteSpace($tempRoot) -or
                -not (Test-Path -LiteralPath $tempRoot -PathType Container)) {
                continue
            }
            foreach ($tempLog in @(Get-ChildItem -LiteralPath $tempRoot -File -ErrorAction SilentlyContinue |
                    Where-Object {
                        $_.LastWriteTimeUtc -ge $startedUtc.AddMinutes(-5) -and
                        $_.Name -match '(?i)^WSUS.*\.(log|tmp)$'
                    })) {
                $trackedPaths.Add($tempLog.FullName)
            }
        }

        foreach ($path in @($trackedPaths | Select-Object -Unique)) {
            try {
                $item = Get-Item -LiteralPath $path -ErrorAction Stop
                $signals.Add("file=$path|bytes=$($item.Length)|write=$($item.LastWriteTimeUtc.Ticks)")
            }
            catch { }
        }

        try {
            $processState = Get-CimInstance -ClassName Win32_Process `
                -Filter "ProcessId = $($Process.Id)" -OperationTimeoutSec 5 `
                -ErrorAction Stop
            if ($processState) {
                $signals.Add(
                    "io=$($processState.ReadOperationCount)/$($processState.WriteOperationCount)/" +
                    "$($processState.OtherOperationCount)/$($processState.ReadTransferCount)/" +
                    "$($processState.WriteTransferCount)/$($processState.OtherTransferCount)"
                )
            }
        }
        catch { }

        return (@($signals | Sort-Object) -join ';')
    }

    $lastFingerprint = & $getProgressFingerprint
    while (-not $Process.WaitForExit($PollMilliseconds)) {
        $Process.Refresh()
        $fingerprint = & $getProgressFingerprint
        if ($fingerprint -ne $lastFingerprint) {
            $lastFingerprint = $fingerprint
            $lastProgressUtc = [DateTime]::UtcNow
            $progressEvents++
        }

        $elapsedSeconds = [int]([DateTime]::UtcNow - $startedUtc).TotalSeconds
        $stalledSeconds = [int]([DateTime]::UtcNow - $lastProgressUtc).TotalSeconds
        $cpuSeconds = 0
        try { $cpuSeconds = [math]::Round($Process.TotalProcessorTime.TotalSeconds, 1) } catch { }
        Write-Progress -Activity 'WSUS postinstall repair' `
            -Status "elapsed=${elapsedSeconds}s; no observable progress=${stalledSeconds}s; progressEvents=$progressEvents; processCpu=${cpuSeconds}s" `
            -PercentComplete -1

        if (($stalledSeconds * 1000) -ge $StallMilliseconds) {
            $tails = [System.Collections.Generic.List[string]]::new()
            foreach ($path in @($OutputPaths)) {
                try {
                    $tail = (Get-Content -LiteralPath $path -Tail 6 -ErrorAction Stop) -join ' | '
                    if ($tail) { $tails.Add("$path`: $tail") }
                }
                catch { }
            }
            try { Stop-Process -Id $Process.Id -Force -ErrorAction Stop } catch { }
            try { [void]$Process.WaitForExit(5000) } catch { }
            $stallMinutes = [math]::Round($StallMilliseconds / 60000, 1)
            throw "wsusutil postinstall made no observable progress for $stallMinutes minute(s) " +
                "(elapsed=${elapsedSeconds}s, progressEvents=$progressEvents, signal='$lastFingerprint'). " +
                "Output tail: $($tails -join ' || ')"
        }
    }

    Write-Progress -Activity 'WSUS postinstall repair' -Completed
    $Process.WaitForExit()
    $Process.Refresh()
    return [pscustomobject]@{
        ElapsedSeconds         = [int]([DateTime]::UtcNow - $startedUtc).TotalSeconds
        LastProgressAgeSeconds = [int]([DateTime]::UtcNow - $lastProgressUtc).TotalSeconds
        ProgressEvents         = $progressEvents
    }
}

function Invoke-CMWsusReplicaHealthCheck {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [switch] $RepairContractMismatch
    )

    $probe = {
        param(
            [bool] $AllowRepair,
            [string] $PostinstallArgumentBuilderText,
            [string] $PostinstallProgressMonitorText
        )

        $result = [ordered]@{
            Server             = $env:COMPUTERNAME
            ProbeSucceeded     = $false
            WsusRunning        = $false
            LastResult         = 'Unknown'
            LastError          = ''
            LastErrorText      = ''
            PoolUp             = $false
            Phase              = ''
            ProcessedItems     = -1
            TotalItems         = -1
            UpdateCount        = -1
            ContractMismatch   = $false
            RepairAttempted    = $false
            RepairSucceeded    = $false
            PostinstallExitCode = $null
            Detail             = ''
        }

        try {
            [void][System.Reflection.Assembly]::LoadWithPartialName(
                'Microsoft.UpdateServices.Administration')
            $wsus = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer()
            $subscription = $wsus.GetSubscription()
            $result.WsusRunning =
                "$($subscription.GetSynchronizationStatus())" -eq 'Running'
            if ($result.WsusRunning) {
                $progress = $subscription.GetSynchronizationProgress()
                $result.Phase = "$($progress.Phase)"
                $result.ProcessedItems = [int]$progress.ProcessedItems
                $result.TotalItems = [int]$progress.TotalItems
            }
            Import-Module WebAdministration -ErrorAction Stop
            $result.PoolUp = (Get-WebAppPoolState -Name WsusPool -ErrorAction Stop).Value -eq 'Started'

            $history = @($subscription.GetSynchronizationHistory() |
                Sort-Object StartTime -Descending | Select-Object -First 1)
            if ($history.Count -gt 0) {
                $latest = $history[0]
                $result.LastResult = "$($latest.Result)"
                $result.LastError = "$($latest.Error)"
                $result.LastErrorText = "$($latest.ErrorText)"
            }
            $result.ProbeSucceeded = $true
            $result.ContractMismatch = [bool]($result.LastErrorText -match
                "(?is)spGetUpdatesForBulkHideInReplicaSync.+expects parameter\s+'?@xmlAllUpdateIds'?.+not supplied")
            if (-not $result.ContractMismatch -or -not $AllowRepair -or $result.WsusRunning) {
                $result.RepairSucceeded = -not $result.ContractMismatch
                $result.Detail = if ($result.ContractMismatch -and $result.WsusRunning) {
                    'Prior sync reported a WSUS replica API/SUSDB contract mismatch; native synchronization is active, so repair is deferred'
                }
                elseif ($result.ContractMismatch) {
                    'WSUS replica API/SUSDB contract mismatch detected'
                }
                else {
                    "LastResult=$($result.LastResult), Running=$($result.WsusRunning), Error=$($result.LastError), ErrorText=$($result.LastErrorText)"
                }
                return [pscustomobject]$result
            }

            $result.RepairAttempted = $true
            $wsusUtil = Join-Path $env:ProgramFiles 'Update Services\Tools\WsusUtil.exe'
            if (-not (Test-Path -LiteralPath $wsusUtil -PathType Leaf)) {
                throw "wsusutil.exe was not found at '$wsusUtil'"
            }
            $setup = Get-ItemProperty `
                -Path 'HKLM:\SOFTWARE\Microsoft\Update Services\Server\Setup' `
                -ErrorAction Stop
            $contentPath = "$($setup.ContentDir)"
            if ([string]::IsNullOrWhiteSpace($contentPath)) {
                throw 'WSUS ContentDir is empty in the server setup registry'
            }
            $sqlServerName = "$($setup.SqlServerName)"
            $argumentBuilder = [scriptblock]::Create($PostinstallArgumentBuilderText)
            $progressMonitor = [scriptblock]::Create($PostinstallProgressMonitorText)
            $arguments = @(& $argumentBuilder -SqlServerName $sqlServerName `
                    -ContentPath $contentPath)

            $stdoutPath = [System.IO.Path]::GetTempFileName()
            $stderrPath = [System.IO.Path]::GetTempFileName()
            $process = $null
            try {
                $process = Start-Process -FilePath $wsusUtil -ArgumentList $arguments `
                    -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath `
                    -WindowStyle Hidden -PassThru -ErrorAction Stop
                $monitorResult = & $progressMonitor -Process $process `
                    -OutputPaths @($stdoutPath, $stderrPath)
                $result.PostinstallExitCode = [int]$process.ExitCode
                $output = @(
                    [System.IO.File]::ReadAllText($stdoutPath)
                    [System.IO.File]::ReadAllText($stderrPath)
                ) -join "`n"
                if ($process.ExitCode -ne 0 -or
                    $output -match '(?im)^\s*(Fatal Error|Exception|Post install failed)') {
                    $tail = (($output -split '\r?\n' | Select-Object -Last 12) -join ' | ').Trim()
                    throw "wsusutil postinstall failed (exit $($process.ExitCode)): $tail"
                }
            }
            finally {
                foreach ($path in @($stdoutPath, $stderrPath)) {
                    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
                }
            }

            Restart-Service -Name WsusService -Force -ErrorAction Stop
            try {
                Import-Module WebAdministration -ErrorAction Stop
                if (Test-Path -LiteralPath 'IIS:\AppPools\WsusPool') {
                    Restart-WebAppPool -Name WsusPool -ErrorAction Stop
                }
            }
            catch {
                throw "WSUS postinstall succeeded, but WsusPool restart failed: $($_.Exception.Message)"
            }
            [void][Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer()
            $result.RepairSucceeded = $true
            $result.Detail =
                "wsusutil postinstall repaired the local WSUS database contract " +
                "(SQL='$sqlServerName', ContentDir='$contentPath', elapsed=$($monitorResult.ElapsedSeconds)s, " +
                "progressEvents=$($monitorResult.ProgressEvents))"
        }
        catch {
            $result.ProbeSucceeded = $false
            $result.Detail = $_.Exception.Message
        }

        return [pscustomobject]$result
    }

    try {
        $argumentBuilderText = ${function:Get-CMWsusPostinstallArguments}.ToString()
        $progressMonitorText = ${function:Wait-CMWsusPostinstallProgress}.ToString()
        $state = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN `
            -ScriptBlock $probe -ArgumentList @(
                [bool]$RepairContractMismatch, $argumentBuilderText,
                $progressMonitorText
            ) `
            -OperationTimeoutMs 300000
        $state = @($state | Where-Object { $_ -and
                $_.PSObject.Properties.Name -contains 'ProbeSucceeded' }) | Select-Object -Last 1
    }
    catch {
        $state = [pscustomobject]@{
            Server = $ServerFQDN; ProbeSucceeded = $false; WsusRunning = $false
            LastResult = 'Unknown'; LastError = ''; LastErrorText = ''
            ContractMismatch = $false; RepairAttempted = $false
            RepairSucceeded = $false; PostinstallExitCode = $null
            Detail = $_.Exception.Message
        }
    }

    if (-not $state) {
        $state = [pscustomobject]@{
            Server = $ServerFQDN; ProbeSucceeded = $false; WsusRunning = $false
            LastResult = 'Unknown'; LastError = ''; LastErrorText = ''
            ContractMismatch = $false; RepairAttempted = $false
            RepairSucceeded = $false; PostinstallExitCode = $null
            Detail = 'WSUS replica health probe returned no structured result'
        }
    }

    $level = if (-not $state.ProbeSucceeded -or
        ($state.ContractMismatch -and -not $state.RepairSucceeded -and -not $state.WsusRunning)) {
        'Failure'
    }
    else {
        ''
    }
    $message = "WSUS replica health on $ServerFQDN`: LastResult=$($state.LastResult), " +
        "Running=$($state.WsusRunning), ContractMismatch=$($state.ContractMismatch), " +
        "RepairAttempted=$($state.RepairAttempted), RepairSucceeded=$($state.RepairSucceeded); " +
        "$($state.Detail)"
    if ($level -eq 'Failure') {
        Write-DscStatus $message -Failure
    }
    else {
        Write-DscStatus $message
    }
    return $state
}

function New-MemLabsClientCertificateMutex {
    param([Parameter(Mandatory)][string]$Name)

    $security = [Security.AccessControl.MutexSecurity]::new()
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $callerSid = $identity.User }
    finally { $identity.Dispose() }
    foreach ($sid in @(
            [Security.Principal.SecurityIdentifier]::new('S-1-5-18'),
            [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'),
            $callerSid
        )) {
        $rule = [Security.AccessControl.MutexAccessRule]::new(
            $sid, [Security.AccessControl.MutexRights]::FullControl, [Security.AccessControl.AccessControlType]::Allow)
        $security.AddAccessRule($rule)
    }
    $created = $false
    if ($PSVersionTable.PSEdition -eq 'Core') {
        return [Threading.MutexAcl]::Create($false, $Name, [ref]$created, $security)
    }
    return [Threading.Mutex]::new($false, $Name, [ref]$created, $security)
}

function Invoke-MemLabsClientCertificateStateLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$StateDirectory,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList,
        [ValidateRange(0, 30)][int]$TimeoutSeconds = 10
    )

    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $pathBytes = [Text.Encoding]::UTF8.GetBytes([IO.Path]::GetFullPath($StateDirectory).ToUpperInvariant())
        $key = [BitConverter]::ToString($hash.ComputeHash($pathBytes)).Replace('-', '')
    }
    finally { $hash.Dispose() }
    $mutex = $null
    $owned = $false
    try {
        $mutex = New-MemLabsClientCertificateMutex -Name "Global\MemLabs_PkiPrestage_$key"
        try { $owned = $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds)) }
        catch [Threading.AbandonedMutexException] { $owned = $true }
        if (-not $owned) { throw "Timed out acquiring PKI pre-stage state lock for '$StateDirectory'." }
        & $ScriptBlock @ArgumentList
    }
    finally {
        if ($mutex) {
            try { if ($owned) { $mutex.ReleaseMutex() } }
            finally { $mutex.Dispose() }
        }
    }
}

function Assert-MemLabsClientCertificateReceipt {
    param(
        [Parameter(Mandatory)]$Receipt,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$RequestId,
        [Parameter(Mandatory)][string[]]$Targets
    )

    if ($Receipt.RunId -isnot [string] -or $Receipt.RequestId -isnot [string] -or
        $Receipt.RunId -ne $RunId -or $Receipt.RequestId -ne $RequestId -or
        $Receipt.Success -isnot [bool]) {
        throw 'Invalid PKI pre-stage receipt identity or Boolean Success value.'
    }
    $expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($target in $Targets) {
        if ([string]::IsNullOrWhiteSpace($target)) { throw 'PKI pre-stage target names must not be empty.' }
        [void]$expected.Add($target)
    }
    $rows = @($Receipt.Results)
    if ($rows.Count -ne $expected.Count) {
        throw "Invalid PKI pre-stage receipt: expected $($expected.Count) target result(s), received $($rows.Count)."
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows) {
        if ($row.Target -isnot [string] -or -not $expected.Contains($row.Target) -or
            -not $seen.Add($row.Target) -or $row.Ready -isnot [bool]) {
            throw 'Invalid PKI pre-stage receipt: missing, duplicate, unrequested, or untyped target result.'
        }
        if ($Receipt.Success -and -not $row.Ready) {
            throw "Invalid PKI pre-stage receipt: success claimed while '$($row.Target)' is not ready."
        }
    }
    if (-not $Receipt.Success -and @($rows | Where-Object { -not $_.Ready }).Count -eq 0) {
        throw 'Invalid PKI pre-stage receipt: failure summary contradicts all-ready target results.'
    }
}

function Publish-MemLabsClientCertificateReceipt {
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][string]$ExpectedRunId,
        [Parameter(Mandatory)][string]$ExpectedRequestId
    )

    $receipt = $Json | ConvertFrom-Json -ErrorAction Stop
    # Request publication and receipt commit share this lock, not just an atomic rename.
    Invoke-MemLabsClientCertificateStateLock -StateDirectory $Root -ScriptBlock {
        param($directory, $value, $runId, $requestId)
        $expected = (Get-Content -LiteralPath (Join-Path $directory 'ScriptWorkflow.expected.runid') -Raw -ErrorAction Stop).Trim()
        if ($expected -ne $runId) { throw 'Deployment changed before PKI pre-stage receipt could be written.' }
        $current = Read-ScriptWorkflowData -ConfigurationFile (Join-Path $directory 'ScriptWorkflow.pki-request.json') `
            -RequiredSteps @('RunId', 'RequestId', 'Targets')
        if ($current.RunId -ne $runId -or $current.RequestId -ne $requestId) {
            return [pscustomobject]@{
                Status = 'Superseded'; RunId = $runId; RequestId = $requestId
                CurrentRequestId = $current.RequestId
            }
        }
        Assert-MemLabsClientCertificateReceipt -Receipt $value -RunId $runId -RequestId $requestId -Targets @($current.Targets)
        Write-ScriptWorkflowJsonAtomic -Configuration $value -ConfigurationFile (Join-Path $directory 'ScriptWorkflow.pki-result.json')
        [pscustomobject]@{ Status = 'Written'; RunId = $runId; RequestId = $requestId }
    } -ArgumentList @($Root, $receipt, $ExpectedRunId, $ExpectedRequestId)
}

function Wait-MemLabsClientCertificatePrestage {
    param(
        [Parameter(Mandatory = $true)][string] $RunId,
        [Parameter(Mandatory = $true)][string[]] $Targets
    )

    $root = 'C:\staging\DSC'
    $seenTargets = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $normalizedTargets = [Collections.Generic.List[string]]::new()
    foreach ($target in $Targets) {
        if ([string]::IsNullOrWhiteSpace($target)) { throw 'PKI pre-stage target names must not be empty.' }
        if ($seenTargets.Add($target)) { $normalizedTargets.Add($target) }
    }
    $Targets = $normalizedTargets.ToArray()
    $requestId = [guid]::NewGuid().ToString()
    $request = [ordered]@{ RunId = $RunId; RequestId = $requestId; Targets = @($Targets) }
    $requestPath = Join-Path $root 'ScriptWorkflow.pki-request.json'
    $receiptPath = Join-Path $root 'ScriptWorkflow.pki-result.json'
    Invoke-MemLabsClientCertificateStateLock -StateDirectory (Split-Path -Parent $requestPath) -ScriptBlock {
        param($value, $path)
        Write-ScriptWorkflowJsonAtomic -Configuration $value -ConfigurationFile $path
    } -ArgumentList @($request, $requestPath)
    Write-DscStatus "MEMLABS-PULSE-CERTS: Request=$requestId waiting for verified certificates on $($Targets -join ', ')"
    $deadline = (Get-Date).AddSeconds(120 + 120 * $Targets.Count)
    do {
        if (Test-Path -LiteralPath $receiptPath) {
            $receipt = Read-ScriptWorkflowData -ConfigurationFile $receiptPath -RequiredSteps @('RunId', 'RequestId', 'Success')
            if ($receipt.RunId -eq $RunId -and $receipt.RequestId -eq $requestId) {
                Assert-MemLabsClientCertificateReceipt -Receipt $receipt -RunId $RunId -RequestId $requestId -Targets $Targets
                if ($receipt.Success -ne $true) {
                    throw "PKI client pre-stage failed: $($receipt.Detail). See host per-target PKI readiness diagnostics before retrying Phase 8."
                }
                Write-DscStatus "Host verified PKI client readiness for $($Targets.Count) target(s) (Request=$requestId)."
                return
            }
        }
        Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    throw "PKI client pre-stage timed out without a matching host receipt (RunId=$RunId, Request=$requestId, targets=$($Targets -join ', ')). Client push was not started."
}

function Get-CMReportingPointReadiness {
    param(
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [Parameter(Mandatory = $true)]
        [string] $SiteCode
    )

    $configuration = $null
    $guestState = $null
    $errors = @()
    try {
        $configuration = Get-CMReportingServicePoint -SiteSystemServerName $ServerFQDN -ErrorAction Stop
    }
    catch { $errors += "configuration: $($_.Exception.Message)" }
    try {
        $guestState = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN -ArgumentList @($ServerFQDN) `
            -OperationTimeoutMs 100000 -ScriptBlock {
            param($ExpectedFqdn)
            $service = @('PowerBIReportServer', 'SQLServerReportingServices', 'ReportServer') |
                ForEach-Object { Get-Service -Name $_ -ErrorAction SilentlyContinue } |
                Where-Object { $_ } | Select-Object -First 1
            $serviceReady = [bool]($service -and $service.Status -eq 'Running')
            $endpointReady = $false
            $oldCallback = [Net.ServicePointManager]::ServerCertificateValidationCallback
            [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
            foreach ($url in @(
                    "https://$ExpectedFqdn/ReportServer/ReportService2005.asmx",
                    "http://$ExpectedFqdn/ReportServer/ReportService2005.asmx",
                    "http://localhost/ReportServer/ReportService2005.asmx"
                )) {
                try {
                    $response = Invoke-WebRequest -Uri $url -UseDefaultCredentials -UseBasicParsing `
                        -TimeoutSec 30 -ErrorAction Stop
                    if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 500) {
                        $endpointReady = $true
                        break
                    }
                }
                catch {}
            }
            [Net.ServicePointManager]::ServerCertificateValidationCallback = $oldCallback
            [pscustomobject]@{ ServiceReady = $serviceReady; EndpointReady = $endpointReady }
        }
    }
    catch { $errors += "guest: $($_.Exception.Message)" }

    $serviceReady = [bool]($guestState -and $guestState.ServiceReady)
    $endpointReady = [bool]($guestState -and $guestState.EndpointReady)
    [pscustomobject]@{
        Ready                = [bool]($configuration -and $serviceReady -and $endpointReady)
        ConfigurationVisible = [bool]$configuration
        ServiceReady         = $serviceReady
        EndpointReady        = $endpointReady
        Detail               = "configuration=$([bool]$configuration), service=$serviceReady, ReportServer endpoint=$endpointReady$(if ($errors.Count) { "; errors=$($errors -join ' | ')" })"
    }
}

function Restart-CMRoleProvisioning {
    param(
        [Parameter(Mandatory = $true)]
        [string] $RoleName,
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN,
        [Parameter(Mandatory = $true)]
        [string] $Detail
    )

    Write-CMRoleProvisioningDiagnostics -RoleName $RoleName -ServerFQDN $ServerFQDN
    try {
        Restart-Service -Name SMS_SITE_COMPONENT_MANAGER -Force -ErrorAction Stop
        Write-DscStatus "$RoleName on $ServerFQDN is not physically ready ($Detail). Restarted SMS_SITE_COMPONENT_MANAGER before retrying."
    }
    catch {
        Write-DscStatus "$RoleName on $ServerFQDN is not physically ready ($Detail). Could not restart SMS_SITE_COMPONENT_MANAGER: $($_.Exception.Message)" -Warning
    }
}

function Write-CMRoleProvisioningDiagnostics {
    param(
        [Parameter(Mandatory = $true)]
        [string] $RoleName,
        [Parameter(Mandatory = $true)]
        [string] $ServerFQDN
    )

    $shortName = ($ServerFQDN -split '\.')[0]
    try {
        $installDir = Get-ItemPropertyValue -Path 'HKLM:\SOFTWARE\Microsoft\SMS\Setup' `
            -Name 'Installation Directory' -ErrorAction Stop
        $sitecompLog = Join-Path $installDir 'Logs\sitecomp.log'
        if (Test-Path -LiteralPath $sitecompLog) {
            $hits = @(Select-String -LiteralPath $sitecompLog `
                    -Pattern "$([regex]::Escape($shortName))|$([regex]::Escape($ServerFQDN))" `
                    -ErrorAction SilentlyContinue | Select-Object -Last 8)
            foreach ($hit in $hits) {
                $text = ($hit.Line -replace '\s+', ' ').Trim()
                if ($text.Length -gt 320) { $text = $text.Substring(0, 320) + '...' }
                Write-DscStatus "  [$RoleName sitecomp] $text"
            }
        }
    }
    catch {
        Write-DscStatus "  [$RoleName sitecomp] diagnostic failed: $($_.Exception.Message)"
    }

    try {
        $remote = Invoke-CMRoleTargetCommand -ComputerName $ServerFQDN -OperationTimeoutMs 45000 -ScriptBlock {
            $services = @('RpcSs', 'Winmgmt', 'LanmanServer', 'WinRM', 'SMS_EXECUTIVE', 'W3SVC', 'WsusService', 'PowerBIReportServer',
                    'SQLServerReportingServices', 'ReportServer') |
                ForEach-Object {
                    $service = Get-Service -Name $_ -ErrorAction SilentlyContinue
                    if ($service) { "$($service.Name)=$($service.Status)" }
                }
            $shares = @(Get-SmbShare -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '^SMS|^SCCM' } |
                    ForEach-Object { "$($_.Name)=$($_.Path)" })
            $featureReceipts = @(Get-ChildItem -Path 'C:\staging\InstallFeatureStatus*.txt' -File `
                    -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending |
                    Select-Object -First 4 | ForEach-Object {
                        "$($_.Name)=$(Get-Content -LiteralPath $_.FullName -TotalCount 1 -ErrorAction SilentlyContinue)"
                    })
            $pendingReboot = @()
            if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') {
                $pendingReboot += 'CBS'
            }
            if (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') {
                $pendingReboot += 'WindowsUpdate'
            }
            $tails = @()
            $candidateLogs = @(
                'C:\Windows\Temp\mpMSI.log',
                'C:\Windows\Temp\mpsetup.log',
                'C:\SMS_BOOTSTRAP.log',
                'C:\SMS\Logs\SMS_BOOTSTRAP.log',
                'C:\SMS\Logs\smsdpprov.log',
                'C:\SMS\Logs\mpMSI.log',
                'C:\SMS\Logs\mpsetup.log',
                'C:\Windows\Logs\DISM\dism.log',
                'C:\Windows\Logs\CBS\CBS.log',
                'C:\PBIRS\PBIRS\LogFiles\ReportingServicesService*.log',
                'C:\Program Files\Microsoft Power BI Report Server\PBIRS\LogFiles\ReportingServicesService*.log'
            )
            $dpShare = Get-SmbShare -Name 'SMS_DP$' -ErrorAction SilentlyContinue
            if ($dpShare) { $candidateLogs += (Join-Path $dpShare.Path 'sms\logs\smsdpprov.log') }
            foreach ($candidate in $candidateLogs) {
                foreach ($log in @(Get-Item -Path $candidate -ErrorAction SilentlyContinue |
                            Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 2)) {
                    $lines = @(Get-Content -LiteralPath $log.FullName -Tail 30 -ErrorAction SilentlyContinue |
                            Where-Object { $_ -match 'error|fail|0x8|exception|fatal' } |
                            Select-Object -Last 5)
                    foreach ($line in $lines) {
                        $text = ($line -replace '\s+', ' ').Trim()
                        if ($text.Length -gt 260) { $text = $text.Substring(0, 260) + '...' }
                        $tails += "$($log.Name): $text"
                    }
                }
            }
            [pscustomobject]@{
                Services        = @($services)
                Shares          = @($shares)
                FeatureReceipts = @($featureReceipts)
                PendingReboot   = @($pendingReboot)
                Tails           = @($tails)
            }
        }
        Write-DscStatus "  [$RoleName target] services=$(@($remote.Services) -join ', '); shares=$(@($remote.Shares) -join ', ')"
        Write-DscStatus "  [$RoleName target] featureReceipts=$(@($remote.FeatureReceipts) -join ' | '); pendingReboot=$(@($remote.PendingReboot) -join ', ')"
        foreach ($tail in @($remote.Tails)) { Write-DscStatus "  [$RoleName target] $tail" }
    }
    catch {
        Write-DscStatus "  [$RoleName target] diagnostic failed: $($_.Exception.Message)"
    }
}

function Get-MemLabsConfigMgrRoleHttpsState {
    param(
        [Parameter(Mandatory)] [string] $ServerFQDN,
        [Parameter(Mandatory)] [string] $SiteCode,
        [Parameter(Mandatory)] [ValidateSet('MP', 'DP', 'SUP')] [string] $Role,
        [string] $ProviderSiteCode = $SiteCode
    )

    $roleNames = @{ MP = 'SMS Management Point'; DP = 'SMS Distribution Point'; SUP = 'SMS Software Update Point' }
    $shortName = ($ServerFQDN -split '\.')[0]
    $rows = @(Get-WmiObject -Namespace "root\SMS\site_$ProviderSiteCode" -Class SMS_SCI_SysResUse `
            -Filter "SiteCode='$SiteCode' AND RoleName='$($roleNames[$Role])'" -ErrorAction Stop |
            Where-Object {
                "$($_.NALPath)".IndexOf("\\$ServerFQDN\", [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
                "$($_.NALPath)".IndexOf("\\$shortName\", [StringComparison]::OrdinalIgnoreCase) -ge 0
            })
    if ($rows.Count -ne 1) {
        return [pscustomobject]@{ Ready = $false; Detail = "$Role on $ServerFQDN/${SiteCode}: expected one site-control row, found $($rows.Count)." }
    }
    $rows[0].Get()
    $propertyName = if ($Role -eq 'SUP') { 'SSLWSUS' } else { 'SslState' }
    $properties = @($rows[0].Props | Where-Object { $_.PropertyName -eq $propertyName })
    $value = 0
    $measured = $properties.Count -eq 1 -and [int]::TryParse("$($properties[0].Value)", [ref]$value)
    $ready = $measured -and (($Role -eq 'SUP' -and $value -eq 1) -or ($Role -ne 'SUP' -and ($value -band 1) -eq 1))
    if ($Role -eq 'SUP') {
        $ports = @($rows[0].Props | Where-Object { $_.PropertyName -eq 'WSUSIISSSLPort' })
        $ready = $ready -and $ports.Count -eq 1 -and "$($ports[0].Value)" -eq '8531'
    }
    [pscustomobject]@{
        Ready = [bool]$ready
        Detail = "$Role on $ServerFQDN/${SiteCode}: $propertyName measured=$measured, value=$value, HTTPS ready=$ready."
    }
}

function Invoke-MemLabsConfigMgrPkiConversion {
    param(
        [Parameter(Mandatory)] [object] $DeployConfig,
        [Parameter(Mandatory)] [object] $CurrentVM,
        [Parameter(Mandatory)] [string] $ConfigFilePath,
        [Parameter(Mandatory)] [string] $LogPath
    )

    $options = if ($CurrentVM.cmOptions) { $CurrentVM.cmOptions } else { $DeployConfig.cmOptions }
    if (-not $CurrentVM.pkiReconfigure -or -not $options.UsePKI -or
        $CurrentVM.role -notin @('CAS', 'Primary') -or -not $CurrentVM.siteCode) {
        throw 'ConfigMgr PKI conversion requires a selected existing CAS or Primary with UsePKI enabled.'
    }
    $siteCode = "$($CurrentVM.siteCode)"
    $provider = Get-SMSProvider -SiteCode $siteCode
    if (-not $provider.FQDN -or -not (Set-CMSiteProvider -SiteCode $siteCode -ProviderFQDN $provider.FQDN)) {
        throw "Cannot connect to the ConfigMgr provider for PKI conversion of site '$siteCode'."
    }
    Set-Location "$siteCode`:\" -ErrorAction Stop
    $domainName = "$($DeployConfig.vmOptions.domainName)"
    $managedSites = @($siteCode)
    if ($CurrentVM.role -eq 'Primary') {
        $managedSites += @($DeployConfig.virtualMachines | Where-Object {
                $_.role -eq 'Secondary' -and $_.parentSiteCode -eq $siteCode -and $_.pkiReconfigure
            } | ForEach-Object { "$($_.siteCode)" })
    }
    $roleHosts = @($DeployConfig.virtualMachines | Where-Object {
            $_.pkiReconfigure -and "$($_.siteCode)" -in $managedSites -and
            (-not $_.domain -or "$($_.domain)" -ieq $domainName)
        })
    $roleTargets = @()
    foreach ($hostVM in $roleHosts) {
        $fqdn = "$($hostVM.vmName).$domainName"
        foreach ($role in @('MP', 'DP', 'SUP')) {
            $selected = switch ($role) {
                'MP' { $hostVM.installMP }
                'DP' { $hostVM.installDP -or $hostVM.enablePullDP }
                'SUP' { $hostVM.installSUP }
            }
            # Default co-located MP/DP roles need not have explicit InstallMP/DP flags.
            if ($hostVM.role -in @('Primary', 'Secondary') -and $role -in @('MP', 'DP')) {
                $installed = @(
                    if ($role -eq 'MP') {
                        Get-CMManagementPoint -SiteSystemServerName $fqdn -SiteCode $hostVM.siteCode -ErrorAction Stop
                    }
                    else {
                        Get-CMDistributionPoint -SiteSystemServerName $fqdn -SiteCode $hostVM.siteCode -ErrorAction Stop
                    }
                )
                if ($installed.Count -gt 1) { throw "Ambiguous $role configuration on '$fqdn'." }
                $selected = $selected -or $installed.Count -eq 1
            }
            if ($selected) {
                $roleTargets += [pscustomobject]@{ HostVM = $hostVM; FQDN = $fqdn; Role = $role }
            }
        }
    }
    $dpHosts = @($roleTargets | Where-Object { $_.Role -eq 'DP' })
    $certificatePath = 'C:\temp\ConfigMgrClientDistributionPointCertificate.pfx'
    $certificatePassword = $null
    if ($dpHosts.Count -gt 0) {
        $credentialPath = Join-Path $env:windir 'temp\ProvisionScript\certauth.txt'
        if (-not (Test-Path -LiteralPath $certificatePath -PathType Leaf) -or
            -not (Test-Path -LiteralPath $credentialPath -PathType Leaf)) {
            throw "Site '$siteCode' cannot convert existing DPs without its exported DP certificate and password file."
        }
        $certificatePassword = Get-Content -LiteralPath $credentialPath -ErrorAction Stop |
            ConvertTo-SecureString -AsPlainText -Force
    }
    foreach ($fqdn in @($roleTargets | Where-Object { $_.Role -in @('MP', 'DP') } |
            ForEach-Object { $_.FQDN } | Select-Object -Unique)) {
        if (-not (Test-MPHttpsBinding -MPFQDN $fqdn)) {
            throw "PKI conversion cannot proceed: '$fqdn' has no usable IIS HTTPS certificate binding."
        }
    }

    Invoke-DotSource -Script "$PSScriptRoot\EnableHTTPS.ps1" -Arguments $ConfigFilePath, $LogPath, $true -Rethrow
    Set-CMSite -SiteCode $siteCode -UsePkiClientCertificate $true -ClientComputerCommunicationType HttpsOnly -ErrorAction Stop
    foreach ($target in $roleTargets) {
        $hostVM = $target.HostVM
        $fqdn = $target.FQDN
        $role = $target.Role
        switch ($role) {
            'MP' {
                Set-CMManagementPoint -SiteSystemServerName $fqdn -SiteCode $hostVM.siteCode -EnableSsl $true -ErrorAction Stop
            }
            'DP' {
                Set-CMDistributionPoint -SiteSystemServerName $fqdn -SiteCode $hostVM.siteCode `
                    -ClientCommunicationType Https -CertificatePath $certificatePath `
                    -CertificatePassword $certificatePassword -Force -ErrorAction Stop
            }
            'SUP' {
                Set-CMSoftwareUpdatePoint -SiteSystemServerName $fqdn -SiteCode $hostVM.siteCode `
                    -EnableSsl $true -HttpPort 8530 -HttpsPort 8531 -ErrorAction Stop
            }
        }
        $verified = Wait-CMRoleRegistered -RoleName "$role HTTPS configuration" -ServerFQDN $fqdn `
            -TimeoutSeconds 180 -PollSeconds 5 -Probe {
                $state = Get-MemLabsConfigMgrRoleHttpsState -ServerFQDN $fqdn -SiteCode $hostVM.siteCode -Role $role -ProviderSiteCode $siteCode
                if ($state.Ready) { return $state }
            }
        if (-not $verified) {
            $state = Get-MemLabsConfigMgrRoleHttpsState -ServerFQDN $fqdn -SiteCode $hostVM.siteCode -Role $role -ProviderSiteCode $siteCode
            throw "ConfigMgr PKI conversion was not verified: $($state.Detail)"
        }
        Write-DscStatus "PKI conversion verified: $role on $fqdn/$($hostVM.siteCode)."
    }
    $siteVerified = Wait-CMRoleRegistered -RoleName 'Site HTTPS-only mode' -ServerFQDN $provider.FQDN `
        -TimeoutSeconds 180 -PollSeconds 5 -Probe {
            $sites = @(Get-CMSite -SiteCode $siteCode -ErrorAction Stop)
            $components = @(Get-CMSiteComponent -SiteCode $siteCode -ComponentName SMS_SITE_COMPONENT_MANAGER -ErrorAction Stop)
            $ssl = @($components.Props | Where-Object { $_.PropertyName -eq 'IISSSLState' })
            if ($sites.Count -eq 1 -and $ssl.Count -eq 1 -and ([int]$ssl[0].Value -band 1) -eq 1 -and
                ($CurrentVM.role -eq 'CAS' -or "$($sites[0].Mode)" -eq '1')) {
                return $sites[0]
            }
        }
    if (-not $siteVerified) { throw "ConfigMgr PKI conversion did not establish verified HTTPS-only mode for site '$siteCode'." }
}

function Install-DP {
    param (
        [Parameter()]
        [string]
        $ServerFQDN,
        [string]
        $ServerSiteCode,
        [bool]
        $usePKI = $false,
        [object]
        $DeployConfig
    )

    $i = 0
    $maxAttempts = 3
    $installFailure = $false
    $DPFQDN = $ServerFQDN
    $dpinstalled = $false

    $initialDpReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
    if (-not (Confirm-CMDistributionPointAccess -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode -Readiness $initialDpReadiness)) { return $false }
    if (-not $initialDpReadiness.Ready -and
        -not (Confirm-CMRoleTargetPrerequisites -ServerFQDN $DPFQDN -RoleName 'DP')) {
        return $false
    }

    if (-not (Confirm-DpInstallationAdminAccess -ServerFQDN $DPFQDN -ServerSiteCode $ServerSiteCode -DeployConfig $DeployConfig)) {
        Write-ClientDpProvisioningDiagnostics -ServerFQDN $DPFQDN
        return $false
    }

    do {

        $i++

        # Create Site system Server
        #============
        $SystemServer = Get-CMSiteSystemServer -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode
        if (-not $SystemServer) {
            Write-DscStatus "Creating new CM Site System server on $DPFQDN SiteCode: $ServerSiteCode"
            New-CMSiteSystemServer -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode *>&1 | Write-StatusLogEntry
            $SystemServer = Wait-CMRoleRegistered -RoleName 'Site System' -ServerFQDN $DPFQDN -TimeoutSeconds 15 -PollSeconds 3 `
                -Probe { Get-CMSiteSystemServer -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode }
        }

        # Install DP
        #============
        $dpReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
        if (-not $dpReadiness.ConfigurationVisible) {
            Write-DscStatus "DP Role not detected on $DPFQDN. Adding Distribution Point role."
            $Date = [DateTime]::Now.AddYears(30)
            #Add-CMDistributionPoint -InputObject $SystemServer -CertificateExpirationTimeUtc $Date *>&1 | Write-StatusLogEntry
            if ($usePKI) {
                $CertPath = "C:\temp\ConfigMgrClientDistributionPointCertificate.pfx"
                if (Test-Path $CertPath) {
                    $CertAuth = "$env:windir\temp\ProvisionScript\certauth.txt"
                    if (Test-Path $CertAuth) {
                        $certPass = Get-Content $CertAuth | ConvertTo-SecureString -AsPlainText -Force
                        "Add-CMDistributionPoint -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode -CertificatePath $CertPath -CertificatePassword $certPass -EnableSSL -EnablePxe -EnableNonWdsPxe -AllowPxeResponse -EnableUnknownComputerSupport -Force" *>&1 | Write-StatusLogEntry
                        Add-CMDistributionPoint -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode -CertificatePath $CertPath -CertificatePassword $certPass -EnableSSL -EnablePxe -EnableNonWdsPxe -AllowPxeResponse -EnableUnknownComputerSupport -Force *>&1 | Write-StatusLogEntry
                    }
                    else {
                        "Could Not find $CertAuth" *>&1 | Write-StatusLogEntry
                        $installFailure = $true
                    }
                }
                else {
                    "Could Not find $CertPath" *>&1 | Write-StatusLogEntry
                    $installFailure = $true
                }
            }
            else {
                Add-CMDistributionPoint -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode -CertificateExpirationTimeUtc $Date -EnablePxe -EnableNonWdsPxe -AllowPxeResponse -EnableUnknownComputerSupport -Force *>&1 | Write-StatusLogEntry
            }
            if (-not $installFailure) {
                $null = Wait-CMRoleRegistered -RoleName 'DP configuration' -ServerFQDN $DPFQDN -TimeoutSeconds 60 `
                    -Probe { Get-CMDistributionPoint -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode }
            }
        }
        if (-not $installFailure) {
            $lastDpReadiness = $null
            $dpinstalled = Wait-CMRoleRegistered -RoleName 'DP physical readiness' -ServerFQDN $DPFQDN `
                -TimeoutSeconds 300 -PollSeconds 15 -ConsecutiveSuccesses 2 -Probe {
                    $currentReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
                    if ($currentReadiness.Ready) { return $currentReadiness }
                    return $null
                }
            if (-not $dpinstalled) {
                $lastDpReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
                $detail = if ($lastDpReadiness) { $lastDpReadiness.Detail } else { 'readiness could not be measured' }
                if ($i -lt $maxAttempts) {
                    Restart-CMRoleProvisioning -RoleName 'DP' -ServerFQDN $DPFQDN -Detail $detail
                }
                else {
                    Write-CMRoleProvisioningDiagnostics -RoleName 'DP' -ServerFQDN $DPFQDN
                    Write-DscStatus "DP on $DPFQDN did not become physically ready after $i bounded attempt(s) ($detail)." -Failure
                }
            }
        }

        if ($i -ge $maxAttempts -and -not $dpinstalled) {
            Write-DscStatus "No Progress after $i tries, Giving up on $DPFQDN SiteCode: $ServerSiteCode ."
            $installFailure = $true
        }

        if (-not $dpinstalled -and -not $installFailure) {
            Start-Sleep -Seconds 10
        }

    } until ($dpinstalled -or $installFailure)

    if (Test-ClientDpProvisioningTarget -ServerFQDN $DPFQDN -DeployConfig $DeployConfig) {
        if ($dpinstalled) {
            $dpinstalled = Wait-ClientDpProvisioningReady -ServerFQDN $DPFQDN
        }
        else {
            Write-ClientDpProvisioningDiagnostics -ServerFQDN $DPFQDN
        }
    }

    if ($dpinstalled -and $usePKI) {
        $dpinstalled = Confirm-CMDistributionPointHttps -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
    }

    return [bool]$dpinstalled
}

function Get-MemLabsPullDpClientState {
    param([Parameter(Mandatory)][string]$ServerFQDN, [Parameter(Mandatory)][string]$SiteCode)

    $states = @(Invoke-Command -ComputerName $ServerFQDN -ArgumentList $SiteCode -ErrorAction Stop -ScriptBlock {
        param($ExpectedSite)

        $installer = New-Object -ComObject WindowsInstaller.Installer -ErrorAction Stop
        try {
            $products = @($installer.RelatedProducts('{252DA259-82CA-4177-B8D0-49C78937BA3E}'))
            $installed = $products.Count -gt 0
        }
        finally {
            if ([Runtime.InteropServices.Marshal]::IsComObject($installer)) {
                [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($installer)
            }
        }
        $assignedSite = ''
        $httpsState = [long]0
        $pkiReady = $false
        if ($installed) {
            $assignment = Invoke-CimMethod -Namespace root\ccm -ClassName SMS_Client -MethodName GetAssignedSite -ErrorAction Stop
            if ($assignment.ReturnValue -ne 0) { throw "GetAssignedSite failed: $($assignment.ReturnValue)." }
            $assignedSite = "$($assignment.sSiteCode)"
            $properties = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\CCM' -ErrorAction Stop
            if ($null -ne $properties.HttpsState) { $httpsState = [long]$properties.HttpsState }
            $pkiReady = $null -ne $properties.PKICertReady -and
                [long]$properties.PKICertReady -notin @(0, -1, [long][uint32]::MaxValue)
        }
        $sslReady = ($httpsState -band 0xC0000000L) -eq 0 -and
            (($httpsState -band 1) -ne 0 -or ($httpsState -band 0x180) -eq 0x180)
        $setupRunning = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='ccmsetup.exe'" -ErrorAction Stop).Count -gt 0
        [pscustomobject]@{
            Installed = $installed
            Ready = $installed -and $assignedSite -ieq $ExpectedSite -and $sslReady -and $pkiReady -and -not $setupRunning
            Detail = "fullClientMsi=$installed assignedSite='$assignedSite' expectedSite='$ExpectedSite' clientHttpsState=$httpsState PKICertReady=$pkiReady ccmsetupRunning=$setupRunning"
        }
    })
    if ($states.Count -ne 1) { throw "Expected one client state from '$ServerFQDN', received $($states.Count)." }
    return $states[0]
}

function Confirm-CMDistributionPointHttps {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Consumes the existing provisioned PFX password input without logging it.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ServerFQDN,
        [Parameter(Mandatory)][string]$SiteCode,
        [switch]$ReadOnly
    )

    try {
        $providerCode = (Get-Location).Drive.Name
        $state = Get-MemLabsConfigMgrRoleHttpsState -ServerFQDN $ServerFQDN -SiteCode $SiteCode -Role DP -ProviderSiteCode $providerCode
        if ($state.Ready) { return $true }
        if ($ReadOnly) { throw "Retained source must already advertise HTTPS; no source repair was attempted. $($state.Detail)" }
        $certificate = 'C:\temp\ConfigMgrClientDistributionPointCertificate.pfx'
        $passwordFile = "$env:windir\temp\ProvisionScript\certauth.txt"
        if (-not (Test-Path -LiteralPath $certificate -PathType Leaf) -or
            -not (Test-Path -LiteralPath $passwordFile -PathType Leaf)) {
            throw 'The existing DP PKI certificate/password input is missing.'
        }
        $password = Get-Content -LiteralPath $passwordFile -ErrorAction Stop |
            ConvertTo-SecureString -AsPlainText -Force
        $arguments = @{
            SiteSystemServerName = $ServerFQDN; SiteCode = $SiteCode; ClientCommunicationType = 'Https'
            CertificatePath = $certificate; CertificatePassword = $password; Force = $true; ErrorAction = 'Stop'
        }
        $null = Set-CMDistributionPoint @arguments
        $ready = Wait-CMRoleRegistered -RoleName 'DP provider HTTPS configuration' -ServerFQDN $ServerFQDN -TimeoutSeconds 180 -PollSeconds 5 -Probe {
            $observed = Get-MemLabsConfigMgrRoleHttpsState -ServerFQDN $ServerFQDN -SiteCode $SiteCode -Role DP -ProviderSiteCode $providerCode
            if ($observed.Ready) { return $observed }
        }
        if (-not $ready) { throw 'Provider-managed DP HTTPS configuration did not converge.' }
        return $true
    }
    catch {
        Write-DscStatus "DP HTTPS configuration failed for '$ServerFQDN': $($_.Exception.Message)" -Failure
        return $false
    }
}

function Confirm-MemLabsPullDpHttpsClient {
    param(
        [Parameter(Mandatory)][string]$ServerFQDN,
        [Parameter(Mandatory)][string]$SiteCode,
        [switch]$ReadOnly
    )

    $stagingShare = $null
    $completed = $false
    try {
        $sites = @(Get-CMSite -SiteCode $SiteCode -ErrorAction Stop)
        if ($sites.Count -ne 1) { throw "Cannot resolve one client-assignment site for '$SiteCode'." }
        if ($sites[0].Type -eq 1) {
            $SiteCode = "$($sites[0].ReportingSiteCode)"
            $sites = @(Get-CMSite -SiteCode $SiteCode -ErrorAction Stop)
        }
        if ($sites.Count -ne 1 -or $sites[0].Type -ne 2) { throw 'An HTTPS Pull DP requires an owning Primary for client assignment.' }
        $state = Get-MemLabsPullDpClientState -ServerFQDN $ServerFQDN -SiteCode $SiteCode
        if ($state.Ready) { return $true }
        if ($ReadOnly) { throw "Existing target client prerequisite is not ready; no client repair was attempted. $($state.Detail)" }
        $siteServer = "$($sites[0].ServerName)".TrimStart('\')
        $managementPoints = @(Get-CMManagementPoint -SiteCode $SiteCode -ErrorAction Stop |
            Where-Object { $_.NetworkOSPath } | Where-Object {
                (Get-MemLabsConfigMgrRoleHttpsState -ServerFQDN ("$($_.NetworkOSPath)".TrimStart('\')) -SiteCode $SiteCode -Role MP -ProviderSiteCode (Get-Location).Drive.Name).Ready
            })
        if (-not $managementPoints.Count) { throw "No management point is available for client assignment to '$SiteCode'." }
        $managementPoint = "$($managementPoints[0].NetworkOSPath)".TrimStart('\')
        $source = "Microsoft.PowerShell.Core\FileSystem::\\$siteServer\SMS_$SiteCode\Client"
        if (-not (Test-Path -LiteralPath "$source\ccmsetup.exe" -PathType Leaf)) { throw "Client installation source is missing: '$source'." }
        $stageName = "MemLabs-PullDpClient-$([guid]::NewGuid().ToString('N'))"
        $stagingShare = "Microsoft.PowerShell.Core\FileSystem::\\$ServerFQDN\admin`$\Temp\$stageName"
        $null = New-Item -Path $stagingShare -ItemType Directory -ErrorAction Stop
        Copy-Item -Path "$source\*" -Destination $stagingShare -Recurse -Force -ErrorAction Stop
        Write-DscStatus "Installing the full PKI ConfigMgr client on '$ServerFQDN' before HTTPS content pulling ($($state.Detail))."
        $submission = @(Invoke-Command -ComputerName $ServerFQDN -ArgumentList $stageName, $SiteCode, $managementPoint -ErrorAction Stop -ScriptBlock {
            param($StageName, $Code, $ManagementPoint)
            if (@(Get-CimInstance -ClassName Win32_Process -Filter "Name='ccmsetup.exe'" -ErrorAction Stop).Count) {
                throw 'ccmsetup is already running; retry after it finishes.'
            }
            $sourcePath = Join-Path $env:windir "Temp\$StageName"
            $arguments = @('/UsePKICert', "/source:`"$sourcePath`"", "/mp:https://$ManagementPoint",
                "SMSSITECODE=$Code", "SMSMP=https://$ManagementPoint")
            $process = Start-Process -FilePath "$sourcePath\ccmsetup.exe" -ArgumentList $arguments -PassThru -ErrorAction Stop
            if (-not $process.WaitForExit(600000)) {
                throw "ccmsetup launcher exceeded 600 seconds (PID $($process.Id)); it was not terminated."
            }
            [pscustomobject]@{ ExitCode = $process.ExitCode }
        })
        if ($submission.Count -ne 1 -or $submission[0].ExitCode -notin @(0, 7)) {
            throw "ccmsetup submission failed (exit codes: $($submission.ExitCode -join ','))."
        }
        $ready = Wait-CMRoleRegistered -RoleName 'Pull DP full-client PKI preflight' -ServerFQDN $ServerFQDN -TimeoutSeconds 900 -PollSeconds 15 -Probe {
            $observed = Get-MemLabsPullDpClientState -ServerFQDN $ServerFQDN -SiteCode $SiteCode
            if ($observed.Ready) { return $observed }
        }
        if (-not $ready) {
            $state = Get-MemLabsPullDpClientState -ServerFQDN $ServerFQDN -SiteCode $SiteCode
            throw "Full-client PKI preflight did not converge. $($state.Detail) Inspect ccmsetup.log and ClientIDManagerStartup.log on '$ServerFQDN'."
        }
        $completed = $true
        return $true
    }
    catch {
        Write-DscStatus "Pull DP HTTPS client prerequisite failed for '$ServerFQDN': $($_.Exception.Message)" -Failure
        return $false
    }
    finally {
        if ($stagingShare -and $completed) {
            try { Remove-Item -LiteralPath $stagingShare -Recurse -Force -ErrorAction Stop }
            catch { Write-DscStatus "Client prerequisite succeeded, but setup source cleanup failed at '$stagingShare': $($_.Exception.Message)" -Warning }
        }
        elseif ($stagingShare) {
            Write-DscStatus "Client setup source retained at '$stagingShare'; remove it after ccmsetup has completed."
        }
    }
}

function Install-PullDP {
    param (
        [Parameter()]
        [string]
        $ServerFQDN,
        [string]
        $ServerSiteCode,
        [string]
        $SourceDPFQDN,
        [bool]
        $usePKI = $false,
        [object]
        $DeployConfig,
        [switch]$ReadOnlySource
    )

    $i = 0
    $maxAttempts = 3
    $installFailure = $false
    $DPFQDN = $ServerFQDN
    $dpinstalled = $false

    $initialDpReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
    if (-not (Confirm-CMDistributionPointAccess -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode -Readiness $initialDpReadiness)) { return $false }
    if (-not $initialDpReadiness.Ready -and
        -not (Confirm-CMRoleTargetPrerequisites -ServerFQDN $DPFQDN -RoleName 'DP')) {
        return $false
    }

    if (-not (Confirm-DpInstallationAdminAccess -ServerFQDN $DPFQDN -ServerSiteCode $ServerSiteCode -DeployConfig $DeployConfig)) {
        Write-ClientDpProvisioningDiagnostics -ServerFQDN $DPFQDN
        return $false
    }

    if ($usePKI) {
        if (-not (Confirm-CMDistributionPointHttps -ServerFQDN $SourceDPFQDN -SiteCode $ServerSiteCode -ReadOnly:$ReadOnlySource)) { return $false }
        if (-not (Confirm-MemLabsPullDpHttpsClient -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode)) { return $false }
    }

    do {

        $i++

        # Create Site system Server
        #============
        $SystemServer = Get-CMSiteSystemServer -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode
        if (-not $SystemServer) {
            Write-DscStatus "Creating new CM Site System server on $DPFQDN SiteCode: $ServerSiteCode"
            New-CMSiteSystemServer -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode *>&1 | Write-StatusLogEntry
            $SystemServer = Wait-CMRoleRegistered -RoleName 'Site System' -ServerFQDN $DPFQDN -TimeoutSeconds 15 -PollSeconds 3 `
                -Probe { Get-CMSiteSystemServer -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode }
        }

        # Install Pull DP
        #=================
        $dpReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
        if (-not $dpReadiness.ConfigurationVisible) {
            # The source DP MUST already be an installed standard DP, otherwise
            # Add-CMDistributionPoint -SourceDistributionPoint throws a terminating
            # "No object corresponds to the specified parameters" that aborts the
            # caller. Guard here so a not-yet-ready source degrades to a retry/skip
            # instead of taking down the whole InstallDPMPClient run.
            $sourceDpReadiness = Get-CMDistributionPointReadiness -ServerFQDN $SourceDPFQDN -SiteCode $ServerSiteCode -ReadOnly:$ReadOnlySource
            if (-not $sourceDpReadiness.Ready) {
                Write-DscStatus "Pull DP source '$SourceDPFQDN' is not physically ready ($($sourceDpReadiness.Detail)); cannot add pull DP $DPFQDN this pass."
                if ($i -ge $maxAttempts) { $installFailure = $true }
                else { Start-Sleep -Seconds 30 }
                continue
            }
            Write-DscStatus "DP Role not detected on $DPFQDN. Adding Distribution Point role as a Pull DP, with Source DP $SourceDPFQDN."
            $Date = [DateTime]::Now.AddYears(30)
            if ($usePKI) {
                $CertPath = "C:\temp\ConfigMgrClientDistributionPointCertificate.pfx"
                if (Test-Path $CertPath) {
                    $CertAuth = "$env:windir\temp\ProvisionScript\certauth.txt"
                    if (Test-Path $CertAuth) {
                        $certPass = Get-Content $CertAuth | ConvertTo-SecureString -AsPlainText -Force
                        Add-CMDistributionPoint -SiteCode $ServerSiteCode -SiteSystemServerName $DPFQDN -CertificatePath $CertPath -CertificatePassword $certPass -EnablePullDP -SourceDistributionPoint $SourceDPFQDN -Force *>&1 | Write-StatusLogEntry
                    }
                    else {
                        "Could Not find $CertAuth" *>&1 | Write-StatusLogEntry
                        $installFailure = $true
                    }
                }
                else {
                    "Could Not find $CertPath" *>&1 | Write-StatusLogEntry
                    $installFailure = $true
                }
            }
            else {
                Add-CMDistributionPoint -SiteCode $ServerSiteCode -SiteSystemServerName $DPFQDN -CertificateExpirationTimeUtc $Date -EnablePullDP -SourceDistributionPoint $SourceDPFQDN -Force *>&1 | Write-StatusLogEntry

            }
            if (-not $installFailure) {
                $null = Wait-CMRoleRegistered -RoleName 'DP configuration' -ServerFQDN $DPFQDN -TimeoutSeconds 60 `
                    -Probe { Get-CMDistributionPoint -SiteSystemServerName $DPFQDN -SiteCode $ServerSiteCode }
            }
        }

        if (-not $installFailure) {
            $dpinstalled = Wait-CMRoleRegistered -RoleName 'Pull DP physical readiness' -ServerFQDN $DPFQDN `
                -TimeoutSeconds 300 -PollSeconds 15 -ConsecutiveSuccesses 2 -Probe {
                    $currentReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
                    if ($currentReadiness.Ready) { return $currentReadiness }
                    return $null
                }
            if (-not $dpinstalled) {
                $lastDpReadiness = Get-CMDistributionPointReadiness -ServerFQDN $DPFQDN -SiteCode $ServerSiteCode
                $detail = if ($lastDpReadiness) { $lastDpReadiness.Detail } else { 'readiness could not be measured' }
                if ($i -lt $maxAttempts) {
                    Restart-CMRoleProvisioning -RoleName 'Pull DP' -ServerFQDN $DPFQDN -Detail $detail
                }
                else {
                    Write-CMRoleProvisioningDiagnostics -RoleName 'Pull DP' -ServerFQDN $DPFQDN
                    Write-DscStatus "Pull DP on $DPFQDN did not become physically ready after $i bounded attempt(s) ($detail)." -Failure
                }
            }
        }

        if ($i -ge $maxAttempts -and -not $dpinstalled) {
            Write-DscStatus "No Progress after $i tries, Giving up on $DPFQDN SiteCode: $ServerSiteCode ."
            $installFailure = $true
        }

        if (-not $dpinstalled -and -not $installFailure) {
            Start-Sleep -Seconds 10
        }

    } until ($dpinstalled -or $installFailure)

    if (Test-ClientDpProvisioningTarget -ServerFQDN $DPFQDN -DeployConfig $DeployConfig) {
        if ($dpinstalled) {
            $dpinstalled = Wait-ClientDpProvisioningReady -ServerFQDN $DPFQDN
        }
        else {
            Write-ClientDpProvisioningDiagnostics -ServerFQDN $DPFQDN
        }
    }

    return [bool]$dpinstalled
}

function Confirm-MPHttpsBinding {
    # An HTTPS (PKI) Management Point requires the MP box's IIS "Default Web Site"
    # to have a 443 binding with a valid ServerAuth cert. If it is missing, the
    # MP MSI aborts with "Error 25055. Internet Information Services Default Web
    # Site is not correctly configured for SSL" and SMS_MP is never created.
    #
    # On a re-run the site-system's Phase 8 CertReq/AddCertificateToIIS can report
    # InDesiredState even though the actual http.sys 443 SSL cert was lost, so we
    # cannot rely on it. Verify + self-heal the binding on the MP box HERE, right
    # before Add-CMManagementPoint -CommunicationType Https, so the MSI precheck
    # always passes. Idempotent: a no-op when the binding is already correct.
    param (
        [Parameter(Mandatory = $true)]
        [string]$MPFQDN
    )

    Write-DscStatus "Ensuring IIS Default Web Site SSL (443) binding on $MPFQDN before HTTPS MP install (prevents MP MSI error 25055)..."

    $sb = {
        $fn  = 'ConfigMgr WebServer Certificate'
        $log = New-Object System.Collections.Generic.List[string]
        $now = Get-Date
        $fqdn = "$env:COMPUTERNAME.$env:USERDNSDOMAIN"
        $srvAuthOid = '1.3.6.1.5.5.7.3.1'
        $tplExtOid  = '1.3.6.1.4.1.311.21.7'

        # 1. Locate a date-valid cert by the FriendlyName the binding expects.
        $cert = Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue |
            Where-Object { $_.FriendlyName -eq $fn -and $_.NotBefore -lt $now -and $_.NotAfter -gt $now } |
            Sort-Object NotBefore -Descending | Select-Object -First 1

        # 2. Recover a WebServer-template cert (CA-issued, ServerAuth, this host's
        #    FQDN, has the V2 template extension) that merely lost its FriendlyName.
        if (-not $cert) {
            $cand = Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object {
                ($_.EnhancedKeyUsageList.ObjectId -contains $srvAuthOid) -and
                ($_.Subject -match [regex]::Escape($fqdn)) -and
                ($_.Issuer -ne $_.Subject) -and
                ($_.Extensions.Oid.Value -contains $tplExtOid) -and
                ($_.NotBefore -lt $now -and $_.NotAfter -gt $now)
            } | Sort-Object NotBefore -Descending | Select-Object -First 1
            if ($cand) {
                try {
                    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('My', 'LocalMachine')
                    $store.Open('ReadWrite')
                    $live = $store.Certificates | Where-Object { $_.Thumbprint -eq $cand.Thumbprint } | Select-Object -First 1
                    if ($live) { $live.FriendlyName = $fn }
                    $store.Close()
                    $log.Add("Recovered CA-issued ServerAuth cert $($cand.Thumbprint.Substring(0,8)).. that had lost FriendlyName '$fn'; re-applied name")
                    $cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.FriendlyName -eq $fn } | Select-Object -Last 1
                }
                catch { $log.Add("WARN: could not re-apply FriendlyName to recovered cert: $($_.Exception.Message)") }
            }
        }

        # 3. Nothing usable in the store -- re-enroll from the CA template.
        if (-not $cert) {
            try {
                $enroll = Get-Certificate -Template 'ConfigMgrWebServerCertificate' -DnsName $fqdn -SubjectName "CN=$fqdn" -CertStoreLocation Cert:\LocalMachine\My -ErrorAction Stop
                if ($enroll -and $enroll.Certificate) {
                    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('My', 'LocalMachine')
                    $store.Open('ReadWrite')
                    $live = $store.Certificates | Where-Object { $_.Thumbprint -eq $enroll.Certificate.Thumbprint } | Select-Object -First 1
                    if ($live) { $live.FriendlyName = $fn }
                    $store.Close()
                    $cert = $enroll.Certificate
                    $log.Add("Re-enrolled WebServer cert $($cert.Thumbprint.Substring(0,8)).. from ConfigMgrWebServerCertificate template")
                }
            }
            catch { $log.Add("WARN: re-enroll from ConfigMgrWebServerCertificate template failed: $($_.Exception.Message)") }
        }

        if (-not $cert) {
            $log.Add("FAIL: no valid WebServer cert found, recovered, or enrolled on this host. IIS 443 cannot be bound (MP HTTPS install will fail 25055). Verify the machine is in 'ConfigMgr IIS Servers' and the CA advertises 'ConfigMgrWebServerCertificate'.")
            return $log
        }

        # 4. Ensure Default Web Site has a 443 https binding carrying this cert.
        try {
            Import-Module WebAdministration -ErrorAction Stop
            $bound = netsh http show sslcert ipport=0.0.0.0:443 2>&1
            if ($bound -match $cert.Thumbprint) {
                $log.Add("OK: Default Web Site:443 already bound to WebServer cert $($cert.Thumbprint.Substring(0,8)).")
            }
            else {
                $b = Get-WebBinding -Name 'Default Web Site' -Port 443 -Protocol 'https' -ErrorAction SilentlyContinue
                if (-not $b) {
                    New-WebBinding -Name 'Default Web Site' -IPAddress '*' -Port 443 -Protocol 'https' -ErrorAction Stop
                    $b = Get-WebBinding -Name 'Default Web Site' -Port 443 -Protocol 'https' -ErrorAction SilentlyContinue
                }
                if ($b) {
                    $b.AddSslCertificate($cert.Thumbprint, 'my')
                    $log.Add("Bound WebServer cert $($cert.Thumbprint.Substring(0,8)).. to Default Web Site:443")
                }
                else {
                    $log.Add("FAIL: could not create the 443 https binding on Default Web Site")
                }
            }
        }
        catch { $log.Add("WARN: IIS 443 binding step failed: $($_.Exception.Message)") }

        return $log
    }

    try {
        $result = Invoke-Command -ComputerName $MPFQDN -ScriptBlock $sb -ErrorAction Stop
        foreach ($line in @($result)) { Write-DscStatus "  [$MPFQDN 443] $line" }
        # Signal to the caller whether we actually created/updated the 443 binding
        # (as opposed to finding it already correct or failing to obtain a cert).
        # A newly-bound MP means the earlier server-side install failed at 25055, so
        # the caller can force Site Component Manager to retry immediately.
        $changed = @($result | Where-Object { $_ -match 'Bound WebServer cert' }).Count -gt 0
        return $changed
    }
    catch {
        Write-DscStatus "WARNING: Could not verify/repair IIS 443 SSL binding on $MPFQDN`: $($_.Exception.Message). HTTPS MP install may fail with error 25055."
        return $false
    }
}

function Test-MPHttpsBinding {
    param (
        [Parameter(Mandatory = $true)]
        [string]$MPFQDN
    )

    $probe = {
        try {
            Import-Module WebAdministration -ErrorAction Stop
            $binding = Get-WebBinding -Name 'Default Web Site' -Port 443 -Protocol 'https' -ErrorAction SilentlyContinue
            if (-not $binding) { return $false }

            $sslText = @(netsh http show sslcert ipport=0.0.0.0:443 2>&1) -join "`n"
            $match = [regex]::Match($sslText, '(?im)Certificate Hash\s*:\s*([0-9a-f ]+)')
            if (-not $match.Success) { return $false }
            $thumbprint = ($match.Groups[1].Value -replace '\s+', '').ToUpperInvariant()
            $now = Get-Date
            $cert = Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue | Where-Object {
                $_.Thumbprint -eq $thumbprint -and $_.NotBefore -lt $now -and $_.NotAfter -gt $now -and
                ($_.EnhancedKeyUsageList.ObjectId -contains '1.3.6.1.5.5.7.3.1')
            } | Select-Object -First 1
            return [bool]$cert
        }
        catch {
            return $false
        }
    }

    try {
        $result = @(Invoke-Command -ComputerName $MPFQDN -ScriptBlock $probe -ErrorAction Stop)
        return $result.Count -gt 0 -and [bool]$result[-1]
    }
    catch {
        Write-DscStatus "WARNING: Could not verify IIS 443 SSL binding health on $MPFQDN`: $($_.Exception.Message)."
        return $false
    }
}

function Install-MP {
    param (
        [string]
        $ServerFQDN,
        [string]
        $ServerSiteCode,
        [bool]
        $UsePKI = $false
    )

    $i = 0
    $maxAttempts = 3
    $installFailure = $false
    $MPFQDN = $ServerFQDN

    $initialMpReadiness = Get-CMManagementPointReadiness -ServerFQDN $MPFQDN -SiteCode $ServerSiteCode
    if (-not $initialMpReadiness.Ready -and
        -not (Confirm-CMRoleTargetPrerequisites -ServerFQDN $MPFQDN -RoleName 'MP')) {
        return $false
    }

    # For an HTTPS (PKI) MP, guarantee the MP box's IIS 443 SSL binding is in
    # place before we ever call Add-CMManagementPoint -CommunicationType Https;
    # otherwise the remote MP MSI aborts with "Error 25055 ... not correctly
    # configured for SSL" and SMS_MP is never provisioned.
    if ($UsePKI) {
        $null = Confirm-MPHttpsBinding -MPFQDN $MPFQDN
    }

    do {

        $i++
        $SystemServer = Get-CMSiteSystemServer -SiteSystemServerName $MPFQDN -SiteCode $ServerSiteCode
        if (-not $SystemServer) {
            Write-DscStatus "Creating new CM Site System server on $MPFQDN"
            New-CMSiteSystemServer -SiteSystemServerName $MPFQDN -SiteCode $ServerSiteCode *>&1 | Write-StatusLogEntry
            $SystemServer = Wait-CMRoleRegistered -RoleName 'Site System' -ServerFQDN $MPFQDN -TimeoutSeconds 15 -PollSeconds 3 `
                -Probe { Get-CMSiteSystemServer -SiteSystemServerName $MPFQDN -SiteCode $ServerSiteCode }
        }

        $mpReadiness = Get-CMManagementPointReadiness -ServerFQDN $MPFQDN -SiteCode $ServerSiteCode
        if (-not $mpReadiness.ConfigurationVisible) {
            Write-DscStatus "MP Role not detected on $MPFQDN. Adding Management Point role."
            if ($UsePKI) {
                Add-CMManagementPoint -InputObject $SystemServer -CommunicationType Https -EnableSSL *>&1 | Write-StatusLogEntry
            }
            else {
                Add-CMManagementPoint -InputObject $SystemServer -CommunicationType Http *>&1 | Write-StatusLogEntry
            }
            $null = Wait-CMRoleRegistered -RoleName 'MP configuration' -ServerFQDN $MPFQDN -TimeoutSeconds 60 `
                -Probe { Get-CMManagementPoint -SiteSystemServerName $MPFQDN -SiteCode $ServerSiteCode }
        }
        $lastMpReadiness = $null
        $mpinstalled = Wait-CMRoleRegistered -RoleName 'MP physical readiness' -ServerFQDN $MPFQDN `
            -TimeoutSeconds 300 -PollSeconds 15 -ConsecutiveSuccesses 2 -Probe {
                $currentReadiness = Get-CMManagementPointReadiness -ServerFQDN $MPFQDN -SiteCode $ServerSiteCode
                if ($currentReadiness.Ready) { return $currentReadiness }
                return $null
            }
        if (-not $mpinstalled) {
            $lastMpReadiness = Get-CMManagementPointReadiness -ServerFQDN $MPFQDN -SiteCode $ServerSiteCode
            $detail = if ($lastMpReadiness) { $lastMpReadiness.Detail } else { 'readiness could not be measured' }
            if ($i -lt $maxAttempts) {
                Restart-CMRoleProvisioning -RoleName 'MP' -ServerFQDN $MPFQDN -Detail $detail
            }
            else {
                Write-CMRoleProvisioningDiagnostics -RoleName 'MP' -ServerFQDN $MPFQDN
                Write-DscStatus "MP on $MPFQDN did not become physically ready after $i bounded attempt(s) ($detail)." -Failure
            }
        }

        if ($i -ge $maxAttempts -and -not $mpinstalled) {
            Write-DscStatus "No Progress after $i tries, Giving up."
            $installFailure = $true
        }

        if (-not $mpinstalled -and -not $installFailure) {
            Start-Sleep -Seconds 10
        }

    } until ($mpinstalled -or $installFailure)

    return [bool]$mpinstalled
}

function Install-SUP {
    param (
        [string]
        $ServerFQDN,
        [string]
        $ServerSiteCode,
        [bool]
        $usePKI = $false
    )

    $i = 0
    $maxAttempts = 3
    $installFailure = $false

    $initialSupReadiness = Get-CMSoftwareUpdatePointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
    if (-not $initialSupReadiness.Ready -and
        -not (Confirm-CMRoleTargetPrerequisites -ServerFQDN $ServerFQDN -RoleName 'SUP')) {
        return $false
    }
    
    do {

        $i++
        $SystemServer = Get-CMSiteSystemServer -SiteSystemServerName $ServerFQDN -SiteCode $ServerSiteCode
        if (-not $SystemServer) {
            Write-DscStatus "Creating new CM Site System server on $ServerFQDN SiteCode: $ServerSiteCode"
            try {
                New-CMSiteSystemServer -SiteSystemServerName $ServerFQDN -SiteCode $ServerSiteCode -ErrorAction Stop *>&1 | Write-StatusLogEntry
            } catch {
                if ($_.Exception.Message -notmatch 'already exists') { Write-DscStatus "WARNING: New-CMSiteSystemServer failed: $($_.Exception.Message)" }
            }
            $SystemServer = Wait-CMRoleRegistered -RoleName 'Site System' -ServerFQDN $ServerFQDN -TimeoutSeconds 15 -PollSeconds 3 `
                -Probe { Get-CMSiteSystemServer -SiteSystemServerName $ServerFQDN -SiteCode $ServerSiteCode }
        }

        $supReadiness = Get-CMSoftwareUpdatePointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
        if (-not $supReadiness.ConfigurationVisible) {
            Write-DscStatus "SUP Role not detected on $ServerFQDN. Adding Software Update Point role."
            try {
                Add-CMSoftwareUpdatePoint -SiteCode $ServerSiteCode -SiteSystemServerName $ServerFQDN -WsusIisPort 8530 -WsusIisSslPort 8531 -WsusSSL:$usePKI *>&1 | Write-StatusLogEntry
            }
            catch {
                if ($_.FullyQualifiedErrorId -like '*RoleExists*') {
                    Write-DscStatus "SUP Role already exists on $ServerFQDN (configuration detection lag). Physical readiness will still be verified."
                }
                else {
                    $_ | Write-StatusLogEntry
                    Write-DscStatus "Failed to add SUP on $ServerFQDN`: $_"
                }
            }
            if (-not $supReadiness.ConfigurationVisible) {
                $null = Wait-CMRoleRegistered -RoleName 'SUP configuration' -ServerFQDN $ServerFQDN -TimeoutSeconds 60 `
                    -Probe { Get-CMSoftwareUpdatePoint -SiteCode $ServerSiteCode -SiteSystemServerName $ServerFQDN }
            }
        }
        $lastSupReadiness = $null
        $installed = Wait-CMRoleRegistered -RoleName 'SUP physical readiness' -ServerFQDN $ServerFQDN `
            -TimeoutSeconds 300 -PollSeconds 15 -ConsecutiveSuccesses 2 -Probe {
                $currentReadiness = Get-CMSoftwareUpdatePointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
                if ($currentReadiness.Ready) { return $currentReadiness }
                return $null
            }
        if (-not $installed) {
            $lastSupReadiness = Get-CMSoftwareUpdatePointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
            $detail = if ($lastSupReadiness) { $lastSupReadiness.Detail } else { 'readiness could not be measured' }
            if ($i -lt $maxAttempts) {
                Restart-CMRoleProvisioning -RoleName 'SUP' -ServerFQDN $ServerFQDN -Detail $detail
            }
            else {
                Write-CMRoleProvisioningDiagnostics -RoleName 'SUP' -ServerFQDN $ServerFQDN
                Write-DscStatus "SUP on $ServerFQDN did not become physically ready after $i bounded attempt(s) ($detail)." -Failure
            }
        }
        elseif (-not (Confirm-CMWsusPoolHardening -ServerFQDN $ServerFQDN)) {
            Write-DscStatus "SUP on $ServerFQDN is physically present, but WsusPool hardening did not converge." -Failure
            $installed = $false
            $installFailure = $true
        }

        if ($i -ge $maxAttempts -and -not $installed) {
            Write-DscStatus "No Progress for SUP Role after $i tries, Giving up."
            $installFailure = $true
        }

        if (-not $installed -and -not $installFailure) {
            Start-Sleep -Seconds 10
        }

    } until ($installed -or $installFailure)

    return [bool]$installed
}


function Add-ReportingUser {
    [CmdletBinding()]
    Param(
        [string]
        $SiteCode,
        [string]
        $UserName,
        [Parameter(Mandatory = $true)]
        [String]$unencrypted
    )

    # Encrypt the Password
    $SMSSite = "SMS_Site"
    $class_PWD = [wmiclass]""
    $class_PWD.psbase.Path = "ROOT\SMS\site_$($SiteCode):$($SMSSite)"
    $Parameters = $class_PWD.GetMethodParameters("EncryptDataEx")
    $Parameters.Data = $unencrypted
    $Parameters.SiteCode = $SiteCode
    $encryptedPassword = $class_PWD.InvokeMethod("EncryptDataEx", $Parameters, $null)

    # Create the user in the site
    $SMSSCIReserved = "SMS_SCI_Reserved"
    $class_User = [wmiclass]""
    $class_User.psbase.Path = "ROOT\SMS\Site_$($SiteCode):$($SMSSCIReserved)"
    $user = $class_User.createInstance()
    $user.ItemName = "$($UserName)| 0"
    $user.ItemType = "User"
    $user.UserName = $UserName
    $user.Availability = "0"
    $user.FileType = "2"
    $user.SiteCode = $SiteCode
    $user.Reserved2 = $encryptedPassword.EncryptedData.ToString()
    $user.Put() | Out-Null
}

function Install-SRP {
    param (
        [string]
        $ServerFQDN,
        [string]
        $ServerSiteCode,
        [string]
        $UserName,
        [string]
        $SqlServerName,
        [string]
        $DatabaseName
    )

    $i = 0
    $maxAttempts = 3
    $installFailure = $false

    $initialRpReadiness = Get-CMReportingPointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
    if (-not $initialRpReadiness.Ready -and
        -not (Confirm-CMRoleTargetPrerequisites -ServerFQDN $ServerFQDN -RoleName 'RP')) {
        return $false
    }

    do {

        $i++
        $SystemServer = Get-CMSiteSystemServer -SiteSystemServerName $ServerFQDN -SiteCode $ServerSiteCode
        if (-not $SystemServer) {
            Write-DscStatus "Creating new CM Site System server on $ServerFQDN"
            New-CMSiteSystemServer -SiteSystemServerName $ServerFQDN -SiteCode $ServerSiteCode  *>&1 | Write-StatusLogEntry
            $SystemServer = Wait-CMRoleRegistered -RoleName 'Site System' -ServerFQDN $ServerFQDN -TimeoutSeconds 15 -PollSeconds 3 `
                -Probe { Get-CMSiteSystemServer -SiteSystemServerName $ServerFQDN -SiteCode $ServerSiteCode }
        }

        $rpReadiness = Get-CMReportingPointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
        if (-not $rpReadiness.ConfigurationVisible) {
            Write-DscStatus "Reporting Point Role not detected on $ServerFQDN. Adding Reporting Point role using DB Server [$SqlServerName], DB Name [$DatabaseName], UserName [$UserName]"
            Add-CMReportingServicePoint -SiteCode $ServerSiteCode -SiteSystemServerName $ServerFQDN -UserName $UserName -DatabaseServerName $SqlServerName -DatabaseName $DatabaseName -ReportServerInstance "PBIRS" *>&1 | Write-StatusLogEntry
            $null = Wait-CMRoleRegistered -RoleName 'Reporting Point configuration' -ServerFQDN $ServerFQDN -TimeoutSeconds 60 `
                -Probe { Get-CMReportingServicePoint -SiteSystemServerName $ServerFQDN }
        }
        $lastRpReadiness = $null
        $installed = Wait-CMRoleRegistered -RoleName 'Reporting Point physical readiness' -ServerFQDN $ServerFQDN `
            -TimeoutSeconds 300 -PollSeconds 15 -ConsecutiveSuccesses 2 -Probe {
                $currentReadiness = Get-CMReportingPointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
                if ($currentReadiness.Ready) { return $currentReadiness }
                return $null
            }
        if (-not $installed) {
            $lastRpReadiness = Get-CMReportingPointReadiness -ServerFQDN $ServerFQDN -SiteCode $ServerSiteCode
            $detail = if ($lastRpReadiness) { $lastRpReadiness.Detail } else { 'readiness could not be measured' }
            if ($i -lt $maxAttempts) {
                Restart-CMRoleProvisioning -RoleName 'Reporting Point' -ServerFQDN $ServerFQDN -Detail $detail
            }
            else {
                Write-CMRoleProvisioningDiagnostics -RoleName 'Reporting Point' -ServerFQDN $ServerFQDN
                Write-DscStatus "Reporting Point on $ServerFQDN did not become physically ready after $i bounded attempt(s) ($detail)." -Failure
            }
        }

        if ($i -ge $maxAttempts -and -not $installed) {
            Write-DscStatus "No Progress for Reporting Point Role after $i tries, Giving up."
            $installFailure = $true
        }

        if (-not $installed -and -not $installFailure) {
            Start-Sleep -Seconds 10
        }

    } until ($installed -or $installFailure)

    return [bool]$installed
}

function Write-ScriptWorkFlowData {
    param (
        [object]
        $Configuration,
        [string]
        $ConfigurationFile
    )

    $null = Invoke-WithScriptWorkflowJsonMutex -ArgumentList $Configuration, $ConfigurationFile -ScriptBlock {
        param($configurationToWrite, $file)
        Write-ScriptWorkflowJsonAtomic -Configuration $configurationToWrite -ConfigurationFile $file
    }
}

function Get-UpdatePack {

    [CmdletBinding()]
    param (
        [Parameter()]
        [string]
        $UpdateVersion
    )

    Write-DscStatus "Get CM Update..." -NoStatus
    $updatepack = ""
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Scope = 'Function')]
    $CMPSSuppressFastNotUsedCheck = $true

    $updatepacklist = Get-CMSiteUpdate | Where-Object { $_.State -ne 196612 -and $_.Name -eq "Configuration Manager $UpdateVersion" } # filter hotfixes
    $doneUpdates = Get-CMSiteUpdate | Where-Object { $_.State -eq 196612 -and $_.Name -eq "Configuration Manager $UpdateVersion" }
    if ($doneUpdates.Count -ge 1 -and $updatepacklist.Count -eq 0) {
        Write-DscStatus "$UpdateVersion Update already installed. Skipping."
        return $updatepack
    }
    $getupdateretrycount = 0
    while ($updatepacklist.Count -eq 0) {

        if ($getupdateretrycount -eq 3) {
            break
        }

        Write-DscStatus "No update found. Running Invoke-CMSiteUpdateCheck and waiting for 2 mins..." -NoStatus
        $getupdateretrycount++

        Invoke-CMSiteUpdateCheck -ErrorAction Ignore *>&1 | Write-StatusLogEntry
        Start-Sleep 120

        $updatepacklist = Get-CMSiteUpdate | Where-Object { $_.State -ne 196612 -and $_.Name -eq "Configuration Manager $UpdateVersion" } # filter hotfixes
    }

   

    if ($updatepacklist.Count -eq 0) {
        # No updates
    }
    elseif ($updatepacklist.Count -eq 1) {
        # Single update
        $updatepack = $updatepacklist
    }
    else {
        # Multiple updates. Sort numerically, not lexically: CM fullversion is 5.00.NNNN.NNNN
        # and a string sort only agrees with a version sort while the build stays 4 digits.
        # At build 10000, "5.00.10000.1000" sorts BELOW "5.00.9999.1000" and we would pick the
        # older pack. Cast per-item rather than casting the property so an unexpected value
        # floors instead of throwing.
        $updatepack = ($updatepacklist | Sort-Object -Property @{ Expression = { try { [version]$_.fullversion } catch { [version]'0.0' } } })[-1]
    }

    return $updatepack
}

function Test-WsusBaselineImportSuccess {
    # Returns $true when import.log tail shows a successful wsusutil completion.
    # wsusutil writes the same final line on success regardless of the cab size.
    param([string]$ImportLog)
    if (-not (Test-Path $ImportLog)) { return $false }
    try {
        $tail = Get-Content $ImportLog -Tail 25 -ErrorAction Stop
    } catch { return $false }
    if (-not $tail) { return $false }
    $joined = ($tail -join "`n")
    if ($joined -match 'Successfully imported metadata' -or $joined -match 'Import .* (succeeded|completed)') {
        return $true
    }
    return $false
}

function Get-WsusTaxonomyCategoryCount {
    # Lightweight count of the WSUS UpdateCategories taxonomy. Used to gauge
    # whether a cab import landed (postinstall=~17, healthy cab=~400+).
    #
    # This runs ON the WSUS host, so prefer the LOCAL AdminProxy API, which is
    # port/SSL-independent. On a PKI WSUS the ApiRemoting30 endpoint is set to
    # Require SSL, so a Get-WsusServer call on 8530 (HTTP) returns 403 and the
    # old code returned -1 even when the taxonomy was fully populated -- which
    # made Wait-WsusBaselineImport conclude the cab "did not complete", retry,
    # and log the spurious "Baseline import retry ended exit=, TaxonomyCats=-1"
    # warning on every PKI lab. Fall back to the remoting API (requested HTTP
    # port, then the 8531 SSL endpoint) only if the local API is unavailable.
    param([string]$ServerName = $env:COMPUTERNAME, [int]$PortNumber = 8530)
    $isLocal = ($ServerName -eq $env:COMPUTERNAME) -or ($ServerName -eq 'localhost') -or ($ServerName -eq '.')
    if ($isLocal) {
        try {
            [void][System.Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
            $ws = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer()
            if ($ws) { return @($ws.GetUpdateCategories() | Where-Object { $null -ne $_ }).Count }
        } catch {}
    }
    try {
        $w = Get-WsusServer -Name $ServerName -PortNumber $PortNumber -ErrorAction Stop
        if ($w) { return @($w.GetUpdateCategories() | Where-Object { $null -ne $_ }).Count }
    } catch {}
    try {
        $w = Get-WsusServer -Name $ServerName -PortNumber 8531 -UseSsl -ErrorAction Stop
        if ($w) { return @($w.GetUpdateCategories() | Where-Object { $null -ne $_ }).Count }
    } catch {}
    return -1
}

function Get-WsusTaxonomyCategoryCountBounded {
    param(
        [string]$ServerName = $env:COMPUTERNAME,
        [int]$PortNumber = 8530,
        [int]$TimeoutSeconds = 30,
        [scriptblock]$ProbeScript
    )

    if (-not $ProbeScript) {
        $ProbeScript = {
            param($probeServerName, $probePortNumber)
            $isLocal = ($probeServerName -eq $env:COMPUTERNAME) -or ($probeServerName -eq 'localhost') -or ($probeServerName -eq '.')
            if ($isLocal) {
                try {
                    [void][System.Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
                    $ws = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer()
                    if ($ws) { return @($ws.GetUpdateCategories() | Where-Object { $null -ne $_ }).Count }
                }
                catch {}
            }
            try {
                $ws = Get-WsusServer -Name $probeServerName -PortNumber $probePortNumber -ErrorAction Stop
                if ($ws) { return @($ws.GetUpdateCategories() | Where-Object { $null -ne $_ }).Count }
            }
            catch {}
            try {
                $ws = Get-WsusServer -Name $probeServerName -PortNumber 8531 -UseSsl -ErrorAction Stop
                if ($ws) { return @($ws.GetUpdateCategories() | Where-Object { $null -ne $_ }).Count }
            }
            catch {}
            return -1
        }
    }

    $started = Get-Date
    $process = $null
    $stdoutPath = [System.IO.Path]::GetTempFileName()
    $stderrPath = [System.IO.Path]::GetTempFileName()
    try {
        $probeText = $ProbeScript.ToString()
        $probeBase64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probeText))
        $serverBase64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($ServerName))
        $childCommand = @"
`$probeText = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$probeBase64'))
`$serverName = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('$serverBase64'))
`$probe = [scriptblock]::Create(`$probeText)
& `$probe `$serverName $PortNumber
"@
        $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childCommand))
        $enginePath = $null
        try { $enginePath = (Get-Process -Id $PID -ErrorAction Stop).Path } catch {}
        if (-not $enginePath) {
            $engineName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
            $enginePath = Join-Path $PSHOME $engineName
        }
        $process = Start-Process -FilePath $enginePath `
            -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encodedCommand) `
            -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -WindowStyle Hidden -PassThru -ErrorAction Stop

        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch {}
            try { [void]$process.WaitForExit(2000) } catch {}
            return [pscustomobject]@{
                Count      = -1
                ElapsedSec = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
                TimedOut   = $true
                Error      = ''
            }
        }
        $process.WaitForExit()
        $process.Refresh()
        $exitCode = [int]$process.ExitCode

        $count = -1
        foreach ($value in @([System.IO.File]::ReadAllLines($stdoutPath))) {
            $parsed = 0
            if ([int]::TryParse("$value".Trim(), [ref]$parsed)) { $count = $parsed }
        }
        $stderr = ([System.IO.File]::ReadAllText($stderrPath)).Trim()
        return [pscustomobject]@{
            Count      = $count
            ElapsedSec = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
            TimedOut   = $false
            Error      = $(if ($exitCode -ne 0) { "probe process exit=${exitCode}: $stderr" } else { '' })
        }
    }
    catch {
        return [pscustomobject]@{
            Count      = -1
            ElapsedSec = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
            TimedOut   = $false
            Error      = $_.Exception.Message
        }
    }
    finally {
        if ($process) { try { $process.Dispose() } catch {} }
        Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
}

function Start-WsusBaselineImportBackground {
    # Launch `wsusutil import` against C:\staging\wsus\WsusCategoriesBaseline.cab
    # in the background and persist PID + start time + expected-count to a
    # state file for Wait-WsusBaselineImport to consume. Owns the entire cab
    # lifecycle (previously this was split across WSUSSync DSC + perfloading
    # and a post-Phase-7 reboot could kill wsusutil mid-import, leaving a
    # partial taxonomy that the next CM sync would fail on).
    #
    # No-op when the cab is absent, wsusutil is missing, the taxonomy is
    # already populated (count >= ExpectedCount), or a launch already
    # produced a state file with a still-running PID.
    #
    # Returns one of: 'launched', 'already-running', 'already-imported',
    # 'no-cab', 'no-wsusutil', 'fast-fail', 'error'.
    param(
        [string]$Tag = '[WSUS]',
        [int]$MaxWaitMinutes = 30,
        [int]$ExpectedCount = 100   # taxonomy threshold above which we consider the cab "landed"
    )

    $cabPath   = 'C:\staging\wsus\WsusCategoriesBaseline.cab'
    $stateFile = 'C:\staging\wsus\WsusCategoriesBaseline.import.state.json'
    $importLog = 'C:\staging\wsus\WsusCategoriesBaseline.import.log'

    if (-not (Test-Path $cabPath)) {
        Write-DscStatus "$Tag Baseline cab not present at $cabPath - skipping import (Phase 7 MU fire-and-forget sync should populate taxonomy instead)."
        return 'no-cab'
    }

    # NEVER import the cab into a DOWNSTREAM / replica WSUS. `wsusutil import`
    # is valid ONLY for a top-level WSUS that syncs from Microsoft Update -- the
    # cab is generated from an MU-sourced catalog, so importing it into a WSUS
    # configured to sync from an UPSTREAM WSUS server (a child primary's or
    # secondary's SUP -> the CAS/parent SUP) corrupts the local sync anchor and
    # the very next upstream sync fails with UssInternalError ("updates pipeline
    # broken"). Downstream SUPs get their categories via replication from the
    # upstream, not via import. Skip only on a POSITIVE downstream determination
    # (SyncFromMicrosoftUpdate=false AND an upstream server name set) so an
    # unconfigured / genuinely top-level SUP still imports.
    try {
        [void][System.Reflection.Assembly]::LoadWithPartialName('Microsoft.UpdateServices.Administration')
        $wsusCfgChk = [Microsoft.UpdateServices.Administration.AdminProxy]::GetUpdateServer().GetConfiguration()
        if ((-not $wsusCfgChk.SyncFromMicrosoftUpdate) -and $wsusCfgChk.UpstreamWsusServerName) {
            Write-DscStatus "$Tag WSUS is a downstream/replica (syncs from upstream '$($wsusCfgChk.UpstreamWsusServerName)') - skipping cab import; categories replicate from the upstream (importing would break the sync with UssInternalError)."
            return 'downstream-skip'
        }
    } catch {}

    # Skip if a prior pass already imported a healthy taxonomy.
    $preCount = Get-WsusTaxonomyCategoryCount
    if ($preCount -ge $ExpectedCount) {
        Write-DscStatus "$Tag Baseline cab already imported (TaxonomyCats=$preCount >= $ExpectedCount). Skipping re-import."
        if (Test-Path $stateFile) { Remove-Item $stateFile -Force -ErrorAction SilentlyContinue }
        return 'already-imported'
    }

    # Honor an in-flight import from a previous pass (idempotent re-entry).
    if (Test-Path $stateFile) {
        try {
            $existing = Get-Content $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
            $exPid = [int]$existing.ProcessId
            $exName = if ($existing.ProcessName) { [string]$existing.ProcessName } else { 'WsusUtil' }
            $exProc = Get-Process -Id $exPid -ErrorAction SilentlyContinue
            if ($exProc -and $exProc.ProcessName -ieq $exName) {
                Write-DscStatus "$Tag Baseline import already running (pid=$exPid). Not relaunching."
                return 'already-running'
            }
        } catch {}
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
    }

    $wsusUtil = Join-Path $env:ProgramFiles 'Update Services\Tools\WsusUtil.exe'
    if (-not (Test-Path $wsusUtil)) {
        Write-DscStatus "$Tag WsusUtil.exe not found at $wsusUtil - cab import skipped."
        return 'no-wsusutil'
    }

    try {
        # Rotate the import log so we don't confuse Test-WsusBaselineImportSuccess
        # with tail lines from a prior partial run.
        if (Test-Path $importLog) {
            try { Move-Item -Path $importLog -Destination "$importLog.prev" -Force -ErrorAction SilentlyContinue } catch {}
        }

        Write-DscStatus "$Tag Launching wsusutil import (cab=$([math]::Round((Get-Item $cabPath).Length/1MB,1)) MB, pre-TaxonomyCats=$preCount, max wait $MaxWaitMinutes min)..."
        $proc = Start-Process -FilePath $wsusUtil -ArgumentList @('import', $cabPath, $importLog) -PassThru -NoNewWindow -ErrorAction Stop
        Start-Sleep -Seconds 2

        if ($proc.HasExited -and $proc.ExitCode -ne 0) {
            $tail = ''
            if (Test-Path $importLog) {
                $tailLines = Get-Content $importLog -Tail 5 -ErrorAction SilentlyContinue
                if ($tailLines) { $tail = ($tailLines -join ' | ') }
            }
            Write-DscStatus "$Tag WARN: wsusutil import fast-failed (exit=$($proc.ExitCode)). Tail: $tail"
            return 'fast-fail'
        }

        $state = [PSCustomObject]@{
            ProcessId       = $proc.Id
            ProcessName     = $proc.ProcessName
            StartTimeUtc    = (Get-Date).ToUniversalTime().ToString('o')
            CabPath         = $cabPath
            ImportLog       = $importLog
            MaxWaitMinutes  = $MaxWaitMinutes
            ExpectedCount   = $ExpectedCount
            PreTaxonomyCats = $preCount
        }
        try {
            $state | ConvertTo-Json | Set-Content -Path $stateFile -Encoding UTF8 -Force
        }
        catch {
            Write-DscStatus "$Tag WARN: failed to persist baseline import state ($($_.Exception.Message)). Wait-WsusBaselineImport will be unable to verify."
        }
        Write-DscStatus "$Tag wsusutil import running in background (pid=$($proc.Id))."
        return 'launched'
    }
    catch {
        Write-DscStatus "$Tag WARN: wsusutil import launch threw: $($_.Exception.Message)"
        return 'error'
    }
}

function Wait-WsusBaselineImport {
    # Wait for a previously-launched `wsusutil import` (see
    # Start-WsusBaselineImportBackground) to finish AND verify success via
    # three checks before allowing a CM-side sync to proceed on top of it:
    #   1. import.log tail shows a wsusutil completion marker
    #   2. WSUS taxonomy count >= ExpectedCount (default 100)
    #   3. If neither (1) nor (2) holds, the import is partial; retry once
    #      synchronously, then surface a WARN and proceed.
    #
    # No-op when the state file is absent (cab path wasn't used, or a
    # previous Wait already cleared it). Bounded to MaxWaitMinutes from
    # the import's original StartTimeUtc so a long Phase 8/9 doesn't
    # extend the deadline. Removes the state file on terminal exit so a
    # later perfloading Wait call is a clean no-op.
    param(
        [string]$Tag = '[WSUS]',
        [int]$RetryOnPartial = 1
    )

    $stateFile = 'C:\staging\wsus\WsusCategoriesBaseline.import.state.json'
    $importLog = 'C:\staging\wsus\WsusCategoriesBaseline.import.log'
    if (-not (Test-Path $stateFile)) { return }

    try {
        $state = Get-Content $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
    }
    catch {
        Write-DscStatus "$Tag Baseline import state file unreadable ($($_.Exception.Message)). Proceeding without wait."
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
        return
    }

    $importPid = 0
    try { $importPid = [int]$state.ProcessId } catch {}
    $expectedName  = if ($state.ProcessName) { [string]$state.ProcessName } else { 'WsusUtil' }
    $maxMinutes    = 30
    try { if ($state.MaxWaitMinutes) { $maxMinutes = [int]$state.MaxWaitMinutes } } catch {}
    $expectedCount = 100
    try { if ($state.ExpectedCount)  { $expectedCount = [int]$state.ExpectedCount } } catch {}
    if ($state.ImportLog) { $importLog = [string]$state.ImportLog }
    $startTimeUtc = [DateTime]::UtcNow
    try { $startTimeUtc = ([DateTime]::Parse($state.StartTimeUtc)).ToUniversalTime() } catch {}
    $deadlineUtc  = $startTimeUtc.AddMinutes($maxMinutes)

    # Poll until the wsusutil process exits or we hit the deadline.
    if ($importPid -gt 0) {
        $proc = Get-Process -Id $importPid -ErrorAction SilentlyContinue
        if ($proc -and ($expectedName -and $proc.ProcessName -ieq $expectedName)) {
            $remainingSec = ($deadlineUtc - [DateTime]::UtcNow).TotalSeconds
            if ($remainingSec -gt 0) {
                Write-DscStatus "$Tag Waiting for in-flight WSUS baseline import (pid=$importPid, up to $([math]::Round($remainingSec/60,1)) min remaining)..."
                $lastLogUtc = [DateTime]::UtcNow
                while ($true) {
                    $p = Get-Process -Id $importPid -ErrorAction SilentlyContinue
                    if (-not $p -or ($expectedName -and $p.ProcessName -ine $expectedName)) { break }
                    if ([DateTime]::UtcNow -ge $deadlineUtc) {
                        Write-DscStatus "$Tag WARN: Baseline import (pid=$importPid) exceeded $maxMinutes-min deadline. Proceeding anyway; sync may fail."
                        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
                        return
                    }
                    Start-Sleep -Seconds 5
                    if (([DateTime]::UtcNow - $lastLogUtc).TotalSeconds -ge 60) {
                        $remSec = [math]::Max(0, ($deadlineUtc - [DateTime]::UtcNow).TotalSeconds)
                        $liveProbe = Get-WsusTaxonomyCategoryCountBounded
                        $probeState = if ($liveProbe.TimedOut) { 'timeout' } elseif ($liveProbe.Error) { "error=$($liveProbe.Error)" } else { 'ok' }
                        Write-DscStatus "$Tag Baseline import still running (pid=$importPid, TaxonomyCats=$($liveProbe.Count), TaxonomyProbe=$($liveProbe.ElapsedSec)s/$probeState, $([math]::Round($remSec/60,1)) min remaining)..."
                        $lastLogUtc = [DateTime]::UtcNow
                    }
                }
            }
        }
    }

    # Verify the import actually completed (not just "process gone").
    $elapsedMin   = [math]::Round(([DateTime]::UtcNow - $startTimeUtc).TotalMinutes, 1)
    $logProbeStart = Get-Date
    $logSuccess   = Test-WsusBaselineImportSuccess -ImportLog $importLog
    $logProbeSec  = [math]::Round(((Get-Date) - $logProbeStart).TotalSeconds, 1)
    $postProbe    = Get-WsusTaxonomyCategoryCountBounded
    $postCount    = $postProbe.Count
    $countLanded  = ($postCount -ge $expectedCount)
    $probeTiming  = "logProbe=${logProbeSec}s taxonomyProbe=$($postProbe.ElapsedSec)s"

    if ($logSuccess -and $countLanded) {
        Write-DscStatus "$Tag Baseline import verified (elapsed=${elapsedMin}min, TaxonomyCats=$postCount, log='Successfully imported metadata', $probeTiming)."
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
        return
    }

    if ($countLanded -and -not $logSuccess) {
        Write-DscStatus "$Tag Baseline import looks landed (TaxonomyCats=$postCount >= $expectedCount) but no success marker in $importLog ($probeTiming). Proceeding."
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
        return
    }

    if ($postProbe.TimedOut -or $postProbe.Error) {
        $probeFailure = if ($postProbe.TimedOut) { 'timed out' } else { "failed: $($postProbe.Error)" }
        Write-DscStatus "$Tag WARN: Baseline import process ended but the taxonomy verification probe $probeFailure after $($postProbe.ElapsedSec)s (logSuccess=$logSuccess, $probeTiming). The taxonomy is UNKNOWN, not absent; not launching a duplicate import."
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
        return
    }

    # Partial import (process ended without populating the taxonomy).
    Write-DscStatus "$Tag WARN: Baseline import did not complete (elapsed=${elapsedMin}min, TaxonomyCats=$postCount, expected>=$expectedCount, logSuccess=$logSuccess, $probeTiming). Likely killed by reboot or wsusutil error."

    if ($RetryOnPartial -gt 0) {
        Write-DscStatus "$Tag Retrying wsusutil import synchronously (one shot)..."
        Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
        $wsusUtil = Join-Path $env:ProgramFiles 'Update Services\Tools\WsusUtil.exe'
        $cabPath  = if ($state.CabPath) { [string]$state.CabPath } else { 'C:\staging\wsus\WsusCategoriesBaseline.cab' }
        if (-not (Test-Path $wsusUtil)) {
            Write-DscStatus "$Tag WARN: WsusUtil.exe missing at $wsusUtil. Cannot retry."
            return
        }
        if (-not (Test-Path $cabPath)) {
            Write-DscStatus "$Tag WARN: Cab missing at $cabPath. Cannot retry."
            return
        }
        try {
            if (Test-Path $importLog) {
                try { Move-Item -Path $importLog -Destination "$importLog.partial" -Force -ErrorAction SilentlyContinue } catch {}
            }
            $retryDeadlineMin = 20
            $retry = Start-Process -FilePath $wsusUtil -ArgumentList @('import', $cabPath, $importLog) -PassThru -NoNewWindow -ErrorAction Stop
            Write-DscStatus "$Tag wsusutil import retry running (pid=$($retry.Id), up to $retryDeadlineMin min)..."
            $retryDeadline = (Get-Date).AddMinutes($retryDeadlineMin)
            while (-not $retry.HasExited -and (Get-Date) -lt $retryDeadline) {
                Start-Sleep -Seconds 10
            }
            if (-not $retry.HasExited) {
                try { $retry.Kill() } catch {}
                Write-DscStatus "$Tag WARN: wsusutil import retry exceeded $retryDeadlineMin min and was killed. Proceeding with whatever taxonomy is loaded."
                return
            }
            $finalProbe = Get-WsusTaxonomyCategoryCountBounded
            $finalCount = $finalProbe.Count
            if ($retry.ExitCode -eq 0 -and $finalCount -ge $expectedCount) {
                Write-DscStatus "$Tag Baseline import retry succeeded (exit=0, TaxonomyCats=$finalCount, taxonomyProbe=$($finalProbe.ElapsedSec)s)."
            }
            else {
                Write-DscStatus "$Tag WARN: Baseline import retry ended exit=$($retry.ExitCode), TaxonomyCats=$finalCount, taxonomyProbe=$($finalProbe.ElapsedSec)s$(if ($finalProbe.TimedOut) { '/timeout' } else { '' }). Proceeding; CM sync may need extra cycles to populate categories."
            }
        }
        catch {
            Write-DscStatus "$Tag WARN: wsusutil import retry threw: $($_.Exception.Message). Proceeding."
        }
    }
}
