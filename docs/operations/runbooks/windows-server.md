# Runbook: running Technopick MFI on Windows Server 2025 (ADR-0050)

One Windows Server 2025 machine runs everything: PostgreSQL 17, RabbitMQ, the two services
(core banking and the integration runtime) as Windows services, and IIS in front with TLS.
Scripts: `scripts\powershell\` in every release (and `infrastructure/scripts/powershell/`).
Configuration: `deploy\windows-server\`. Run every script from an elevated Windows PowerShell.

Any release to a server that serves real members needs approval first, and is announced to the
branches: tellers and members lose service for the minute the services restart.

Backups, restore checks and monitoring: sections below (ADR-0051).

## What is on the server
| Path (MFI_HOME = `C:\Technopick\MFI`) | What | Who can read it |
|------|------|------|
| `releases\<version>\` | each installed release | the two services, the staff site |
| `current` | junction to the active release | |
| `jre` | junction to the Java 25 runtime | |
| `config\core-banking.env`, `config\integration.env` | settings and secrets, same names as on Linux | Administrators, SYSTEM |
| `config\integration.yml` | optional lists for the integration runtime (paybills, source ranges) | + the integration service |
| `config-public\staff-web-config.json` | the staff app's public settings, served as `/config.json` | + the staff site |
| `services\<id>\` | WinSW wrapper and the service definition written at activation (holds the settings) | + that service only |
| `logs\<id>\` | `<id>.out.log` (the application), `.err.log`, `.wrapper.log` | + that service (write) |
| `release-history.log` | every activation, failure and rollback | Administrators |
| `config\backup.env`, `config\backup.pgpass` | backup settings (no secrets) and the backup role's password | Administrators, SYSTEM |
| `logs\backup\` | one log per nightly backup | Administrators, SYSTEM |
| the backup folder (for example `E:\mfi-backups`) | one folder per backup, same format as on Linux | Administrators, SYSTEM |

| Windows service | Runs as | Listens on |
|------|------|------|
| `mfi-core-banking` | `NT SERVICE\mfi-core-banking` (virtual account, no password) | 127.0.0.1:8080 |
| `mfi-integration` | `NT SERVICE\mfi-integration` | 127.0.0.1:8081 |

IIS has two sites, each with its own app pool: `mfi-staff` (staff app and `/api/` on the staff name)
and `mfi-callbacks` (only POST to the M-Pesa, USSD and SMS callback paths on the callback name).
Actuator endpoints are never published through IIS; the Default Web Site is stopped so other names
get no answer.

## First time on a server
1. Windows Server 2025 Standard, patched, joined to nothing it does not need; RDP only from the
   administrators' network; Windows Firewall on, inbound 443 (and 80 for redirects) only.
2. Install Java 25 (Eclipse Temurin JDK or JRE MSI), PostgreSQL 17 (EDB installer; listen on
   `localhost` only, `scram-sha-256` in `pg_hba.conf`), and RabbitMQ with its Erlang (vendor installers;
   delete the `guest` user, create `mfi` with a password from the secret store).
3. Create the database `mfi` and the roles `mfi_owner` (owns the schemas, runs migrations), `mfi_app`
   and `mfi_relay` (`NOSUPERUSER NOBYPASSRLS`), as on Linux; passwords from the secret store.
4. Download, and keep with the change record:
   - WinSW v2.12.0 `WinSW-x64.exe` from https://github.com/winsw/winsw/releases (the setup refuses any
     other file: its SHA-256 is pinned in `MfiCommon.ps1`);
   - URL Rewrite 2.1 (x64) from https://www.iis.net/downloads/microsoft/url-rewrite and Application
     Request Routing 3.0 (x64) from https://www.microsoft.com/download/details.aspx?id=47333 (the setup
     refuses installers without a valid Microsoft Corporation signature).
5. Prepare the host:
   ```powershell
   .\Initialize-MfiHost.ps1 -Release D:\drop\mfi-1.4.0.tar.gz -JavaHome 'C:\Program Files\Eclipse Adoptium\jdk-25...' `
      -WinSwExe D:\drop\WinSW-x64.exe -DatabaseService postgresql-x64-17 -BrokerService RabbitMQ
   ```
6. Write `config\core-banking.env` and `config\integration.env` from the `.example` files next to them,
   with secrets from the secret store (never typed into tickets or chat), and
   `config-public\staff-web-config.json` (public values only). The scripts reset the files' permissions
   at every activation.
7. Install and activate the release (below).
8. Import the two certificates (PFX from the organisation's CA, private key not exportable) into
   `Cert:\LocalMachine\My`, then:
   ```powershell
   .\Set-MfiIisSites.ps1 -StaffHostName staff.kilimo.co.ke -CallbackHostName callbacks.kilimo.co.ke `
      -IdentityProviderOrigin https://idp.kilimo.co.ke `
      -StaffCertThumbprint <thumbprint> -CallbackCertThumbprint <thumbprint> `
      -UrlRewriteMsi D:\drop\rewrite_amd64_en-US.msi -ArrMsi D:\drop\requestRouter_amd64.msi
   ```

## A release
```powershell
.\Install-MfiRelease.ps1 -Archive D:\drop\mfi-1.4.1.tar.gz   # checks .sha256 and every file; never overwrites
.\Enable-MfiRelease.ps1 -Version 1.4.1
```
Activation re-checks the files, switches `current`, writes each service's definition from the
release's template and its `.env` file, restarts core banking (which applies new database migrations,
then runs its startup checks) and waits until it is ready, then does the same for the integration
runtime. If either is not ready within 240 seconds it switches back to the previous release, restarts
both and waits again:

| Exit | Meaning |
|------|---------|
| 0 | the new release is active |
| 1 | the new release did not come up; the previous one is active again (or there was none) |
| 2 | neither came up: the services are down, act now (below) |

The reason a service did not come up is printed from `logs\<id>\`. `STARTUP_REFUSED:` lines mean a
setting is unsafe for production; fix the setting, not the check.

A changed setting in `config\*.env` takes effect at the next activation, or at once with
`.\Restart-MfiServices.ps1`, which writes the service definitions again and restarts both services,
waiting for each to be ready (exit 1 and the log lines if one is not; nothing is rolled back). Do not
restart the services from the Services console after changing a setting: they would keep the old one.

## Rolling back
```powershell
.\Undo-MfiRelease.ps1      # the release that was active before the current one
```
Database migrations are not undone: releases keep the schema usable by the release before them.

## If both services are down (exit 2)
1. Read `logs\mfi-core-banking\mfi-core-banking.out.log` and `.err.log`.
2. Check PostgreSQL and RabbitMQ are running (`Get-Service postgresql*, RabbitMQ`).
3. Fix the cause (setting, disk, database), then `Enable-MfiRelease.ps1` the release that should run.

## Backups
The database role `mfi_backup` (`LOGIN NOSUPERUSER BYPASSRLS`, `GRANT pg_read_all_data`) reads everything
and can change nothing. Its password comes from the secret store.

1. Put backups on a different drive from the database (and off the server every day, below).
2. Write `C:\Technopick\MFI\config\backup.pgpass` with one line,
   `localhost:5432:mfi:mfi_backup:<password>`, from the secret store.
3. If backups are to be encrypted (recommended): install Gpg4win, import only the backup public key
   into a key folder (for example `config\gnupg`); the private key is kept off the server by the people
   named in the key ceremony (approval needed).
4. Schedule it:
   ```powershell
   .\Register-MfiBackupTask.ps1 -BackupDir E:\mfi-backups -At 01:30 -KeepDays 30 `
      -MetricsFile 'C:\Program Files\windows_exporter\textfile_inputs\mfi_backup.prom' `
      -GpgRecipient backups@kilimo.co.ke -GpgExe 'C:\Program Files (x86)\GnuPG\bin\gpg.exe' -GpgHome C:\Technopick\MFI\config\gnupg
   Start-ScheduledTask -TaskPath \Technopick\ -TaskName 'Technopick MFI backup'    # once, to check
   ```
   The task runs as SYSTEM, one run at a time, started late if the server was off. Each run writes
   `logs\backup\backup-<date>.log`; a failed run leaves a `*.incomplete` folder and a non-zero
   "Last Run Result", and after 26 hours without success the alert `MfiBackupMissing` fires.
5. Copy each night's backup folder off the server (a file share in another building, or the agreed
   cloud store) with the organisation's tool; a backup that is only on this server is lost with it.

A backup folder from this server restores on Linux with `mfi-restore-verify.sh` too (CI proves it).

## Restoring and the monthly restore test
```powershell
$env:PGUSER = 'mfi_owner'; $env:PGPASSWORD = '<from the secret store>'   # an administrator role
.\Restore-MfiBackup.ps1 -Backup E:\mfi-backups\mfi-mfi-20270104T223000Z -Database mfi_restore_test
```
It checks every file, creates missing roles (without passwords), restores into a NEW database only,
and proves the restored data equals the backup's fingerprint (row counts, ledger totals, balances, audit
chain heads, row digests), that every journal entry balances and that the audit chains are intact.
`RESULT: restore verified` or `RESULT: FAILED (n)`. `-VerifyOnly` compares a backup with an existing
database without changing it. Run the restore test monthly into a throwaway database, record the
result, then drop that database. To go live from a restore, see the backup-and-restore runbook (the
services are pointed at the restored database by its name in `config\*.env`, then
`Restart-MfiServices.ps1`).

## Point-in-time recovery
The nightly backup can only give back last night. Point-in-time recovery (ADR-0052) can give back the
database as it was at any moment since the oldest base backup kept, for example the minute before a
mistaken change: PostgreSQL copies every completed piece of its write-ahead log (WAL, 16 MB segments)
into an archive folder, a daily base backup copies the whole server, and a restore replays the archive on
a copy of a base backup up to the chosen moment.

### Turning it on (once; needs a PostgreSQL restart, so a maintenance window and approval)
1. Choose two folders on a drive other than the database's: the WAL archive and the base backups. Size:
   the database's size for each base backup kept, plus the WAL written in that time: while anything is
   being written a 16 MB segment is closed at least every 5 minutes (up to about 4.6 GB a day from that
   alone), more under heavy load. Watch the first week's growth (`mfi_wal_archive_size_bytes`).
2. As an administrator with a PostgreSQL superuser from the secret store:
   ```powershell
   $env:PGUSER = 'postgres'; $env:PGPASSWORD = '<from the secret store>'
   .\Enable-MfiPointInTimeRecovery.ps1 -ArchiveDir E:\mfi-wal-archive -BaseBackupDir E:\mfi-base-backups `
      -At 00:30 -KeepBaseBackups 8 -MetricsDir 'C:\Program Files\windows_exporter\textfile_inputs' -RestartPostgreSql
   Start-ScheduledTask -TaskPath \Technopick\ -TaskName 'Technopick MFI base backup'   # the first base backup, now
   ```
   Without `-RestartPostgreSql` it writes the settings and stops (exit 2) so the restart can wait for
   the window; run it again afterwards. It is safe to run again at any time (it makes a new password
   for `mfi_basebackup`).
3. What it sets up: archiving with PostgreSQL's `basic_archive` module (each segment written through a
   temporary file and flushed; a different file of the same name is never overwritten); a partly filled
   segment is closed after 5 minutes (`-ArchiveTimeoutSeconds`), the most committed work that could be
   lost if the server and its disks were lost together; role `mfi_basebackup` (replication and
   `pg_monitor` only) whose password is made by the script and kept only in `config\basebackup.pgpass`
   (nobody needs it, so it is not in the secret store); if `pg_hba.conf` does not let that role in from
   this machine, rules for it are added at the top and the old file kept beside it; the archive folder
   is open to Administrators, SYSTEM and PostgreSQL's service account only, the base backups to
   Administrators and SYSTEM; two tasks as SYSTEM: the daily base backup and a check every 5 minutes.
4. Until the first base backup has finished, nothing can be restored to a point in time.

### Every day (automatic)
`Backup-MfiBaseBackup.ps1` copies the server with `pg_basebackup`, checks every file with
`pg_verifybackup`, keeps the newest `-KeepBaseBackups` and deletes archived WAL older than the oldest one
kept. The earliest moment that can be restored to is reported as `mfi_pitr_earliest_restore_timestamp_seconds`
(8 daily base backups: about a week). Logs: `logs\basebackup\`.

The archive and the base backups must also leave the server, like the nightly backups: they are not
encrypted on this server (only Administrators and SYSTEM can read them), so the off-site copy must be
encrypted by the copying tool (decision pending: off-site store, retention, encryption).

### Restoring to a moment
```powershell
$env:PGUSER = 'postgres'; $env:PGPASSWORD = '<from the secret store>'
.\Restore-MfiPointInTime.ps1 -BaseBackupDir E:\mfi-base-backups -ArchiveDir E:\mfi-wal-archive `
   -TargetTime '2026-12-10 14:05:00+03:00' -DataDir E:\restore\mfi-20261210-1405 -Port 5440
```
- Give the time with its offset (`+03:00` for Nairobi). Transactions committed at or before it are kept.
  To find the moment, the audit trail and the PostgreSQL log show when the mistake happened.
- It starts a separate PostgreSQL instance from a copy (port 5440, this machine only, archiving off);
  the live server, the base backups and the archive are only read. It prints the transaction it stopped
  before, and PASS/FAIL checks (migrations, every journal entry balanced, audit chains intact).
- It refuses: a folder that exists, a port in use, a time without offset or in the future, a time
  before the oldest base backup (it names the earliest possible), a base backup whose files do not
  match its manifest. If the archive does not reach the time, or a segment before it is damaged, the
  copy stops with an error instead of opening at an earlier moment.
- The instance is left running. Read from it (`psql -h localhost -p 5440 -d mfi`) or copy out what is
  needed. Stop it with `pg_ctl -D <DataDir> stop` and delete its two folders when finished.

### Using what was restored (needs approval: it affects real members)
- **Correcting some records**: compare the restored instance with the live database and put the
  differences right through the platform (manual journals with maker-checker, reversals); the ledger is
  never edited directly.
- **Going back to that moment entirely** (everything after it is lost; agree it first):
  1. stop the services: `Stop-Service mfi-integration, mfi-core-banking`
  2. `pg_dump -h localhost -p 5440 -d mfi -Fc -f E:\restore\mfi-at-1405.dump`
  3. restore it on the live server into a NEW database (for example `mfi_20261210_1405`) with
     `pg_restore`, then check it with `Restore-MfiBackup.ps1 -VerifyOnly` against a backup taken from
     the restored instance (or run `restore-checks.sql`)
  4. point `config\core-banking.env` and `config\integration.env` at the new database name,
     `Restart-MfiServices.ps1`; keep the old database untouched until the incident is closed
  5. start the base backup task at once, so later restores start from the new state.

### The monthly point-in-time test
Restore to a recent moment into a throwaway folder with `-Stop`, record the result
(`RESULT: point-in-time restore verified`), delete the folders. CI runs the full drill on every change
(`tests\Test-MfiPitrDrill.ps1`, TEST-ONLY: never on a real server).

### Alerts
- `MfiWalArchiveFailing` (critical): PostgreSQL cannot write to the archive (full drive, folder
  permissions changed or removed). Fix the cause; the waiting segments are archived by themselves.
  Meanwhile `pg_wal` grows on the database drive: watch `MfiWindowsDiskLow`. Never delete files from
  `pg_wal` or the archive by hand.
- `MfiWalArchiveOff` (critical): archiving was switched off; run the setup script again.
- `MfiWalArchiveBacklog` (warning): more than 10 segments waiting for 30 minutes: a slow archive drive.
- `MfiWalArchiveUnreadable`, `MfiWalArchiveCheckMissing` (warning): the 5-minute check cannot read
  PostgreSQL or has stopped running: look at the task's "Last Run Result".
- `MfiBaseBackupMissing` (critical, 26 hours) and `MfiBaseBackupNeverReported`: see
  `logs\basebackup\`; a failed attempt leaves a `*.incomplete` folder, removed by the next success.

## Monitoring
- **windows_exporter** (from https://github.com/prometheus-community/windows_exporter, MSI) with the
  collectors `cpu,cs,logical_disk,memory,net,os,service,system,textfile` and its textfile folder
  `C:\Program Files\windows_exporter\textfile_inputs`, where the backup writes `mfi_backup.prom`.
  Allow its port (9182) in Windows Firewall from the Prometheus server only. Scrape it as job `windows`.
- **Core banking's figures** (`/actuator/prometheus`, MONITORING service account token): set
  `SERVER_ADDRESS` in `config\core-banking.env` to the server's private address, allow port 8080 from the
  Prometheus server only, run `Restart-MfiServices.ps1`, and scrape it as job `mfi-core`. The figures are
  never published through IIS.
- Alerts (`infrastructure/monitoring/prometheus/mfi-alerts.yml`): every platform alert, plus for Windows
  `MfiWindowsHostUnreachable`, `MfiWindowsServiceNotRunning` (core banking, integration runtime,
  PostgreSQL, RabbitMQ, IIS), `MfiWindowsDiskLow` (under 15% free) and `MfiWindowsDiskFull` (under 5%), and the point-in-time
  recovery alerts above (from `mfi_wal_archive.prom` and `mfi_basebackup.prom` in the textfile folder).
  A stopped service: check its log in `logs\<id>\`, then `Start-Service` (or `Restart-MfiServices.ps1`
  for the two platform services). A full disk: old logs and backups first; never PostgreSQL's files.

## Known limits
- One server only; no second application server, no standby database. Point-in-time recovery restores
  onto this same machine (or another with the same PostgreSQL version from the off-site copies); a
  standby that takes over by itself is not set up.
- Off-site copying of backups is the organisation's tool and procedure, not these scripts.
