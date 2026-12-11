# ADR-0057: Closing one savings account while the member stays

- Status: Accepted (increment 57, 2026-12-11). Extends ADR-0017 (savings accounts), ADR-0019 (savings interest) and
  ADR-0042 (member exit).

## Context
A savings account could only be closed as part of a full member exit. A member who wanted to close one of several
accounts (consolidating, or closing a dormant one) had no path: the balance could be withdrawn, but interest accrued
since the last monthly credit stayed behind, and the account stayed open. Nothing in the database stopped an account
being set to CLOSED with money in it.

## Decision
- **Staff ask, a second person approves.** A teller, branch manager or supervisor asks with a reason and a payout. A
  branch manager or supervisor who did not ask approves or rejects (with a reason). Anyone allowed to ask may cancel
  (with a reason). One request per account waits at a time.
- **What the member gets:** the ledger balance plus interest accrued since the last monthly credit, less withholding
  tax at the product's rate, the same calculation as a member exit. The figures are fixed at approval, on the
  business date, and the database recomputes and checks them.
- **Where it goes:** into another active account of the same member at the same branch and currency, or in cash from
  the asking teller's open till at that branch. A till with a cash closure waiting cannot be closed, and the cash
  closure counts as a waiting item for the till. M-Pesa and bank payouts are not offered yet.
- **What stops it:** active holds (guarantees, payments in progress), teller transactions waiting for approval, an
  overdraft, and fixed deposits that pay into the account at maturity. These are shown before asking and checked again
  at approval.
- **Posting:** one `CLOSURE` entry moves the balance out of the account, gross interest out of interest payable, tax
  into the withholding tax account and the payout into the other account or out of the till. The database refuses any
  other shape, and any `CLOSURE` entry without an approved closure.
- **Closed means closed:** a savings account becomes CLOSED only through an approved closure or a member exit, it
  must be at zero, and it never reopens.
- Account page: "Close this account" with the quote, blockers and request. A new "Account closures" page lists waiting
  requests (approve, reject, cancel) and recent closures.

## Consequences
- Interest accrual and the monthly credit already skip closed accounts. The interest payable reconciliation now
  subtracts interest paid out by closures, as it does for exits (the first API test run found the difference).
- Member exit is unchanged and still closes every account at once.

## Not yet built
- Payout by M-Pesa or bank transfer, and closure fees.
- An M-Pesa payment that arrives for a closed account (it is not yet routed to suspense with a reason).

## Needs sign-off
Who may ask and approve, whether a closure fee applies, and whether dormant accounts with small balances may be closed
in bulk.
