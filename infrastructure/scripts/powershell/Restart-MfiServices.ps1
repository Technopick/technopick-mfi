<#
.SYNOPSIS
  Applies changed settings (config\*.env) to the active release and restarts both services, waiting for
  each to be ready (ADR-0050). Run elevated.

.DESCRIPTION
  Writes each service's definition again from the active release's template and its .env file, resets
  the settings files' permissions, then restarts core banking and the integration runtime in turn.
  Exit 0 when both are ready, 1 when one is not (its last log lines are shown; nothing is rolled back).
  Env: MFI_HOME (default C:\Technopick\MFI), MFI_READY_TIMEOUT seconds per service (default 240).
#>
[CmdletBinding()]
param()
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome
$timeout = 240
if ($env:MFI_READY_TIMEOUT) { $timeout = [int]$env:MFI_READY_TIMEOUT }
$current = Get-MfiCurrentVersion $mfiHome
if (-not $current) { Write-Host 'no release is active'; exit 1 }
Set-MfiConfigAcl $mfiHome
foreach ($id in $script:MfiServices.Keys) {
    $deps = @((Get-Service -Name $id).ServicesDependedOn | ForEach-Object { $_.Name })
    Write-MfiServiceDefinition $mfiHome $id $deps
}
foreach ($id in $script:MfiServices.Keys) {
    Write-MfiLog "restarting $id (release $current)"
    Stop-Service -Name $id -Force -ErrorAction SilentlyContinue
    Start-Service -Name $id
    if (-not (Wait-MfiReady $mfiHome $id $timeout)) { exit 1 }
}
Add-MfiHistory $mfiHome "RESTARTED $current with the current settings"
Write-MfiLog 'both services ready'
exit 0
