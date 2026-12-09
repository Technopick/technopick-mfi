# ADR-0051: Backups, restore checks and monitoring on Windows Server

- Status: Accepted (increment 51, 2026-12-10). Completes ADR-0050 for the client's single Windows Server
  2025 with PostgreSQL on the same machine.

## Context
ADR-0045 gave Linux a nightly logical backup with a fingerprint read in the same snapshot, a restore that
only creates a new database and proves it equals the backup, and alerts when backups stop. On the pilot's
Windows server the database lives next to the application, so a lost server loses both: backups must run
there, leave the server, and be provably restorable, and monitoring must see the Windows services and disks.

## Decision
- **One backup format for both systems.** `Backup-MfiDatabase.ps1` writes exactly what `mfi-backup.sh`
  writes (roles without passwords, `pg_dump` custom format, fingerprint read in the dump's snapshot,
  manifest, `SHA256SUMS`), with Linux line endings, so a backup from either system restores on the other.
  `Restore-MfiBackup.ps1` mirrors `mfi-restore-verify.sh` (new database only, fingerprint, independent
  checks, `-VerifyOnly`). CI restores a Windows-made backup with the Linux script.
- **The same least-privileged role** `mfi_backup` (`BYPASSRLS`, `pg_read_all_data`); its password is in a
  pgpass file readable by Administrators and SYSTEM only, never in the task or its settings.
- **Nightly by Task Scheduler as SYSTEM**: one run at a time, at most four hours, started late if the
  server was off, a log per run, settings in `config\backup.env` (no secrets), the active release's script.
- **Encryption with gpg (Gpg4win)**, the same as Linux, to a public key kept on the server; the private
  key stays with the key holders (key ceremony, approval needed).
- **Monitoring through windows_exporter**: the backup writes the same figures for its textfile collector,
  so `MfiBackupMissing` works unchanged; new alerts for the exporter being unreachable, a platform service
  stopped (core banking, integration runtime, PostgreSQL, RabbitMQ, IIS) and low or full disks, tested with
  promtool. Core banking's figures are scraped directly over a firewall rule, never through IIS.
- **Off-site copies are the organisation's tool** (a share in another building or the agreed cloud store):
  the runbook requires a daily copy; the scripts do not move data off the server.

## Consequences
- Backups on Windows are proven in CI on Windows Server 2025 (encrypted backup, restore, damage caught,
  the scheduled task as SYSTEM) and across systems (Windows backup restored on Linux).
- Not covered: point-in-time recovery (WAL archiving) and a standby database; restoring a Linux backup on
  Windows is the same format but is not run in CI.
