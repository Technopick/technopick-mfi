# Balance migration files (format `technopick-migration/v1`, ADR-0048, ADR-0049)

Members, savings balances, share balances and running loans come over from the previous system once,
in one run, into a tenant that was just onboarded and has not traded. Procedure:
`docs/operations/runbooks/balance-migration.md`. `example-TEST-ONLY/` is a fictitious file set for the
fictitious TEST-MAVUNO Sacco (three running loans: one current with money paid ahead, one in arrears,
one part-paid with a penalty; two guarantees).

A file set is one folder with five files, plus `loans.csv` and `loan_installments.csv` when there are
running loans and `guarantors.csv` when any of them is guaranteed. CSV files are UTF-8 with the header row exactly as below.
Amounts are plain numbers with at most 2 decimals and no thousands separators (`1250.50`, not
`1,250.50`). Dates are `YYYY-MM-DD`. Every problem in every file is reported at once.

## manifest.json
| Field | Meaning |
|-------|---------|
| `format` | `technopick-migration/v1` |
| `tenant_code` | the onboarded tenant; it must have no members, no postings and no earlier migration |
| `source_system` | the system the files come from (written into each member's verification note) |
| `cutover_date` | balances are as at the end of this day; it must be before the tenant's business date |
| `clearing_account` | an EQUITY account of the tenant used for nothing else (the example: `3900-OPENING-BALANCES`); it must not appear in the trial balance |
| `consent_version` | the consent members gave in the previous system |
| `prepared_by`, `reviewed_by` | two different people; members are created by the first and verified by the second |

## members.csv
`legacy_number,first_name,middle_name,last_name,date_of_birth,id_type,id_number,kra_pin,phone,email,branch,joined_on,kyc_verified`

- `legacy_number`: 1-40 letters, digits, `/ . _ -`; unique.
- `id_type`: `NATIONAL_ID` (6-9 digits), `PASSPORT` (6-12 capitals/digits) or `ALIEN_ID` (6-10 digits);
  a document may belong to one member only.
- `phone`: a Kenyan mobile number as `07…`, `01…`, `2547…`, `+2547…` (and the `1` equivalents); stored as `254…`.
- `kra_pin` and `email` optional. Members must be 18 or over on the business date.
- `kyc_verified`: `Y` (verified in the previous system: created ACTIVE, verified by the reviewer) or
  `N` (created PENDING_VERIFICATION, verified in the app; may not have savings accounts).

## savings.csv
`legacy_account,legacy_member,product,branch,balance,opened_on,status`

- `product`: a savings product code of the tenant. A negative balance only on an overdraft product.
- `status`: `ACTIVE` or `DORMANT`. Closed accounts holding money come as DORMANT; empty closed ones stay behind.
- Per savings control account and branch, the accounts must total the trial balance exactly.

## shares.csv
`legacy_member,amount`

- One row per member, a whole number of shares at the par value set up in the app (Shares settings
  must exist first). Holdings below the minimum are a warning.
- Per branch (the member's branch), holdings must total share capital in the trial balance.

## trial_balance.csv
`account_code,branch,debit,credit`

- The previous system's closing trial balance at the cut-over date, by branch, mapped onto the new
  chart of accounts. Every branch must balance by itself (record balances between branches in an
  inter-branch account).
- Loan principal, interest receivable, penalty receivable and loan overpayment accounts must equal what
  the loan files give, per account and branch.
- Refused with a reason, because their balances belong to records rather than to the trial balance:
  till cash (count tills into branch cash first), savings interest payable (credit members first),
  M-Pesa suspense (clear it first), unpaid loan fees (collect or waive them first), and other accounts
  kept by their own records such as fixed deposits, interest in suspense and the loan loss allowance.
- An M-Pesa clearing balance is a warning: the first statement reconciliation shows it until explained.

## loans.csv
`legacy_loan,legacy_member,product,branch,principal,disbursed_on,credit`

- One row per running loan (repaid and written-off loans stay in the old system).
- `legacy_member`: a KYC-verified member in members.csv. `product`: a loan product of the tenant; the
  loan takes its newest approved version (accounts, penalty rule, allocation order). An old loan keeps
  its amount and term even outside the product's current limits (a warning lists them).
- `principal`: the amount disbursed. `disbursed_on`: the real disbursement date (it starts the first
  instalment's interest period). `credit`: money paid ahead and not yet used, held for the member
  (empty = 0); it pays instalments as they fall due.

## loan_installments.csv
`legacy_loan,installment_no,due_date,principal,interest,principal_paid,interest_paid,interest_accrued,penalty_charged,penalty_paid`

- The loan's whole schedule, numbered 1 to n, due dates increasing and after the disbursement date; the
  principal of the instalments adds up to the loan's principal.
- Per instalment, up to the end of the cut-over date: what was paid of principal, interest and
  penalties; the interest accrued (recognised); the penalties charged. Empty paid, accrued or penalty
  columns mean 0.
- `interest_paid` at most `interest_accrued` at most `interest` (money paid ahead goes in `credit`);
  `principal_paid` at most `principal`; `penalty_paid` at most `penalty_charged`; penalties only on
  instalments overdue at the cut-over date.
- `interest_accrued` at most what this system accrues by the cut-over date: the instalment's interest
  spread evenly over the days from the previous due date (or the disbursement) to its due date. Less is
  allowed: the first close accrues the difference to interest income (a warning says how much).
- The first close charges a product's penalty on overdue instalments that have none charged (a warning
  counts them).

## guarantors.csv
`legacy_loan,legacy_guarantor,legacy_account,amount,consent_reference`

- Guarantees still in force at the cut-over date: a verified member other than the borrower, one of
  their own ACTIVE savings accounts in savings.csv, the amount still locked, and the reference of the
  signed guarantee form. The guarantees on an account cannot exceed its balance.

## What the tool writes
`<CODE>-member-numbers.csv`, `<CODE>-account-numbers.csv` and `<CODE>-loan-numbers.csv` (old number to
new number), also kept in the database (`migration.member_map`, `migration.account_map`,
`migration.loan_map`) and never changed.
