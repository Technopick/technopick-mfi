# ADR-0071: Refunds of loan credit in cash and by M-Pesa

Status: accepted (2026-12-13). Backlog item 15 (second half).

## Context
Credit left on a closed loan (overpayments, early settlement) could only be refunded into one of the member's savings
accounts (ADR-0032). Members without a savings account, or who want the money in hand, had to be served outside the
system. M-Pesa is how most members are paid. Automated B2C payment (the disbursement pipeline, ADR-0012/0039) is
built but still runs against the TEST-ONLY simulator; sending real money needs approval to connect to the live network.

## Decision
- **Three ways to pay** a refund of credit on a closed loan. One person asks, another (a supervisor) approves or
  rejects:
  - **Savings** (as before): paid at approval into one of the member's active savings accounts.
  - **Cash:** paid at approval from the asking person's own open till at the loan's branch (Dr loan overpayment,
    Cr the till's cash account). A teller may ask, but only for cash. The till cannot close while the refund waits;
    approval is refused if the till has closed.
  - **M-Pesa:** to the member's registered phone (shown masked).
    - Approval reserves the credit but moves no money.
    - Finance or operations pays the member (from the M-Pesa portal for now), then records the receipt and the B2C
      account it came from on the business date. Recording the payment posts Dr loan overpayment, Cr that account's
      clearing account.
    - The person who asked cannot record the payment. A receipt is used once.
    - An approved refund that was not paid is cancelled with a reason, which frees the credit.
- **Credit.**
  - `lending.loan_credit` (credit available to refund) now excludes reserved M-Pesa refunds.
  - `lending.loan_credit_held` (what the ledger still holds) feeds the LOAN_OVERPAYMENT reconciliation, so a reserved
    refund still reconciles until it is paid.
- **Exit.** A member cannot leave while an approved M-Pesa refund waits to be paid (a new exit blocker). It is added
  to `membership.blockers` in place, keeping the earlier changes.
- **Database checks.** Each method names exactly its destination. Payment and cancellation are allowed only from an
  approved M-Pesa refund; nothing changes after that. Every entry moves exactly the amount from the overpayment account
  to the savings account, the till cash account or the B2C clearing account, with no other lines.
- **API and staff app.**
  - The refund request takes `method` (`SAVINGS` by default).
  - New endpoints `POST .../credit-refunds/{id}/payment` (finance, operations) and `.../cancel` (finance, operations,
    supervisor). The list also shows PAID and CANCELLED refunds.
  - The loan page lets managers and operations choose how to pay; tellers ask for cash.
  - The Credit refunds page (now open to finance) has a "Waiting for M-Pesa payment" section to record receipts or
    cancel.

## Safe defaults (can change after deployment)
- M-Pesa refunds are paid by a person and recorded, not sent automatically. Sending them through the B2C pipeline
  (automatic dispatch, result and status queries) is a later step that needs approval to connect to the live network.
- No limit on cash refunds beyond the till's own rules; large cash refunds may need a threshold like teller
  withdrawals.
- The M-Pesa statement reconciliation (ADR-0038) shows a refund's B2C line as an exception until it is linked to the
  refund's journal entry.
