<#
.SYNOPSIS
  Restores the PostgreSQL server as it was at a chosen moment into a NEW, separate instance on this machine
  (ADR-0052, runbook docs/operations/runbooks/windows-server.md#point-in-time-recovery). The live server,
  its data, its base backups and its WAL archive are only read.

.DESCRIPTION
    1. picks the newest base backup that finished before -TargetTime (or says the earliest time possible)
    2. pg_verifybackup checks every file of it against its manifest
    3. copies it into -DataDir (which must not exist) and the archived WAL from its start into
       <DataDir>.wal, readable only by Administrators, SYSTEM and you
    4. starts it on -Port (this machine only), with archiving off, replaying WAL up to -TargetTime and
       then opening for use; a target the archive does not reach, or damaged WAL before it, stops with
       an error instead of opening at an earlier moment
    5. checks: every migration succeeded, every journal entry balances and has lines, every audit chain
       verifies, every active tenant has a business date; optionally writes the fingerprint
       (backup-fingerprint.sql) for comparison
  It is left running for you to read or copy data from (pg_dump -p <Port>), unless -Stop. Putting it in
  place of the live server is a separate, approved step (runbook); this script never does it.

.PARAMETER TargetTime
  With its UTC offset, e.g. '2026-12-10 14:05:00+03:00'. Transactions committed at or before it are kept.

.NOTES
  Env: PGUSER, PGPASSWORD   a superuser of the live server (the restored instance has the same roles)
       MFI_PG_BIN           default C:\Program Files\PostgreSQL\17\bin

.EXAMPLE
  .\Restore-MfiPointInTime.ps1 -BaseBackupDir E:\mfi-base-backups -ArchiveDir E:\mfi-wal-archive `
     -TargetTime '2026-12-10 14:05:00+03:00' -DataDir E:\restore\mfi-20261210-1405 -Port 5440
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $BaseBackupDir,
    [Parameter(Mandatory)] [string] $ArchiveDir,
    [Parameter(Mandatory)] [string] $TargetTime,
    [Parameter(Mandatory)] [string] $DataDir,
    [ValidateRange(1024, 65535)] [int] $Port = 5440,
    [ValidatePattern('^[a-z][a-z0-9_]{0,62}$')] [string] $Database = 'mfi',
    [string] $FingerprintFile = '',
    [ValidateRange(60, 86400)] [int] $TimeoutSeconds = 7200,
    [switch] $Stop
)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$bin = if ($env:MFI_PG_BIN) { $env:MFI_PG_BIN } else { 'C:\Program Files\PostgreSQL\17\bin' }
$sql = Join-Path $PSScriptRoot '..\sql'
$env:PGCLIENTENCODING = 'UTF8'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$started = Get-Date
$script:failures = 0
function Pass([string] $m) { Write-Host "PASS $m" }
function Fail([string] $m) { Write-Host "FAIL $m"; $script:failures++ }
function Finish {
    Write-MfiLog "finished in $([int]((Get-Date) - $started).TotalSeconds) s"
    if ($script:failures -gt 0) { Write-Host "RESULT: FAILED ($($script:failures))"; exit 1 }
    Write-Host 'RESULT: point-in-time restore verified'
    exit 0
}
function Stop-Instance {
    $r = Invoke-MfiNative (Join-Path $bin 'pg_ctl.exe') @('-D', $DataDir, '-m', 'fast', '-w', '-t', '120', 'stop')
    Write-MfiLog "stopped the restored instance$(if ($r.Code -ne 0) { ": $($r.Output.Trim())" })"
}
# what the restored server wrote: pg_ctl's log and, when logging_collector is on, its own log folder
function Get-InstanceLog {
    $text = @()
    if (Test-Path -LiteralPath $script:log) { $text += Get-Content -LiteralPath $script:log }
    $logFolder = Join-Path $DataDir 'log'
    if (Test-Path -LiteralPath $logFolder) {
        Get-ChildItem -LiteralPath $logFolder -File | Sort-Object LastWriteTime | ForEach-Object { $text += Get-Content -LiteralPath $_.FullName }
    }
    return ,$text
}

# the target
if ($TargetTime -notmatch '(Z|[+-][0-9]{2}(:?[0-9]{2})?)\s*$') { Fail "give -TargetTime with its UTC offset, e.g. '2026-12-10 14:05:00+03:00'"; Finish }
try {
    $target = [DateTimeOffset]::Parse($TargetTime, [System.Globalization.CultureInfo]::InvariantCulture)
} catch { Fail "-TargetTime '$TargetTime' is not a time"; Finish }
if ($target -gt [DateTimeOffset]::UtcNow) { Fail "-TargetTime $TargetTime is in the future"; Finish }
$targetText = $target.ToString('yyyy-MM-dd HH:mm:ss.ffffffzzz', [System.Globalization.CultureInfo]::InvariantCulture)
$DataDir = [System.IO.Path]::GetFullPath($DataDir)
$walDir = "$DataDir.wal"
$script:log = "$DataDir.log"
Write-MfiLog "restoring the server as it was at $targetText into $DataDir (port $Port)"

# never over anything that exists, never on a port in use
foreach ($p in @($DataDir, $walDir)) { if (Test-Path -LiteralPath $p) { Fail "$p already exists; restore only into a new folder"; Finish } }
if (@(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue).Count -gt 0) { Fail "port $Port is in use; choose another -Port"; Finish }

# 1. the base backup
$bases = @(Get-ChildItem -LiteralPath $BaseBackupDir -Directory | Where-Object { $_.Name -match '^base-[0-9]{8}T[0-9]{6}Z$' } |
           ForEach-Object { $i = Read-MfiBaseInfo $_.FullName; if ($i -and $i['finished_at_utc'] -and $i['start_wal']) {
               [pscustomobject]@{ Dir = $_.FullName; Name = $_.Name; StartWal = $i['start_wal']
                                  Finished = [DateTimeOffset]::Parse($i['finished_at_utc'], [System.Globalization.CultureInfo]::InvariantCulture) } } } |
           Sort-Object Finished)
if ($bases.Count -eq 0) { Fail "no complete base backup in $BaseBackupDir"; Finish }
$usable = @($bases | Where-Object { $_.Finished -lt $target })
if ($usable.Count -eq 0) {
    Fail ("$targetText is before the earliest time these base backups can restore to: " + $bases[0].Finished.ToString('yyyy-MM-dd HH:mm:ssZ') + " (base backup $($bases[0].Name))")
    Finish
}
$base = $usable[$usable.Count - 1]
Write-MfiLog "base backup $($base.Name), finished $($base.Finished.ToString('yyyy-MM-dd HH:mm:ssZ')), WAL from $($base.StartWal)"

# 2. its files
$r = Invoke-MfiNative (Join-Path $bin 'pg_verifybackup.exe') @('--quiet', '--ignore', 'base-info.txt', $base.Dir)
if ($r.Code -ne 0) { Fail "base backup $($base.Name) does not match its manifest: $($r.Output.Trim())"; Finish }
Pass "base backup $($base.Name): every file and its WAL match the manifest"

# 3. copies, readable by you: the restored server runs as you, with Administrators membership removed
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
foreach ($d in @($DataDir, $walDir)) { New-Item -ItemType Directory -Path $d | Out-Null; Set-MfiAcl $d @{ $me = 'FullControl' } }
Copy-Item -Path (Join-Path $base.Dir '*') -Destination $DataDir -Recurse -Force
Remove-Item -LiteralPath (Join-Path $DataDir 'base-info.txt') -Force
# the live server's old log files came with the copy; this instance writes its own
$copiedLogs = Join-Path $DataDir 'log'
if (Test-Path -LiteralPath $copiedLogs) { Get-ChildItem -LiteralPath $copiedLogs -File | Remove-Item -Force }
$from = $base.StartWal.Substring(8)
$wal = @(Get-ChildItem -LiteralPath $ArchiveDir -File | Where-Object {
    $_.Name -like '*.history' -or ($_.Name -match '^[0-9A-F]{24}$' -and $_.Name.Substring(8) -ge $from) })
foreach ($f in $wal) { Copy-Item -LiteralPath $f.FullName -Destination $walDir }
$segments = @($wal | Where-Object { $_.Name -match '^[0-9A-F]{24}$' } | Sort-Object Name)
if ($segments.Count -eq 0) { Fail "no archived WAL from $($base.StartWal) on in $ArchiveDir"; Finish }
Write-MfiLog "copied $($segments.Count) archived segment(s), $($segments[0].Name) to $($segments[$segments.Count - 1].Name)"

# 4. a separate instance: this machine only, archiving off, replaying to the target then opening
$restoreCommand = 'copy "' + (Join-Path $walDir '%f') + '" "%p"'
$conf = @('', '# Technopick MFI point-in-time restore (ADR-0052): a separate instance, never archiving',
          "port = $Port", "listen_addresses = 'localhost'", "archive_mode = 'off'", "archive_library = ''",
          ("restore_command = '" + $restoreCommand.Replace('\', '\\').Replace("'", "''") + "'"),
          "recovery_target_time = '$targetText'", "recovery_target_action = 'promote'", "hot_standby = 'on'")
Add-Content -LiteralPath (Join-Path $DataDir 'postgresql.auto.conf') -Value $conf -Encoding ASCII
New-Item -ItemType File -Path (Join-Path $DataDir 'recovery.signal') | Out-Null
# started through the Windows shell: the server holds none of this script's handles and outlives pg_ctl
$p = Start-Process -FilePath (Join-Path $bin 'pg_ctl.exe') -WindowStyle Hidden -PassThru `
        -ArgumentList ('-D "' + $DataDir + '" -l "' + $script:log + '" -w -t ' + $TimeoutSeconds + ' start')
$null = $p.Handle
$p.WaitForExit()
$env:PGHOST = 'localhost'
$env:PGPORT = "$Port"
$psqlExe = Join-Path $bin 'psql.exe'
$waited = 0
$open = $false
while ($waited -lt $TimeoutSeconds) {
    $status = Invoke-MfiNative (Join-Path $bin 'pg_ctl.exe') @('-D', $DataDir, 'status')
    if ($status.Code -ne 0) { break }   # the server stopped (recovery failed)
    $q = Invoke-MfiNative $psqlExe @('-X', '-A', '-t', '-d', 'postgres', '-c', 'SELECT pg_is_in_recovery()')
    if ($q.Code -eq 0 -and $q.StdOut.Trim() -eq 'f') { $open = $true; break }
    Start-Sleep -Seconds 3; $waited += 3
}
$logText = Get-InstanceLog
$stopLine = @($logText | Where-Object { $_ -match 'recovery stopping (before|after)|last completed transaction was at log time' })
$stopLine | Select-Object -Last 2 | ForEach-Object { Write-MfiLog "  log: $($_.Trim())" }
if (-not $open) {
    Fail "the restored server did not open at $targetText; it stopped or is still replaying. Last log lines:"
    $logText | Select-Object -Last 15 | ForEach-Object { Write-Host "     | $_" }
    if ((Invoke-MfiNative (Join-Path $bin 'pg_ctl.exe') @('-D', $DataDir, 'status')).Code -eq 0) { Stop-Instance }
    Finish
}
if (-not ($logText -match 'recovery stopping before')) {
    Fail 'replay ended without reaching a transaction after the target; refusing to call it a restore to that time'
    Stop-Instance; Finish
}
Pass "replayed to $targetText and opened on port $Port"

# 5. checks
$exists = (Invoke-MfiPsql $bin @('-d', 'postgres', '-c', "SELECT count(*) FROM pg_database WHERE datname = '$Database'"))
if ($exists -ne '1') {
    Fail "database $Database does not exist in the restored server"
} else {
    foreach ($l in ((Invoke-MfiPsql $bin @('-d', $Database, '-f', (Join-Path $sql 'restore-checks.sql'))) -split "`r?`n")) {
        if ($l -like 'PASS*') { Write-Host $l } elseif ($l -like 'FAIL*') { Write-Host $l; $script:failures++ }
    }
    if ($FingerprintFile) {
        $fp = @((Invoke-MfiPsql $bin @('-d', $Database, '-f', (Join-Path $sql 'backup-fingerprint.sql'))) -split "`r?`n" | Where-Object { $_ -ne '' })
        [System.IO.File]::WriteAllText($FingerprintFile, (($fp -join "`n") + "`n"), $utf8)
        Write-MfiLog "fingerprint ($($fp.Count) lines) written to $FingerprintFile"
    }
}
if ($Stop) { Stop-Instance } else {
    Write-MfiLog "left running: psql -h localhost -p $Port -d $Database   (read or pg_dump what you need)"
    Write-MfiLog "stop it with: & '$(Join-Path $bin 'pg_ctl.exe')' -D '$DataDir' stop"
}
Finish
