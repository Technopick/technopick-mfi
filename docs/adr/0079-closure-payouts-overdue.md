# ADR-0079: An alert for closure payouts left unpaid

Status: accepted (2026-12-13). Follow-up to ADR-0075 (closure payouts by M-Pesa or bank).

## Context
An approved M-Pesa or bank closure payout waits in the closure payouts payable account until finance or operations
records its payment (ADR-0075). The member's account is already closed, so a forgotten payout means a member who is
owed money and is not paid. Reconciliation kept the money visible, but nothing flagged how long it had waited.

## Decision
- **Setting (V72).** Finance sets the most business days a payout may wait, `max_payout_days`. It defaults to 5 and
  can be 1 to 60. Days are counted on the business date from the approval date. Leaving the setting out of a save keeps
  its value.
- **Overdue list.** `savings.closure_payouts_overdue(tenant)` lists approved M-Pesa or bank payouts above zero, with no
  recorded payment, that have waited longer than allowed.
- **Monitoring.**
  - The health snapshot publishes the count as `mfi_closure_payouts_overdue`; the snapshot was changed in place.
  - Alert MfiClosurePayoutOverdue is a warning after one hour, with a promtool test.
  - The runbook entry says what to do: record the payment if it was made, pay it and record it if it was not, or tell
    the branch manager if it cannot be paid.
  - The monitoring runbook's figures table now lists this figure and the cash-in-transit figure from ADR-0074.
- **API.**
  - The closure settings take and show `maxPayoutDays` and show `payoutsOverdue`.
  - Each closure shows `daysWaiting` while its payout waits, and `overdue`.
- **Staff app.** The Account closures page has the setting, a warning with the count of overdue payouts, and an
  "overdue" line on each payout waiting too long.

## Safe defaults (can change after deployment)
- **Days:** 5 business days, counted from approval.
- **Severity:** the alert is a warning, not paging.
- **No automatic action:** a payout is never returned to the member's account or cancelled automatically.
