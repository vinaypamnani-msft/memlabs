#requires -Version 5.1
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments','Common',Justification='Consumed by the imported native configuration function.')]
[CmdletBinding()]
param([string]$RootPath)

$ErrorActionPreference='Stop'
if (-not $RootPath) { $RootPath=Split-Path -Parent $PSScriptRoot }
Set-StrictMode -Version Latest
$script:Assertions=0
function Assert-DpGuest {
    param([bool]$Condition,[string]$Message)
    $script:Assertions++
    if(-not $Condition){throw "FAIL: $Message"}
    Write-Output "PASS: $Message"
}
function Read-DpGuestAst {
    param([string]$Path)
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'A required production guest contract cannot be parsed.'}
    return $ast
}
function Import-DpGuestFunction {
    param($Ast,[string]$Name)
    $nodes=@($Ast.FindAll({param($n)
        $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $Name
    },$true))
    if($nodes.Count -ne 1){throw "Required helper missing or ambiguous: $Name"}
    [scriptblock]::Create($nodes[0].Extent.Text)
}
$ast=Read-DpGuestAst (Join-Path $RootPath 'control\Common.ControlDeployment.ps1')
& {
    $identityBlocks=@($ast.FindAll({param($n)
        $n -is [Management.Automation.Language.ScriptBlockExpressionAst] -and
        $n.Extent.Text.Contains('$Payload.Principal') -and $n.Extent.Text.Contains('Results=@(& $work @workArguments)')
    },$true))
    if($identityBlocks.Count -ne 1){throw 'Expected one fixed identity-bound guest wrapper.'}
    $identityWrapper=[scriptblock]::Create($identityBlocks[0].ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}'))
    $current=[Security.Principal.WindowsIdentity]::GetCurrent()
    try{$principal=$current.Name}finally{$current.Dispose()}
    $authority=($principal -split '\\',2)[0]
    $identityProbe=@{Mode='success';Calls=0;Computer='DP-PS1SITE'}
    function Get-CimInstance {
        [CmdletBinding()]param([Parameter(Position=0)][string]$ClassName,[int]$OperationTimeoutSec)
        if($ClassName -cne 'Win32_ComputerSystem'){throw 'Unexpected identity probe query.'}
        [pscustomobject]@{
            Name=$(if($identityProbe.Mode -eq 'wrong-computer'){'FOREIGN'}else{$identityProbe.Computer})
            PartOfDomain=($identityProbe.Mode -ne 'not-joined')
            Domain=$(if($identityProbe.Mode -eq 'wrong-domain'){'foreign.test'}else{'dpstaging.lab'})
        }
    }
    function Get-IdentityContractPayload {$identityProbe.Calls++;[pscustomobject]@{Measured=$true}}
    $original=$env:COMPUTERNAME
    try {
        foreach($mode in @('success','wrong-principal','local-token','wrong-computer','wrong-domain','not-joined')){
            $identityProbe.Mode=$mode;$identityProbe.Calls=0;$identityProbe.Computer='DP-PS1SITE'
            $env:COMPUTERNAME='DP-PS1SITE'
            if($mode -eq 'local-token'){$env:COMPUTERNAME=$authority;$identityProbe.Computer=$authority}
            $payload=@{
                Computer=$identityProbe.Computer;Domain='dpstaging.lab'
                Principal=$(if($mode -eq 'wrong-principal'){'FOREIGN\vmbuildadmin'}else{$principal})
                ScriptText='Get-IdentityContractPayload';Arguments=@()
            }
            $proof=@(& $identityWrapper $payload)
            if($mode -eq 'success'){
                Assert-DpGuest ($proof.Count -eq 1 -and $proof[0].DomainIdentityVerified -and $identityProbe.Calls -eq 1 -and
                    $proof[0].Results.Count -eq 1 -and $proof[0].Results[0].Measured) 'Actual guest wrapper executes the readback only after identity/computer/domain proof'
            }else{
                Assert-DpGuest ($proof.Count -eq 1 -and -not $proof[0].DomainIdentityVerified -and $identityProbe.Calls -eq 0) "$mode is rejected before the guest can issue any provider query"
            }
        }
    }
    finally {$env:COMPUTERNAME=$original}
}
$blocks=@($ast.FindAll({param($n)
    $n -is [Management.Automation.Language.ScriptBlockExpressionAst] -and
    $n.Extent.Text.Contains('A DP test volume is not the exact dedicated')
},$true))
if($blocks.Count -ne 1){throw 'Expected one fixed guest disk readback.'}
$readback=[scriptblock]::Create($blocks[0].ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}'))
$probe=@{Mode='normal'}
function Get-CimInstance {
    [CmdletBinding()]
    param([Parameter(Position=0)][string]$ClassName)
    if($ClassName -cne 'Win32_ComputerSystem'){throw 'Unexpected read-only CIM query.'}
    [pscustomobject]@{Name='DP-DPF';PartOfDomain=$true;Domain=$(if($probe.Mode -eq 'domain'){'foreign.test'}else{'dpstaging.lab'})}
}
function Get-SmbShare {
    [CmdletBinding()]param()
    if($probe.Mode -eq 'role'){[pscustomobject]@{Name='SMS_DP$'}}
}
function Get-Partition {
    [CmdletBinding()]param([string]$DriveLetter)
    $number=switch($DriveLetter){'C'{0};'F'{1};'G'{2};default{throw 'Unexpected drive'}}
    if($DriveLetter -eq 'F' -and $probe.Mode -eq 'os'){$number=0}
    [pscustomobject]@{DiskNumber=$number}
}
function Get-Volume {
    [CmdletBinding()]param([string]$DriveLetter)
    [pscustomobject]@{
        FileSystem=$(if($probe.Mode -eq 'filesystem'){'ReFS'}else{'NTFS'})
        UniqueId=$(if($probe.Mode -eq 'volume-id'){''}elseif($probe.Mode -eq 'volume-collision'){'same-data-volume'}else{"volume-$DriveLetter"})
        Size=1GB;SizeRemaining=1GB;FileSystemLabel="fixture-$DriveLetter"
    }
}
function Get-Disk {
    [CmdletBinding()]param([int]$Number)
    [pscustomobject]@{
        Number=$Number;UniqueId=$(if($probe.Mode -eq 'disk-id'){''}elseif($probe.Mode -eq 'disk-collision'){'same-data-disk'}else{"disk-$Number"});SerialNumber="serial-$Number"
        IsBoot=($Number -eq 0);IsSystem=($Number -eq 0)
        BusType=$(if($probe.Mode -eq 'bus'){'USB'}elseif($probe.Mode -eq 'sas'){'SAS'}else{'SCSI'})
        Size=$(if($probe.Mode -eq 'size'){16GB}elseif($Number -eq 2){8GB}else{2GB})
    }
}
$result=@(& $readback dpstaging.lab)
Assert-DpGuest ($result.Count -eq 1 -and $result[0].dpRoleAbsent -and $result[0].volumes.Count -eq 2 -and
    $result[0].volumes[0].diskNumber -ne $result[0].volumes[1].diskNumber) 'Actual shipped guest readback certifies only distinct dedicated F/G disks'
$probe.Mode='sas'
$sasResult=@(& $readback dpstaging.lab)
Assert-DpGuest ($sasResult.Count -eq 1 -and $sasResult[0].volumes.Count -eq 2) 'Actual guest readback accepts the measured Hyper-V SAS presentation without weakening non-OS, exact-size or identity checks'
foreach($mode in @('domain','role','os','filesystem','volume-id','disk-id','volume-collision','disk-collision','bus','size')){
    $probe.Mode=$mode;$caught=$null
    try {& $readback dpstaging.lab|Out-Null}catch{$caught=$_}
    Assert-DpGuest ($null -ne $caught) "$mode guest evidence cannot authorize a disposable pressure fixture"
}
$siteBlocks=@($ast.FindAll({param($n)
    $n -is [Management.Automation.Language.ScriptBlockExpressionAst] -and
    $n.Extent.Text.Contains('The active primary site does not match the measured customer-aligned')
},$true))
if($siteBlocks.Count -ne 1){throw 'Expected one fixed primary site readback.'}
$siteReadback=[scriptblock]::Create($siteBlocks[0].ScriptBlock.Extent.Text.TrimStart('{').TrimEnd('}'))
function Get-CimInstance {
    [CmdletBinding()]
    param([Parameter(Position=0)][string]$ClassName,[string]$Namespace,[string]$Filter,$InputObject)
    if($null -ne $InputObject){return $InputObject}
    if($ClassName -ceq 'SMS_Site'){
        if($probe.Mode -eq 'provider-empty'){return}
        return [pscustomobject]@{
            Version=$(if($probe.Mode -eq 'wrong-major'){'6.00.9141.1000'}else{'5.00.9141.1000'})
            BuildNumber=$(if($probe.Mode -eq 'site-build'){9152}else{9141})
            Type=$(if($probe.Mode -eq 'wrong-type'){1}else{2})
            Status=$(if($probe.Mode -eq 'wrong-status'){2}else{1})
            Mode=$(if($probe.Mode -eq 'missing-mode'){$null}elseif($probe.Mode -eq 'wrong-mode'){3}else{0})
        }
    }
    if($ClassName -cne 'SMS_SCI_SysResUse'){throw 'Unexpected primary-site CIM query.'}
    foreach($role in @('SMS Management Point','SMS Distribution Point')){
        if($probe.Mode -eq 'missing-primary-dp' -and $role -ceq 'SMS Distribution Point'){continue}
        if($probe.Mode -eq 'missing-primary-mp' -and $role -ceq 'SMS Management Point'){continue}
        $remoteRole=($probe.Mode -eq 'remote-dp' -and $role -ceq 'SMS Distribution Point') -or
            ($probe.Mode -eq 'remote-mp' -and $role -ceq 'SMS Management Point')
        $roleHost=if($remoteRole){'DP-DPF'}else{'DP-PS1SITE'}
        $props=if($probe.Mode -eq 'missing-ssl'){@()}else{@([pscustomobject]@{PropertyName='SslState';Value=$(if($probe.Mode -eq 'https'){1}elseif($probe.Mode -eq 'null-ssl'){$null}else{0})})}
        [pscustomobject]@{RoleName=$role;NetworkOSPath="\\$roleHost.dpstaging.lab";Props=@($props)}
    }
    if($probe.Mode -eq 'extra-dp'){[pscustomobject]@{RoleName='SMS Distribution Point';NetworkOSPath='\\DP-DPF.dpstaging.lab';Props=@()}}
    if($probe.Mode -eq 'extra-mp'){[pscustomobject]@{RoleName='SMS Management Point';NetworkOSPath='\\DP-DPF.dpstaging.lab';Props=@()}}
}
function Get-ItemProperty {
    [CmdletBinding()]param([string]$LiteralPath)
    @{'Installation Directory'='C:\CM'}
}
function Get-Item {
    [CmdletBinding()]param([string]$LiteralPath)
    [pscustomobject]@{VersionInfo=[pscustomobject]@{FileVersion='5.00.9141.1000';ProductVersion='5.00.9141.1000'}}
}
$originalComputerName=$env:COMPUTERNAME
try {
    $env:COMPUTERNAME='DP-PS1SITE';$probe.Mode='normal'
    $siteResult=@(& $siteReadback P01)
    Assert-DpGuest ($siteResult.Count -eq 1 -and $siteResult[0].primaryDpInstalled -and
        $siteResult[0].remoteDpRolesInstalled -eq 0 -and $siteResult[0].binaries.Count -eq 2 -and
        $siteResult[0].transport -ceq 'HTTP') 'Actual site readback requires the normal local HTTP MP/DP and records transfer binary versions'
    foreach($mode in @('provider-empty','site-build','wrong-major','wrong-type','wrong-status','wrong-mode','missing-mode',
            'missing-primary-dp','missing-primary-mp','remote-dp','remote-mp','missing-ssl','null-ssl','https','extra-dp','extra-mp')){
        $probe.Mode=$mode;$caught=$null
        try {& $siteReadback P01|Out-Null}catch{$caught=$_}
        Assert-DpGuest ($null -ne $caught) "$mode primary evidence cannot certify the approved HTTP baseline"
    }
}
finally {$env:COMPUTERNAME=$originalComputerName}
$validation=Read-DpGuestAst (Join-Path $RootPath 'common\Common.Validation.ps1')
. (Import-DpGuestFunction -Ast $validation -Name Add-ValidationMessage)
. (Import-DpGuestFunction -Ast $validation -Name Test-ValidVmDisks)
function Write-Log {param($Message,[switch]$Verbose,[switch]$LogOnly)}
$config=[pscustomobject]@{
    controlProfile='DpStaging2509Http';vmOptions=[pscustomobject]@{prefix='DP-';domainName='dpstaging.lab';network='10.220.206.0'}
    cmOptions=[pscustomobject]@{UsePKI=$false};pkiOptions=[pscustomobject]@{EnablePKI=$false}
    virtualMachines=@([pscustomobject]@{vmName='DPF';role='DomainMember';operatingSystem='Server 2025';additionalDisks=[pscustomobject]@{F='2GB';G='8GB'}})
}
$config=& {
    Set-StrictMode -Off
    $Common=@{InJob=$true;IsAzureVM=$false}
    function Set-VmCmOptionsResolved {param($Config)}
    function Get-ExistingForDomain {param($DomainName,$Role)}
    function Get-MemLabsDataRoot {Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))}
    $configAst=Read-DpGuestAst (Join-Path $RootPath 'common\Common.Config.ps1')
    . (Import-DpGuestFunction -Ast $configAst -Name New-DeployConfig)
    New-DeployConfig -ConfigObject $config
}
$vm=$config.virtualMachines[0]
Assert-DpGuest ($config.controlProfile -ceq 'DpStaging2509Http' -and $vm.vmName -ceq 'DP-DPF') 'Actual native configuration projection preserves the approved profile and prefixed fixture under this engine'
$valid=[pscustomobject]@{Failures=0;Warnings=0;Problems=0;Message=[Text.StringBuilder]::new()}
Test-ValidVmDisks -VM $vm -ReturnObject $valid -ConfigObject $config
Assert-DpGuest ($valid.Failures -eq 0) 'The exact approved fixture sizes pass native validation under this engine'
$ordinary=[pscustomobject]@{Failures=0;Warnings=0;Problems=0;Message=[Text.StringBuilder]::new()}
Test-ValidVmDisks -VM $vm -ReturnObject $ordinary
Assert-DpGuest ($ordinary.Failures -eq 2) 'Ordinary validation still rejects both small volumes without the explicit fixture contract'
Write-Output "PASS: Test-DpReproGuestContracts ($script:Assertions assertions; engine $($PSVersionTable.PSVersion); no live VM or filesystem changes)"
