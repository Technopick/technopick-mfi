<#
.SYNOPSIS
  Restores a backup (made on Windows or Linux) into a NEW database and proves it is complete (ADR-0051).

.DESCRIPTION
    1. checksums of every file in the backup folder
    2. roles that do not exist yet are created (without passwords; set them from the secret store)
    3. a new, empty database is created - an existing database is never touched
    4. pg_restore of the dump (decrypted first if it is encrypted; the private key must be in gpg)
    5. the restored database's fingerprint must equal the one taken with the backup, line for line
    6. independent checks: migrations, every journal entry balanced, audit chains intact
  With -VerifyOnly: steps 1, 5 and 6 against an existing database, changing nothing.
  Prints PASS/FAIL lines; exit 0 only if everything passed.

.NOTES
  Env: PGHOST, PGPORT, PGUSER, PGPASSWORD   an administrator able to CREATE DATABASE and roles
       MFI_PG_BIN (default C:\Program Files\PostgreSQL\17\bin), MFI_GPG_EXE (default gpg.exe)

.EXAMPLE
  .\Restore-MfiBackup.ps1 -Backup E:\backups\mfi-mfi-20270104T223000Z -Database mfi_restore_test
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Backup,
    [Parameter(Mandatory)] [ValidatePattern('^[a-z][a-z0-9_]{0,62}$')] [string] $Database,
    [switch] $VerifyOnly
)
. (Join-Path $PSScriptRoot 'MfiCommon.ps1')
$bin = if ($env:MFI_PG_BIN) { $env:MFI_PG_BIN } else { 'C:\Program Files\PostgreSQL\17\bin' }
$psqlExe = Join-Path $bin 'psql.exe'
$env:PGCLIENTENCODING = 'UTF8'
$sql = Join-Path $PSScriptRoot '..\sql'
$Backup = (Get-Item -LiteralPath $Backup).FullName
$started = Get-Date
$script:failures = 0
function Pass([string] $m) { Write-Host "PASS $m" }
function Fail([string] $m) { Write-Host "FAIL $m"; $script:failures++ }
function Psql([string] $Db, [string[]] $Arguments) {
    $r = Invoke-MfiNative $psqlExe (@('-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-d', $Db) + $Arguments)
    if ($r.Code -ne 0) { throw "psql: $($r.Output)" }
    return $r.StdOut   # notices on standard error never mix into a fingerprint
}
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('mfi-restore-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    Write-MfiLog "backup $Backup -> database $Database$(if ($VerifyOnly) { ' (verify only)' })"

    # 1. checksums
    $bad = @()
    $lines = @(Get-Content -LiteralPath (Join-Path $Backup 'SHA256SUMS'))
    foreach ($line in $lines) {
        if ($line -notmatch '^([0-9a-f]{64}) [ *](.+)$') { $bad += "unreadable line: $line"; continue }
        $f = Join-Path $Backup $Matches[2]
        if (-not (Test-Path -LiteralPath $f) -or (Get-FileHash -Algorithm SHA256 -LiteralPath $f).Hash.ToLowerInvariant() -ne $Matches[1]) { $bad += $Matches[2] }
    }
    if ($bad.Count -gt 0) { Fail "checksums do not match; the backup is damaged or was changed ($($bad -join ', '))"; exit 1 }
    Pass "checksums: $($lines.Count) files"

    $exists = (Psql 'postgres' @('-c', "SELECT count(*) FROM pg_database WHERE datname = '$Database'")).Trim()
    if (-not $VerifyOnly) {
        # 3 (checked first). never restore over an existing database
        if ($exists -ne '0') { Fail "database $Database already exists; restore only into a new database"; exit 1 }

        # 2. roles that are missing (existing roles are left exactly as they are)
        $roles = Get-Content -LiteralPath (Join-Path $Backup 'roles.sql')
        $created = 0
        foreach ($l in $roles) {
            if ($l -notmatch '^CREATE ROLE ([a-z_][a-z0-9_]*);$') { continue }
            $role = $Matches[1]
            if ((Psql 'postgres' @('-c', "SELECT count(*) FROM pg_roles WHERE rolname = '$role'")).Trim() -eq '0') {
                $pattern = '^(CREATE|ALTER) ROLE ' + $role + '[ ;]|^GRANT [a-z_0-9]+ TO ' + $role + '[ ;]'
                # the restoring administrator grants the memberships: the original grantor (GRANTED BY, PostgreSQL
                # 16+) may be a superuser this server does not have
                $stmts = @($roles | Where-Object { $_ -match $pattern } | ForEach-Object { $_ -replace ' GRANTED BY [^ ;]+', '' })
                $file = Join-Path $work "role-$role.sql"
                [System.IO.File]::WriteAllText($file, (($stmts -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
                Psql 'postgres' @('-f', $file) | Out-Null
                Write-MfiLog "created role $role (no password)"
                $created++
            }
        }
        Pass "roles: $created created, others already present"

        # 4. restore
        $dump = Join-Path $Backup 'mfi.dump'
        if (Test-Path -LiteralPath (Join-Path $Backup 'mfi.dump.gpg')) {
            Write-MfiLog 'decrypting the dump'
            $gpg = if ($env:MFI_GPG_EXE) { $env:MFI_GPG_EXE } else { 'gpg.exe' }
            $dump = Join-Path $work 'mfi.dump'
            if (Test-Path -LiteralPath $gpg) { Start-MfiGpgHelpers $gpg $(if ($env:GNUPGHOME) { $env:GNUPGHOME } else { '' }) }
            $r = Invoke-MfiNative $gpg @('--batch', '--quiet', '--output', $dump, '--decrypt', (Join-Path $Backup 'mfi.dump.gpg'))
            if ($r.Code -ne 0) { Fail "could not decrypt the dump: $($r.Output)"; exit 1 }
        }
        Psql 'postgres' @('-c', "CREATE DATABASE $Database") | Out-Null
        Write-MfiLog 'restoring'
        $r = Invoke-MfiNative (Join-Path $bin 'pg_restore.exe') @('--exit-on-error', '--single-transaction', '-d', $Database, $dump)
        if ($r.Code -ne 0) { Fail "pg_restore into ${Database}: $($r.Output)"; exit 1 }
        Pass "pg_restore into $Database"
    } elseif ($exists -ne '1') {
        Fail "database $Database does not exist"; exit 1
    }

    # 5. fingerprint
    $now = @((Psql $Database @('-f', (Join-Path $sql 'backup-fingerprint.sql'))) -split "`r?`n" | Where-Object { $_ -ne '' })
    $then = @(Get-Content -LiteralPath (Join-Path $Backup 'fingerprint.txt') | Where-Object { $_ -ne '' })
    $diff = @(Compare-Object -ReferenceObject $then -DifferenceObject $now -SyncWindow 0)
    if ($diff.Count -eq 0 -and $now.Count -eq $then.Count) {
        Pass "fingerprint: $($now.Count) lines identical (rows, ledger totals, balances, audit heads, row digests)"
    } else {
        Fail "fingerprint differs from the backup's:"
        $diff | Select-Object -First 20 | ForEach-Object {
            Write-Host ('     ' + $(if ($_.SideIndicator -eq '<=') { '< ' } else { '> ' }) + $_.InputObject)
        }
    }

    # 6. independent checks
    foreach ($l in ((Psql $Database @('-f', (Join-Path $sql 'restore-checks.sql'))) -split "`r?`n")) {
        if ($l -like 'PASS*') { Write-Host $l }
        elseif ($l -like 'FAIL*') { Write-Host $l; $script:failures++ }
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-MfiLog "finished in $([int]((Get-Date) - $started).TotalSeconds) s"
if ($script:failures -gt 0) { Write-Host "RESULT: FAILED ($($script:failures))"; exit 1 }
Write-Host 'RESULT: restore verified'
exit 0
