# ADR-0072: Head-office cash orders

Status: accepted (2026-12-13). Backlog item 16.

## Context
Branch vaults have cash limits (ADR-0067), and a vault over its limit is flagged with the excess to bank. Until now,
moving cash between a vault and the bank (banking the excess, or bringing cash in before a busy day) had to be done by
manual journal. That gave no approval, no record of the cash-in-transit (CIT) seal or bank slip, and no check that
the cash arrived.

## Decision
- **Accounts (finance).** A cash-in-transit account and a bank account.
  - The cash-in-transit account must be a new, unused, active, postable asset account. It becomes a control account,
    so manual journals cannot reach it.
  - The bank account must be an asset account that is not a till, a vault or another control account.
  - Each order keeps the accounts in force when it was asked for. The cash-in-transit account cannot change while
    orders are open.
- **Order.** A branch manager or operations asks for one of:
  - **TO_BANK:** bank the vault's cash.
  - **FROM_BANK:** cash for the branch vault.

  Each order has an amount and a reason. Only one order may be open per branch, currency and direction. A TO_BANK
  order cannot exceed what the vault holds.
- **Approval.** Operations or a supervisor who did not ask approves, or rejects with a reason. An order not yet
  dispatched can be cancelled with a reason.
- **Dispatch, on the business date, with a reference.**
  - TO_BANK (the CIT seal number): vault → cash in transit. The vault is never left below zero.
  - FROM_BANK (the bank withdrawal reference): bank → cash in transit.
- **Receipt, on the business date, by someone other than the dispatcher, with a reference.**
  - TO_BANK (the bank deposit slip): cash in transit → bank.
  - FROM_BANK (the vault receipt): cash in transit → vault.
- **Database checks.**
  - Every step and every person rule above.
  - Each entry has source `CASH_ORDER` and is exactly two lines of the order's amount, at the branch, between the
    right accounts. A `CASH_ORDER` entry must belong to an order.
  - Nothing changes once an order is received, rejected or cancelled, and nothing is deleted.
- **Reconciliation.** A new CASH_IN_TRANSIT check: the account's balance equals the orders dispatched and not yet
  received.
- **API and staff app.**
  - API: `/api/v1/savings/cash-order-settings` and `/api/v1/savings/cash-orders` with
    approve, reject, cancel, dispatch and receive.
  - Staff app: a "Cash orders" page for branch managers, operations, supervisors and finance, with the accounts, the
    request form, open orders with their next step, and history.

## Safe defaults (can change after deployment)
- **Differences:** the amount received must equal the amount sent. A shortage found at the bank or in the vault is
  handled outside the order (as a vault count difference or a manual journal), and is a later enhancement.
- **Bank accounts:** one per institution; per-branch bank accounts are a later option.
- **Who dispatches and receives:** the database requires two different people at those steps and leaves which roles
  to local practice. Expected practice: the branch manager dispatches TO_BANK orders and confirms FROM_BANK receipts;
  finance or operations confirms bank deposits and dispatches withdrawals.
- **No monitoring alert yet** for an order in transit for too long; the cash-in-transit reconciliation and the open
  orders list show it.
