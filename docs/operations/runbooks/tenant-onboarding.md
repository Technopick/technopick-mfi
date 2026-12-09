# Runbook: onboarding a new institution (ADR-0047)

Tool: `mfi-tenant-onboard.sh` (in every release under `scripts/bash/`). File reference:
`infrastructure/onboarding/README.md` (in releases under `onboarding/`).

Onboarding a real institution on a server that serves members needs approval first. The definition
file holds no secrets, but it is the institution's configuration: keep it with the signed review.

## 1. Prepare (person A)
Copy `example-sacco-TEST-ONLY.json`, fill it in from the institution's signed-off decisions (chart
of accounts from finance, product terms from the credit committee, cash approval limits from the
board, M-Pesa short codes from Safaricom's onboarding letter), and set `prepared_by`.

Check it against a database as often as needed; nothing is kept:
```bash
export PGHOST=<db> PGUSER=mfi_owner PGDATABASE=mfi      # password from the secret store / .pgpass
mfi-tenant-onboard.sh kilimo-sacco.json --operator "A. Analyst"
```
It lists every ERROR (must be fixed) and WARNING (read and accept or fix), then runs a dry run: every
row is created and every database rule checked, then everything is rolled back.

## 2. Review (person B)
Person B checks the file against the institution's decisions, line by line, sets `reviewed_by`, runs
the dry run again, and signs off the file's SHA-256 printed at the top (in the change ticket or on
paper). From here the file must not change; any change means a new review and a new hash.

## 3. Apply (the operator, after approval)
```bash
mfi-tenant-onboard.sh kilimo-sacco.json --operator "C. Operator" --apply --expect-sha256 <hash signed by B> --out ./handover
```
It refuses a file whose hash differs from the signed one. On success it prints the new tenant id,
writes `<CODE>-staff-for-identity-provider.csv` (username, roles, branch, tenant id) and records the
run in `onboarding.run` (file hash, preparer, reviewer, operator, summary), which cannot be changed.
Running it again for the same code is refused: onboarding never changes an existing tenant.

## 4. After onboarding
1. Identity provider: create each staff login from the CSV with its roles and the `tenant_id` claim;
   each person sets their own password. Do not send passwords by e-mail or chat.
2. In the staff app, finance and supervisors set what is configured there (share capital, fixed
   deposit products, member exit, loan limits and guarantor calls, IFRS 9 rates, prudential return
   settings and account mapping, SMS, end-of-day schedule, B2C float thresholds).
3. Integration runtime: add the paybill and B2C short codes with their callback tokens and Safaricom's
   source ranges to `/etc/mfi/integration.yml` (secrets from the secret store), then restart it.
4. Members, balances and loans from the old system are not loaded by this tool (see below).

## If something is wrong after applying
Nothing has been posted yet, but the tenant exists and cannot be onboarded again. Settings that live in
the app (step 4.2) are changed there. Everything else in the file - accounts, branches, tills, product
terms, cash approval limits, short codes - has no screen yet: correcting it is a database change by the
platform team, reviewed and approved like the file itself (for a badly wrong file, closing the tenant
and onboarding a corrected file under a new code). Nobody edits the tables by hand outside that process.

## Not covered yet
Migrating members, savings balances, share balances and running loans from the institution's previous
system (opening balances), adding a branch or till to an existing tenant (today: platform team), and
creating identity provider logins automatically.
