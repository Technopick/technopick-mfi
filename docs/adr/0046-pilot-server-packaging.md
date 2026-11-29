# ADR-0046: Packaging for a pilot server, startup safety checks, release and rollback

- Status: Accepted (increment 46, 2026-11-29). Nothing has been deployed: a real server, its
  certificates, identity provider, firewall and the go-ahead to serve members are still to come
  and need approval.

## Context
The platform had container images for the TEST-ONLY stack and a Windows service template, but no
way to put a release on a real Linux server, no defined way back when a release fails, and nothing
stopping a service from running in production with example passwords, the M-Pesa simulator, or a
database role that bypasses tenant isolation.

## Decision
- **Startup safety checks in both services.** `mfi.environment` (`MFI_ENVIRONMENT`) defaults to
  `production`; only an explicit `test-only` or `development` turns the checks off, and any other
  value is refused. A forgotten setting therefore fails closed. In production the services refuse to
  start, listing every reason (`STARTUP_REFUSED:`), when:
  - core: a secret is empty or an example value; a remote database link lacks `sslmode=require` or
    stricter; the database role is a superuser, bypasses row-level security or owns the schemas;
    active TEST tenants exist; the issuer is not https; background jobs are off; the OpenAPI
    document is on;
  - integration: the same for its secrets and database link; RabbitMQ on another host without TLS;
    http or simulator endpoints for core, the token URL, Daraja or SMS; the insecure Daraja flag;
    M-Pesa sending on without a real Daraja address; callback tokens under 24 characters or example
    values; callbacks configured with no allowed source range or with `/0`.
  The checks run after migrations and before the web server or any route starts.
- **Release archive** (`mfi-release-build.sh`): both jars, the built staff app (without its
  per-server `config.json`), deployment files, operations scripts, alert rules, a `MANIFEST` (version,
  commit, uncommitted changes, schema version) and `SHA256SUMS` of every file.
- **Server layout**: `/opt/mfi/releases/<version>` (root-owned, read-only to the services),
  `/opt/mfi/current` link, `/etc/mfi/*.env` (root:mfi 0640) for settings and secrets,
  `/etc/mfi-public/` for the staff app's public settings, `/etc/mfi/tls/` (root 0700).
- **systemd units** run each jar as the unprivileged `mfi` user with a read-only system, no new
  privileges, no capabilities, private /tmp and devices, a system-call filter and restricted address
  families (systemd exposure score 1.5 of 10). Services listen on 127.0.0.1.
- **nginx** terminates TLS for two names: the staff host (staff app with HSTS, CSP and other headers,
  `/api/` with the client address overwritten, never appended) and a callback host exposing only the
  POST callback paths, rate-limited. Actuator endpoints are never published; unknown names are dropped.
- **Install** checks the archive's `.sha256`, every file against `SHA256SUMS` and that no extra files
  are present, and never overwrites an installed version. **Activate** re-checks the files, switches
  the link atomically, restarts core (which migrates) and then the integration runtime, waits for each
  to report ready, and otherwise switches back and restarts the previous release automatically (exit
  1), or reports that neither came up (exit 2). Every step goes to `release-history.log`.
- **Migrations are not rolled back.** Each release must keep the schema usable by the release before
  it (expand, then contract in a later release); a release that cannot is marked, and its rollback is a
  restore from the backup taken before it.
- Runtime images no longer install packages (health checks use bash), so building them depends on no
  package archive.

## Not built yet
Several application servers behind a load balancer, zero-downtime releases, configuration management
(Ansible or similar), firewall rules, log shipping, the Windows Server equivalents (WinSW template
only), and a staging environment.

## Consequences
- A mistake in settings stops the service at start, with the reason, instead of running unsafely.
- Development and TEST-ONLY runs must say so (`MFI_ENVIRONMENT=test-only`); the test suites and the
  end-to-end stack do.
- A failed release costs a few minutes of downtime and puts the previous release back without a
  person deciding under pressure; a broken migration still needs the backup.
