<#
  TEST-ONLY backup and restore drill for Windows Server (ADR-0051) on a throwaway machine (a CI runner).
  Never run it on a real server. Mirrors infrastructure/scripts/bash/tests/backup-restore-drill.sh:
  builds a throwaway database from the migrations and the TEST-ONLY load-test seed, backs it up with
  Backup-MfiDatabase.ps1 as the least-privileged backup role (encrypted with a throwaway key), restores
  it with Restore-MfiBackup.ps1 into a new database, and proves the checks catch damage. Then it schedules
  the nightly task, runs it as SYSTEM, and leaves an unencrypted TEST-ONLY backup in MFI_DRILL_EXPORT for
  a Linux job to restore with mfi-restore-verify.sh.

  Env: PGBIN PGHOST PGUSER PGPASSWORD   administrator of the TEST PostgreSQL on this machine
       MFI_GPG_EXE                      gpg.exe (servers use Gpg4win; CI uses Git for Windows' gpg)
       MFI_DRILL_EXPORT                 folder for the backup the Linux job restores
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$P = Split-Path -Parent $PSScriptRoot
. (Join-Path $P 'MfiCommon.ps1')
$repo = (Resolve-Path (Join-Path $P '..\..\..')).Path
$migrations = Join-Path $repo 'services\core-banking\src\main\resources\db\migration'
$seedFile = Join-Path $repo 'services\core-banking\src\test\resources\perf\perf-seed-TEST-ONLY.sql'
$T = '00000000-0000-0000-0000-0000000000c3'
$src = 'mfi_drill_src'; $dst = 'mfi_drill_dst'; $dst2 = 'mfi_drill_dst2'
# a short path: gpg's helpers keep their sockets in the key folder
$work = Join-Path $env:SystemDrive ('mfi-drill-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work | Out-Null
$env:MFI_PG_BIN = $env:PGBIN
$env:PGCLIENTENCODING = 'UTF8'
$psqlExe = Join-Path $env:PGBIN 'psql.exe'
$utf8 = New-Object System.Text.UTF8Encoding($false)
$script:failures = 0
function Pass([string] $m) { Write-Host "DRILL PASS $m" }
function Fail([string] $m) { Write-Host "DRILL FAIL $m"; $script:failures++ }
function Check([bool] $ok, [string] $m) { if ($ok) { Pass $m } else { Fail $m } }
function Admin([string] $Db, [string[]] $Arguments) {
    $r = Invoke-MfiNative $psqlExe (@('-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-d', $Db) + $Arguments)
    if ($r.Code -ne 0) { throw "psql on ${Db}: $($r.Output)" }
    return $r.StdOut.Trim()
}
function AdminSql([string] $Db, [string] $Sql) {
    $f = Join-Path $work ('q-' + [guid]::NewGuid().ToString('N') + '.sql')
    [System.IO.File]::WriteAllText($f, $Sql, $utf8)
    return Admin $Db @('-f', $f)
}
# each script in its own Windows PowerShell 5.1, as an administrator would run it
# Output goes to files and the step has 15 minutes: a step that hangs is stopped and shows how far it got.
# (Waiting for the process, not for its output, also means a helper it leaves running cannot hold us up.)
function Invoke-Step([string] $Script, [string[]] $Arguments = @()) {
    $out = Join-Path $work ('step-' + [guid]::NewGuid().ToString('N') + '.out')
    $err = "$out.err"
    $argLine = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $P $Script)) + $Arguments |
                ForEach-Object { if ($_ -match '[\s"]' -or $_ -eq '') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $p = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argLine `
            -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $null = $p.Handle   # keeps the exit code readable after the process ends (Windows PowerShell 5.1)
    $finished = $p.WaitForExit(900000)
    if (-not $finished) { $p.Kill() }
    $text = ''
    foreach ($f in @($out, $err)) {
        if (Test-Path -LiteralPath $f) {
            $fs = [System.IO.File]::Open($f, 'Open', 'Read', 'ReadWrite')
            $text += (New-Object System.IO.StreamReader($fs)).ReadToEnd()
            $fs.Close()
        }
    }
    if (-not $finished) { $text += "`nSTEP STOPPED: $Script did not finish within 15 minutes" }
    $text -split "`r?`n" | Where-Object { $_ -ne '' } | ForEach-Object { Write-Host "   | $_" }
    return [pscustomobject]@{ Code = $(if ($finished) { $p.ExitCode } else { -1 }); Output = $text }
}
function New-Secret { -join ((48..57) + (65..90) + (97..122) | Get-Random -Count 24 | ForEach-Object { [char]$_ }) }

Write-Host '== roles (TEST-ONLY passwords generated for this run)'
$backupPw = New-Secret
AdminSql 'postgres' @"
DO `$`$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_app') THEN
    CREATE ROLE mfi_app LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_relay') THEN
    CREATE ROLE mfi_relay LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_backup') THEN
    CREATE ROLE mfi_backup LOGIN NOSUPERUSER BYPASSRLS NOCREATEDB NOCREATEROLE; END IF;
END `$`$;
ALTER ROLE mfi_backup PASSWORD '$backupPw';
GRANT pg_read_all_data TO mfi_backup;
CREATE ROLE mfi_drill_reader NOLOGIN;
"@ | Out-Null
Admin 'postgres' @('-c', "CREATE DATABASE $src") | Out-Null

Write-Host '== migrations (recorded in a Flyway-shaped history, as Flyway would)'
Admin $src @('-c', 'CREATE TABLE public.flyway_schema_history (installed_rank int PRIMARY KEY, version varchar(50), description varchar(200) NOT NULL, type varchar(20) NOT NULL, script varchar(1000) NOT NULL, checksum int, installed_by varchar(100) NOT NULL, installed_on timestamp NOT NULL DEFAULT now(), execution_time int NOT NULL, success boolean NOT NULL)') | Out-Null
$files = Get-ChildItem -LiteralPath $migrations -Filter 'V*__*.sql' | Sort-Object { [int]($_.Name -replace '^V([0-9]+)__.*$', '$1') }
$rank = 0
foreach ($f in $files) {
    $rank++
    Admin $src @('-f', $f.FullName) | Out-Null
    $v = $f.Name -replace '^V([0-9]+)__.*$', '$1'
    Admin $src @('-c', "INSERT INTO public.flyway_schema_history VALUES ($rank, '$v', 'drill', 'SQL', '$($f.Name)', NULL, 'drill', now(), 0, true)") | Out-Null
}
Write-Host "   $rank migrations"

Write-Host '== TEST-ONLY data: 2000 savings accounts, 800 loans, audit trail'
$seed = (Get-Content -Raw -LiteralPath $seedFile).Replace('{T}', $T).Replace('{NS}', '2000').Replace('{NL}', '800')
AdminSql $src $seed | Out-Null
AdminSql $src @"
SELECT set_config('app.tenant_id', '$T', false);
INSERT INTO audit.staff_action (tenant_id, chain_no, occurred_at, actor, roles, method, route, path, status, duration_ms,
                                request_id, prev_hash, hash)
SELECT '$T', 0, timestamptz '2026-11-28 09:00:00+03' + g * interval '1 minute', 'drill:teller-' || (g % 4), 'TELLER', 'POST',
       '/api/v1/teller/deposits', '/api/v1/teller/deposits', 200, 12, 'drill-' || g, '', ''
  FROM generate_series(1, 50) g;
GRANT USAGE ON SCHEMA ledger TO mfi_drill_reader;
"@ | Out-Null
Write-Host ('   source: ' + (Admin $src @('-c', "SELECT (SELECT count(*) FROM ledger.journal_line) || ' journal lines, ' || pg_size_pretty(pg_database_size(current_database()))")))

Write-Host '== throwaway encryption key (TEST-ONLY)'
$gpgHome = Join-Path $work 'gnupg'
New-Item -ItemType Directory -Path $gpgHome | Out-Null
# Git for Windows' gpg (an MSYS program) takes C:\... as a relative folder; give it its own form of the path.
# Gpg4win, used on servers, takes Windows paths as they are.
$cygpath = Join-Path (Split-Path -Parent $env:MFI_GPG_EXE) 'cygpath.exe'
$env:GNUPGHOME = if (Test-Path $cygpath) { (Invoke-MfiNative $cygpath @('-u', $gpgHome)).StdOut.Trim() } else { $gpgHome }
# a parameter file: Windows PowerShell 5.1 drops empty arguments, so no --passphrase ''
$keySpec = Join-Path $work 'key.txt'
[System.IO.File]::WriteAllText($keySpec, "%no-protection`nKey-Type: RSA`nKey-Length: 3072`nSubkey-Type: RSA`nSubkey-Length: 3072`nSubkey-Usage: encrypt`nName-Real: MFI drill TEST-ONLY`nName-Email: drill@technopick.invalid`nExpire-Date: 0`n%commit`n", $utf8)
Start-MfiGpgHelpers $env:MFI_GPG_EXE $env:GNUPGHOME
$r = Invoke-MfiNative $env:MFI_GPG_EXE @('--batch', '--quiet', '--gen-key', $keySpec)
Check ($r.Code -eq 0) "throwaway key generated $(if ($r.Code -ne 0) { $r.Output })"

Write-Host '== backup as mfi_backup (BYPASSRLS + pg_read_all_data only)'
$backups = Join-Path $work 'backups'
New-Item -ItemType Directory -Path $backups | Out-Null
$metrics = Join-Path $work 'mfi_backup.prom'
$saved = @{ PGUSER = $env:PGUSER; PGPASSWORD = $env:PGPASSWORD }
$env:PGUSER = 'mfi_backup'; $env:PGPASSWORD = $backupPw; $env:PGDATABASE = $src
$env:MFI_BACKUP_DIR = $backups; $env:MFI_BACKUP_GPG_RECIPIENT = 'drill@technopick.invalid'; $env:MFI_BACKUP_GPG_HOME = $env:GNUPGHOME
$env:MFI_BACKUP_METRICS_FILE = $metrics
$r = Invoke-Step 'Backup-MfiDatabase.ps1'
$env:PGUSER = $saved.PGUSER; $env:PGPASSWORD = $saved.PGPASSWORD
foreach ($n in @('PGDATABASE', 'MFI_BACKUP_DIR', 'MFI_BACKUP_GPG_RECIPIENT', 'MFI_BACKUP_GPG_HOME', 'MFI_BACKUP_METRICS_FILE')) { Remove-Item "Env:\$n" }
Check ($r.Code -eq 0) 'backup taken as mfi_backup'
$B = @(Get-ChildItem -LiteralPath $backups -Directory -Filter 'mfi-*')[0].FullName
$prom = if (Test-Path $metrics) { Get-Content -Raw $metrics } else { '' }
Check ($prom -match ('(?m)^mfi_backup_last_success_timestamp_seconds\{database="' + $src + '"\} [0-9]{10}$')) 'success reported for monitoring (windows_exporter textfile format)'
Check ((Test-Path "$B\mfi.dump.gpg") -and -not (Test-Path "$B\mfi.dump")) 'the dump is stored encrypted only'
Check (-not (Test-Path "$backups\*.incomplete")) 'no incomplete folder left'
Get-Content "$B\manifest.txt" | ForEach-Object { Write-Host "   $_" }
Check (((Get-Content -Raw "$B\SHA256SUMS") -notmatch "`r") -and ((Get-Content -Raw "$B\fingerprint.txt") -notmatch "`r")) 'checksums and fingerprint written with Linux line endings'

Write-Host '== a role that exists only in the backup is recreated on restore'
Admin $src @('-c', 'REVOKE USAGE ON SCHEMA ledger FROM mfi_drill_reader') | Out-Null
Admin 'postgres' @('-c', 'DROP ROLE mfi_drill_reader') | Out-Null

Write-Host '== restore into a new database'
$r = Invoke-Step 'Restore-MfiBackup.ps1' @('-Backup', $B, '-Database', $dst)
Check ($r.Code -eq 0 -and $r.Output -match 'RESULT: restore verified') 'restore verified'
Check ((Admin $dst @('-c', "SELECT has_schema_privilege('mfi_drill_reader', 'ledger', 'USAGE')")) -eq 't') 'missing role recreated with its grants'

Write-Host '== the source, still unchanged, matches the backup'
$r = Invoke-Step 'Restore-MfiBackup.ps1' @('-Backup', $B, '-Database', $src, '-VerifyOnly')
Check ($r.Code -eq 0) 'source matches its backup'

Write-Host '== never over an existing database'
$r = Invoke-Step 'Restore-MfiBackup.ps1' @('-Backup', $B, '-Database', $dst)
Check ($r.Code -ne 0 -and $r.Output -match 'already exists') "refused to restore over $dst"

Write-Host '== a changed byte in the backup is caught'
Copy-Item -LiteralPath $B -Destination (Join-Path $work 'damaged') -Recurse
$fs = [System.IO.File]::Open((Join-Path $work 'damaged\mfi.dump.gpg'), 'Open', 'ReadWrite')
$fs.Position = 4000; $old = $fs.ReadByte(); $fs.Position = 4000; $fs.WriteByte(255 - $old); $fs.Close()   # inverted: always a change
$r = Invoke-Step 'Restore-MfiBackup.ps1' @('-Backup', (Join-Path $work 'damaged'), '-Database', $dst2)
Check ($r.Code -ne 0 -and $r.Output -match 'checksums do not match') 'damaged backup refused before restoring'

Write-Host '== silent changes after restore are caught (TEST-ONLY tampering, triggers bypassed as superuser)'
AdminSql $dst @"
SET session_replication_role = replica;
UPDATE ledger.journal_line SET narrative = 'changed' WHERE (tenant_id, entry_id, line_no) =
  (SELECT tenant_id, entry_id, line_no FROM ledger.journal_line ORDER BY entry_id, line_no LIMIT 1);
"@ | Out-Null
$r = Invoke-Step 'Restore-MfiBackup.ps1' @('-Backup', $B, '-Database', $dst, '-VerifyOnly')
Check ($r.Code -ne 0 -and $r.Output -match 'FAIL fingerprint' -and $r.Output -match 'digest\|ledger\.journal_line') 'a changed narrative (totals unchanged) is caught by the row digest'
AdminSql $dst @"
SET session_replication_role = replica;
UPDATE audit.staff_action SET actor = 'someone-else' WHERE chain_no = 7;
"@ | Out-Null
$r = Invoke-Step 'Restore-MfiBackup.ps1' @('-Backup', $B, '-Database', $dst, '-VerifyOnly')
Check ($r.Output -match 'FAIL audit chain TEST-PERF: broken at link 7') 'a changed audit row is caught by the chain check'

Write-Host '== the nightly task, run as SYSTEM'
$env:MFI_HOME = Join-Path $work 'mfi-home'
foreach ($d in @('', 'config', 'logs')) { New-Item -ItemType Directory -Path (Join-Path $env:MFI_HOME $d) -Force | Out-Null }
[System.IO.File]::WriteAllText((Join-Path $env:MFI_HOME 'config\backup.pgpass'), "localhost:5432:${src}:mfi_backup:$backupPw`n", $utf8)
# the password file itself, read by libpq as this user before the task reads it as SYSTEM
$savedPw = $env:PGPASSWORD
Remove-Item Env:\PGPASSWORD
$env:PGPASSFILE = Join-Path $env:MFI_HOME 'config\backup.pgpass'
$r = Invoke-MfiNative $psqlExe @('-X', '-A', '-t', '-w', '-h', 'localhost', '-p', '5432', '-U', 'mfi_backup', '-d', $src, '-c', 'SELECT current_user')
Check ($r.Code -eq 0 -and $r.StdOut.Trim() -eq 'mfi_backup') "the password file lets mfi_backup in ($($r.Output.Trim()))"
Remove-Item Env:\PGPASSFILE
$env:PGPASSWORD = $savedPw
$taskDir = Join-Path $work 'task-backups'
$taskMetrics = Join-Path $work 'task.prom'
$r = Invoke-Step 'Register-MfiBackupTask.ps1' @('-BackupDir', $taskDir, '-At', '03:00', '-KeepDays', '7', '-PgBin', $env:PGBIN,
        '-Database', $src, '-MetricsFile', $taskMetrics, '-ScriptPath', (Join-Path $P 'Backup-MfiDatabase.ps1'))
Check ($r.Code -eq 0) 'nightly backup task registered'
$who = @((Get-Acl (Join-Path $env:MFI_HOME 'config\backup.pgpass')).Access | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
Check ((Compare-Object $who @('BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM')) -eq $null) "the backup password file is readable by Administrators and SYSTEM only ($($who -join ', '))"
$task = Get-ScheduledTask -TaskPath '\Technopick\' -TaskName 'Technopick MFI backup'
Check ($task.Principal.UserId -eq 'SYSTEM' -and @($task.Triggers).Count -eq 1) 'task runs daily as SYSTEM'
Start-ScheduledTask -TaskPath '\Technopick\' -TaskName 'Technopick MFI backup'
$waited = 0
do {
    Start-Sleep -Seconds 5; $waited += 5
    $state = (Get-ScheduledTask -TaskPath '\Technopick\' -TaskName 'Technopick MFI backup').State
} while ($state -eq 'Running' -and $waited -lt 600)
Start-Sleep -Seconds 3
$info = Get-ScheduledTaskInfo -TaskPath '\Technopick\' -TaskName 'Technopick MFI backup'
Get-ChildItem (Join-Path $env:MFI_HOME 'logs\backup') -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName | ForEach-Object { Write-Host "   task | $_" } }
$taskBackup = @(Get-ChildItem -LiteralPath $taskDir -Directory -Filter 'mfi-*' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.incomplete' })
Check ($info.LastTaskResult -eq 0 -and $taskBackup.Count -eq 1 -and (Test-Path $taskMetrics)) "the task made a backup as SYSTEM in ${waited}s (result $($info.LastTaskResult)), with its log and monitoring figures"
if ($taskBackup.Count -eq 1) {
    $r = Invoke-Step 'Restore-MfiBackup.ps1' @('-Backup', $taskBackup[0].FullName, '-Database', $src, '-VerifyOnly')
    Check ($r.Code -eq 0) "the task's backup matches the database"
    # TEST-ONLY seed data, unencrypted: for the Linux job that restores it with mfi-restore-verify.sh
    if ($env:MFI_DRILL_EXPORT) { Copy-Item -LiteralPath $taskBackup[0].FullName -Destination $env:MFI_DRILL_EXPORT -Recurse }
}
Unregister-ScheduledTask -TaskPath '\Technopick\' -TaskName 'Technopick MFI backup' -Confirm:$false

foreach ($d in @($dst, $dst2)) { Invoke-MfiNative $psqlExe @('-X', '-q', '-d', 'postgres', '-c', "DROP DATABASE IF EXISTS $d") | Out-Null }
Stop-MfiGpgHelpers $env:MFI_GPG_EXE $env:GNUPGHOME
Write-Host ''
if ($script:failures -gt 0) { Write-Host "DRILL RESULT: $($script:failures) failure(s)"; exit 1 }
Write-Host 'DRILL RESULT: all checks passed'
