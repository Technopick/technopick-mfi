# Runbook: migrating members, savings and shares from the previous system (ADR-0048)

Tool: `mfi-migrate-balances.sh` (in every release under `scripts/bash/`). File reference:
`infrastructure/migration/README.md` (in releases under `migration/`).

Migrating a real institution's members is an action affecting real customers: it needs approval
first, on a server that is set up for production. The files hold personal data: keep them only where
the institution's data protection rules allow, never in e-mail, chat or the repository, and delete
working copies when the cut-over is signed off.

Running loans are not migrated by this tool yet. A trial balance with loan balances is refused.

## 0. Before the cut-over
1. The tenant is onboarded (`tenant-onboarding.md`), its go-live date is the first business day after
   the cut-over, and nothing has been posted.
2. Finance has set up Shares in the app (par value, minimum holding, share capital account).
3. The chart of accounts has an EQUITY account used only for opening balances (`3900-OPENING-BALANCES`
   in the example) and every account the old trial balance needs, including any inter-branch account.
4. In the previous system, at the close of the cut-over day: post savings interest to members, clear
   M-Pesa suspense, count tills into the vault, and print the closing trial balance by branch.

## 1. Prepare (person A)
Export members, savings accounts, share holdings and the trial balance into the five files, mapping old
account codes and products onto the new ones. Check them as often as needed; nothing is kept:
```bash
export PGHOST=<db> PGUSER=mfi_owner PGDATABASE=mfi      # password from the secret store / .pgpass
mfi-migrate-balances.sh ./cutover-2027-01 --operator "A. Analyst"
```
It lists every ERROR (must be fixed) and WARNING, then a dry run creates every member, account and
entry, proves the clearing account returns to zero in every branch and that the new ledger equals the
old trial balance per account and branch, and rolls everything back.

## 2. Review (person B)
Person B compares the files with the old system (member counts, savings and share totals per branch,
the trial balance), sets `reviewed_by`, runs the dry run again, and signs off the combined SHA-256
printed at the top. Any change to any file means a new review and a new hash.

## 3. Apply (the operator, after approval)
```bash
mfi-migrate-balances.sh ./cutover-2027-01 --operator "C. Operator" --apply --expect-sha256 <hash signed by B> --out ./handover
```
It refuses files whose hash differs from the signed one, and a tenant that already has members,
postings or a migration. Everything is one transaction: either all of it is applied or nothing is.
It writes `<CODE>-member-numbers.csv` and `<CODE>-account-numbers.csv` and records the run in
`migration.run` (file hash, preparer, reviewer, operator, summary), which cannot be changed.

## 4. After applying, before opening for business
1. Finance checks the trial balance report in the app against the old one, branch by branch, and the
   savings control and share capital reconciliations.
2. Staff verify the members that came PENDING_VERIFICATION, as for any new member.
3. Give staff the old-to-new number lists; members are told their new account numbers. Keep the lists
   with the cut-over sign-off.
4. Members' phone numbers came from the old system: USSD and SMS reach the number on file.

## If something is wrong after applying
The migration cannot be run again on the same tenant, and its records cannot be changed. A wrong
balance is corrected with a reviewed manual journal or adjustment in the app, as for any error; a badly
wrong migration found before trading is corrected by closing the tenant and onboarding and migrating
again under a new code, with approval. Nobody edits the tables by hand.
