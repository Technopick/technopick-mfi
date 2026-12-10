<#
.SYNOPSIS
  Reports WAL archiving to monitoring (ADR-0052). Run every 5 minutes by "Technopick MFI WAL archive check".

.DESCRIPTION
  Writes MFI_METRICS_DIR\mfi_wal_archive.prom (windows_exporter textfile) from pg_stat_archiver and the
  segments still waiting to be archived, read as mfi_basebackup (pg_monitor). When the server cannot be
  reached it writes mfi_wal_archive_up 0. Alerts: MfiWalArchiveFailing, MfiWalArchiveBacklog,
  MfiWalArchiveOff, MfiWalArchiveCheckMissing. Also prints the figures; exit 1 when archiving is failing,
  off or unreadable.

.PARAMETER SettingsFile
  config\basebackup.env (see Backup-MfiBaseBackup.ps1).
#>
[CmdletBinding()]
param([string] $SettingsFile = '')
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
if ($SettingsFile) { Import-MfiSettings $SettingsFile }
$bin = if ($env:MFI_PG_BIN) { $env:MFI_PG_BIN } else { 'C:\Program Files\PostgreSQL\17\bin' }
$env:PGCLIENTENCODING = 'UTF8'
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$lines = @(
    '# HELP mfi_wal_archive_check_timestamp_seconds When this check last ran.',
    '# TYPE mfi_wal_archive_check_timestamp_seconds gauge',
    "mfi_wal_archive_check_timestamp_seconds $now",
    '# HELP mfi_wal_archive_up 1 if the check could read the server.',
    '# TYPE mfi_wal_archive_up gauge')
$code = 0
try {
    $row = Invoke-MfiPsql $bin @('-c', @"
SELECT (current_setting('archive_mode') = 'on' AND current_setting('archive_library') = 'basic_archive')::int
       || '|' || archived_count || '|' || failed_count
       || '|' || coalesce(extract(epoch FROM last_archived_time)::bigint, 0)
       || '|' || coalesce(extract(epoch FROM last_failed_time)::bigint, 0)
       || '|' || (SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready')
       || '|' || coalesce(last_archived_wal, '') || '|' || coalesce(last_failed_wal, '')
  FROM pg_stat_archiver
"@)
    $f = $row.Split('|')
    $lines += @('mfi_wal_archive_up 1',
        '# HELP mfi_wal_archive_enabled 1 if WAL archiving (basic_archive) is on.',
        '# TYPE mfi_wal_archive_enabled gauge',
        "mfi_wal_archive_enabled $($f[0])",
        '# HELP mfi_wal_archive_archived_total Segments archived since the server statistics were reset.',
        '# TYPE mfi_wal_archive_archived_total counter',
        "mfi_wal_archive_archived_total $($f[1])",
        '# HELP mfi_wal_archive_failed_total Failed archiving attempts since the statistics were reset.',
        '# TYPE mfi_wal_archive_failed_total counter',
        "mfi_wal_archive_failed_total $($f[2])",
        '# HELP mfi_wal_archive_last_success_timestamp_seconds When a segment was last archived (0: never).',
        '# TYPE mfi_wal_archive_last_success_timestamp_seconds gauge',
        "mfi_wal_archive_last_success_timestamp_seconds $($f[3])",
        '# HELP mfi_wal_archive_last_failure_timestamp_seconds When archiving last failed (0: never).',
        '# TYPE mfi_wal_archive_last_failure_timestamp_seconds gauge',
        "mfi_wal_archive_last_failure_timestamp_seconds $($f[4])",
        '# HELP mfi_wal_archive_ready_segments Completed segments still waiting to be archived.',
        '# TYPE mfi_wal_archive_ready_segments gauge',
        "mfi_wal_archive_ready_segments $($f[5])")
    $failing = [long]$f[4] -gt [long]$f[3]
    Write-MfiLog "archiving $(if ($f[0] -eq '1') { 'on' } else { 'OFF' }); archived $($f[1]) (last $($f[6])), failed $($f[2]) (last $($f[7])), waiting $($f[5])$(if ($failing) { '; FAILING: the last attempt failed after the last success' })"
    if ($f[0] -ne '1' -or $failing) { $code = 1 }
} catch {
    $lines += 'mfi_wal_archive_up 0'
    Write-MfiLog "could not read the server: $($_.Exception.Message)"
    $code = 1
}
if ($env:MFI_METRICS_DIR) { Write-MfiTextMetrics (Join-Path $env:MFI_METRICS_DIR 'mfi_wal_archive.prom') $lines }
exit $code
