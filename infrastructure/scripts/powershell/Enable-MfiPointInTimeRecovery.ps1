<#
.SYNOPSIS
  Turns on point-in-time recovery for the PostgreSQL server on this Windows server (ADR-0052, runbook
  docs/operations/runbooks/windows-server.md#point-in-time-recovery). Run elevated; safe to run again.

.DESCRIPTION
  - WAL archiving with PostgreSQL's own basic_archive module: every completed WAL segment is copied into
    -ArchiveDir (written through a temporary file, flushed to disk, never overwriting a different file);
    a partly filled segment is closed and archived after -ArchiveTimeoutSeconds, so at most that much
    committed work can be lost if the server's disk is lost too
  - the archive folder: Administrators, SYSTEM and PostgreSQL's service account only; the base backup
    folder: Administrators and SYSTEM only
  - role mfi_basebackup (REPLICATION and pg_monitor; not a superuser, no table access): its password is made
    here, set as a SCRAM verifier (never in SQL text or logs) and kept only in config\basebackup.pgpass
    (Administrators and SYSTEM); nobody types or sees it, so nothing goes into the secret store
  - proves archiving works: closes a segment and waits for it in the archive
  - scheduled tasks, as SYSTEM: "Technopick MFI base backup" daily at -At (Backup-MfiBaseBackup.ps1,
    keeping -KeepBaseBackups and the WAL they need) and "Technopick MFI WAL archive check" every
    5 minutes (Test-MfiWalArchive.ps1); both report through windows_exporter's textfile folder
  Turning archiving on needs PostgreSQL restarted once. Without -RestartPostgreSql the settings are
  written and the script stops (exit 2), saying so: restart in a maintenance window (the services
  reconnect) and run it again.

.NOTES
  Env: PGHOST, PGPORT, PGUSER, PGPASSWORD   a PostgreSQL superuser (from the secret store) for the setup only

.EXAMPLE
  .\Enable-MfiPointInTimeRecovery.ps1 -ArchiveDir E:\mfi-wal-archive -BaseBackupDir E:\mfi-base-backups `
     -At 00:30 -KeepBaseBackups 8 -MetricsDir 'C:\Program Files\windows_exporter\textfile_inputs' -RestartPostgreSql
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ArchiveDir,
    [Parameter(Mandatory)] [string] $BaseBackupDir,
    [ValidatePattern('^([01][0-9]|2[0-3]):[0-5][0-9]$')] [string] $At = '00:30',
    [ValidateRange(1, 60)] [int] $KeepBaseBackups = 8,
    [ValidateRange(60, 3600)] [int] $ArchiveTimeoutSeconds = 300,
    [string] $PgBin = 'C:\Program Files\PostgreSQL\17\bin',
    # the PostgreSQL Windows service; found from the data directory when not given
    [string] $PgService = '',
    [string] $MetricsDir = '',
    [switch] $RestartPostgreSql,
    # normally the active release's scripts; a drill may name another copy
    [string] $ScriptDir = ''
)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
Assert-MfiAdministrator
$mfiHome = Get-MfiHome
if (-not $ScriptDir) {
    if (-not (Get-MfiCurrentVersion $mfiHome)) { throw 'activate a release first: the tasks run the active release''s scripts' }
    $ScriptDir = Join-Path $mfiHome 'current\scripts\powershell'
}
foreach ($s in @('Backup-MfiBaseBackup.ps1', 'Test-MfiWalArchive.ps1')) {
    if (-not (Test-Path -LiteralPath (Join-Path $ScriptDir $s))) { throw "$s not found in $ScriptDir" }
}
if (-not (Test-Path -LiteralPath (Join-Path $mfiHome 'config'))) { throw "$mfiHome\config does not exist: prepare the host first (Initialize-MfiHost.ps1)" }
foreach ($t in @('psql.exe', 'pg_basebackup.exe', 'pg_verifybackup.exe', 'pg_archivecleanup.exe', 'pg_ctl.exe')) {
    if (-not (Test-Path -LiteralPath (Join-Path $PgBin $t))) { throw "$t not found in $PgBin" }
}
if (-not (Test-Path -LiteralPath (Join-Path $PgBin '..\lib\basic_archive.dll'))) { throw "basic_archive.dll not found in $PgBin\..\lib (part of the PostgreSQL installation)" }
$env:PGCLIENTENCODING = 'UTF8'
$port = if ($env:PGPORT) { $env:PGPORT } else { '5432' }
function Q([string] $Sql) { return Invoke-MfiPsql $PgBin @('-d', 'postgres', '-c', $Sql) }
function Lit([string] $Value) { return "'" + $Value.Replace("'", "''") + "'" }
function Norm([string] $Path) { return ([System.IO.Path]::GetFullPath($Path.Replace('/', '\'))).TrimEnd('\').ToLowerInvariant() }

Write-MfiLog 'checking the PostgreSQL server'
if ((Q 'SELECT rolsuper FROM pg_roles WHERE rolname = current_user') -ne 't') { throw 'connect as a PostgreSQL superuser (PGUSER) for this setup' }
if ([int](Q 'SHOW server_version_num') -lt 150000) { throw 'PostgreSQL 15 or later is needed (archive_library)' }
$dataDir = Q 'SHOW data_directory'
$tablespaces = [int](Q "SELECT count(*) FROM pg_tablespace WHERE spcname NOT IN ('pg_default', 'pg_global')")
if ($tablespaces -gt 0) { throw "the server has $tablespaces tablespace(s) of its own; the base backup and restore scripts support only the default ones" }
$ArchiveDir = [System.IO.Path]::GetFullPath($ArchiveDir)
$BaseBackupDir = [System.IO.Path]::GetFullPath($BaseBackupDir)
foreach ($pair in @(@($ArchiveDir, $dataDir), @($BaseBackupDir, $dataDir), @($ArchiveDir, $BaseBackupDir), @($BaseBackupDir, $ArchiveDir))) {
    $a = Norm $pair[0]; $b = Norm $pair[1]
    if ($a -eq $b -or $a.StartsWith("$b\") -or $b.StartsWith("$a\")) { throw "$($pair[0]) and $($pair[1]) must be separate folders, neither inside the other" }
}
if ((Norm $ArchiveDir).Substring(0, 2) -eq (Norm $dataDir).Substring(0, 2)) {
    Write-MfiLog "WARNING: the archive is on the same drive as the database ($($dataDir.Substring(0, 2).ToUpperInvariant())); a failed disk would take both. Use another disk, and copy the archive off the server (runbook)."
}

# the Windows service and the account the archiver runs as
if (-not $PgService) {
    $want = Norm $dataDir
    $found = @(Get-CimInstance Win32_Service | Where-Object {
        $_.PathName -match 'pg_ctl' -and $_.PathName -cmatch '-D\s+"?([^"]+?)"?(\s+-|\s*$)' -and (Norm $Matches[1]) -eq $want })
    if ($found.Count -ne 1) { throw "could not tell which Windows service runs the server in $dataDir ($($found.Count) found); give -PgService" }
    $PgService = $found[0].Name
}
$svc = Get-CimInstance Win32_Service -Filter ("Name = '" + $PgService.Replace("'", "''") + "'")
if (-not $svc) { throw "service $PgService not found" }
$account = switch -Regex ($svc.StartName) {
    '^(LocalSystem|NT AUTHORITY\\SYSTEM)$' { 'NT AUTHORITY\SYSTEM' }
    '^NT AUTHORITY\\NetworkService$' { 'NT AUTHORITY\NETWORK SERVICE' }
    '^NT AUTHORITY\\LocalService$' { 'NT AUTHORITY\LOCAL SERVICE' }
    '^\.\\(.+)$' { "$env:COMPUTERNAME\$($Matches[1])" }
    default { $svc.StartName }
}
if (-not (Test-MfiAccount $account)) { throw "the account $($svc.StartName) of service $PgService could not be resolved" }
Write-MfiLog "server: $dataDir, service $PgService running as $account"

# archiving by some other method is left alone
$mode = Q 'SHOW archive_mode'
$library = Q 'SHOW archive_library'
# as written in the settings files (SHOW says "(disabled)" while archive_mode is off)
$command = Q "SELECT coalesce((SELECT setting FROM pg_file_settings WHERE name = 'archive_command' AND applied ORDER BY seqno DESC LIMIT 1), '')"
$currentDir = Q "SELECT coalesce(current_setting('basic_archive.archive_directory', true), '')"
if ($command -or ($mode -ne 'off' -and $library -and $library -ne 'basic_archive')) {
    throw "this server already archives WAL another way (archive_library '$library', archive_command '$command'); nothing changed"
}
if ($currentDir -and (Norm $currentDir) -ne (Norm $ArchiveDir)) {
    throw "this server already archives into $currentDir; moving the archive is a deliberate change (runbook), nothing changed"
}

Write-MfiLog 'folders'
foreach ($d in @($ArchiveDir, $BaseBackupDir)) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d | Out-Null } }
Set-MfiAcl $ArchiveDir $(if ($account -eq 'NT AUTHORITY\SYSTEM') { @{} } else { @{ $account = 'Modify' } })
Set-MfiAcl $BaseBackupDir
$logDir = Join-Path $mfiHome 'logs\basebackup'
if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
Set-MfiAcl $logDir

Write-MfiLog 'role mfi_basebackup (REPLICATION, pg_monitor; a new password, held only in config\basebackup.pgpass)'
$password = New-MfiSecret 40
$verifier = New-MfiScramVerifier $password
Q @"
DO `$`$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_basebackup') THEN
    CREATE ROLE mfi_basebackup LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;
  END IF;
END `$`$;
ALTER ROLE mfi_basebackup LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS PASSWORD $(Lit $verifier);
GRANT pg_monitor TO mfi_basebackup;
"@ | Out-Null
$pgpass = Join-Path $mfiHome 'config\basebackup.pgpass'
[System.IO.File]::WriteAllText($pgpass, "localhost:${port}:*:mfi_basebackup:$password`n", (New-Object System.Text.UTF8Encoding($false)))
$password = $null
Set-MfiAcl $pgpass

# the role's own connections, through the password file only, as the scheduled tasks will make them
function Test-BaseBackupLogin {
    $saved = @{ PGUSER = $env:PGUSER; PGPASSWORD = $env:PGPASSWORD; PGPASSFILE = $env:PGPASSFILE; PGHOST = $env:PGHOST }
    try {
        $env:PGUSER = 'mfi_basebackup'; $env:PGPASSFILE = $pgpass; $env:PGHOST = 'localhost'
        if ($env:PGPASSWORD) { Remove-Item Env:\PGPASSWORD }
        $psqlExe = Join-Path $PgBin 'psql.exe'
        $sql = Invoke-MfiNative $psqlExe @('-X', '-A', '-t', '-w', '-d', 'postgres', '-c', 'SELECT current_user')
        $repl = Invoke-MfiNative $psqlExe @('-X', '-A', '-t', '-w', '-d', "host=localhost port=$port dbname=replication replication=true user=mfi_basebackup", '-c', 'IDENTIFY_SYSTEM')
        return [pscustomobject]@{ Ok = ($sql.Code -eq 0 -and $repl.Code -eq 0); Output = ($sql.Output + "`n" + $repl.Output).Trim() }
    } finally {
        foreach ($k in $saved.Keys) { if ($null -ne $saved[$k]) { Set-Item "Env:\$k" $saved[$k] } elseif (Test-Path "Env:\$k") { Remove-Item "Env:\$k" } }
    }
}
$login = Test-BaseBackupLogin
if (-not $login.Ok) {
    # the server's access rules do not let the role in from this machine: add rules for it, keeping a copy
    $hba = Q 'SHOW hba_file'
    $copy = "$hba.before-mfi-" + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    Copy-Item -LiteralPath $hba -Destination $copy
    Write-MfiLog "pg_hba.conf has no rule letting mfi_basebackup in from this machine ($($login.Output)); adding one (copy kept: $copy)"
    $rules = @('', '# Technopick MFI base backups and archive checks, this machine only (ADR-0052)',
               'host    replication     mfi_basebackup  127.0.0.1/32            scram-sha-256',
               'host    replication     mfi_basebackup  ::1/128                 scram-sha-256',
               'host    postgres        mfi_basebackup  127.0.0.1/32            scram-sha-256',
               'host    postgres        mfi_basebackup  ::1/128                 scram-sha-256')
    # placed first: a broader rule further down cannot turn the role away
    $old = [System.IO.File]::ReadAllText($hba)
    [System.IO.File]::WriteAllText($hba, (($rules[1..5] -join "`r`n") + "`r`n`r`n" + $old), (New-Object System.Text.UTF8Encoding($false)))
    $errors = Q 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL'
    if ($errors -ne '0') { Copy-Item -LiteralPath $copy -Destination $hba -Force; throw 'the changed pg_hba.conf did not parse; the copy was put back' }
    Q 'SELECT pg_reload_conf()' | Out-Null
    Start-Sleep -Seconds 2
    $login = Test-BaseBackupLogin
    if (-not $login.Ok) { throw "mfi_basebackup still cannot connect: $($login.Output)" }
}
Write-MfiLog 'mfi_basebackup connects through its password file (normal and replication connections)'

Write-MfiLog "WAL archiving settings (ALTER SYSTEM): basic_archive into $ArchiveDir, segments closed after at most ${ArchiveTimeoutSeconds}s"
if ((Q 'SHOW wal_level') -eq 'minimal') { Q "ALTER SYSTEM SET wal_level = 'replica'" | Out-Null }
Q "ALTER SYSTEM SET archive_library = 'basic_archive'" | Out-Null
# the module's setting is known to this session only once it is loaded here
Invoke-MfiPsql $PgBin @('-d', 'postgres', '-c', "LOAD 'basic_archive'",
                        '-c', ("ALTER SYSTEM SET basic_archive.archive_directory = " + (Lit ($ArchiveDir.Replace('\', '/'))))) | Out-Null
Q "ALTER SYSTEM SET archive_timeout = '${ArchiveTimeoutSeconds}s'" | Out-Null
Q "ALTER SYSTEM SET archive_mode = 'on'" | Out-Null
Q 'SELECT pg_reload_conf()' | Out-Null
Start-Sleep -Seconds 2
# what only a restart applies (pg_settings.pending_restart is not reliable on Windows: each connection
# starts from the server's running settings)
$pendingList = @()
if ((Q 'SHOW archive_mode') -ne 'on') { $pendingList += 'archive_mode' }
if ((Q 'SHOW wal_level') -eq 'minimal') { $pendingList += 'wal_level' }
$pending = $pendingList -join ', '
if ($pending) {
    if (-not $RestartPostgreSql) {
        Write-MfiLog "PostgreSQL must be restarted once for: $pending"
        Write-MfiLog "In a maintenance window: Restart-Service -Name '$PgService' -Force   (the MFI services reconnect), then run this script again."
        exit 2
    }
    Write-MfiLog "restarting $PgService for: $pending"
    Restart-Service -Name $PgService -Force
    $waited = 0
    while ((Invoke-MfiNative (Join-Path $PgBin 'pg_isready.exe') @('-h', 'localhost', '-p', $port)).Code -ne 0) {
        Start-Sleep -Seconds 2; $waited += 2
        if ($waited -ge 180) { throw "PostgreSQL did not come back within 180 s after the restart" }
    }
    Write-MfiLog "  back after ${waited}s"
    # dependent services stopped by the restart are started again
    foreach ($dep in @((Get-Service -Name $PgService).DependentServices)) { if ($dep.Status -ne 'Running' -and $dep.StartType -eq 'Automatic') { Start-Service $dep.Name } }
}
if ((Q 'SHOW archive_mode') -ne 'on' -or (Q 'SHOW archive_library') -ne 'basic_archive') { throw 'archiving is not on after the restart' }

Write-MfiLog 'proving it: one segment closed and waited for in the archive'
Q 'SELECT pg_current_xact_id()' | Out-Null
$segment = Q 'SELECT pg_walfile_name(pg_switch_wal())'
$waited = 0
while ($true) {
    $last = Q "SELECT coalesce(last_archived_wal, '') || '|' || coalesce(last_failed_wal, '') FROM pg_stat_archiver"
    $parts = $last.Split('|')
    if ($parts[0] -and $parts[0].Substring(0, [Math]::Min(24, $parts[0].Length)) -ge $segment -and (Test-Path -LiteralPath (Join-Path $ArchiveDir $segment))) { break }
    Start-Sleep -Seconds 2; $waited += 2
    if ($waited -ge 120) { throw "segment $segment did not reach $ArchiveDir within 120 s (last archived '$($parts[0])', last failed '$($parts[1])'; see the PostgreSQL log)" }
}
Write-MfiLog "  $segment archived after ${waited}s"

Write-MfiLog 'settings and scheduled tasks'
$settings = @(
    '# Written by Enable-MfiPointInTimeRecovery.ps1 (ADR-0052). No secrets: the password is in basebackup.pgpass.',
    'PGHOST=localhost', "PGPORT=$port", 'PGUSER=mfi_basebackup', 'PGDATABASE=postgres', "PGPASSFILE=$pgpass",
    "MFI_PG_BIN=$PgBin", "MFI_BASEBACKUP_DIR=$BaseBackupDir", "MFI_WAL_ARCHIVE_DIR=$ArchiveDir",
    "MFI_BASEBACKUP_KEEP=$KeepBaseBackups", "MFI_BASEBACKUP_LOG_DIR=$logDir")
if ($MetricsDir) { $settings += "MFI_METRICS_DIR=$MetricsDir" }
$envFile = Join-Path $mfiHome 'config\basebackup.env'
[System.IO.File]::WriteAllText($envFile, (($settings -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
Set-MfiConfigAcl $mfiHome

$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$(Join-Path $ScriptDir 'Backup-MfiBaseBackup.ps1')`" -SettingsFile `"$envFile`""
$options = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 6) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'Technopick MFI base backup' -TaskPath '\Technopick\' -Action $action -Trigger (New-ScheduledTaskTrigger -Daily -At $At) `
    -Principal $principal -Settings $options -Description 'Daily base backup for point-in-time recovery (ADR-0052)' -Force | Out-Null
$action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$(Join-Path $ScriptDir 'Test-MfiWalArchive.ps1')`" -SettingsFile `"$envFile`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
$options = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'Technopick MFI WAL archive check' -TaskPath '\Technopick\' -Action $action -Trigger $trigger `
    -Principal $principal -Settings $options -Description 'Reports WAL archiving to monitoring every 5 minutes (ADR-0052)' -Force | Out-Null
Write-MfiLog "point-in-time recovery is on: WAL into $ArchiveDir; base backups daily at $At into $BaseBackupDir (newest $KeepBaseBackups kept)"
Write-MfiLog 'take the first base backup now: Start-ScheduledTask -TaskPath \Technopick\ -TaskName "Technopick MFI base backup"'
Write-MfiLog 'until a base backup exists, nothing can be restored to a point in time'
exit 0
