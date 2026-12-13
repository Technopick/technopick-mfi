# ADR-0083: A fee on member exits

Status: accepted (2026-12-13). Follow-up to ADR-0042 (member exit) and ADR-0075 (closure fee, which does not apply to
exits).

## Context
Many Saccos' by-laws charge a fee when a member leaves. The closure fee (ADR-0075) covers closing one account while the
member stays, but a member's exit refunded everything with no fee.

## Decision
- **Settings (V76).** In the exit settings, finance sets a flat exit fee and its fee income account.
  - The fee is 0 by default, at most 100,000, with at most 2 decimals.
  - The income account must be an active, postable INCOME account, checked by the database. A fee above 0 needs one.
  - If a later save leaves out the fee and the account, they keep their current values.
- **Approval.** When the exit is approved, the fee in force is charged, but never more than the member's refund.
  - `refund_total` is now what the member is owed after the fee: the refund payment and the MEMBER_REFUNDS_PAYABLE
    reconciliation use it unchanged.
  - The exit request records `exit_fee` and the income account. Exits approved earlier carry 0.
- **Posting.**
  - The exit entry credits fee income with exactly the fee and refunds payable with exactly the rest.
  - If the member has money in more than one branch, the fee is taken branch by branch until it is covered.
  - The exit check (`membership.check_exit`) is redefined to count both. It refuses a fee other than the one in force
    capped at the refund (`EXIT_FEE`). Every earlier rule is kept.
- **API.** `exitFee` and `exitFeeIncomeAccount` on the exit settings. `exitFee` on each exit. `exitFeeToday` on a
  member's position, where `refundToday` is now after the fee.
- **Staff app.** The Members leaving page has the fee and its account in the exit settings. It shows "after the exit fee
  of ..." on a member's position, and the fee under each approved exit's refund.

## Safe defaults
- No fee until finance sets one.
- The fee is charged at approval, at the amount then in force, not the amount when the member asked to leave.
- No fee is charged on a refund of 0.
