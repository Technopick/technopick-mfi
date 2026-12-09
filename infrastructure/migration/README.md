# Balance migration files (format `technopick-migration/v1`, ADR-0048)

Members, savings balances and share balances come over from the previous system once, into a tenant
that was just onboarded and has not traded. Running loans are not in this format yet (next increment);
a trial balance that holds loans is refused. Procedure: `docs/operations/runbooks/balance-migration.md`.
`example-TEST-ONLY/` is a fictitious file set for the fictitious TEST-MAVUNO Sacco.

A file set is one folder with five files. CSV files are UTF-8 with the header row exactly as below.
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
- Refused with a reason, because their balances belong to records rather than to the trial balance:
  till cash (count tills into branch cash first), loan accounts (next increment), savings interest
  payable (credit members first), M-Pesa suspense (clear it first), and other accounts kept by their own
  records such as fixed deposits.
- An M-Pesa clearing balance is a warning: the first statement reconciliation shows it until explained.

## What the tool writes
`<CODE>-member-numbers.csv` and `<CODE>-account-numbers.csv` (old number to new number), also kept in
the database (`migration.member_map`, `migration.account_map`) and never changed.
