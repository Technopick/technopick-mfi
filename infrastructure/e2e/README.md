# TEST-ONLY end-to-end stack

Runs the whole platform locally or in CI with test data and a TEST-ONLY Daraja simulator:
PostgreSQL, RabbitMQ, Keycloak (test realm), core banking, integration, simulator and the staff web
app behind nginx. Every password, secret and key here is a test value. Never point it at real
customers, real money or live payment networks.

## Run
```
mvn -DskipTests package -pl services/core-banking,services/integration,simulators/daraja-simulator -am
mvn -pl simulators/daraja-simulator dependency:copy-dependencies -DincludeScope=runtime -DoutputDirectory=target/lib
(cd apps/staff-web && npm ci && npm run build)
docker compose -f infrastructure/e2e/docker-compose.yml up -d --build --wait
docker compose -f infrastructure/e2e/docker-compose.yml --profile seed run --rm seed
```
Open http://localhost:8088. Test users (password `e2e-only-<user>`): `officer` (LOAN_OFFICER),
`manager` (BRANCH_MANAGER), `supervisor` (SUPERVISOR), `ops` (OPERATIONS), `teller` (TELLER), `finance` (FINANCE). Loan product `BIASHARA`, savings
product `SAV01`, branch `NBO01`; cash above KES 50,000 out / 1,000,000 in needs approval. Stop with `docker compose -f infrastructure/e2e/docker-compose.yml down -v`.

TEST-ONLY USSD handset: http://localhost:18091 (dials `*483*1#`; posts to the integration runtime the way a
USSD aggregator does). A member needs a PIN setup requested by a teller and approved by a manager or
supervisor (customer page, then "PIN requests"); they then confirm their ID number and choose a PIN on the
handset. Use a phone number no other test member has.

TEST-ONLY SMS inbox: http://localhost:18092 (enter a phone such as +254712345678). SMS to members is
off until a supervisor switches it on under "SMS" in the staff app. Phones ending 998 make the simulator
answer 503 (retried); 997 is reported as not delivered.

Browser test: `cd apps/staff-web && npx playwright install chromium && npm run e2e`.

## How it is wired
- Keycloak issues tokens with the browser-facing issuer `http://localhost:8180/realms/technopick`;
  core validates that issuer and fetches keys from `keycloak:8080` inside the network. Staff tokens
  carry `roles` and `tenant_id` (hard-coded test tenant); the integration runtime uses the
  `mfi-integration` client-credentials client with role INTEGRATION.
- The simulator generates a key pair at start and writes only the public key to a shared volume;
  the integration runtime reads it as `mfi.daraja.certificate-pem` (Spring config tree), so no
  private key is ever committed.
- Callbacks (Daraja and USSD) are accepted only from the stack's private subnet `172.30.57.0/24`.
- Seed data: `seed/onboarding-e2e-TEST-ONLY.json`, one fictitious institution with go-live today, loaded by
  `seed/seed-e2e.sh` through the real onboarding tool (`infrastructure/scripts/bash/mfi-tenant-onboard.sh`, ADR-0047).
