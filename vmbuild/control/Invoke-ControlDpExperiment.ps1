#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$RequestId,
    [Parameter(Mandatory)][string]$ClientSid,
    [Parameter(Mandatory)][string]$PackageHash,
    [Parameter(Mandatory)][guid]$ReferenceOperationId,
    [Parameter(Mandatory)]
    [ValidateSet('Prepare','PrepareOwned','BaselineA','BaselineB','BaselineG','PressureA','RecoveryA','PressureB','RecoveryB','PressureG','RecoveryG','MarkerPlacement','Cleanup','Inspect')]
    [string]$Step
)

$ErrorActionPreference='Stop'
$system=[Environment]::GetFolderPath('System')
$env:PATH=$system+';'+[Environment]::GetFolderPath('Windows')
$env:PSModulePath=[IO.Path]::Combine($PSHOME,'Modules')+';'+
    [IO.Path]::Combine($system,'WindowsPowerShell\v1.0\Modules')+';'+
    [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'),'WindowsPowerShell\Modules')
. (Join-Path $PSScriptRoot 'Common.Control.ps1')
Assert-MemLabsControlPackage -Path $PSScriptRoot -Hash $PackageHash
. (Join-Path $PSScriptRoot 'Common.ControlDeployment.ps1')
. (Join-Path $PSScriptRoot 'Common.ControlDpExperiment.ps1')
Import-MemLabsControlHyperV
Invoke-MemLabsControlDpExperiment -ClientSid $ClientSid -RequestId $RequestId -PackagePath $PSScriptRoot `
    -ReferenceOperationId $ReferenceOperationId -Step $Step
