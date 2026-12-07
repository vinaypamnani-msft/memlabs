#requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','Common',Justification='Consumed by the imported native configuration function.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','prefix',Justification='Consumed by the extracted monitor finally block.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','McpOperationId',Justification='Consumed by the extracted monitor finally block.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','OwnershipReceiptPath',Justification='Consumed by the extracted monitor finally block.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','jobHandle',Justification='Consumed by the extracted monitor finally block.')]
[CmdletBinding()]
param([string]$RootPath=(Split-Path -Parent $PSScriptRoot))

$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
. (Join-Path $RootPath 'control\Common.Control.ps1')
. (Join-Path $RootPath 'control\Common.ControlDeployment.ps1')
$script:assertions=0
function Assert-DpRepro {
    param([bool]$Condition,[string]$Message)
    $script:assertions++
    if(-not $Condition){throw "FAIL: $Message"}
    Write-Output "PASS: $Message"
}
function Assert-DpReproThrows {
    param([scriptblock]$Action,[string]$Pattern,[string]$Message)
    $caught=$null
    try{& $Action|Out-Null}catch{$caught=$_}
    Assert-DpRepro ($null -ne $caught -and $caught.Exception.Message -match $Pattern) $Message
}
function Import-DpReproFunction {
    param([string]$Path,[string]$Name)
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'Cannot parse a required production helper.'}
    $nodes=@($ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name},$true))
    if($nodes.Count -ne 1){throw "Missing or ambiguous helper: $Name"}
    [scriptblock]::Create($nodes[0].Extent.Text)
}
$fixture=Join-Path ([IO.Path]::GetTempPath()) ('memlabs-dp-repro-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixture)
$runtime=Join-Path $fixture 'runtime'
$owner='S-1-5-21-1-2-3-1001'
$state=@{VMs=@();GuestCalls=0;GuestMode='normal';HostDiskMode='normal';HostDiskCalls=@{}}
function Get-VM {
    [CmdletBinding()]param([guid]$Id)
    if($PSBoundParameters.ContainsKey('Id')){return @($state.VMs|Where-Object Id -EQ $Id)}
    return $state.VMs
}
function Assert-MemLabsControlNoReparsePoint {param([string]$Path)}
function Assert-MemLabsControlProtectedPath {
    param([string]$Path,[string]$Boundary)
    if(-not $Path.StartsWith($Boundary.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) -or -not(Test-Path -LiteralPath $Path)){
        throw 'Fixture protected path escaped its private boundary.'
    }
}
function Get-MemLabsControlPaths {
    param([string]$ClientSid)
    if($ClientSid -ne $owner){throw 'Wrong authenticated owner.'}
    [pscustomobject]@{RuntimeRoot=$runtime;InstallRoot=(Join-Path $fixture 'install')}
}
function Get-VMHardDiskDrive {
    [CmdletBinding()]param($VM)
    if(-not $state.HostDiskCalls.ContainsKey($VM.Name)){$state.HostDiskCalls[$VM.Name]=0}
    $state.HostDiskCalls[$VM.Name]++
    $root=Join-Path (Join-Path (Join-Path $fixture 'vms') 'dpstaging.lab') $VM.Name
    foreach($slot in @(0,2,3)){
        $leaf=if($slot -eq 0){$VM.Name+'_OS.vhdx'}elseif($slot -eq 2){$VM.Name+'_DATA_0.vhdx'}else{$VM.Name+'_DATA_1.vhdx'}
        $path=Join-Path $root $leaf
        $controller='SCSI';$location=$slot
        if($slot -eq 2){
            switch($state.HostDiskMode){
                'wrong-controller' {$controller='IDE'}
                'physical' {$path=''}
                'outside' {$path=Join-Path $fixture 'outside-DATA_0.vhdx'}
                'changed-binding' {if($state.HostDiskCalls[$VM.Name] -gt 1){$location=4}}
            }
        }
        [pscustomobject]@{Path=$path;ControllerType=$controller;ControllerNumber=0;ControllerLocation=$location}
    }
    if($state.HostDiskMode -eq 'extra-attachment'){
        [pscustomobject]@{Path=(Join-Path $root 'extra.vhdx');ControllerType='SCSI';ControllerNumber=0;ControllerLocation=5}
    }
}
function Get-VHD {
    [CmdletBinding()]param([string]$Path)
    $size=if($Path -like '*DATA_0*'){2GB}elseif($Path -like '*DATA_1*'){8GB}else{127GB}
    $identity=if($Path -like '*DATA_0*'){'11111111-1111-4111-8111-111111111111'}elseif($Path -like '*DATA_1*'){'22222222-2222-4222-8222-222222222222'}else{'33333333-3333-4333-8333-333333333333'}
    $format='VHDX';$parent=''
    if($Path -like '*DATA_0*'){
        switch($state.HostDiskMode){
            'wrong-size' {$size=3GB}
            'missing-identity' {$identity=''}
            'invalid-identity' {$identity='not-a-guid'}
            'empty-identity' {$identity=[guid]::Empty.ToString('D')}
            'duplicate-identity' {$identity='22222222-2222-4222-8222-222222222222'}
            'wrong-format' {$format='VHD'}
            'outside-parent' {$parent=Join-Path $fixture 'foreign-parent.vhdx'}
            'cyclic-parent' {$parent=$Path}
            'valid-parent' {if($Path -notlike '*_parent.vhdx'){$parent=Join-Path (Split-Path -Parent $Path) 'DATA_0_parent.vhdx'}}
        }
    }
    [pscustomobject]@{Size=$size;DiskIdentifier=$identity;VhdFormat=$format;ParentPath=$parent}
}

try {
    $definition=Get-MemLabsControlLabProfileDefinition -DeploymentProfile DpStaging2509Http
    Assert-DpRepro ($definition.Release -ceq '2509' -and $definition.ExpectedBaselineBuild -eq 9141 -and
        $definition.StartupMemoryGB -eq 23 -and -not $definition.UsePki -and $definition.OsIds.Count -eq 1) 'The customer-aligned preset pins 2509/9141 HTTP rather than current-branch or 2609'
    $inventory=[pscustomobject]@{OldDomain='old.test';BasePath=(Join-Path $fixture 'vms');Network='10.220.206.0'}
    $configuration=Get-MemLabsControlStandaloneConfiguration -Domain dpstaging.lab -Prefix DP- -SiteCode P01 -Inventory $inventory -DeploymentProfile DpStaging2509Http
    $members=@($configuration.virtualMachines|Where-Object role -CEQ 'DomainMember')
    $memory=($configuration.virtualMachines|ForEach-Object{[Management.Automation.LanguagePrimitives]::ConvertTo($_.memory,[long])}|Measure-Object -Sum).Sum
    Assert-DpRepro ($configuration.virtualMachines.Count -eq 5 -and $members.Count -eq 3 -and $memory -eq 23GB -and
        $configuration.cmOptions.version -ceq '2509' -and -not $configuration.cmOptions.UsePKI -and
        -not $configuration.pkiOptions.EnablePKI -and -not $configuration.virtualMachines[0].InstallCA -and
        $configuration.virtualMachines[1].installDP -and $configuration.virtualMachines[1].installMP -and
        $configuration.controlProfile -ceq 'DpStaging2509Http' -and
        -not $configuration.cmOptions.pushClientToDomainMembers -and $configuration.cmOptions.OfflineSCP) 'The fixed repro topology retains the normal HTTP primary MP/local DP and three clean remote fixtures'
    Assert-DpRepro (@($members.vmName|Sort-Object) -join ',' -ceq 'DPAUTO,DPF,DPG') 'The A/B/healthy-G fixture names are fixed and separate'
    foreach($member in $members){
        Assert-DpRepro ($member.operatingSystem -ceq 'Server 2025' -and $member.additionalDisks.F -ceq '2GB' -and
            $member.additionalDisks.G -ceq '8GB' -and -not $member.pushClient) "$($member.vmName) requests small dedicated F/G disks without client push or early role installation"
    }
    & {
        $validationPath=Join-Path $RootPath 'common\Common.Validation.ps1'
        . (Import-DpReproFunction -Path $validationPath -Name Add-ValidationMessage)
        . (Import-DpReproFunction -Path $validationPath -Name Test-ValidVmDisks)
        function Write-Log {param($Message,[switch]$Verbose,[switch]$LogOnly)}
        function Get-NormalizedDpTestConfig {
            param($SourceConfig)
            & {
                param($SourceConfig)
                Set-StrictMode -Off
                $Common=@{InJob=$true;IsAzureVM=$false}
                function Set-VmCmOptionsResolved {param($Config)}
                function Get-ExistingForDomain {param($DomainName,$Role)}
                function Get-MemLabsDataRoot { $fixture }
                . (Import-DpReproFunction -Path (Join-Path $RootPath 'common\Common.Config.ps1') -Name New-DeployConfig)
                $copy=$SourceConfig|ConvertTo-Json -Depth 12|ConvertFrom-Json
                New-DeployConfig -ConfigObject $copy
            } $SourceConfig
        }
        $candidate=Get-NormalizedDpTestConfig $configuration
        Assert-DpRepro ($candidate.controlProfile -ceq 'DpStaging2509Http' -and
            $candidate.virtualMachines[2].vmName -ceq 'DP-DPF') 'Actual native configuration projection preserves the approved profile and prefixes fixture identities'
        $result=[pscustomobject]@{Failures=0;Warnings=0;Problems=0;Message=[Text.StringBuilder]::new()}
        foreach($vm in @($candidate.virtualMachines|Where-Object role -CEQ 'DomainMember')){Test-ValidVmDisks -VM $vm -ReturnObject $result -ConfigObject $candidate}
        Assert-DpRepro ($result.Failures -eq 0) 'All six exact fixture volumes pass the shipped native disk validator without skipping validation'
        $candidate.PSObject.Properties.Remove('controlProfile')
        $legacyResult=[pscustomobject]@{Failures=0;Warnings=0;Problems=0;Message=[Text.StringBuilder]::new()}
        foreach($vm in @($candidate.virtualMachines|Where-Object role -CEQ 'DomainMember')){Test-ValidVmDisks -VM $vm -ReturnObject $legacyResult -ConfigObject $candidate}
        Assert-DpRepro ($legacyResult.Failures -eq 6) 'Removing the explicit fixture contract retains the ordinary 10GiB floor for all six small volumes'
        foreach($mode in @('wrong-profile','wrong-name','wrong-role','wrong-os','wrong-letter','wrong-size','extra-disk')){
            $candidate=Get-NormalizedDpTestConfig $configuration
            $vm=$candidate.virtualMachines[2]
            switch($mode){
                'wrong-profile' {$candidate.controlProfile='StandalonePki2609'}
                'wrong-name' {$vm.vmName='DP-OTHER'}
                'wrong-role' {$vm.role='Primary'}
                'wrong-os' {$vm.operatingSystem='Server 2022'}
                'wrong-letter' {$vm.additionalDisks.PSObject.Properties.Remove('F');$vm.additionalDisks|Add-Member -NotePropertyName H -NotePropertyValue '2GB'}
                'wrong-size' {$vm.additionalDisks.F='3GB'}
                'extra-disk' {$vm.additionalDisks|Add-Member -NotePropertyName H -NotePropertyValue '10GB'}
            }
            $rejected=[pscustomobject]@{Failures=0;Warnings=0;Problems=0;Message=[Text.StringBuilder]::new()}
            Test-ValidVmDisks -VM $vm -ReturnObject $rejected -ConfigObject $candidate
            Assert-DpRepro ($rejected.Failures -gt 0) "$mode cannot broaden the dedicated small-volume exception"
        }
    }
    $names=@(
        'azureFiles/os/SERVER-2025.vhdx','azureFiles/os/win11-25h2.vhdx','azureFiles/_fileList.json','azureFiles/_fileList_develop.json',
        $definition.SetupInput,'azureFiles/CM/ConfigMgr_2609.iso','azureFiles/iso/SQL-2022/enu_sql_server_2022_enterprise_edition_x64_dvd_aa36de9e.iso',
        'azureFiles/tools/fixture.exe','azureFiles/support/baselines.zip'
    )
    $manifest=@{inputs=@($names|ForEach-Object{[pscustomobject]@{Name=$_;Hash=('A'*64);Length=1}})}
    $selected=@(Get-MemLabsControlWorkspaceInputs -Manifest $manifest -DeploymentProfile DpStaging2509Http)
    Assert-DpRepro ($selected.Count -eq 7 -and 'azureFiles/os/win11-25h2.vhdx' -cnotin $selected.Name -and
        'azureFiles/CM/ConfigMgr_2609.iso' -cnotin $selected.Name -and $definition.SetupInput -cin $selected.Name) 'Repro preparation copies only approved profile media, not the unrelated Win11 image or 2609 setup ISO'
    $memberInputs=@(Get-MemLabsControlWorkspaceInputs -Manifest $manifest)
    Assert-DpRepro ($memberInputs.Count -eq 4 -and @($memberInputs.Name|Where-Object{$_ -like 'azureFiles/CM/*'}).Count -eq 0) 'Existing single-member workspace media selection remains unchanged'
    $legacy=@(Get-MemLabsControlWorkspaceInputs -Manifest $manifest -DeploymentProfile StandalonePki2609)
    Assert-DpRepro ('azureFiles/os/win11-25h2.vhdx' -cin $legacy.Name -and 'azureFiles/CM/ConfigMgr_2609.iso' -cin $legacy.Name -and
        $definition.SetupInput -cnotin $legacy.Name) 'The existing PKI preset retains its own pinned media without importing the new baseline'

    & {
        $mediaPackage=Join-Path $fixture 'media-package'
        $mediaJob=Join-Path $fixture 'media-job'
        $null=[IO.Directory]::CreateDirectory((Join-Path $mediaPackage 'deployment'))
        $null=[IO.Directory]::CreateDirectory((Join-Path $mediaJob 'vmbuild\azureFiles'))
        $sourceRows=@(for($index=0;$index -lt 10;$index++){
            $name="vmbuild/source-$index.ps1";$path=Join-Path $mediaJob $name.Replace('/','\')
            [IO.File]::WriteAllText($path,'# approved source')
            @{Name=$name;Hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash;Length=(Get-Item -LiteralPath $path).Length}
        })
        $critical=@(
            @{id='Server 2025';name='azureFiles/os/SERVER-2025.vhdx';section='OS'}
            @{id='SQL Server 2022';name='azureFiles/iso/SQL-2022/enu_sql_server_2022_enterprise_edition_x64_dvd_aa36de9e.iso';section='ISO'}
            @{id='2509';name=$definition.SetupInput;section='CMVersions'}
        )
        $catalog=@{OS=@();ISO=@();CMVersions=@()}
        foreach($file in $critical){
            $path=Join-Path $mediaJob ('vmbuild\'+$file.name.Replace('/','\'))
            $null=[IO.Directory]::CreateDirectory((Split-Path -Parent $path))
            [IO.File]::WriteAllText($path,"approved $($file.id) fixture")
            $entry=@{id=$file.id;filename=$file.name.Substring('azureFiles/'.Length).Replace('/','\');md5=(Get-FileHash -LiteralPath $path -Algorithm MD5).Hash}
            if($file.section -ceq 'CMVersions'){$entry.baselineVersion='2509';$entry.versions=@('2509','2603')}
            $catalog[$file.section]+=$entry
        }
        $catalogPath=Join-Path $mediaJob 'vmbuild\azureFiles\_fileList_develop.json'
        Write-MemLabsControlJson -Path $catalogPath -Value $catalog
        $inputs=@(foreach($name in @($critical.name)+@('azureFiles/_fileList_develop.json')){
            $path=Join-Path $mediaJob ('vmbuild\'+$name.Replace('/','\'))
            @{Name=$name;Hash=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash;Length=(Get-Item -LiteralPath $path).Length}
        })
        $mediaManifest=@{files=$sourceRows;inputs=$inputs}
        $mediaManifestPath=Join-Path $mediaPackage 'deployment\source-manifest.json'
        Write-MemLabsControlJson -Path $mediaManifestPath -Value $mediaManifest
        Assert-MemLabsControlPreparedLabFiles -PackagePath $mediaPackage -JobRoot $mediaJob -DeploymentProfile DpStaging2509Http
        Assert-DpRepro $true 'The real DP prepared-media verifier accepts exact 2509 catalog/source/input hashes without requiring Win11 or 2609 media'
        $catalog.CMVersions[0].baselineVersion='2603'
        Write-MemLabsControlJson -Path $catalogPath -Value $catalog
        $catalogInput=@($inputs|Where-Object Name -CEQ 'azureFiles/_fileList_develop.json')[0]
        $catalogInput.Hash=(Get-FileHash -LiteralPath $catalogPath -Algorithm SHA256).Hash
        $catalogInput.Length=(Get-Item -LiteralPath $catalogPath).Length
        Write-MemLabsControlJson -Path $mediaManifestPath -Value $mediaManifest
        Assert-DpReproThrows {Assert-MemLabsControlPreparedLabFiles -PackagePath $mediaPackage -JobRoot $mediaJob -DeploymentProfile DpStaging2509Http} 'unambiguously' 'A renamed 2603 baseline cannot satisfy the pinned 2509 customer-aligned contract'
    }

    & {
        . (Import-DpReproFunction -Path (Join-Path $RootPath 'New-Lab.ps1') -Name Assert-NewLabAutomationNetwork)
        function Get-MemLabsRequestedDeploymentVMs {param($DeployConfig) $DeployConfig.virtualMachines}
        function Test-MemLabsUsesDhcpAppliance {$true}
        function Test-MemLabsDhcpApplianceScopeReady {param($ScopeId) $true}
        function Test-NetworkFastPath {
            param($NetworkName,$NetworkSubnet,$Cache,$DomainName,$DNSServer,[switch]$SkipDhcpScopeValidation)
            if($DomainName -cne 'dpstaging.lab' -or -not $SkipDhcpScopeValidation){throw 'Wrong scoped network admission.'}
            $true
        }
        function Write-Log {param($Message,[switch]$LogOnly)}
        $candidate=$configuration|ConvertTo-Json -Depth 12|ConvertFrom-Json
        foreach($vm in $candidate.virtualMachines){$vm|Add-Member -NotePropertyName network -NotePropertyValue ''}
        $candidate|Add-Member -NotePropertyName parameters -NotePropertyValue ([pscustomobject]@{})
        $cache=@{Switches=@([pscustomobject]@{Name='10.220.206.0';Notes='dpstaging.lab'})}
        Assert-NewLabAutomationNetwork -DeployConfig $candidate -Cache $cache -DNSServer 10.220.206.1 -DeploymentProfile DpStaging2509Http
        Assert-DpRepro $true 'The explicit HTTP fixture profile uses the same read-only network/DHCP admission'
        $candidate.virtualMachines[1].installDP=$false
        Assert-DpReproThrows {Assert-NewLabAutomationNetwork -DeployConfig $candidate -Cache $cache -DNSServer 10.220.206.1 -DeploymentProfile DpStaging2509Http} 'fixed five-VM' 'The approved native-primary-DP baseline cannot be silently disabled'
    }

    $operation=[guid]::NewGuid()
    $job=Join-Path $runtime ('Deployments\'+$operation.ToString('D'))
    $ownership=Join-Path $job 'Ownership'
    $null=[IO.Directory]::CreateDirectory($ownership)
    $configurationPath=Join-Path $job 'configuration.json'
    Write-MemLabsControlJson -Path $configurationPath -Value $configuration
    $hash=(Get-FileHash -LiteralPath $configurationPath -Algorithm SHA256).Hash
    $state.VMs=@(foreach($vm in $configuration.virtualMachines){
        [pscustomobject]@{
            Id=[guid]::NewGuid();Name='DP-'+$vm.vmName;State='Running';CreationTime=[datetime]::UtcNow
            Notes=(@{domain='dpstaging.lab';role=$vm.role;operatingSystem='Server 2025';inProgress=$false;success=$true;lastPhaseComplete=11}|ConvertTo-Json -Compress)
        }
    })
    . (Import-DpReproFunction -Path (Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1') -Name Write-MemLabsCreatedDeploymentReceipt)
    & {
        $tokens=$null;$errors=$null
        $monitorAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'tools\Invoke-MemLabsMonitoredDeployment.ps1'),[ref]$tokens,[ref]$errors)
        if($errors.Count){throw 'Cannot parse monitored receipt contracts.'}
        $guardNodes=@($monitorAst.FindAll({param($n)
            $n -is [Management.Automation.Language.IfStatementAst] -and (
                $n.Extent.Text.Contains('Specify a single-member receipt or fixture receipt directory') -or
                $n.Extent.Text.Contains('Private creation receipts require a fresh') -or
                $n.Extent.Text.Contains('Fixture receipt directories require the fixed') -or
                $n.Extent.Text.Contains('Standalone PKI automation requires a fresh'))
        },$true)|Sort-Object {$_.Extent.StartOffset})
        if($guardNodes.Count -ne 4){throw 'Expected four shipped receipt/profile admission guards.'}
        $guards=[scriptblock]::Create($monitorAst.ParamBlock.Extent.Text+"`n"+(($guardNodes|ForEach-Object{$_.Extent.Text})-join"`n")+"`n[pscustomobject]@{Validated=`$true}")
        $valid=@{Configuration=$configurationPath;Automation=$true;RequireNewVMs=$true;AutomationProfile='DpStaging2509Http';OwnershipReceiptDirectory=$ownership;McpOperationId=$operation}
        $accepted=@(& $guards @valid)
        Assert-DpRepro ($accepted.Count -eq 1 -and $accepted[0].Validated) 'The actual monitor admission accepts only the fresh receipt-bound DP fixture contract'
        foreach($mode in @('wrong-profile','missing-operation','not-new','two-receipt-modes','resume')){
            $argsCopy=$valid.Clone()
            switch($mode){
                'wrong-profile' {$argsCopy.AutomationProfile='StandalonePki2609'}
                'missing-operation' {$argsCopy.McpOperationId=[guid]::Empty}
                'not-new' {$argsCopy.RequireNewVMs=$false}
                'two-receipt-modes' {$argsCopy.OwnershipReceiptPath=Join-Path $fixture 'single.json'}
                'resume' {$argsCopy.StartPhase=2}
            }
            Assert-DpReproThrows {& $guards @argsCopy} 'receipt|fresh' "$mode cannot widen the real monitor fixture receipt-directory contract"
        }
        $cleanupNodes=@($monitorAst.FindAll({param($n)
            $n -is [Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally -and
            $n.Finally.Extent.Text.Contains('if ($OwnershipReceiptDirectory)')
        },$true))
        if($cleanupNodes.Count -ne 1){throw 'Expected one contained-child finally block owning fixture receipts.'}
        $cleanup=[scriptblock]::Create($cleanupNodes[0].Finally.Extent.Text.TrimStart('{').TrimEnd('}'))
        $originalWriter=${function:Write-MemLabsCreatedDeploymentReceipt}
        $probe=@{LeaseHeld=$false;Calls=0;Disposed=$false;CleanupPass=$true}
        function Write-MemLabsCreatedDeploymentReceipt {
            [CmdletBinding()]
            param($Path,$ConfigurationPath,$Name,$DomainName,$OperationId,$StartedUtc)
            if(-not $probe.LeaseHeld -or -not $probe.Disposed){throw 'A receipt was attempted outside the lease or before child cleanup.'}
            $probe.Calls++
            & $originalWriter @PSBoundParameters
        }
        $config=$configuration|ConvertTo-Json -Depth 12|ConvertFrom-Json
        foreach($vm in $config.virtualMachines){$vm|Add-Member -NotePropertyName hidden -NotePropertyValue $false}
        $prefix='DP-';$domainName='dpstaging.lab';$McpOperationId=$operation;$startedUtc=[datetime]::UtcNow.AddSeconds(-1)
        $OwnershipReceiptPath='';$jobHandle=[IntPtr]::Zero
        foreach($mode in @('success','failed-child','cleanup-failure','zero-targets')){
            $probe.Calls=0;$probe.Disposed=$false;$probe.CleanupPass=$mode -ne 'cleanup-failure'
            $OwnershipReceiptDirectory=if($mode -eq 'success'){$ownership}else{Join-Path $fixture ("receipt-$mode")}
            $null=[IO.Directory]::CreateDirectory($OwnershipReceiptDirectory)
            $process=[pscustomobject]@{HasExited=($mode -ne 'cleanup-failure');ExitCode=$(if($mode -eq 'failed-child'){1}else{0})}
            $process|Add-Member -MemberType ScriptMethod -Name Kill -Value {param($Tree)}
            $process|Add-Member -MemberType ScriptMethod -Name WaitForExit -Value {param($Milliseconds) $probe.CleanupPass}
            $process|Add-Member -MemberType ScriptMethod -Name Dispose -Value {$probe.Disposed=$true}
            $savedMachines=$config.virtualMachines
            if($mode -eq 'zero-targets'){$config.virtualMachines=@()}
            $lease=[IO.File]::Open((Join-Path $fixture 'receipt-fixture.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::Read)
            $failure=$null
            try{$probe.LeaseHeld=$true;try{& $cleanup}catch{$failure=$_}}
            finally{$probe.LeaseHeld=$false;$lease.Dispose();$config.virtualMachines=$savedMachines}
            if($mode -eq 'cleanup-failure'){
                Assert-DpRepro ($null -ne $failure -and $probe.Calls -eq 0) 'Contained-child cleanup failure cannot certify any new fixture ownership'
            }else{
                if($failure){throw $failure}
                $expected=if($mode -eq 'zero-targets'){0}else{3}
                Assert-DpRepro ($probe.Calls -eq $expected -and $probe.Disposed -and
                    @(Get-ChildItem -LiteralPath $OwnershipReceiptDirectory -Filter '*.json' -File).Count -eq $expected) "$mode actual finally block certifies only created Server2025 members after cleanup while the lease is held"
            }
        }
    }
    $secrets=Join-Path $runtime 'Secrets'
    $null=[IO.Directory]::CreateDirectory($secrets)
    [IO.File]::WriteAllText((Join-Path $secrets 'vmbuildadmin.txt'),'synthetic-fixture-only')
    function Invoke-MemLabsControlVerifiedDomainCommand {
        [CmdletBinding()]
        param([guid]$VMId,[string]$VmName,[string]$Domain,[string]$DomainNetBiosName,[pscredential]$Credential,[object[]]$ArgumentList,[scriptblock]$ScriptBlock)
        $state.GuestCalls++
        if($Credential.UserName -ine 'vmbuildadmin@dpstaging.lab'){throw 'Only the explicit domain UPN may observe the retained lab.'}
        if($state.ContainsKey('VerificationFailure')){
            switch($state.VerificationFailure){
                'identity' {
                    $failure=[InvalidOperationException]::new('private identity observation cause')
                    $failure.Data['FailureReason']='GuestIdentityUnverified'
                    throw $failure
                }
                'provider' {throw 'private provider observation cause'}
                'timeout' {
                    $failure=[InvalidOperationException]::new('private observation timeout cause')
                    $failure.Data['ObservationCleanupErrors']=@('fixture-cleanup-type')
                    throw $failure
                }
            }
        }
        if($ScriptBlock.ToString() -match '\b(?:Set|Remove|Initialize|Format|Start|Stop)-'){
            throw 'Fixture verification must remain read-only.'
        }
        $vm=@($state.VMs|Where-Object Id -EQ $VMId)[0]
        if($vm.Name -ceq 'DP-PS1SITE'){return [pscustomobject]@{siteCode='P01';version='5.00.9141.1000';build=9141;binaries=@();transport='HTTP';primaryDpInstalled=$true;remoteDpRolesInstalled=0}}
        [pscustomobject]@{computer=$vm.Name;domain='dpstaging.lab';dpRoleAbsent=$true;volumes=@(
            [pscustomobject]@{letter='F';diskUniqueId='fresh-f-'+$VMId;volumeUniqueId='fresh-volume-f-'+$VMId;diskSizeBytes=2GB}
            [pscustomobject]@{letter='G';diskUniqueId='fresh-g-'+$VMId;volumeUniqueId='fresh-volume-g-'+$VMId;diskSizeBytes=8GB}
        )}
    }
    $plan=@{Profile='DpStaging2509Http';ExpectedCmBuild=9141;ExpectedCmSetupVersion='5.00.9141.1000';Configuration=$configuration;ConfigurationHash=$hash;Inventory=$inventory}
    $verified=Get-MemLabsControlDpFixtureVerification -Plan $plan -RuntimeRoot $runtime -OperationId $operation
    Assert-DpRepro ($verified.fixtures.Count -eq 3 -and $verified.primaryDpInstalled -and -not $verified.remoteDpRolesInstalled -and -not $verified.diskPressureApplied -and
        -not $verified.reproductionProved -and -not $verified.customerParentBuildAndHotfixesVerified) 'Fixture completion records newly owned VM/disk identities without claiming remote role installation, disk pressure, customer identity or reproduction'
    $beforeMalformedBuild=$state.GuestCalls
    $plan.ExpectedCmBuild=@(9141,$null)
    Assert-DpReproThrows {Get-MemLabsControlDpFixtureVerification -Plan $plan -RuntimeRoot $runtime -OperationId $operation} 'measurement requires' 'A cleanup-contaminated media build cannot certify a DP fixture'
    Assert-DpRepro ($state.GuestCalls -eq $beforeMalformedBuild) 'Malformed media evidence is rejected before every guest probe'
    $plan.ExpectedCmBuild=9141
    $state.HostDiskMode='valid-parent'
    $parentBindings=@(Get-MemLabsControlDpHostDiskBindings -VM @($state.VMs|Where-Object Name -CEQ 'DP-DPF')[0] `
        -BasePath $inventory.BasePath -Domain dpstaging.lab)
    Assert-DpRepro ($parentBindings.Count -eq 2 -and @($parentBindings|Where-Object letter -CEQ 'F')[0].vhdEdges.Count -eq 2) 'Private checkpoint parent graphs remain valid host backing for the measured fixture volumes'
    foreach($mode in @('wrong-controller','physical','outside','wrong-size','missing-identity','invalid-identity','empty-identity','duplicate-identity','wrong-format','outside-parent','cyclic-parent','extra-attachment')){
        $state.HostDiskMode=$mode
        Assert-DpReproThrows {Get-MemLabsControlDpHostDiskBindings -VM @($state.VMs|Where-Object Name -CEQ 'DP-DPF')[0] `
            -BasePath $inventory.BasePath -Domain dpstaging.lab} '.' "$mode cannot authorize a disposable fixture host-disk binding"
    }
    $state.HostDiskMode='changed-binding';$state.HostDiskCalls=@{}
    Assert-DpReproThrows {Get-MemLabsControlDpFixtureVerification -Plan $plan -RuntimeRoot $runtime -OperationId $operation} 'binding changed' 'A hot-changed data attachment cannot be certified from stale guest observations'
    $state.HostDiskMode='normal';$state.HostDiskCalls=@{}
    $receiptPath=Join-Path $ownership 'DP-DPAUTO.json'
    $originalReceipt=Read-MemLabsControlPrivateJson -Path $receiptPath -Boundary $runtime
    foreach($field in @('VmId','OperationId','ConfigurationHash','Domain','Name','SchemaVersion','ApprovalMode','InitialTargetAbsent')){
        $receipt=$originalReceipt|ConvertTo-Json -Depth 10|ConvertFrom-Json -AsHashtable
        $receipt[$field]=switch($field){
            'VmId' {[guid]::NewGuid().ToString('D')}
            'OperationId' {[guid]::NewGuid().ToString('D')}
            'ConfigurationHash' {'b'*64}
            'Domain' {'foreign.test'}
            'Name' {'DP-DPF'}
            'SchemaVersion' {2}
            'ApprovalMode' {'CopiedReceipt'}
            'InitialTargetAbsent' {$false}
        }
        Write-MemLabsControlJson -Path $receiptPath -Value $receipt
        $before=$state.GuestCalls
        Assert-DpReproThrows {Get-MemLabsControlDpFixtureVerification -Plan $plan -RuntimeRoot $runtime -OperationId $operation} 'creation receipt' "$field cannot be substituted in a private fixture receipt"
        Assert-DpRepro ($state.GuestCalls -eq $before) "$field rejection precedes every guest probe"
    }
    Write-MemLabsControlJson -Path $receiptPath -Value $originalReceipt
    & {
        $tokens=$null;$errors=$null
        $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'control\Common.ControlDeployment.ps1'),[ref]$tokens,[ref]$errors)
        if($errors.Count){throw 'Cannot parse the production DP guest readback.'}
        $nodes=@($ast.FindAll({param($n)
            $n -is [Management.Automation.Language.ScriptBlockExpressionAst] -and
            $n.Extent.Text.Contains('A DP test volume is not the exact dedicated')
        },$true))
        if($nodes.Count -ne 1){throw 'Expected one fixed guest disk readback block.'}
        $guestBlock=[scriptblock]::Create($nodes[0].ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}'))
        $probe=@{Mode='normal'}
        function Get-CimInstance {
            [CmdletBinding()]param([string]$ClassName)
            [pscustomobject]@{Name='DP-DPF';PartOfDomain=$true;Domain=$(if($probe.Mode -eq 'foreign-domain'){'other.test'}else{'dpstaging.lab'})}
        }
        function Get-SmbShare {
            [CmdletBinding()]param()
            if($probe.Mode -eq 'existing-role'){[pscustomobject]@{Name='SMS_DP$'}}
        }
        function Get-Partition {
            [CmdletBinding()]param([string]$DriveLetter)
            $number=switch($DriveLetter){'C'{0};'F'{1};'G'{2};default{throw 'Unexpected drive'}}
            if($DriveLetter -eq 'F' -and $probe.Mode -eq 'os-disk'){$number=0}
            [pscustomobject]@{DiskNumber=$number}
        }
        function Get-Volume {
            [CmdletBinding()]param([string]$DriveLetter)
            [pscustomobject]@{
                FileSystem=$(if($probe.Mode -eq 'wrong-filesystem'){'ReFS'}else{'NTFS'})
                UniqueId=$(if($probe.Mode -eq 'missing-volume-id'){''}else{"volume-$DriveLetter"})
                Size=1GB;SizeRemaining=1GB;FileSystemLabel="fixture-$DriveLetter"
            }
        }
        function Get-Disk {
            [CmdletBinding()]param([int]$Number)
            [pscustomobject]@{
                Number=$Number;UniqueId=$(if($probe.Mode -eq 'missing-disk-id'){''}else{"disk-$Number"})
                SerialNumber="serial-$Number";IsBoot=($Number -eq 0);IsSystem=($Number -eq 0)
                BusType=$(if($probe.Mode -eq 'wrong-bus'){'USB'}else{'SCSI'})
                Size=$(if($probe.Mode -eq 'wrong-size'){16GB}elseif($Number -eq 2){8GB}else{2GB})
            }
        }
        $records=@(& $guestBlock dpstaging.lab)
        Assert-DpRepro ($records.Count -eq 1 -and $records[0].dpRoleAbsent -and $records[0].volumes.Count -eq 2 -and
            $records[0].volumes[0].diskNumber -eq 1 -and $records[0].volumes[1].diskNumber -eq 2) 'The actual guest readback measures distinct dedicated volume/disk identities before any role or fill operation'
        foreach($mode in @('foreign-domain','existing-role','os-disk','wrong-filesystem','missing-volume-id','missing-disk-id','wrong-bus','wrong-size')){
            $probe.Mode=$mode
            Assert-DpReproThrows {& $guestBlock dpstaging.lab} '.' "$mode cannot be certified as a disposable DP data fixture"
        }
    }
    & {
        . (Import-DpReproFunction -Path (Join-Path $RootPath 'control\Common.ControlDeployment.ps1') -Name Invoke-MemLabsControlVerifiedDomainCommand)
        $commandProbe=@{Mode='success';Removed=0;Stopped=0;Invoked=0;LastTimeout=0;Lease=$false;CleanupWaits=0;Job=$null;InitialState='Running'}
        function Invoke-Command {
            [CmdletBinding()]param($VMId,[pscredential]$Credential,$ArgumentList,[switch]$AsJob,$ScriptBlock)
            if(-not $AsJob -or $Credential.UserName -ine 'vmbuildadmin@dpstaging.lab'){throw 'Guest observation must use a bounded job and explicit domain UPN.'}
            $commandProbe.Invoked++
            $commandProbe.Job=[pscustomobject]@{State=$(if($commandProbe.Mode -like 'timeout*'){$commandProbe.InitialState}else{'Completed'});StopAttempted=$false}
            $commandProbe.Job
        }
        function Wait-Job {
            [CmdletBinding()]param($Job,$Timeout)
            if(-not $commandProbe.Lease){throw 'Observation wait escaped coordination.'}
            if($Job.StopAttempted -and $Job.State -notin @('Completed','Failed','Stopped')){
                $commandProbe.CleanupWaits++;$Job.State='Stopped';return $Job
            }
            $commandProbe.LastTimeout=$Timeout
            if($commandProbe.Mode -notlike 'timeout*'){$Job}
        }
        function Receive-Job {
            [CmdletBinding()]param($Job)
            if($commandProbe.Mode -eq 'guest-error'){throw 'contained guest observation error'}
            $envelope=[pscustomobject]@{DomainIdentityVerified=$true;Results=@([pscustomobject]@{Measured=$true})}
            switch($commandProbe.Mode){
                'local-token' {$envelope.DomainIdentityVerified=$false}
                'string-proof' {$envelope.DomainIdentityVerified='true'}
                'extra-result' {$envelope.Results+=@([pscustomobject]@{Unexpected=$true})}
            }
            $envelope
            if($commandProbe.Mode -eq 'extra-envelope'){$envelope}
        }
        function Stop-Job {
            [CmdletBinding()]param($Job)
            if(-not $commandProbe.Lease){throw 'Observation cancellation escaped coordination.'}
            $commandProbe.Stopped++;$Job.StopAttempted=$true
            if($commandProbe.Mode -eq 'timeout-unsettled'){throw 'contained stop failure'}
            $Job.State='Stopped'
        }
        function Remove-Job {
            [CmdletBinding()]param($Job,[switch]$Force)
            if(-not $commandProbe.Lease){throw 'Observation removal escaped coordination.'}
            $commandProbe.Removed++
            if($commandProbe.Mode -in @('timeout-cleanup','timeout-unsettled')){throw 'contained observation cleanup failure'}
        }
        $fixtureSecret=[Security.SecureString]::new()
        foreach($character in 'fixture-only'.ToCharArray()){$fixtureSecret.AppendChar($character)}
        $domainCredential=[pscredential]::new('vmbuildadmin@dpstaging.lab',$fixtureSecret)
        foreach($mode in @('success','local-token','string-proof','extra-envelope','extra-result','guest-error','timeout','timeout-cleanup','timeout-unsettled')){
            $commandProbe.Mode=$mode;$commandProbe.Removed=0;$commandProbe.Stopped=0;$commandProbe.Lease=$true
            $caught=$null;$answer=@()
            try{$answer=@(Invoke-MemLabsControlVerifiedDomainCommand -VmId $state.VMs[1].Id -VmName DP-PS1SITE `
                -Domain dpstaging.lab -DomainNetBiosName DPSTAGING -Credential $domainCredential -ScriptBlock {[pscustomobject]@{Measured=$true}})}
            catch{$caught=$_}
            finally{$commandProbe.Lease=$false}
            if($mode -eq 'success'){
                Assert-DpRepro ($null -eq $caught -and $answer.Count -eq 1 -and $answer[0].Measured) 'The actual bounded domain observation helper returns only its identity-bound guest result'
            }else{
                Assert-DpRepro ($null -ne $caught -and $answer.Count -eq 0) "$mode cannot publish a successful guest observation"
                if($mode -in @('local-token','string-proof')){Assert-DpRepro ($caught.Exception.Data['FailureReason'] -ceq 'GuestIdentityUnverified') 'Unproved caller identity is not misclassified as missing ConfigMgr media'}
                if($mode -eq 'timeout-cleanup'){Assert-DpRepro ($caught.Exception.Message -match 'timed out' -and @($caught.Exception.Data['ObservationCleanupErrors']).Count -eq 1) 'Cleanup failure cannot hide the original guest observation timeout'}
            }
            Assert-DpRepro ($commandProbe.Removed -eq 1 -and ($mode -notlike 'timeout*' -or $commandProbe.Stopped -eq 1)) "$mode cleans up only its own bounded observation job"
            Assert-DpRepro ($commandProbe.Job.State -in @('Completed','Failed','Stopped')) "$mode cannot release coordination with an unsettled observation job"
        }
        foreach($initialState in @('NotStarted','Blocked','Disconnected','Suspended','Stopping')){
            $commandProbe.Mode='timeout-unsettled';$commandProbe.InitialState=$initialState;$commandProbe.Lease=$true
            $beforeWaits=$commandProbe.CleanupWaits;$caught=$null
            try{
                Invoke-MemLabsControlVerifiedDomainCommand -VmId $state.VMs[1].Id -VmName DP-PS1SITE `
                    -Domain dpstaging.lab -DomainNetBiosName DPSTAGING -Credential $domainCredential -ScriptBlock {[pscustomobject]@{Measured=$true}} | Out-Null
            }catch{$caught=$_}finally{$commandProbe.Lease=$false}
            Assert-DpRepro ($caught.Exception.Message -match 'timed out' -and $commandProbe.Job.State -eq 'Stopped' -and
                $commandProbe.CleanupWaits -eq $beforeWaits+1) "$initialState cancellation is terminal before coordination returns"
        }
        $commandProbe.InitialState='Running'
        Assert-DpRepro ($commandProbe.LastTimeout -eq 120) 'Ordinary identity-bound guest observations retain their 120-second limit'
        $commandProbe.Mode='success'
        $commandProbe.Lease=$true
        $null=Invoke-MemLabsControlVerifiedDomainCommand -VmId $state.VMs[1].Id -VmName DP-PS1SITE `
            -Domain dpstaging.lab -DomainNetBiosName DPSTAGING -Credential $domainCredential -ScriptBlock {[pscustomobject]@{Measured=$true}} -TimeoutSeconds 1200
        $commandProbe.Lease=$false
        Assert-DpRepro ($commandProbe.LastTimeout -eq 1200) 'Fixed Windows servicing can retain its own job and bounded twenty-minute foreground budget'
        $beforeInvalidBudget=$commandProbe.Invoked
        Assert-DpReproThrows {Invoke-MemLabsControlVerifiedDomainCommand -VmId $state.VMs[1].Id -VmName DP-PS1SITE `
            -Domain dpstaging.lab -DomainNetBiosName DPSTAGING -Credential $domainCredential -ScriptBlock {throw 'must not run'} -TimeoutSeconds 1201} `
            'range|greater|less' 'An out-of-policy servicing budget is rejected before connecting to a guest'
        Assert-DpRepro ($commandProbe.Invoked -eq $beforeInvalidBudget) 'Rejected servicing limits cannot create a guest job'
        $beforeInvoke=$commandProbe.Invoked
        $ambiguous=[pscredential]::new('DPSTAGING\vmbuildadmin',$domainCredential.Password)
        Assert-DpReproThrows {Invoke-MemLabsControlVerifiedDomainCommand -VmId $state.VMs[1].Id -VmName DP-PS1SITE `
            -Domain dpstaging.lab -DomainNetBiosName DPSTAGING -Credential $ambiguous -ScriptBlock {throw 'must not run'}} 'explicit domain UPN' 'Ambiguous down-level credentials cannot initiate a provider observation'
        Assert-DpRepro ($commandProbe.Invoked -eq $beforeInvoke) 'Rejected credential shape precedes any guest connection'
    }
    & {
        . (Import-DpReproFunction -Path (Join-Path $RootPath 'control\Common.Control.ps1') -Name New-MemLabsControlOperationJob)
        $receiver=Join-Path $fixture 'real-job-receiver'
        $null=[IO.Directory]::CreateDirectory($receiver)
        $body=@'
[CmdletBinding()]
param([string]$Mode,[guid]$SourceOperationId,[guid]$RequestId,[string]$ClientSid,[string]$PackageHash,[guid]$PlanId=[guid]::Empty)
if($Mode -cne 'VerifyLab' -or $SourceOperationId -ne [guid]'__SOURCE__' -or $PlanId -ne [guid]::Empty){
    throw 'Source operation binding mismatch; no deployment branch was entered.'
}
[pscustomobject]@{success=$true;mode=$Mode;sourceOperationId=$SourceOperationId.ToString('D');requestId=$RequestId.ToString('D')}
'@
        $body.Replace('__SOURCE__',$operation.ToString('D'))|Set-Content -LiteralPath (Join-Path $receiver 'Invoke-ControlDeployment.ps1') -Encoding utf8
        foreach($mode in @('correct','swapped-source')){
            $request=[guid]::NewGuid()
            $sourceId=if($mode -eq 'correct'){$operation}else{[guid]::NewGuid()}
            $jobState=@{ClientSid=$owner;PackagePath=$receiver;PackageHash=('b'*64);Active=$null;History=[ordered]@{};Runtime=@{state='Busy';activeOperation=@{}}}
            $bindingJob=New-MemLabsControlOperationJob -State $jobState -Method verify_lab -OperationId $request `
                -SourceOperationId $sourceId -PlanId ([guid]::NewGuid())
            if(-not $bindingJob.Async.AsyncWaitHandle.WaitOne(30000)){$bindingJob.Shell.Dispose();throw 'The harmless real job receiver did not complete.'}
            $jobState.Active=$bindingJob
            $completion=Complete-MemLabsControlOperation -State $jobState
            if($mode -eq 'correct'){
                Assert-DpRepro ($completion.state -ceq 'Succeeded' -and $completion.result.mode -ceq 'VerifyLab' -and
                    $completion.result.sourceOperationId -ceq $operation.ToString('D') -and
                    $completion.result.requestId -ceq $request.ToString('D')) 'The shipped asynchronous job helper binds distinct source/request GUIDs to VerifyLab and never passes mutation PlanId'
            }else{
                Assert-DpRepro ($completion.state -ceq 'Failed' -and $completion.result.error -match 'binding mismatch') 'A swapped source GUID fails in the actual isolated job rather than selecting another deployment branch'
            }
            Assert-DpRepro ($null -eq $jobState.Active -and $jobState.Runtime.state -ceq 'Ready') 'The actual job completion boundary disposes failed/successful jobs and releases ownership'
        }
    }
    & {
        Assert-MemLabsControlArguments -Method verify_lab -Arguments @{sourceOperationId=$operation.ToString('D')}
        Assert-DpRepro $true 'The read-only verification API accepts only a canonical original creation operation'
        foreach($bad in @(@{sourceOperationId='*'},@{sourceOperationId=$operation.ToString('D');confirm=$true},@{sourceOperationId=$operation.ToString('D');script='arbitrary'})){
            Assert-DpReproThrows {Assert-MemLabsControlArguments -Method verify_lab -Arguments $bad} '.' 'Read-only lab verification cannot accept wildcard IDs, confirmation or arbitrary guest commands'
        }
        $readerProbe=@{HistoryValid=$true;PackageChecks=0;DhcpValid=$true}
        function Assert-MemLabsControlPackage {param($Path,$Hash) $readerProbe.PackageChecks++}
        function Test-MemLabsControlRedactionInventory {param($RuntimeRoot,$JobRoot) $readerProbe.HistoryValid}
        function New-MemLabsControlPrivateDirectory {
            param($Path)
            if(-not $Path.StartsWith($fixture+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Verification fixture escaped temporary storage.'}
            $null=[IO.Directory]::CreateDirectory($Path)
        }
        function Test-MemLabsControlPreservedLabVms {param($Baseline,$ObservedUtc) $readerProbe.DhcpValid}
        $preparedId=[guid]::NewGuid()
        $preparedRoot=Join-Path $runtime ("Deployments\$preparedId")
        $null=[IO.Directory]::CreateDirectory((Join-Path $preparedRoot 'vmbuild\config'))
        $null=[IO.Directory]::CreateDirectory((Join-Path $preparedRoot 'vmbuild\cache'))
        Copy-Item -LiteralPath $configurationPath -Destination (Join-Path $preparedRoot 'vmbuild\config\control-lab.json')
        [IO.File]::WriteAllText((Join-Path $preparedRoot 'vmbuild\cache\vmbuildadmin.txt'),'fixture-only')
        $historicalPlan=@{
            SchemaVersion=1;Profile='DpStaging2509Http';PlanId=$preparedId.ToString('D');PackageHash=('a'*64)
            ConfigurationHash=$hash;ExpectedCmBuild=9141;ExpectedCmSetupVersion='5.00.9141.1000'
            ExpiresUtc=[datetimeoffset]::UtcNow.AddHours(-1).ToString('o');ObservedUtc=[datetimeoffset]::UtcNow.ToString('o')
            Inventory=@{Preserve=@();BasePath=$inventory.BasePath};Configuration=$configuration
        }
        $planPath=Join-Path $preparedRoot 'lab-plan.json'
        $startedPath=Join-Path $preparedRoot 'replacement-started.json'
        $sourceRoot=Join-Path $runtime ("Deployments\$operation")
        $sourceProgress=Join-Path $sourceRoot 'progress.json'
        Write-MemLabsControlJson -Path $planPath -Value $historicalPlan
        Write-MemLabsControlJson -Path $startedPath -Value @{planId=$preparedId.ToString('D');operationId=$operation.ToString('D')}
        Write-MemLabsControlJson -Path $sourceProgress -Value @{sourceOperationId=$preparedId.ToString('D');stage='Original observation failed'}
        $retained=Get-MemLabsControlRetainedDpLabPlan -ClientSid $owner -SourceOperationId $operation
        Assert-DpRepro ($retained.Plan.PlanId -ceq $preparedId.ToString('D') -and $readerProbe.PackageChecks -eq 1 -and
            $retained.CredentialPath -like '*vmbuild\cache\vmbuildadmin.txt') 'An expired consumed creation can be read-only verified using its bound historical inputs and original protected package'
        Assert-DpReproThrows {Read-MemLabsControlLabPlan -ClientSid $owner -PlanId $preparedId -PackageHash ('a'*64)} 'expired|consumed' 'The same historical evidence cannot authorize any mutation or replay'
        Assert-DpReproThrows {Get-MemLabsControlRetainedDpLabPlan -ClientSid 'S-1-5-18' -SourceOperationId $operation} 'authenticated owner' 'Retained-lab verification cannot cross authenticated-account boundaries'
        foreach($mode in @('wrong-source-binding','changed-configuration','wrong-profile','unproven-history')){
            Write-MemLabsControlJson -Path $planPath -Value $historicalPlan
            Write-MemLabsControlJson -Path $startedPath -Value @{planId=$preparedId.ToString('D');operationId=$operation.ToString('D')}
            Copy-Item -LiteralPath $configurationPath -Destination (Join-Path $preparedRoot 'vmbuild\config\control-lab.json') -Force
            $readerProbe.HistoryValid=$true
            switch($mode){
                'wrong-source-binding' {Write-MemLabsControlJson -Path $startedPath -Value @{planId=$preparedId.ToString('D');operationId=[guid]::NewGuid().ToString('D')}}
                'changed-configuration' {[IO.File]::AppendAllText((Join-Path $preparedRoot 'vmbuild\config\control-lab.json'),' ')}
                'wrong-profile' {$wrong=$historicalPlan.Clone();$wrong.Profile='StandalonePki2609';Write-MemLabsControlJson -Path $planPath -Value $wrong}
                'unproven-history' {$readerProbe.HistoryValid=$false}
            }
            $beforeGuest=$state.GuestCalls
            Assert-DpReproThrows {Get-MemLabsControlRetainedDpLabPlan -ClientSid $owner -SourceOperationId $operation} '.' "$mode cannot authorize even read-only retained-lab recovery"
            Assert-DpRepro ($state.GuestCalls -eq $beforeGuest) "$mode is rejected before all guest probes"
        }
        Write-MemLabsControlJson -Path $planPath -Value $historicalPlan
        Write-MemLabsControlJson -Path $startedPath -Value @{planId=$preparedId.ToString('D');operationId=$operation.ToString('D')}
        Copy-Item -LiteralPath $configurationPath -Destination (Join-Path $preparedRoot 'vmbuild\config\control-lab.json') -Force
        $readerProbe.HistoryValid=$true
        $dispatchProbe=@{Method='';Source=[guid]::Empty}
        function New-MemLabsControlOperationJob {
            param($State,$Method,$OperationId,$SourceOperationId)
            $dispatchProbe.Method=$Method;$dispatchProbe.Source=$SourceOperationId
            [pscustomobject]@{Id=$OperationId.ToString('D')}
        }
        $dispatchState=@{ClientSid=$owner;Active=$null;PackagePath=$fixture;Runtime=@{deploymentSupported=$true;state='Ready';activeOperation=$null}}
        $beforeDispatchGuests=$state.GuestCalls
        $acceptedVerification=Invoke-MemLabsControlDispatch -State $dispatchState -Method verify_lab -Arguments @{sourceOperationId=$operation.ToString('D')}
        Assert-DpRepro ($acceptedVerification.state -ceq 'Running' -and -not $acceptedVerification.vmChangesPerformed -and
            $dispatchProbe.Method -ceq 'verify_lab' -and $dispatchProbe.Source -eq $operation -and
            $dispatchState.Runtime.state -ceq 'Busy' -and $state.GuestCalls -eq $beforeDispatchGuests) 'Exact historical-source dispatch starts only the separate read-only verification job and does not probe guests on the broker thread'
        $verifyPackage=Join-Path $fixture 'verification-package'
        $null=[IO.Directory]::CreateDirectory($verifyPackage)
        $coordinatorTokens=$null;$coordinatorErrors=$null
        $coordinatorAst=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RootPath 'tools\Invoke-MemLabsLiveOperation.ps1'),[ref]$coordinatorTokens,[ref]$coordinatorErrors)
        if($coordinatorErrors.Count){throw 'Cannot parse the actual coordinator failure boundary.'}
        $failureHandlers=@($coordinatorAst.FindAll({param($n)
            $n -is [Management.Automation.Language.CatchClauseAst] -and $n.Extent.Text.Contains('Live operation failed. OperationId=')
        },$true))
        if($failureHandlers.Count -ne 1){throw 'Expected one real coordinator correlation-only failure handler.'}
        $failureHandler=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($failureHandlers[0].Body.Extent.Text.TrimStart('{').TrimEnd('}')))
        $readonlyProbe=@{AfterName='';AfterKind=''}
        $coordinatorFixture=@'
param($Mode,$Intent,$Target,$Operation,[switch]$IncludeOperationOutput)
if($Mode -cne 'Observe' -or -not $IncludeOperationOutput){throw 'Retained-lab verification attempted a mutation.'}
$before=@(foreach($name in $Target){
    $vm=@($state.VMs|Where-Object Name -CEQ $name)[0]
    [pscustomobject]@{Name=$name;Id=$vm.Id.ToString('D');Exists=$true;State='Running';UptimeSeconds=600}
})
$operationId=[guid]::NewGuid().ToString('N');$journalPath=Join-Path $PSScriptRoot 'fixture-journal.jsonl'
$normalizedTargets=$Target;$TargetType='VM';$FailureDiagnostics=$null;$leaseStream=$null
$failureStage='Operation';$failureReason='';$safeFailureMessage='';$remediation='';$conflictingProcessIds=@()
$beforeState=$before;$afterState=@();$activeOwnerMetadata=$null
function Get-LiveOpsVmState {param($Name,$Type,[switch]$AllowMissing) $before}
function Write-LiveOpsJournal {param($Path,$Record)}
try {$output=@(& $Operation)}
catch {& ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__HANDLER__'))))}
$after=@($before|ConvertTo-Json -Depth 5|ConvertFrom-Json)
if($readonlyProbe.AfterKind){
    $row=@($after|Where-Object Name -CEQ $readonlyProbe.AfterName)[0]
    switch($readonlyProbe.AfterKind){
        'off' {$row.State='Off'}
        'missing' {$row.Exists=$false}
        'replaced' {$row.Id=[guid]::NewGuid().ToString('D')}
        'restarted' {$row.UptimeSeconds=0}
    }
}
[pscustomobject]@{OperationId=$operationId;Before=$before;After=$after;Output=$output}
'@
        $coordinatorFixture.Replace('__HANDLER__',$failureHandler)|Set-Content -LiteralPath (Join-Path $verifyPackage 'Invoke-MemLabsLiveOperation.ps1') -Encoding utf8
        function Get-OriginalVerificationHistoryFingerprint {
            $rows=@(foreach($originalRoot in @($sourceRoot,$preparedRoot)){
                Get-ChildItem -LiteralPath $originalRoot -Recurse -File -ErrorAction Stop|ForEach-Object{
                    $_.FullName+'|'+(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                }
            })
            return (($rows|Sort-Object)-join"`n")
        }
        $unchangedBefore=Get-OriginalVerificationHistoryFingerprint
        $verificationId=[guid]::NewGuid()
        $verifiedExisting=Invoke-MemLabsControlLabReverification -ClientSid $owner -RequestId $verificationId -SourceOperationId $operation -PackagePath $verifyPackage
        Assert-DpRepro ($verifiedExisting.success -and $verifiedExisting.sourceOperationId -ceq $operation.ToString('D') -and
            $verifiedExisting.completedPhase -eq 11 -and -not $verifiedExisting.vmChangesPerformed -and
            -not $verifiedExisting.permissionChangesPerformed -and $verifiedExisting.verification.fixtures.Count -eq 3) 'Read-only recovery verifies the existing site and exact fixtures without re-entering any deployment or teardown'
        Assert-DpRepro ((Get-OriginalVerificationHistoryFingerprint) -ceq $unchangedBefore -and
            (Test-Path -LiteralPath (Join-Path $runtime "Deployments\$verificationId\dp-fixtures.json"))) 'New verification evidence is separate and leaves the original failed operation history unchanged'
        $privateProof=Read-MemLabsControlPrivateJson -Path (Join-Path $runtime "Deployments\$verificationId\dp-fixtures.json") -Boundary $runtime
        Assert-DpRepro (@($privateProof.vms).Count -eq 5 -and @($privateProof.vms.vmId|Sort-Object -Unique).Count -eq 5 -and
            @($privateProof.vms.name|Sort-Object -Unique).Count -eq 5) 'The protected read-only certificate binds all five retained VM GUIDs, separately from the three fixture creation receipts'
        foreach($name in @('DC1','PS1SITE','DPF','DPAUTO','DPG')){
            foreach($kind in @('off','missing','replaced','restarted')){
                $readonlyProbe.AfterName='DP-'+$name;$readonlyProbe.AfterKind=$kind
                $request=[guid]::NewGuid()
                $rejected=Invoke-MemLabsControlLabReverification -ClientSid $owner -RequestId $request -SourceOperationId $operation -PackagePath $verifyPackage
                Assert-DpRepro (-not $rejected.success -and -not $rejected.vmChangesPerformed -and
                    -not (Test-Path -LiteralPath (Join-Path $runtime "Deployments\$request\dp-fixtures.json"))) "$name $kind final observation cannot publish a successful retained-lab certificate"
            }
        }
        $readonlyProbe.AfterName='';$readonlyProbe.AfterKind=''
        foreach($case in @('identity','provider','timeout','dhcp')){
            $state.VerificationFailure=if($case -eq 'dhcp'){''}else{$case}
            $readerProbe.DhcpValid=$case -ne 'dhcp'
            $request=[guid]::NewGuid()
            $failed=Invoke-MemLabsControlLabReverification -ClientSid $owner -RequestId $request -SourceOperationId $operation -PackagePath $verifyPackage
            $failureLog=Get-Content -LiteralPath (Join-Path $runtime "Deployments\$request\vmbuild\logs\VMBuild.control.jsonl") -Raw|ConvertFrom-Json
            Assert-DpRepro (-not $failed.success -and -not $failed.vmChangesPerformed -and
                -not (Test-Path -LiteralPath (Join-Path $runtime "Deployments\$request\dp-fixtures.json"))) "$case failure returns only an explicit failed envelope without success evidence"
            if($case -eq 'dhcp'){
                Assert-DpRepro ($failureLog.msg -match 'preserved DHCP') 'The exact DHCP failure remains private diagnostic evidence'
            }else{
                Assert-DpRepro ($failureLog.msg -match "private .*${case}.*cause|private observation timeout cause" -and
                    $failed.journalOperationId -and $failed.journalPath) "$case original cause and coordinator correlation survive the shipped wrapping boundary"
            }
            if($case -eq 'identity'){Assert-DpRepro ($failed.code -ceq 'GuestIdentityUnverified') 'Wrong guest identity retains its safe public classification through the actual coordinator catch'}
            if($case -eq 'timeout'){Assert-DpRepro (@($failureLog.observationCleanupErrors).Count -eq 1) 'Timeout cleanup evidence remains attached to the original observation failure'}
            Assert-DpRepro ((Get-OriginalVerificationHistoryFingerprint) -ceq $unchangedBefore) "$case failure never rewrites any original creation or preparation artifact"
        }
        $state.VerificationFailure='';$readerProbe.DhcpValid=$true
        $historicalCredential=Join-Path $preparedRoot 'vmbuild\cache\vmbuildadmin.txt'
        $historicalBytes=[IO.File]::ReadAllBytes($historicalCredential)
        $currentCredential=Join-Path $runtime 'Secrets\vmbuildadmin.txt'
        $currentBytes=[IO.File]::ReadAllBytes($currentCredential)
        try {
            [IO.File]::Delete($historicalCredential)
            [IO.File]::WriteAllText($currentCredential,'current-secret-must-not-be-a-substitute')
            $beforeGuest=$state.GuestCalls;$request=[guid]::NewGuid()
            $noHistory=Invoke-MemLabsControlLabReverification -ClientSid $owner -RequestId $request -SourceOperationId $operation -PackagePath $verifyPackage
            Assert-DpRepro (-not $noHistory.success -and $state.GuestCalls -eq $beforeGuest) 'Missing historical credentials cannot silently fall back to an available current credential'
        }
        finally {
            [IO.File]::WriteAllBytes($historicalCredential,$historicalBytes)
            [IO.File]::WriteAllBytes($currentCredential,$currentBytes)
        }
        $collision=Invoke-MemLabsControlLabReverification -ClientSid $owner -RequestId $operation -SourceOperationId $operation -PackagePath $verifyPackage
        Assert-DpRepro (-not $collision.success -and (Get-OriginalVerificationHistoryFingerprint) -ceq $unchangedBefore) 'A reused verification request ID cannot modify an existing original operation directory'
        $recovered=Invoke-MemLabsControlLabReverification -ClientSid $owner -RequestId ([guid]::NewGuid()) -SourceOperationId $operation -PackagePath $verifyPackage
        Assert-DpRepro ($recovered.success -and (Get-OriginalVerificationHistoryFingerprint) -ceq $unchangedBefore) 'A new verification request can recover after failed observations without changing historical authority or replaying deployment'
    }
    Write-Output "PASS: Test-CopilotControlDpRepro ($assertions assertions; isolated receipt/profile fixtures; no disk-fill routine or live VM changes)"
}
finally {Remove-Item -LiteralPath $fixture -Recurse -Force -ErrorAction Stop}
