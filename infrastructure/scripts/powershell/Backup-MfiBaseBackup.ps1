<#
.SYNOPSIS
  Base backup for point-in-time recovery on Windows (ADR-0052): a verified physical copy of the whole
  PostgreSQL server that the archived WAL is replayed onto. Run by the "Technopick MFI base backup" task.

.DESCRIPTION
  1. refuses unless WAL archiving is on (a base backup without the WAL after it restores nothing later)
  2. pg_basebackup as mfi_basebackup into MFI_BASEBACKUP_DIR\base-<UTC time>.incomplete: plain files, the
     WAL needed to make it consistent streamed alongside, a backup_manifest with a checksum of every file
  3. pg_verifybackup checks every file and the WAL against the manifest
  4. base-info.txt: when it finished (the earliest time it can restore to) and its first WAL segment;
     the folder is then renamed to base-<UTC time>
  5. keeps the newest MFI_BASEBACKUP_KEEP base backups, removes older ones, and removes archived WAL older
     than the oldest one kept (pg_archivecleanup): what remains is exactly what restores need
  6. MFI_METRICS_DIR\mfi_basebackup.prom for monitoring (MfiBaseBackupMissing)
  Exit 0 only when all of it succeeded; a failed run leaves its *.incomplete folder for inspection
  (removed by the next successful run).

.PARAMETER SettingsFile
  NAME=value lines (the task passes config\basebackup.env written by Enable-MfiPointInTimeRecovery.ps1):
  PGHOST PGPORT PGUSER PGDATABASE PGPASSFILE MFI_PG_BIN MFI_BASEBACKUP_DIR MFI_WAL_ARCHIVE_DIR
  MFI_BASEBACKUP_KEEP MFI_BASEBACKUP_LOG_DIR MFI_METRICS_DIR
#>
[CmdletBinding()]
param([string] $SettingsFile = '')
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
if ($SettingsFile) { Import-MfiSettings $SettingsFile }
$transcript = $false
if ($env:MFI_BASEBACKUP_LOG_DIR) {
    if (-not (Test-Path -LiteralPath $env:MFI_BASEBACKUP_LOG_DIR)) { New-Item -ItemType Directory -Path $env:MFI_BASEBACKUP_LOG_DIR | Out-Null }
    Start-Transcript -LiteralPath (Join-Path $env:MFI_BASEBACKUP_LOG_DIR ('basebackup-' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd') + '.log')) -Append | Out-Null
    $transcript = $true
}
try {
    foreach ($v in @('MFI_BASEBACKUP_DIR', 'MFI_WAL_ARCHIVE_DIR')) { if (-not (Get-Item "Env:\$v" -ErrorAction SilentlyContinue)) { throw "set $v" } }
    $dir = $env:MFI_BASEBACKUP_DIR
    $archive = $env:MFI_WAL_ARCHIVE_DIR
    $bin = if ($env:MFI_PG_BIN) { $env:MFI_PG_BIN } else { 'C:\Program Files\PostgreSQL\17\bin' }
    $keep = if ($env:MFI_BASEBACKUP_KEEP) { $env:MFI_BASEBACKUP_KEEP } else { '8' }
    if ($keep -notmatch '^[0-9]+$' -or [int]$keep -lt 1) { throw 'MFI_BASEBACKUP_KEEP must be a whole number, 1 or more' }
    $env:PGCLIENTENCODING = 'UTF8'
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    Write-MfiLog "base backup as $($env:PGUSER) into $dir (password file $($env:PGPASSFILE))"

    # 1. only with archiving on
    $state = Invoke-MfiPsql $bin @('-c', "SELECT current_setting('archive_mode') || '|' || current_setting('archive_library') || '|' || current_setting('server_version')")
    $parts = $state.Split('|')
    if ($parts[0] -ne 'on' -or $parts[1] -ne 'basic_archive') {
        throw "WAL archiving is not on (archive_mode '$($parts[0])', archive_library '$($parts[1])'): run Enable-MfiPointInTimeRecovery.ps1"
    }

    # 2. the copy
    $started = [DateTimeOffset]::UtcNow
    $name = 'base-' + $started.ToString('yyyyMMddTHHmmssZ')
    $work = Join-Path $dir "$name.incomplete"
    Write-MfiLog "pg_basebackup -> $work"
    $r = Invoke-MfiNative (Join-Path $bin 'pg_basebackup.exe') @('-D', $work, '--format=plain', '--wal-method=stream',
            '--checkpoint=fast', '--no-password', '--label', "mfi $name")
    if ($r.Code -ne 0) { throw "pg_basebackup: $($r.Output.Trim())" }

    # 3. every file against the manifest, and the WAL it needs
    $r = Invoke-MfiNative (Join-Path $bin 'pg_verifybackup.exe') @('--quiet', $work)
    if ($r.Code -ne 0) { throw "pg_verifybackup: $($r.Output.Trim())" }
    Write-MfiLog 'pg_verifybackup: every file and the WAL match the manifest'

    # 4. what restores need to know
    $label = Get-Content -LiteralPath (Join-Path $work 'backup_label')
    $startWal = ''; $timeline = ''
    foreach ($l in $label) {
        if ($l -match '^START WAL LOCATION: \S+ \(file ([0-9A-F]{24})\)') { $startWal = $Matches[1] }
        if ($l -match '^START TIMELINE: ([0-9]+)') { $timeline = $Matches[1] }
    }
    if (-not $startWal) { throw 'no START WAL LOCATION in backup_label' }
    $finished = [DateTimeOffset]::UtcNow
    $bytes = (Get-ChildItem -LiteralPath $work -Recurse -File -Force | Measure-Object -Property Length -Sum).Sum
    $info = @('format=mfi-basebackup-1', "started_at_utc=$($started.ToString('yyyy-MM-ddTHH:mm:ssZ'))",
              "finished_at_utc=$($finished.ToString('yyyy-MM-ddTHH:mm:ssZ'))", "start_wal=$startWal", "timeline=$timeline",
              "server=$($parts[2])", "bytes=$bytes", 'verified=pg_verifybackup')
    [System.IO.File]::WriteAllText((Join-Path $work 'base-info.txt'), (($info -join "`n") + "`n"), $utf8)
    Rename-Item -LiteralPath $work -NewName $name
    $took = [int]($finished - $started).TotalSeconds
    Write-MfiLog "done in $took s: $(Join-Path $dir $name) ($([Math]::Round($bytes / 1MB, 1)) MB, from WAL $startWal)"

    # 5. retention: base backups, failed attempts, then the WAL nothing needs any more
    $bases = @(Get-ChildItem -LiteralPath $dir -Directory | Where-Object { $_.Name -match '^base-[0-9]{8}T[0-9]{6}Z$' } | Sort-Object Name -Descending)
    $kept = @($bases | Select-Object -First ([int]$keep))
    foreach ($old in @($bases | Select-Object -Skip ([int]$keep))) {
        Remove-Item -LiteralPath $old.FullName -Recurse -Force
        Write-MfiLog "removed old base backup $($old.Name)"
    }
    Get-ChildItem -LiteralPath $dir -Directory -Filter 'base-*.incomplete' | Where-Object { $_.Name -ne "$name.incomplete" } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force; Write-MfiLog "removed failed attempt $($_.Name)" }
    $oldest = $kept[$kept.Count - 1]
    $oldestInfo = Read-MfiBaseInfo $oldest.FullName
    if (-not $oldestInfo -or -not $oldestInfo['start_wal']) { throw "$($oldest.Name) has no base-info.txt; archived WAL left as it is" }
    $before = @(Get-ChildItem -LiteralPath $archive -File).Count
    $r = Invoke-MfiNative (Join-Path $bin 'pg_archivecleanup.exe') @($archive, $oldestInfo['start_wal'])
    if ($r.Code -ne 0) { throw "pg_archivecleanup: $($r.Output.Trim())" }
    $after = @(Get-ChildItem -LiteralPath $archive -File)
    $archiveBytes = ($after | Measure-Object -Property Length -Sum).Sum
    if ($null -eq $archiveBytes) { $archiveBytes = 0 }
    Write-MfiLog "kept $($kept.Count) base backup(s) from $($oldestInfo['finished_at_utc']); archive: $($before - $after.Count) old segment(s) removed, $($after.Count) files left"

    # 6. monitoring
    if ($env:MFI_METRICS_DIR) {
        $earliest = [DateTimeOffset]::Parse($oldestInfo['finished_at_utc'], [System.Globalization.CultureInfo]::InvariantCulture).ToUnixTimeSeconds()
        Write-MfiTextMetrics (Join-Path $env:MFI_METRICS_DIR 'mfi_basebackup.prom') @(
            '# HELP mfi_basebackup_last_success_timestamp_seconds When the last verified base backup finished.',
            '# TYPE mfi_basebackup_last_success_timestamp_seconds gauge',
            "mfi_basebackup_last_success_timestamp_seconds $($finished.ToUnixTimeSeconds())",
            '# HELP mfi_basebackup_last_duration_seconds How long the last base backup took.',
            '# TYPE mfi_basebackup_last_duration_seconds gauge',
            "mfi_basebackup_last_duration_seconds $took",
            '# HELP mfi_basebackup_last_size_bytes Size of the last base backup.',
            '# TYPE mfi_basebackup_last_size_bytes gauge',
            "mfi_basebackup_last_size_bytes $bytes",
            '# HELP mfi_basebackup_kept Base backups kept.',
            '# TYPE mfi_basebackup_kept gauge',
            "mfi_basebackup_kept $($kept.Count)",
            '# HELP mfi_pitr_earliest_restore_timestamp_seconds The earliest time the database can be restored to.',
            '# TYPE mfi_pitr_earliest_restore_timestamp_seconds gauge',
            "mfi_pitr_earliest_restore_timestamp_seconds $earliest",
            '# HELP mfi_wal_archive_size_bytes Size of the WAL archive after clean-up.',
            '# TYPE mfi_wal_archive_size_bytes gauge',
            "mfi_wal_archive_size_bytes $archiveBytes")
    }
    $code = 0
} catch {
    Write-MfiLog "BASE BACKUP FAILED: $($_.Exception.Message)"
    $code = 1
} finally {
    if ($transcript) { Stop-Transcript | Out-Null }
}
exit $code
