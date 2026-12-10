# ADR-0052: Point-in-time recovery on Windows Server

- Status: Accepted (increment 52, 2026-12-10). Builds on ADR-0050 (Windows Server 2025, PostgreSQL on the
  same machine) and ADR-0051 (nightly logical backups).

## Context
The nightly logical backup (ADR-0051) restores to last night only. A mistaken change during the day (an
administrator's statement, a faulty release's data migration, a damaged disk) would lose every member's
transactions since then. A core banking ledger needs to go back to a chosen moment, and to know how much
committed work a lost server could cost (the recovery point).

## Decision
- **WAL archiving with PostgreSQL's own `basic_archive` module** (PostgreSQL 15+), not an `archive_command`
  script: it runs inside the archiver (no process per segment), writes through a temporary file, flushes it
  to disk, and refuses to overwrite an archived file with different content. `archive_timeout` 5 minutes
  bounds the work at risk if the server and its disks are lost together.
- **Daily verified base backups** with `pg_basebackup` (plain files, WAL streamed alongside, manifest with
  checksums) checked by `pg_verifybackup` before they count; the newest N are kept and `pg_archivecleanup`
  removes WAL older than the oldest kept, so the archive holds exactly what restores need.
- **A dedicated role `mfi_basebackup`** with `REPLICATION` and `pg_monitor` only. Its password is generated
  by the setup script, set as a SCRAM verifier computed on the server (the password never appears in SQL
  or logs) and stored only in a pgpass file for Administrators and SYSTEM. No person handles it, so it
  does not go through the secret store. `pg_hba.conf` is changed only if the role cannot already connect
  from the machine, with the previous file kept.
- **Restores never touch the live server.** `Restore-MfiPointInTime.ps1` picks the newest base backup that
  finished before the target, verifies it, copies it and the WAL it needs to new folders, and starts a
  separate instance (own port, localhost only, archiving off) replaying to the target and then opening.
  It accepts the result only if PostgreSQL logged that it stopped before a transaction after the target;
  a target the archive does not reach, or damaged WAL before it, ends in an error instead of a silently
  earlier state. The same ledger and audit checks as the logical restore run on the result.
- **Putting a restore into service is a manual, approved step** (runbook): normally a `pg_dump` of the
  restored instance into a new database on the live server and the services pointed at it, or individual
  corrections through the platform's maker-checker journals. No script swaps data directories.
- **Monitoring through windows_exporter textfiles**: a 5-minute check (pg_stat_archiver, segments waiting)
  and the base backup's own figures, with alerts for failing, switched-off or lagging archiving, a check
  that stopped, and missing base backups (promtool-tested).
- **Turning it on needs one PostgreSQL restart**: the setup script restarts only with `-RestartPostgreSql`;
  otherwise it writes the settings and stops, so the restart happens in an approved window.

## Consequences
- CI proves it on Windows Server 2025 (TEST-ONLY drill): restores to two moments seconds apart give back
  exactly each moment's data fingerprint after a deliberate "accident"; a damaged base backup, damaged or
  missing WAL, targets before the oldest base backup or without a time zone are refused; retention keeps
  only what is needed; a failing archive shows in the monitoring figures and recovers by itself.
- The archive and base backups are not encrypted on the server (Administrators and SYSTEM only); their
  off-site copy must be encrypted by the organisation's copying tool (decision pending, as for ADR-0051).
- Linux has no point-in-time recovery yet (the pilot runs Windows); if Linux servers are used, pgBackRest
  or the same `basic_archive` approach would be adopted there.
- Not covered: a standby server that takes over automatically; restores larger than the CI database or
  replaying a full week of WAL (timings on the pilot server are to be measured in the first monthly test).
