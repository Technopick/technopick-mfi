<#
.SYNOPSIS
  Logical backup of the core banking database on Windows (ADR-0051, runbook docs/operations/runbooks/
  windows-server.md). The same backup folder as mfi-backup.sh on Linux, so either system restores it.

.DESCRIPTION
  Writes one folder per backup:
    roles.sql          role definitions, without passwords (passwords live in the secret store)
    mfi.dump           pg_dump custom format (or mfi.dump.gpg when encrypted)
    fingerprint.txt    row counts, ledger totals, account balances, audit chain heads and per-table row
                       digests, read in the SAME snapshot as the dump
    manifest.txt       when, from where, sizes, tool versions
    SHA256SUMS         checksums of the files above (sha256sum format)
  A failed backup leaves its folder named *.incomplete and exits non-zero.

.PARAMETER SettingsFile
  NAME=value lines setting the variables below (the scheduled task passes config\backup.env).

.NOTES
  Env: PGHOST, PGPORT, PGUSER, PGPASSWORD or PGPASSFILE   connection (role mfi_backup: BYPASSRLS and
                                                          pg_read_all_data; never mfi_app)
       PGDATABASE                  database (default mfi)
       MFI_PG_BIN                  PostgreSQL bin folder (default C:\Program Files\PostgreSQL\17\bin)
       MFI_BACKUP_DIR              where backup folders go (required)
       MFI_BACKUP_GPG_RECIPIENT    optional: encrypt the dump to this public key
       MFI_GPG_EXE, MFI_BACKUP_GPG_HOME   optional: gpg.exe to use and its key folder (public key only)
       MFI_BACKUP_KEEP_DAYS        optional: remove complete backup folders older than this many days
       MFI_BACKUP_METRICS_FILE     optional: .prom file for windows_exporter's textfile collector
                                   (alert MfiBackupMissing)
       MFI_BACKUP_LOG_DIR          optional: write a log of the run there
#>
[CmdletBinding()]
param([string] $SettingsFile = '')
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')

if ($SettingsFile) {
    $settings = Read-MfiEnvFile $SettingsFile
    foreach ($k in $settings.Keys) { Set-Item -Path "Env:\$k" -Value ([string]$settings[$k]) }
    # the settings' password file wins over any password the machine's environment happens to carry
    if ($settings.Contains('PGPASSFILE') -and -not $settings.Contains('PGPASSWORD') -and $env:PGPASSWORD) { Remove-Item Env:\PGPASSWORD }
}
$transcript = $false
if ($env:MFI_BACKUP_LOG_DIR) {
    if (-not (Test-Path -LiteralPath $env:MFI_BACKUP_LOG_DIR)) { New-Item -ItemType Directory -Path $env:MFI_BACKUP_LOG_DIR | Out-Null }
    Start-Transcript -LiteralPath (Join-Path $env:MFI_BACKUP_LOG_DIR ('backup-' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd') + '.log')) -Append | Out-Null
    $transcript = $true
}
try {
    $db = if ($env:PGDATABASE) { $env:PGDATABASE } else { 'mfi' }
    if (-not $env:MFI_BACKUP_DIR) { throw 'set MFI_BACKUP_DIR to the folder backups are written to' }
    $bin = if ($env:MFI_PG_BIN) { $env:MFI_PG_BIN } else { 'C:\Program Files\PostgreSQL\17\bin' }
    $psqlExe = Join-Path $bin 'psql.exe'
    foreach ($t in @('psql.exe', 'pg_dump.exe', 'pg_dumpall.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $bin $t))) { throw "$t not found in $bin (set MFI_PG_BIN)" }
    }
    $env:PGCLIENTENCODING = 'UTF8'
    $sql = Join-Path $PSScriptRoot '..\sql'
    $utf8 = New-Object System.Text.UTF8Encoding($false)

    $started = [DateTimeOffset]::UtcNow
    $stamp = $started.ToString('yyyyMMddTHHmmssZ')
    $name = "mfi-$db-$stamp"
    $work = Join-Path $env:MFI_BACKUP_DIR "$name.incomplete"
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    Write-MfiLog "backup of $db on $(if ($env:PGHOST) { $env:PGHOST } else { 'localhost' }) into $($env:MFI_BACKUP_DIR)\$name"

    $passNote = if ($env:PGPASSWORD) { 'password from the environment' } elseif ($env:PGPASSFILE) {
        "password file $($env:PGPASSFILE)$(if (-not (Test-Path -LiteralPath $env:PGPASSFILE)) { ' (MISSING)' })" } else { 'default password file' }
    Write-MfiLog "connecting as $(if ($env:PGUSER) { $env:PGUSER } else { $env:USERNAME }), $passNote"
    Write-MfiLog 'roles (no passwords)'
    $r = Invoke-MfiNative (Join-Path $bin 'pg_dumpall.exe') @('--roles-only', '--no-role-passwords', '-l', $db, '-f', (Join-Path $work 'roles.sql'))
    if ($r.Code -ne 0) { throw "pg_dumpall: $($r.Output)" }
    # LF line endings, as on Linux, so mfi-restore-verify.sh finds the roles in a Windows backup too
    $rolesFile = Join-Path $work 'roles.sql'
    [System.IO.File]::WriteAllText($rolesFile, ([System.IO.File]::ReadAllText($rolesFile) -replace "`r`n", "`n"), $utf8)

    # One read-only transaction holds the snapshot: the fingerprint is read in it, and pg_dump is given the
    # same snapshot, so both describe exactly the same data even while the system runs.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psqlExe
    $psi.Arguments = "-X -q -A -t -v ON_ERROR_STOP=1 -d `"$db`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psql = [System.Diagnostics.Process]::Start($psi)
    function Send([string] $Line) { $psql.StandardInput.WriteLine($Line); $psql.StandardInput.Flush() }
    function Read-UntilMarker {
        $lines = New-Object System.Collections.Generic.List[string]
        while ($true) {
            $read = $psql.StandardOutput.ReadLineAsync()
            if (-not $read.Wait(300000)) { throw 'psql gave no answer within 5 minutes' }
            $line = $read.Result
            if ($null -eq $line) { throw 'psql ended before answering (see the error above)' }
            if ($line -eq '--marker--') { return ,$lines }
            $lines.Add($line)
        }
    }
    try {
        Send 'BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;'
        Send 'SELECT pg_export_snapshot();'
        Send "SELECT '--marker--';"
        $answer = Read-UntilMarker
        $snapshot = if ($answer.Count -gt 0) { $answer[$answer.Count - 1] } else { '' }
        if ($snapshot -notmatch '^[0-9A-F-]+$') { throw "could not export a snapshot: $snapshot" }
        Write-MfiLog "snapshot $snapshot"

        Write-MfiLog 'fingerprint'
        Send ("\i '" + ((Join-Path $sql 'backup-fingerprint.sql') -replace '\\', '/') + "'")
        Send "SELECT '--marker--';"
        $fingerprint = Read-UntilMarker
        # LF line endings, as on Linux: a backup's fingerprint is the same whichever system took it
        [System.IO.File]::WriteAllText((Join-Path $work 'fingerprint.txt'), (($fingerprint -join "`n") + "`n"), $utf8)
        Write-MfiLog "  $($fingerprint.Count) lines"

        Write-MfiLog 'dump'
        $r = Invoke-MfiNative (Join-Path $bin 'pg_dump.exe') @('--format=custom', '--compress=6', "--snapshot=$snapshot", '--no-sync',
                                                                '-d', $db, '-f', (Join-Path $work 'mfi.dump'))
        if ($r.Code -ne 0) { throw "pg_dump: $($r.Output)" }
        Send 'COMMIT;'
        Send '\q'
        $psql.WaitForExit(30000) | Out-Null
    } finally {
        if (-not $psql.HasExited) { $psql.Kill() }
    }

    $encrypted = $false
    if ($env:MFI_BACKUP_GPG_RECIPIENT) {
        $gpg = if ($env:MFI_GPG_EXE) { $env:MFI_GPG_EXE } else { 'gpg.exe' }
        Write-MfiLog "encrypting the dump to $($env:MFI_BACKUP_GPG_RECIPIENT)"
        $a = @('--batch', '--yes', '--trust-model', 'always')
        if ($env:MFI_BACKUP_GPG_HOME) { $a += @('--homedir', $env:MFI_BACKUP_GPG_HOME) }
        $a += @('--recipient', $env:MFI_BACKUP_GPG_RECIPIENT, '--output', (Join-Path $work 'mfi.dump.gpg'), '--encrypt', (Join-Path $work 'mfi.dump'))
        $gpgHome = if ($env:MFI_BACKUP_GPG_HOME) { $env:MFI_BACKUP_GPG_HOME } else { '' }
        if (Test-Path -LiteralPath $gpg) { Start-MfiGpgHelpers $gpg $gpgHome }
        try {
            $r = Invoke-MfiNative $gpg $a
        } finally {
            if (Test-Path -LiteralPath $gpg) { Stop-MfiGpgHelpers $gpg $gpgHome }
        }
        if ($r.Code -ne 0) { throw "gpg: $($r.Output)" }
        Remove-Item -LiteralPath (Join-Path $work 'mfi.dump')
        $encrypted = $true
    }

    $schema = ''
    foreach ($l in $fingerprint) { if ($l -like 'flyway|version|*') { $schema = $l.Split('|')[2] } }
    $server = (Invoke-MfiNative $psqlExe @('-X', '-A', '-t', '-d', $db, '-c', 'SHOW server_version')).StdOut.Trim()
    $manifest = @("database=$db", "host=$(if ($env:PGHOST) { $env:PGHOST } else { 'local' })", "taken_at_utc=$stamp", "snapshot=$snapshot",
                  "pg_dump=$((Invoke-MfiNative (Join-Path $bin 'pg_dump.exe') @('--version')).Output.Trim())", "server=$server",
                  "schema_version=$schema", "encrypted=$(if ($encrypted) { 'yes' } else { 'no' })", "taken_on=windows")
    foreach ($f in @(Get-ChildItem -LiteralPath $work -File | Where-Object { $_.Name -eq 'roles.sql' -or $_.Name -like 'mfi.dump*' } | Sort-Object Name)) {
        $manifest += "size $($f.Name)=$($f.Length)"
    }
    [System.IO.File]::WriteAllText((Join-Path $work 'manifest.txt'), (($manifest -join "`n") + "`n"), $utf8)

    $sums = foreach ($f in @('roles.sql') + @(Get-ChildItem -LiteralPath $work -File -Filter 'mfi.dump*' | ForEach-Object { $_.Name }) + @('fingerprint.txt', 'manifest.txt')) {
        (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $work $f)).Hash.ToLowerInvariant() + '  ' + $f
    }
    [System.IO.File]::WriteAllText((Join-Path $work 'SHA256SUMS'), (($sums -join "`n") + "`n"), $utf8)
    Rename-Item -LiteralPath $work -NewName $name
    $final = Join-Path $env:MFI_BACKUP_DIR $name
    $took = [int]([DateTimeOffset]::UtcNow - $started).TotalSeconds
    Write-MfiLog "done in $took s: $final"

    if ($env:MFI_BACKUP_METRICS_FILE) {
        $bytes = (Get-ChildItem -LiteralPath $final -File | Measure-Object -Property Length -Sum).Sum
        $prom = @(
            '# HELP mfi_backup_last_success_timestamp_seconds When the last backup that completed was taken.',
            '# TYPE mfi_backup_last_success_timestamp_seconds gauge',
            "mfi_backup_last_success_timestamp_seconds{database=`"$db`"} $($started.ToUnixTimeSeconds())",
            '# HELP mfi_backup_last_duration_seconds How long the last completed backup took.',
            '# TYPE mfi_backup_last_duration_seconds gauge',
            "mfi_backup_last_duration_seconds{database=`"$db`"} $took",
            '# HELP mfi_backup_last_size_bytes Size of the last completed backup folder.',
            '# TYPE mfi_backup_last_size_bytes gauge',
            "mfi_backup_last_size_bytes{database=`"$db`"} $bytes")
        $tmp = "$($env:MFI_BACKUP_METRICS_FILE).tmp"
        [System.IO.File]::WriteAllText($tmp, (($prom -join "`n") + "`n"), $utf8)
        Move-Item -LiteralPath $tmp -Destination $env:MFI_BACKUP_METRICS_FILE -Force
    }

    if ($env:MFI_BACKUP_KEEP_DAYS) {
        if ($env:MFI_BACKUP_KEEP_DAYS -notmatch '^[0-9]+$' -or [int]$env:MFI_BACKUP_KEEP_DAYS -lt 1) { throw 'MFI_BACKUP_KEEP_DAYS must be a whole number of days' }
        $cutoff = (Get-Date).AddDays(-[int]$env:MFI_BACKUP_KEEP_DAYS)
        # only complete folders this script named, and never the one just written
        Get-ChildItem -LiteralPath $env:MFI_BACKUP_DIR -Directory | Where-Object {
            $_.Name -match ('^mfi-' + [regex]::Escape($db) + '-[0-9]{8}T[0-9]{6}Z$') -and $_.Name -ne $name -and $_.LastWriteTime -lt $cutoff
        } | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force; Write-MfiLog "removed old backup: $($_.FullName)" }
    }
    $code = 0
} catch {
    Write-MfiLog "BACKUP FAILED: $($_.Exception.Message)"
    $code = 1
} finally {
    if ($transcript) { Stop-Transcript | Out-Null }
}
exit $code
