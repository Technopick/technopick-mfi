# Linux deployment (ADR-0046)

One server (or one application server beside a database server) running the released jars under
systemd, with nginx terminating TLS. Procedure: `docs/operations/runbooks/release-and-rollback.md`.

| Folder | Contents |
|--------|----------|
| `systemd/` | `mfi-core-banking.service`, `mfi-integration.service`: user `mfi`, settings from `/etc/mfi/*.env`, sandboxed (read-only system, no new privileges, no capabilities, system-call filter) |
| `env/` | annotated examples of `/etc/mfi/core-banking.env` and `/etc/mfi/integration.env` (no secrets) |
| `nginx/mfi.conf` | TLS front: staff host (staff app, `/api/`) and callback host (M-Pesa, USSD, SMS callbacks only) |

Both services refuse to start in production with unsafe settings (`STARTUP_REFUSED:` in the journal):
empty or example secrets, the TEST-ONLY simulators, http endpoints, a database role that is a
superuser, bypasses row-level security or owns the schemas, TEST tenants, callbacks open to anyone.
`MFI_ENVIRONMENT=test-only` turns the checks off; it is for the TEST-ONLY stacks only.

The container images (`services/*/Dockerfile`) run the same jars and are used by the TEST-ONLY
end-to-end stack.
