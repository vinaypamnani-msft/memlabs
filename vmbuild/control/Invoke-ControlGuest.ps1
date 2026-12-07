#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$VmId,
    [Parameter(Mandatory)][Collections.IDictionary]$GuestRequest,
    [Parameter(Mandatory)][guid]$RequestId,
    [Parameter(Mandatory)][string]$ClientSid,
    [Parameter(Mandatory)][string]$PackageHash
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
. (Join-Path $PSScriptRoot 'Common.ControlGuest.ps1')
Import-MemLabsControlHyperV
Invoke-MemLabsControlGuestOperation -VmId $VmId -GuestRequest $GuestRequest -ClientSid $ClientSid `
    -RequestId $RequestId -PackagePath $PSScriptRoot
