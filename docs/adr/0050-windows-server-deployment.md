# ADR-0050: Running on Windows Server 2025 with IIS

- Status: Accepted (increment 50, 2026-12-10). Decided by the client: Windows Server 2025, PostgreSQL on
  the same server, IIS in front. Backups and monitoring on Windows follow in the next increment.

## Context
ADR-0046 packaged the platform for a Linux server (systemd, nginx). The pilot institution runs Windows
Server. The same release, the same production startup checks and the same promises must hold there:
services that cannot read more than they need, settings readable only by those who need them, a TLS
front publishing only the staff app, the API and the callback paths, releases checked before they run,
and automatic rollback when a release does not come up. The Windows scripts written in increment 1 had
only ever been syntax-checked.

## Decision
- **One release archive for both systems.** It also carries `deploy/windows-server` (WinSW template,
  settings examples, IIS settings), `scripts/powershell`, and `staff-web/web.config` (nginx is told not
  to serve it). Windows unpacks it with the built-in `tar.exe` and checks the same `SHA256SUMS`.
- **Windows services through WinSW v2.12.0**, pinned by SHA-256. Each service runs as its own virtual
  account (`NT SERVICE\mfi-core-banking`, `NT SERVICE\mfi-integration`): no password to keep or rotate,
  and nothing granted beyond its release (read), its log and temp folders (write) and its own definition.
- **Same settings files as Linux** (`config\*.env`, same names), readable by Administrators and SYSTEM
  only. At every activation (or `Restart-MfiServices.ps1`) they are written into each service's WinSW
  definition as environment variables; the definition is readable only by that service's account, so
  neither service can read the other's secrets (stricter than one shared group on Linux).
- **`current` is a directory junction** swapped by two renames; the scripts remove junctions with
  `rmdir`, which never follows them.
- **IIS with URL Rewrite and ARR** (installers accepted only with a valid Microsoft Corporation
  signature). Two sites with their own app pools and SNI certificates from `LocalMachine\My`: the staff
  site (staff app, `/api/` to 127.0.0.1:8080, `/config.json` from `config-public`, actuator 404) and the
  callback site (POST only, callback paths only, to 127.0.0.1:8081, 64 KB, 50 requests a second per
  address). Same headers as nginx; the client address and scheme are set, never passed on; no Server or
  X-Powered-By header; the Default Web Site stopped so other names get no answer. The
  Content-Security-Policy names the server's identity provider, so it is a parameter of the IIS setup
  (written to the server's IIS configuration), not part of the release.
- **Scripts in Windows PowerShell 5.1** (what Windows Server ships), also valid in PowerShell 7:
  `Initialize-MfiHost`, `Install-MfiRelease`, `Enable-MfiRelease` (exit 0/1/2 as on Linux),
  `Undo-MfiRelease`, `Restart-MfiServices`, `Set-MfiIisSites`.
- **A drill in CI on a Windows Server 2025 runner** with PostgreSQL 17, RabbitMQ and IIS, the services in
  production mode, mirroring the Linux drill.

## Consequences
- The pilot server needs Java 25, PostgreSQL 17, Erlang and RabbitMQ installed by the administrator
  (vendor installers), and the three downloads (WinSW, URL Rewrite, ARR) kept with the change record.
- Changing a setting means editing the `.env` file and running `Restart-MfiServices.ps1`; restarting
  from the Services console keeps the old settings.
- Not yet: backups, restore drills and monitoring on Windows; Windows on more than one server.
