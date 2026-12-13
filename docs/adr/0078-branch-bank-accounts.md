# ADR-0078: A bank account per branch

Status: accepted (2026-12-13). Follow-up to ADR-0072 (head-office cash orders) and ADR-0075 (closure payouts).

## Context
Cash orders (ADR-0072) and closure bank payouts (ADR-0075) used one institution-wide bank account each. Many Saccos
bank each branch's cash at a local bank branch, with its own account in the ledger. The status report listed
"per-branch bank accounts" as not yet built.

## Decision
- **Branch account (V71).** Finance may give a branch its own bank account in `savings.branch_bank_account`.
  - The database checks it: an active postable asset account that is not a till, a vault, a cash-in-transit account
    or any other control account.
  - The same account serves both cash orders and closure bank payouts for that branch.
  - Setting it back to none returns the branch to the institution's accounts. Rows are never deleted.
- **Effective account.** `savings.bank_account_for(tenant, branch, purpose)` returns the branch's account. If the branch
  has none, it returns the institution's account: the cash order settings account for cash orders, or the closure
  settings account for closures.
  - The cash order and closure checks were changed in place to require the effective account at request.
  - Cash orders and closures already asked for keep the account they were asked with; their postings use that account.
  - A branch with its own account can offer bank payouts for closures even if the institution has no closure bank
    account. The payouts payable account is still needed.
- **History.** A trigger keeps every change: branch, account before and after, who and when. The history is never
  changed or deleted, and the application role can only read it.
- **API.**
  - `GET /api/v1/savings/branch-bank-accounts`: each active branch with its own account and the effective accounts.
    Open to finance, operations, supervisors and branch managers.
  - `PUT /api/v1/savings/branch-bank-accounts/{branchCode}` with `bankAccount` (empty or null returns the branch to the
    institution's accounts). Finance only.
  - `GET /api/v1/savings/branch-bank-accounts/history`.
- **Staff app.** A "Bank account per branch" section on the Cash orders page, with the change list.

## Safe defaults (can change after deployment)
- **Default:** no branch has its own account, so behaviour is unchanged until finance sets one.
- **Purpose:** one account per branch serves both purposes, and the account is in the branch's currency only. Separate
  accounts per purpose or currency would be a later option.
- **Approval:** finance sets accounts without a second person, as with the institution-wide settings. Every change is
  kept.
