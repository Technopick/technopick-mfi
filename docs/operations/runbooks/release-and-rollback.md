# Runbook: releasing and rolling back on a Linux server (ADR-0046)

On Windows Server see `windows-server.md` (same release archive, PowerShell scripts, IIS).

Scripts (in every release under `scripts/bash/`, and in `infrastructure/scripts/bash/`):
`mfi-release-build.sh`, `mfi-host-setup.sh`, `mfi-release-install.sh`, `mfi-release-activate.sh`,
`mfi-release-rollback.sh`. Configuration: `infrastructure/deployment/linux/`.

Any release to a server that serves real members needs approval first, and is announced to the
branches: tellers and members lose service for the minute the services restart.

## What is on the server
| Path | What |
|------|------|
| `/opt/mfi/releases/<version>/` | each installed release, owned by root, read-only to the services |
| `/opt/mfi/current` | link to the active release |
| `/opt/mfi/jre` | link to the Java 25 runtime |
| `/opt/mfi/release-history.log` | every activation, failure and rollback |
| `/etc/mfi/core-banking.env`, `/etc/mfi/integration.env` | settings and secrets, root:mfi 0640 |
| `/etc/mfi/integration.yml` | optional lists for the integration runtime (paybills, source ranges) |
| `/etc/mfi/tls/` | certificates and private keys for nginx, root 0700 |
| `/etc/mfi-public/staff-web-config.json` | the staff app's public settings (identity provider), served as `/config.json` |
| `mfi-core-banking.service`, `mfi-integration.service` | systemd units, user `mfi`, sandboxed |

The services listen on 127.0.0.1 only. nginx terminates TLS for two names: the staff host (staff app
and `/api/`) and the callback host (only the M-Pesa, USSD and SMS callback paths, POST only).
Actuator endpoints are never published through nginx; Prometheus scrapes core directly through a
firewall rule.

## First time on a server
1. Install Java 25 (Temurin), PostgreSQL 17, RabbitMQ and nginx from the distribution or vendor.
2. Create the database roles: `mfi_owner` (owns the schemas, runs migrations), `mfi_app`
   (`NOSUPERUSER NOBYPASSRLS`), `mfi_relay` (`NOSUPERUSER NOBYPASSRLS`), and `mfi_backup` (see the
   backup runbook). Passwords from the secret store.
3. `sudo mfi-host-setup.sh mfi-<version>.tar.gz /usr/lib/jvm/temurin-25-jre`
4. Write `/etc/mfi/core-banking.env` and `/etc/mfi/integration.env` from the `.example` files, with
   secrets from the secret store (never typed into tickets or chat). Write
   `/etc/mfi-public/staff-web-config.json` (public values only). Put the certificates in `/etc/mfi/tls/`.
5. Copy `deploy/nginx/mfi.conf` to `/etc/nginx/conf.d/`, replace the example names, the certificate
   paths and the identity provider origin in the Content-Security-Policy; `nginx -t`; reload.
6. Install and activate the release (below).

## A release
```bash
sudo mfi-release-install.sh mfi-1.4.0.tar.gz      # checks .sha256 and every file; never overwrites
sudo mfi-release-activate.sh 1.4.0
```
Activation re-checks the files, switches `/opt/mfi/current` in one step, restarts core banking (which
applies new database migrations, then runs its startup checks) and waits until it is ready, then does
the same for the integration runtime. If either is not ready within 240 seconds, it switches back to
the previous release, restarts both and waits again:

| Exit | Meaning |
|------|---------|
| 0 | the new release is active |
| 1 | the new release did not come up; the previous one is active again (or there was none) |
| 2 | neither came up: the services are down, act now (below) |

The reason a service did not come up is printed from its journal (`journalctl -u mfi-core-banking`).
`STARTUP_REFUSED:` lines mean a setting is unsafe for production; fix the setting, not the check.

Take a backup before any release whose schema version (in `MANIFEST`) is higher than the active one.

## Rolling back
`sudo mfi-release-rollback.sh` puts back the release that was active before the current one.

**Migrations are not undone.** A rolled-back release runs against the newer schema. That is safe only
because every release must keep the schema usable by the one before it: add tables and columns first
and use them; remove or rename only in a later release, once nothing older can run. Reviewers check
this on every migration. If a release cannot follow that rule, it is marked in its notes and rolling
back means restoring the backup taken before it (the backup runbook), losing everything since.

## Exit 2: nothing is running
1. `journalctl -u mfi-core-banking -n 100` - the cause is almost always in the last lines (database
   unreachable, a secret changed, disk full).
2. Fix the cause, then `sudo systemctl reset-failed mfi-core-banking mfi-integration` and
   `sudo mfi-release-activate.sh <version>` for the release that should run.
3. Tell the branches when service is back; record the incident.

## What the CI drill proves (TEST-ONLY, every push)
On a GitHub-hosted Ubuntu machine with real systemd, PostgreSQL 17 and RabbitMQ: host setup; both
services started from the units **in production mode** (startup checks passed with generated
secrets), as user `mfi`, listening on 127.0.0.1 only; units verified and their sandbox exposure scored;
nginx serving the staff app over TLS with the security headers, `/config.json`, the API (401 without
a token), no metrics, an http redirect, a callback host that exposes nothing but POST callbacks, and
unknown names dropped; an upgrade; a broken release rolled back automatically with service restored;
a damaged archive, a changed file, a reinstall and a release changed on disk all refused; a manual
rollback.

## Not covered yet
A real server, a real certificate and identity provider, the staff app working under the
Content-Security-Policy with a real identity provider, firewall rules, log shipping, more than one
application server behind a load balancer, Windows Server (WinSW template only), and zero-downtime
releases.
