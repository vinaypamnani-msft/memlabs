<#
.SYNOPSIS
    Verifies Get-List can merge deployConfig data when only one VM is cached.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$sourcePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'common\Common.Config.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$parseErrors)

if ($parseErrors.Count -gt 0) {
    throw "Common.Config.ps1 has $($parseErrors.Count) parse error(s): $($parseErrors -join '; ')"
}

$source = Get-Content -LiteralPath $sourcePath -Raw
foreach ($required in @(
        '$return = @($global:vm_List)',
        '$return = @($return | Where-Object { $_.vmName -ne $vm.vmName })',
        '$return = @($return | Sort-Object -Property *)')) {
    if (-not $source.Contains($required)) {
        throw "Get-List is missing scalar-safe array normalization: $required"
    }
}

# Exercise the same one-existing/one-new merge shape that failed in NOCM-B.
$global:vm_List = [pscustomobject]@{ vmName = 'NOC-DC1'; source = 'hyperv' }
$return = @($global:vm_List)
$newVm = [pscustomobject]@{ vmName = 'NOC-W11CLIENT1'; source = 'config' }
$return += $newVm
$return = @($return | Sort-Object vmName)
if ($return.Count -ne 2 -or @($return.vmName) -notcontains 'NOC-DC1' -or @($return.vmName) -notcontains 'NOC-W11CLIENT1') {
    throw "Scalar-safe VM merge failed: $($return | ConvertTo-Json -Compress)"
}

# Exercise the replacement branch: filtering a two-item list down to one must
# still leave an array before the replacement is appended.
$return = @(
    [pscustomobject]@{ vmName = 'NOC-DC1'; source = 'hyperv' },
    [pscustomobject]@{ vmName = 'NOC-W11CLIENT1'; source = 'hyperv'; memory = '2GB' }
)
$replacement = [pscustomobject]@{ vmName = 'NOC-W11CLIENT1'; source = 'config'; memory = '4GB' }
$return = @($return | Where-Object { $_.vmName -ne $replacement.vmName })
$return += $replacement
if ($return.Count -ne 2 -or
    @($return | Where-Object { $_.vmName -eq 'NOC-W11CLIENT1' -and $_.memory -eq '4GB' }).Count -ne 1) {
    throw "Scalar-safe same-name replacement failed: $($return | ConvertTo-Json -Compress)"
}

& {
    $nodes=@($ast.FindAll({param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-List'
    },$true))
    if($nodes.Count -ne 1){throw 'Expected one production Get-List function.'}
    . ([scriptblock]::Create($nodes[0].Extent.Text))
    $validationPath=Join-Path (Split-Path -Parent $PSScriptRoot) 'common\Common.Validation.ps1'
    $validationAst=[Management.Automation.Language.Parser]::ParseFile($validationPath,[ref]$tokens,[ref]$parseErrors)
    if($parseErrors.Count){throw 'Cannot parse the production network validator.'}
    foreach($name in @('Add-ValidationMessage','Test-ValidVmOptions')){
        $functions=@($validationAst.FindAll({param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        },$true))
        if($functions.Count -ne 1){throw "Missing native validator $name."}
        . ([scriptblock]::Create($functions[0].Extent.Text))
    }
    function Write-Log {param($Message,[switch]$Verbose,[switch]$LogOnly,[switch]$Failure)}
    function Test-ValidUserName {param($Name,$VmName,$ReturnObject)}
    function Test-MemLabsVmStorageDriveAllowed {param($DriveLetter) $true}
    function Read-VMListDiskCache {throw 'A projected inventory must not read a live disk cache.'}
    function Save-VMListDiskCache {throw 'A projected inventory must not write a live disk cache.'}
    function Get-VM {throw 'A projected inventory must not refresh Hyper-V.'}
    $resident=@(
        [pscustomobject]@{vmName='OLD-DC1';vmID=[guid]::NewGuid();role='DC';network='10.220.206.0';domain='old.test';infrastructureType='';source='hyperv'},
        [pscustomobject]@{vmName='OLD-PS1';vmID=[guid]::NewGuid();role='Primary';network='10.220.206.0';domain='old.test';infrastructureType='';source='hyperv'}
    )
    $global:vm_List=$resident
    $global:vm_List_Dirty=$false
    $global:DisableSmartUpdate=$true
    $Common=[pscustomobject]@{InJob=$true}
    $config=[pscustomobject]@{
        vmOptions=[pscustomobject]@{domainName='cm2609.lab';domainNetBiosName='CM2609';prefix='CM-';basePath='C:\MemLabs-VMs';adminName='admin';network='10.220.206.0'}
        virtualMachines=@([pscustomobject]@{vmName='CM-PS1SITE';role='Primary';network='';hidden=$false})
    }
    $native=[pscustomobject]@{Failures=0;Warnings=0;Problems=0;Message=[Text.StringBuilder]::new()}
    Test-ValidVmOptions -ConfigObject $config -ReturnObject $native
    if($native.Failures -lt 1 -or $native.Message.ToString() -notmatch 'in use by existing Domain'){
        throw 'Control case failed to reproduce the real old-domain network conflict.'
    }
    $Common | Add-Member -NotePropertyName ReadOnlyValidationInventory -NotePropertyValue @{VMs=@()}
    $projected=[pscustomobject]@{Failures=0;Warnings=0;Problems=0;Message=[Text.StringBuilder]::new()}
    Test-ValidVmOptions -ConfigObject $config -ReturnObject $projected
    if($projected.Failures -ne 0 -or $projected.Warnings -ne 0 -or @(Get-List -Type VM -SmartUpdate -FailOnError).Count -ne 0){
        throw "The real validator did not consume the explicit empty projection: $($projected.Message)"
    }
    if(-not [object]::ReferenceEquals($global:vm_List,$resident) -or $global:vm_List_Dirty -or $resident[0].domain -ne 'old.test'){
        throw 'Projection mutated live inventory/cache or VM domain metadata.'
    }
    $Common.ReadOnlyValidationInventory.VMs=@($resident[0])
    $networks=@(Get-List -Type Network -SmartUpdate)
    if($networks.Count -ne 1 -or $networks[0].Domain -ne 'old.test'){throw 'A nonempty projected topology lost native network derivation.'}
    $Common.ReadOnlyValidationInventory.VMs=@()
    $merged=@(Get-List -Type VM -DeployConfig $config -SmartUpdate)
    if($merged.Count -ne 1 -or $merged[0].vmName -ne 'CM-PS1SITE' -or $merged[0].domain -ne 'cm2609.lab'){
        throw 'Native deployConfig merging did not preserve the new VM in an empty projected view.'
    }
    $flushFailed=$false
    try {Get-List -FlushCache}catch{$flushFailed=$_.Exception.Message -like '*read-only validation projection*'}
    if(-not $flushFailed){throw 'Read-only projection allowed a live cache flush.'}
}
$global:vm_List = $null
Write-Host 'PASS -- Get-List preserves scalar-safe merges and native projected network validation without live inventory/cache mutation (8 focused projection checks).'
