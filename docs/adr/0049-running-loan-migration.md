# ADR-0049: Migrating running loans from the previous system

- Status: Accepted (increment 49, 2026-12-10). No real institution's loans have been migrated.

## Context
ADR-0048 brought members, savings and shares across and refused any trial balance holding loans. A
running loan is more than a balance: end of day accrues its interest per instalment from the period's
start, charges penalties by the product's rule, measures days past due from unpaid instalments, applies
credit as instalments fall due, and closes it when everything is paid; settlement, restructuring, write-
off, IFRS 9, PAR, prudential returns, guarantor calls and member self-service all read the same records.
A migrated loan must behave exactly like a loan made here from its first day.

## Decision
- **Same run, same file set**: `loans.csv`, `loan_installments.csv` (the whole schedule with, per
  instalment, what was paid, interest accrued and penalties charged up to the cut-over date) and
  `guarantors.csv` join V44's files, under the same review, hash, dry run and once-only rule.
- **The same records as a loan made here**, so nothing downstream changes: an application submitted by
  the preparer and approved by the reviewer, the loan (APPROVED, then ACTIVE), its guarantees locked by
  EARMARK holds on the guarantors' savings, schedule version 1, a disbursement of the original principal,
  accrual records and penalty charges dated the cut-over date, and one repayment (channel MIGRATION)
  allocating what was paid before the cut-over, with money paid ahead held as the loan's credit.
- **Every amount through the clearing account**: each of those is posted against the opening balance
  clearing account, so the loan accounts open at the trial balance only if the files agree with it.
  Validation compares principal, interest receivable, penalty receivable and credit with the trial
  balance per account and branch before anything is made; apply proves the whole ledger again.
- **Interest is never accrued twice or out of step**: an instalment's interest accrued at the cut-over
  may not exceed what this system's daily method (accrual/v1) reaches by then, because end of day would
  refuse to continue; less is allowed and the first close accrues the difference to income (warned).
  Interest paid may not exceed interest accrued (money paid ahead is credit).
- **The real disbursement date** is kept in `migration.loan_map` and used by end of day for the first
  instalment's interest period; the disbursement entry itself is dated the first business date.
- **Rules for new lending are relaxed only while the migration is applied** (the clearing account
  registered and the run not yet recorded, which only the administrator's `migration.apply` does):
  product amount and term limits and loan limits (old loans keep their terms; warned), end of day's
  "records only during a running close" for the opening accruals and penalties, and the penalty rule for
  penalties the old system charged. Once the run is recorded every rule applies again, and the clearing
  account takes no posting at all.
- **Not migrated, refused with a reason**: repaid and written-off loans, unpaid loan fees, interest in
  suspense and the loan loss allowance (rebuilt from the loans by suspension at the first close and the
  first IFRS 9 run), borrowers or guarantors not KYC-verified.

## Consequences
- The old system must be closed properly at cut-over: interest accrued and penalties charged to that
  day, fees settled, and a closing trial balance by branch that agrees with the loan files.
- Loan history before the cut-over (individual payments, old reschedules) stays in the old system; the
  new system shows one opening repayment per loan.
- Not covered: written-off loans with recoveries still expected, loans with several disbursements, and
  collateral registers.
