# Runbook: migrating members, savings, shares and running loans from the previous system (ADR-0048, ADR-0049)

Tool: `mfi-migrate-balances.sh` (in every release under `scripts/bash/`). File reference:
`infrastructure/migration/README.md` (in releases under `migration/`).

Migrating a real institution's members is an action affecting real customers: it needs approval
first, on a server that is set up for production. The files hold personal data: keep them only where
the institution's data protection rules allow, never in e-mail, chat or the repository, and delete
working copies when the cut-over is signed off.

Running loans come in the same run (ADR-0049); repaid and written-off loans stay in the old system.

## 0. Before the cut-over
1. The tenant is onboarded (`tenant-onboarding.md`), its go-live date is the first business day after
   the cut-over, and nothing has been posted.
2. Finance has set up Shares in the app (par value, minimum holding, share capital account).
3. The chart of accounts has an EQUITY account used only for opening balances (`3900-OPENING-BALANCES`
   in the example) and every account the old trial balance needs, including any inter-branch account.
4. In the previous system, at the close of the cut-over day: post savings interest to members, accrue
   loan interest and charge penalties up to that day, clear M-Pesa suspense, collect or waive unpaid
   loan fees, count tills into the vault, and print the closing trial balance by branch.
5. Finance decides how the loan loss provision and any interest in suspense are carried: neither is
   opened from the trial balance (move them to retained earnings for the cut-over; the first IFRS 9 run
   and, if switched on, interest suspension at the first close rebuild them from the loans).
6. Loan products exist for every kind of running loan, with the penalty rule the loans should follow
   from now on.

## 1. Prepare (person A)
Export members, savings accounts, share holdings, the trial balance and, for running loans, each loan
with its full schedule (what was paid, accrued and charged per instalment) and its guarantees, mapping
old account codes and products onto the new ones. Check them as often as needed; nothing is kept:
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
It writes `<CODE>-member-numbers.csv`, `<CODE>-account-numbers.csv` and `<CODE>-loan-numbers.csv` and records the run in
`migration.run` (file hash, preparer, reviewer, operator, summary), which cannot be changed.

## 4. After applying, before opening for business
1. Finance checks the trial balance report in the app against the old one, branch by branch, and the
   savings control, share capital and loan reconciliations.
2. Operations runs the first close. Loan officers check a sample of migrated loans (schedule, days past
   due, payoff quote, guarantees) against the old system; the warnings from the checks say how much
   interest or how many penalties the first close adds.
3. Staff verify the members that came PENDING_VERIFICATION, as for any new member.
4. Give staff the old-to-new number lists; members are told their new account and loan numbers (M-Pesa
   payments use the new loan number as the account). Keep the lists with the cut-over sign-off.
5. Members' phone numbers came from the old system: USSD and SMS reach the number on file.

## If something is wrong after applying
The migration cannot be run again on the same tenant, and its records cannot be changed. A wrong
balance is corrected with a reviewed manual journal or adjustment in the app, as for any error; a badly
wrong migration found before trading is corrected by closing the tenant and onboarding and migrating
again under a new code, with approval. Nobody edits the tables by hand.
