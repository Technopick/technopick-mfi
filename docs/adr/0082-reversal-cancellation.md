# ADR-0082: Cancelling a manual journal's scheduled reversal

Status: accepted (2026-12-13). Follow-up to ADR-0065 (recurring and auto-reversing journals).

## Context
A manual journal can carry a reversal date, and end of day posts the mirror entry on that date (ADR-0065). An accrual
sometimes becomes permanent before then, for example when the invoice arrives. Finance had no way to stop the
reversal, so it was posted and a new journal was needed to undo it. Stopping a reversal changes the ledger, so it
needs a second person.

## Decision
- **Request (V75).** Finance asks to cancel the reversal of a posted journal, with a reason of at least 10 characters.
  - The reversal date must still be after the business date, and the journal must not be reversed.
  - A journal has at most one open request.
- **Decision.**
  - Finance or a supervisor who did not ask approves, or rejects with a reason.
  - Approval is refused once the reversal date has come.
  - A rejected request can be followed by a new one. A request is never changed after its decision, and never deleted.
- **Effect.**
  - End of day leaves out a journal whose cancellation is approved.
  - The database also refuses to record its reversal (`MANUAL_JOURNAL_REVERSAL_CANCELLED`). The reversal check was
    changed in place.
- **Not stopped:** a request still waiting on the reversal date does not stop the reversal. The reversal is posted as
  scheduled, and the request can then only be rejected.
- **API.**
  - Finance asks with `POST /api/v1/accounting/manual-journals/{id}/reversal-cancellation`.
  - Finance or a supervisor decides with `/approve` or `/reject` on the same path.
  - The journal view carries the latest request in `reversalCancellation`.
  - Outbox events: `ReversalCancellationRequested`, `ReversalCancelled`, `ReversalCancellationRejected`.
- **Staff app.** In the Manual journals page's "Recently posted" table, the reversal column offers "Cancel reversal"
  with a reason. It shows the waiting request with Approve cancellation and Reject (not to the person who asked), and
  marks a cancelled reversal with its reason and approver.

## Safe defaults
- Only finance asks. Finance or a supervisor decides, as for the journals themselves.
- Recurring templates' next-day reversals can be cancelled the same way, on their journal's date.
