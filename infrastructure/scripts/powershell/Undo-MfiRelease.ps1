<#
.SYNOPSIS
  Puts back the release that was active before the current one (ADR-0050). Run elevated.

.DESCRIPTION
  Uses the release history; activation checks the files and waits for readiness as usual, without a
  further automatic rollback. Database migrations are not undone (see the runbook).
  Env: MFI_HOME (default C:\Technopick\MFI).
#>
[CmdletBinding()]
param()
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome
$current = Get-MfiCurrentVersion $mfiHome
if (-not $current) { Write-Host 'no release is active'; exit 1 }
$previous = ''
foreach ($line in Get-Content -LiteralPath (Join-Path $mfiHome 'release-history.log')) {
    if ($line -match ('^\S+ ACTIVATED ' + [regex]::Escape($current) + ' \(previous ([^)]+)\)$')) { $previous = $Matches[1] }
}
if (-not $previous -or $previous -eq 'none') { Write-Host "no earlier release recorded for $current"; exit 1 }
if (-not (Test-Path -LiteralPath (Join-Path $mfiHome "releases\$previous"))) { Write-Host "release $previous is no longer installed"; exit 1 }
Write-Host "rolling back from $current to $previous"
& (Join-Path $PSScriptRoot 'Enable-MfiRelease.ps1') -Version $previous -NoRollback
exit $LASTEXITCODE
