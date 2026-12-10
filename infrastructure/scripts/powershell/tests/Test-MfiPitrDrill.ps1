<#
  TEST-ONLY point-in-time recovery drill for Windows Server (ADR-0052) on a throwaway machine (a CI runner).
  Never run it on a real server: it turns WAL archiving on, restarts PostgreSQL, and damages its own test
  database on purpose.

  Builds a throwaway database from the migrations and the TEST-ONLY load-test seed, turns point-in-time
  recovery on with Enable-MfiPointInTimeRecovery.ps1, takes a base backup and an archive check through the
  scheduled tasks as SYSTEM, then: records the data's fingerprint at two moments, makes a change between
  them, has an "accident" (deletes the audit trail and some ledger lines), and restores each moment into
  its own new instance with Restore-MfiPointInTime.ps1, which must give back exactly the fingerprint of
  that moment. Then it proves damage, impossible targets and retention are handled, and that a failing
  archive shows in the monitoring figures.

  Env: PGBIN PGHOST PGUSER PGPASSWORD   administrator of the TEST PostgreSQL on this machine
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$P = Split-Path -Parent $PSScriptRoot
. (Join-Path $P 'MfiCommon.ps1')
$repo = (Resolve-Path (Join-Path $P '..\..\..')).Path
$migrations = Join-Path $repo 'services\core-banking\src\main\resources\db\migration'
$seedFile = Join-Path $repo 'services\core-banking\src\test\resources\perf\perf-seed-TEST-ONLY.sql'
$sqlDir = Join-Path $repo 'infrastructure\scripts\sql'
$T = '00000000-0000-0000-0000-0000000000c3'
$db = 'mfi'
$work = Join-Path $env:SystemDrive ('mfi-pitr-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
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
function Fingerprint {
    return @((Admin $db @('-f', (Join-Path $sqlDir 'backup-fingerprint.sql'))) -split "`r?`n" | Where-Object { $_ -ne '' })
}
function Same([string[]] $A, [string[]] $B) { return ($A.Count -eq $B.Count -and @(Compare-Object $A $B -SyncWindow 0).Count -eq 0) }
# each script in its own Windows PowerShell 5.1, output to files, at most 20 minutes (as in the backup drill)
function Invoke-Step([string] $Script, [string[]] $Arguments = @()) {
    $out = Join-Path $work ('step-' + [guid]::NewGuid().ToString('N') + '.out')
    $err = "$out.err"
    $argLine = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $P $Script)) + $Arguments |
                ForEach-Object { if ($_ -match '[\s"]' -or $_ -eq '') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $p = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argLine `
            -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $null = $p.Handle
    $finished = $p.WaitForExit(1200000)
    if (-not $finished) { $p.Kill() }
    $text = ''
    foreach ($f in @($out, $err)) {
        if (Test-Path -LiteralPath $f) {
            $fs = [System.IO.File]::Open($f, 'Open', 'Read', 'ReadWrite')
            $text += (New-Object System.IO.StreamReader($fs)).ReadToEnd()
            $fs.Close()
        }
    }
    if (-not $finished) { $text += "`nSTEP STOPPED: $Script did not finish within 20 minutes" }
    $text -split "`r?`n" | Where-Object { $_ -ne '' } | ForEach-Object { Write-Host "   | $_" }
    return [pscustomobject]@{ Code = $(if ($finished) { $p.ExitCode } else { -1 }); Output = $text }
}
function Invoke-Task([string] $Name) {
    $before = (Get-ScheduledTaskInfo -TaskPath '\Technopick\' -TaskName $Name).LastRunTime
    Start-ScheduledTask -TaskPath '\Technopick\' -TaskName $Name
    $waited = 0
    do {
        Start-Sleep -Seconds 3; $waited += 3
        $state = (Get-ScheduledTask -TaskPath '\Technopick\' -TaskName $Name).State
        $info = Get-ScheduledTaskInfo -TaskPath '\Technopick\' -TaskName $Name
    } while (($state -ne 'Ready' -or $info.LastRunTime -eq $before) -and $waited -lt 900)
    Start-Sleep -Seconds 2
    return [pscustomobject]@{ Result = (Get-ScheduledTaskInfo -TaskPath '\Technopick\' -TaskName $Name).LastTaskResult; Seconds = $waited }
}
# waits until the segment holding everything written so far is in the archive
function Wait-Archived {
    Admin $db @('-c', 'SELECT pg_current_xact_id()') | Out-Null
    $seg = Admin $db @('-c', 'SELECT pg_walfile_name(pg_switch_wal())')
    for ($i = 0; $i -lt 60; $i++) {
        if (Test-Path -LiteralPath (Join-Path $archive $seg)) { return $seg }
        Start-Sleep -Seconds 2
    }
    throw "segment $seg not archived within 120 s"
}
function Get-Bases { return ,@(Get-ChildItem -LiteralPath $bases -Directory | Where-Object { $_.Name -match '^base-[0-9]{8}T[0-9]{6}Z$' } | Sort-Object Name) }

Write-Host '== throwaway database: migrations and TEST-ONLY data (500 savings accounts, 200 loans, audit trail)'
AdminSql 'postgres' @"
DO `$`$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_app') THEN
    CREATE ROLE mfi_app LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_relay') THEN
    CREATE ROLE mfi_relay LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_backup') THEN
    CREATE ROLE mfi_backup LOGIN NOSUPERUSER BYPASSRLS NOCREATEDB NOCREATEROLE; END IF;
END `$`$;
"@ | Out-Null
Admin 'postgres' @('-c', "CREATE DATABASE $db") | Out-Null
Admin $db @('-c', 'CREATE TABLE public.flyway_schema_history (installed_rank int PRIMARY KEY, version varchar(50), description varchar(200) NOT NULL, type varchar(20) NOT NULL, script varchar(1000) NOT NULL, checksum int, installed_by varchar(100) NOT NULL, installed_on timestamp NOT NULL DEFAULT now(), execution_time int NOT NULL, success boolean NOT NULL)') | Out-Null
$rank = 0
foreach ($f in (Get-ChildItem -LiteralPath $migrations -Filter 'V*__*.sql' | Sort-Object { [int]($_.Name -replace '^V([0-9]+)__.*$', '$1') })) {
    $rank++
    Admin $db @('-f', $f.FullName) | Out-Null
    Admin $db @('-c', "INSERT INTO public.flyway_schema_history VALUES ($rank, '$($f.Name -replace '^V([0-9]+)__.*$', '$1')', 'drill', 'SQL', '$($f.Name)', NULL, 'drill', now(), 0, true)") | Out-Null
}
$seed = (Get-Content -Raw -LiteralPath $seedFile).Replace('{T}', $T).Replace('{NS}', '500').Replace('{NL}', '200')
AdminSql $db $seed | Out-Null
$auditSql = @"
SELECT set_config('app.tenant_id', '$T', false);
INSERT INTO audit.staff_action (tenant_id, chain_no, occurred_at, actor, roles, method, route, path, status, duration_ms,
                                request_id, prev_hash, hash)
SELECT '$T', 0, timestamptz '2026-11-28 09:00:00+03' + g * interval '1 minute', 'drill:teller-' || (g % 4), 'TELLER', 'POST',
       '/api/v1/teller/deposits', '/api/v1/teller/deposits', 200, 12, 'drill-' || g || '-' || '@@BATCH@@', '', ''
  FROM generate_series(1, @@N@@) g;
"@
AdminSql $db $auditSql.Replace('@@BATCH@@', 'a').Replace('@@N@@', '40') | Out-Null
Write-Host ('   ' + (Admin $db @('-c', "SELECT (SELECT count(*) FROM ledger.journal_line) || ' journal lines, ' || pg_size_pretty(pg_database_size(current_database()))")))

Write-Host '== point-in-time recovery turned on (archiving, role, password file, tasks; PostgreSQL restarted)'
$env:MFI_HOME = Join-Path $work 'mfi-home'
foreach ($d in @('', 'config', 'logs')) { New-Item -ItemType Directory -Path (Join-Path $env:MFI_HOME $d) -Force | Out-Null }
$archive = Join-Path $work 'wal-archive'
$bases = Join-Path $work 'base-backups'
$metrics = Join-Path $work 'metrics'
New-Item -ItemType Directory -Path $metrics | Out-Null
$enableArgs = @('-ArchiveDir', $archive, '-BaseBackupDir', $bases, '-At', '23:00', '-KeepBaseBackups', '2', '-ArchiveTimeoutSeconds', '60',
                '-PgBin', $env:PGBIN, '-MetricsDir', $metrics, '-ScriptDir', $P)
$r = Invoke-Step 'Enable-MfiPointInTimeRecovery.ps1' ($enableArgs + @('-RestartPostgreSql'))
Check ($r.Code -eq 0 -and $r.Output -match 'archived after') 'archiving turned on (restart included) and a first segment reached the archive'
Check ((Admin $db @('-c', "SELECT current_setting('archive_mode') || '/' || current_setting('archive_library') || '/' || current_setting('archive_timeout')")) -eq 'on/basic_archive/1min') 'archive_mode on with basic_archive, segments closed after at most a minute'
$role = Admin $db @('-c', @"
SELECT rolreplication || '/' || rolsuper || '/' || rolbypassrls || '/' || pg_has_role('mfi_basebackup', 'pg_monitor', 'MEMBER')
       || '/' || has_table_privilege('mfi_basebackup', 'ledger.journal_line', 'SELECT') || '/' || (rolpassword LIKE 'SCRAM-SHA-256`$4096:%')
  FROM pg_authid WHERE rolname = 'mfi_basebackup'
"@)
Check ($role -eq 'true/false/false/true/false/true') "mfi_basebackup: replication and pg_monitor only, no superuser, no table access, SCRAM password ($role)"
$pgpass = Join-Path $env:MFI_HOME 'config\basebackup.pgpass'
$who = @((Get-Acl $pgpass).Access | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
Check ((Compare-Object $who @('BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM')) -eq $null) "the password file is readable by Administrators and SYSTEM only ($($who -join ', '))"
$whoArchive = @((Get-Acl $archive).Access | ForEach-Object { $_.IdentityReference.Value + ':' + $_.FileSystemRights } | Sort-Object -Unique)
Check ($whoArchive.Count -le 3 -and -not ($whoArchive -match 'Users|Everyone|Authenticated')) "the archive is open to Administrators, SYSTEM and PostgreSQL's account only ($($whoArchive -join ', '))"
Check (-not ((Get-Content -Raw (Join-Path $env:MFI_HOME 'config\basebackup.env')) -match 'PGPASSWORD')) 'the settings file holds no password'
$tasks = @(Get-ScheduledTask -TaskPath '\Technopick\' | Where-Object { $_.TaskName -in @('Technopick MFI base backup', 'Technopick MFI WAL archive check') -and $_.Principal.UserId -eq 'SYSTEM' })
$rep = (Get-ScheduledTask -TaskPath '\Technopick\' -TaskName 'Technopick MFI WAL archive check').Triggers[0].Repetition.Interval
Check ($tasks.Count -eq 2 -and $rep -eq 'PT5M') "base backup task (daily) and archive check task (every 5 minutes, $rep) run as SYSTEM"
$r = Invoke-Step 'Enable-MfiPointInTimeRecovery.ps1' $enableArgs
Check ($r.Code -eq 0 -and $r.Output -notmatch 'restarting') 'running it again changes nothing that needs a restart'

Write-Host '== base backup and archive check, through the scheduled tasks as SYSTEM'
$t = Invoke-Task 'Technopick MFI base backup'
Get-ChildItem (Join-Path $env:MFI_HOME 'logs\basebackup') -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName | ForEach-Object { Write-Host "   task | $_" } }
$b = Get-Bases
Check ($t.Result -eq 0 -and $b.Count -eq 1 -and (Read-MfiBaseInfo $b[0].FullName)['verified'] -eq 'pg_verifybackup') "a verified base backup made as SYSTEM in $($t.Seconds)s (result $($t.Result))"
$prom = Get-Content -Raw (Join-Path $metrics 'mfi_basebackup.prom') -ErrorAction SilentlyContinue
Check ($prom -match '(?m)^mfi_basebackup_last_success_timestamp_seconds [0-9]{10}$' -and $prom -match '(?m)^mfi_pitr_earliest_restore_timestamp_seconds [0-9]{10}$') 'base backup and earliest restorable time reported for monitoring'
$t = Invoke-Task 'Technopick MFI WAL archive check'
$prom = Get-Content -Raw (Join-Path $metrics 'mfi_wal_archive.prom') -ErrorAction SilentlyContinue
Check ($t.Result -eq 0 -and $prom -match '(?m)^mfi_wal_archive_up 1$' -and $prom -match '(?m)^mfi_wal_archive_enabled 1$' -and $prom -match '(?m)^mfi_wal_archive_last_failure_timestamp_seconds 0$') 'archive check as SYSTEM: up, on, never failed'

Write-Host '== two moments and an accident'
# the server's clock, in UTC with its offset written out
$nowSql = "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00:00'"
Start-Sleep -Seconds 2
$F1 = Fingerprint
$T1 = Admin $db @('-c', $nowSql)
$L1 = Admin $db @('-c', 'SELECT pg_walfile_name(pg_current_wal_insert_lsn()) || ''|'' || (pg_walfile_name_offset(pg_current_wal_insert_lsn())).file_offset')
Start-Sleep -Seconds 2
AdminSql $db $auditSql.Replace('@@BATCH@@', 'b').Replace('@@N@@', '25') | Out-Null
Start-Sleep -Seconds 2
$F2 = Fingerprint
$T2 = Admin $db @('-c', $nowSql)
Start-Sleep -Seconds 2
AdminSql $db @"
SET session_replication_role = replica;   -- TEST-ONLY: an administrator's mistake, past the database's own rules
DELETE FROM audit.staff_action;
DELETE FROM ledger.journal_line WHERE entry_id IN (SELECT entry_id FROM ledger.journal_line ORDER BY entry_id LIMIT 30);
"@ | Out-Null
$broken = (Admin $db @('-f', (Join-Path $sqlDir 'restore-checks.sql'))) -split "`r?`n" | Where-Object { $_ -like 'FAIL*' }
Check (@($broken).Count -ge 1 -and -not (Same $F2 (Fingerprint))) "the accident broke the live database ($(@($broken).Count) check(s) fail)"
Write-Host "   T1 $T1 (fingerprint $($F1.Count) lines); T2 $T2, 25 audit rows later; then the accident"
$seg = Wait-Archived
Write-Host "   archived up to $seg"

Write-Host '== restore to T2: just before the accident'
$fp2 = Join-Path $work 'restored-T2.txt'
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $archive, '-TargetTime', $T2,
        '-DataDir', (Join-Path $work 'r2'), '-Port', '5441', '-Database', $db, '-FingerprintFile', $fp2, '-Stop')
$got2 = @(Get-Content -LiteralPath $fp2 -ErrorAction SilentlyContinue | Where-Object { $_ -ne '' })
Check ($r.Code -eq 0 -and $r.Output -match 'RESULT: point-in-time restore verified') 'restored to T2: opened, migrations, balanced entries and audit chains verified'
Check (Same $F2 $got2) "restored to T2: fingerprint identical to T2's ($($got2.Count) lines): the accident is undone"

Write-Host '== restore to T1: before the 25 later audit rows'
$fp1 = Join-Path $work 'restored-T1.txt'
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $archive, '-TargetTime', $T1,
        '-DataDir', (Join-Path $work 'r1'), '-Port', '5442', '-Database', $db, '-FingerprintFile', $fp1, '-Stop')
$got1 = @(Get-Content -LiteralPath $fp1 -ErrorAction SilentlyContinue | Where-Object { $_ -ne '' })
Check ($r.Code -eq 0 -and (Same $F1 $got1) -and -not (Same $F1 $F2)) "restored to T1: fingerprint identical to T1's, not T2's"
Check (-not (Test-Path (Join-Path $archive '00000002.history'))) 'the restored instances wrote nothing into the archive'

Write-Host '== refused or caught'
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $archive, '-TargetTime', $T2, '-DataDir', (Join-Path $work 'r2'), '-Port', '5443')
Check ($r.Code -ne 0 -and $r.Output -match 'already exists') 'never into an existing folder'
$early = ([DateTimeOffset]::Parse((Read-MfiBaseInfo (Get-Bases)[0].FullName)['finished_at_utc'], [System.Globalization.CultureInfo]::InvariantCulture)).AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ssK')
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $archive, '-TargetTime', $early, '-DataDir', (Join-Path $work 'r-early'), '-Port', '5443')
Check ($r.Code -ne 0 -and $r.Output -match 'before the earliest time') 'a time before the oldest base backup is refused, naming the earliest possible'
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $archive, '-TargetTime', '2026-12-10 14:05:00', '-DataDir', (Join-Path $work 'r-nozone'), '-Port', '5443')
Check ($r.Code -ne 0 -and $r.Output -match 'UTC offset') 'a time without its UTC offset is refused'
$segName, $offset = $L1.Split('|')
$shortArchive = Join-Path $work 'short-archive'
New-Item -ItemType Directory -Path $shortArchive | Out-Null
Get-ChildItem -LiteralPath $archive -File | Where-Object { $_.Name -like '*.history' -or ($_.Name -match '^[0-9A-F]{24}$' -and $_.Name.Substring(8) -lt $segName.Substring(8)) } |
    ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $shortArchive }
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $shortArchive, '-TargetTime', $T2, '-DataDir', (Join-Path $work 'r-short'), '-Port', '5443')
Check ($r.Code -ne 0 -and $r.Output -match 'did not open') "a time beyond the archived WAL (from $segName on missing) stops with an error, not at an earlier moment"

$damagedBases = Join-Path $work 'damaged-bases'
New-Item -ItemType Directory -Path $damagedBases | Out-Null
$first = (Get-Bases)[0]
Copy-Item -LiteralPath $first.FullName -Destination $damagedBases -Recurse
$victim = Get-ChildItem -LiteralPath (Join-Path $damagedBases "$($first.Name)\base") -Recurse -File | Sort-Object Length -Descending | Select-Object -First 1
$fs = [System.IO.File]::Open($victim.FullName, 'Open', 'ReadWrite'); $fs.Position = 100; $o = $fs.ReadByte(); $fs.Position = 100; $fs.WriteByte(255 - $o); $fs.Close()
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $damagedBases, '-ArchiveDir', $archive, '-TargetTime', $T2, '-DataDir', (Join-Path $work 'r-badbase'), '-Port', '5443')
Check ($r.Code -ne 0 -and $r.Output -match 'does not match its manifest') 'a changed byte in a base backup is refused before anything starts'

$damagedArchive = Join-Path $work 'damaged-archive'
Copy-Item -LiteralPath $archive -Destination $damagedArchive -Recurse
$fs = [System.IO.File]::Open((Join-Path $damagedArchive $segName), 'Open', 'ReadWrite'); $fs.Position = [long]$offset + 200; $o = $fs.ReadByte(); $fs.Position = [long]$offset + 200; $fs.WriteByte(255 - $o); $fs.Close()
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $damagedArchive, '-TargetTime', $T2, '-DataDir', (Join-Path $work 'r-badwal'), '-Port', '5443')
Check ($r.Code -ne 0 -and $r.Output -match 'did not open') "a changed byte in archived WAL ($segName) stops the restore with an error, not at an earlier moment"

Write-Host '== failing archiving shows in the monitoring figures'
$locked = Join-Path $work 'locked-archive'
New-Item -ItemType Directory -Path $locked | Out-Null
$svcAccount = (Get-Acl $archive).Access | Where-Object { $_.IdentityReference.Value -notin @('BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM') } | Select-Object -First 1
$denyWho = if ($svcAccount) { $svcAccount.IdentityReference.Value } else { 'NT AUTHORITY\SYSTEM' }
$acl = Get-Acl $locked
$acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($denyWho, 'Write', 'ContainerInherit,ObjectInherit', 'None', 'Deny')))
Set-Acl -LiteralPath $locked -AclObject $acl
Admin 'postgres' @('-c', "LOAD 'basic_archive'", '-c', "ALTER SYSTEM SET basic_archive.archive_directory = '$($locked.Replace('\', '/'))'", '-c', 'SELECT pg_reload_conf()') | Out-Null
Admin $db @('-c', 'SELECT pg_current_xact_id()') | Out-Null
Admin $db @('-c', 'SELECT pg_switch_wal()') | Out-Null
Start-Sleep -Seconds 8
$t = Invoke-Task 'Technopick MFI WAL archive check'
$prom = Get-Content -Raw (Join-Path $metrics 'mfi_wal_archive.prom')
$okTime = if ($prom -match '(?m)^mfi_wal_archive_last_success_timestamp_seconds ([0-9]+)$') { [long]$Matches[1] } else { 0 }
$badTime = if ($prom -match '(?m)^mfi_wal_archive_last_failure_timestamp_seconds ([0-9]+)$') { [long]$Matches[1] } else { 0 }
Check ($t.Result -ne 0 -and $badTime -gt $okTime -and $prom -match '(?m)^mfi_wal_archive_ready_segments [1-9]') "an archive PostgreSQL cannot write to shows as failing, with segments waiting (task result $($t.Result))"
Admin 'postgres' @('-c', "LOAD 'basic_archive'", '-c', "ALTER SYSTEM SET basic_archive.archive_directory = '$($archive.Replace('\', '/'))'", '-c', 'SELECT pg_reload_conf()') | Out-Null
Start-Sleep -Seconds 2
$seg = Wait-Archived
$t = Invoke-Task 'Technopick MFI WAL archive check'
$prom = Get-Content -Raw (Join-Path $metrics 'mfi_wal_archive.prom')
$okTime = if ($prom -match '(?m)^mfi_wal_archive_last_success_timestamp_seconds ([0-9]+)$') { [long]$Matches[1] } else { 0 }
Check ($t.Result -eq 0 -and $okTime -gt $badTime -and $prom -match '(?m)^mfi_wal_archive_ready_segments 0$') 'put back, the waiting segments are archived and the check is clean again'

Write-Host '== retention: two base backups kept, and only the WAL they need'
foreach ($i in 1..2) { Start-Sleep -Seconds 2; $t = Invoke-Task 'Technopick MFI base backup'; if ($t.Result -ne 0) { Fail "base backup run $i failed ($($t.Result))" } }
$b = Get-Bases
$oldestStart = (Read-MfiBaseInfo $b[0].FullName)['start_wal']
$olderWal = @(Get-ChildItem -LiteralPath $archive -File | Where-Object { $_.Name -match '^[0-9A-F]{24}$' -and $_.Name.Substring(8) -lt $oldestStart.Substring(8) })
Check ($b.Count -eq 2 -and $b[0].Name -ne $first.Name -and $olderWal.Count -eq 0) "after three base backups two are kept, and no archived WAL older than $oldestStart is left"
$r = Invoke-Step 'Restore-MfiPointInTime.ps1' @('-BaseBackupDir', $bases, '-ArchiveDir', $archive, '-TargetTime', $T2, '-DataDir', (Join-Path $work 'r-gone'), '-Port', '5443')
Check ($r.Code -ne 0 -and $r.Output -match 'before the earliest time') 'T2 is now older than what is kept, and the restore says so'

foreach ($n in @('Technopick MFI base backup', 'Technopick MFI WAL archive check')) { Unregister-ScheduledTask -TaskPath '\Technopick\' -TaskName $n -Confirm:$false }
Write-Host ''
if ($script:failures -gt 0) { Write-Host "DRILL RESULT: $($script:failures) failure(s)"; exit 1 }
Write-Host 'DRILL RESULT: all checks passed'
