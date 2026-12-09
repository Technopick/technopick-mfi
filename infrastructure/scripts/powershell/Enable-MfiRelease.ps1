<#
.SYNOPSIS
  Makes an installed release the running one, and puts the previous one back if it does not come up
  ready (ADR-0050, runbook docs/operations/runbooks/windows-server.md). Run elevated.

.DESCRIPTION
    1. re-checks the release's files against its SHA256SUMS
    2. points MFI_HOME\current at it (IIS serves the new staff app at once)
    3. writes each service's definition from the release's template and config\<name>.env, then
       restarts core banking (which applies any new database migrations) and waits for readiness,
       then the integration runtime, and waits again
    4. if either is not ready in time: points current back at the previous release, restarts both,
       waits, and exits 1 ("rolled back") - or 2 if the previous release does not come up either
  Database migrations are not undone by a rollback (see the runbook).

.PARAMETER NoRollback
  Do not put the previous release back if this one fails (used by Undo-MfiRelease.ps1).

.NOTES
  Env: MFI_HOME (default C:\Technopick\MFI), MFI_READY_TIMEOUT seconds per service (default 240).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Version,
    [switch] $NoRollback
)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome
$timeout = 240
if ($env:MFI_READY_TIMEOUT) { $timeout = [int]$env:MFI_READY_TIMEOUT }
$target = Join-Path $mfiHome "releases\$Version"

if ($Version -notmatch $script:VersionPattern -or -not (Test-Path -LiteralPath (Join-Path $target 'MANIFEST'))) {
    Write-Host "release $Version is not installed in $mfiHome\releases"; exit 1
}
$bad = Test-MfiReleaseFiles $target
if ($bad) { Write-Host "REFUSED: release $Version's files have changed since install ($bad)"; exit 1 }
foreach ($n in @('core-banking.env', 'integration.env')) {
    if (-not (Test-Path -LiteralPath (Join-Path $mfiHome "config\$n"))) { Write-Host "write $mfiHome\config\$n first (see the runbook)"; exit 1 }
}
$previous = Get-MfiCurrentVersion $mfiHome
if ($previous -eq $Version) { Write-Host "release $Version is already active"; exit 1 }

if ($previous) {
    $old = [int](Read-MfiManifest (Join-Path $mfiHome "releases\$previous"))['schema_version']
    $new = [int](Read-MfiManifest $target)['schema_version']
    if ($new -gt $old) { Write-MfiLog "NOTE: database schema moves from V$old to V$new; a rollback keeps V$new" }
    elseif ($new -lt $old) { Write-MfiLog "NOTE: release $Version knows schema up to V$new; the database stays at V$old or later" }
}

function Start-MfiAll {
    # settings files stay readable by Administrators and SYSTEM only, whatever was done to them
    Set-MfiConfigAcl $mfiHome
    foreach ($id in $script:MfiServices.Keys) {
        $deps = @((Get-Service -Name $id).ServicesDependedOn | ForEach-Object { $_.Name })
        Write-MfiServiceDefinition $mfiHome $id $deps
    }
    foreach ($id in $script:MfiServices.Keys) {
        Write-MfiLog "  restarting $id"
        try {
            Stop-Service -Name $id -Force -ErrorAction SilentlyContinue
            Start-Service -Name $id
        } catch {
            Write-MfiLog "  $id did not start: $($_.Exception.Message)"
        }
        if (-not (Wait-MfiReady $mfiHome $id $timeout)) { return $false }
    }
    return $true
}

Write-MfiLog "activating $Version (previous: $(if ($previous) { $previous } else { 'none' }))"
Set-MfiCurrentVersion $mfiHome $Version
if (Start-MfiAll) {
    Add-MfiHistory $mfiHome "ACTIVATED $Version (previous $(if ($previous) { $previous } else { 'none' }))"
    Write-MfiLog "release $Version is active"
    exit 0
}

Add-MfiHistory $mfiHome "FAILED $Version"
if ($NoRollback -or -not $previous) {
    Write-MfiLog "release $Version did not come up; no rollback ($(if (-not $previous) { 'no previous release' } else { 'switched off' }))"
    exit 1
}
Write-MfiLog "rolling back to $previous"
Set-MfiCurrentVersion $mfiHome $previous
if (Start-MfiAll) {
    Add-MfiHistory $mfiHome "ROLLED BACK to $previous after $Version failed"
    Write-MfiLog "release $Version failed and $previous is active again"
    exit 1
}
Add-MfiHistory $mfiHome "ROLLBACK FAILED: $previous did not come up either"
Write-MfiLog "ROLLBACK FAILED: $previous did not come up either - manual action needed (see the runbook)"
exit 2
