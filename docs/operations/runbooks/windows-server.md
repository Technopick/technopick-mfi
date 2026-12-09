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
  PostgreSQL, RabbitMQ, IIS), `MfiWindowsDiskLow` (under 15% free) and `MfiWindowsDiskFull` (under 5%).
  A stopped service: check its log in `logs\<id>\`, then `Start-Service` (or `Restart-MfiServices.ps1`
  for the two platform services). A full disk: old logs and backups first; never PostgreSQL's files.

## Known limits
- One server only; no second application server, no standby database (point-in-time recovery and a
  standby are not set up).
- Off-site copying of backups is the organisation's tool and procedure, not these scripts.
