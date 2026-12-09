# Windows Server deployment (ADR-0050)

One Windows Server 2025 machine with PostgreSQL 17, RabbitMQ, the two services as Windows services and
IIS with TLS in front. Procedure: `docs/operations/runbooks/windows-server.md`. Scripts:
`infrastructure/scripts/powershell/` (in releases under `scripts\powershell\`).

| Folder | Contents |
|--------|----------|
| `winsw/service-template.xml` | WinSW 2.12 definition; written per service at activation with the settings as environment variables (readable only by that service's virtual account) |
| `config/` | annotated examples of `config\core-banking.env` and `config\integration.env` (same names as on Linux, no secrets) |
| `iis/staff-web.config` | the staff site's rules and headers; the release build puts it in `staff-web\web.config` |
| `iis/callbacks-web.config` | the callback site's rules: POST to the callback paths only |

Both services refuse to start in production with unsafe settings (`STARTUP_REFUSED:` in
`logs\<id>\<id>.out.log`), exactly as on Linux.
