# ADR-0075: Closure payouts by M-Pesa or bank transfer, and a closure fee

Status: accepted (2026-12-13). Follow-up to ADR-0057 (closing one savings account).

## Context
Closing one savings account (ADR-0057) could only pay the member into another of their accounts or in cash from a
till. A member closing their last account at a branch, or one who does not want cash, had no other way to be paid.
Saccos also commonly charge a fee for closing an account.

## Decision
- **Settings (finance only).** Four settings:
  - a closure payouts payable account: a liability that is new when first chosen, then a control account only
    closures post to;
  - the bank account bank payouts are paid from: an asset, not a till, vault or control account;
  - a flat closure fee, from 0 to 100,000, defaulting to 0;
  - the income account the fee goes to, required when the fee is above 0.

  M-Pesa payouts need the payable account. Bank payouts also need the bank account. The payable account cannot change
  while closures that use it are waiting for a decision or a payment.
- **Asking for a closure.** Besides transfer and cash, staff may choose:
  - M-Pesa, which pays the member's registered phone. The request stores the masked number.
  - Bank transfer, to a bank, account number (4 to 34 letters, digits or dashes) and account name given on the request.

  The request keeps the payable and bank accounts and the fee in force at the time. The quote shows the fee, which
  payout methods are available, and the masked phone.
- **Fee.** At approval the fee charged is the fee set on the request, capped at what the account pays out (balance plus
  interest less tax). A small account is never driven negative. The payout is the balance plus interest, less tax and
  the fee. The CLOSURE entry credits the fee to the fee income account.
- **Approval.** For M-Pesa and bank payouts, approval closes the account and credits the payout to payouts payable.
  The closure shows `payoutStatus` AWAITING_PAYMENT; a payout of 0 has no status.
- **Payment.** FINANCE or OPERATIONS records the payment on the business date. They cannot be the person who asked.
  - For M-Pesa: the 10-character receipt (unique) and an active B2C short code in the account's currency.
  - For bank transfers: a reference of 4 to 40 characters.

  One CLOSURE_PAYOUT entry moves the payout from payouts payable to the B2C clearing account or the bank. It is
  recorded once and never changed (PAID).
- **Database checks (V68).** The database checks:
  - the settings' account classes and the rule that the payable account is new;
  - that the request uses the settings in force;
  - the fee at approval;
  - the payout arithmetic, now including the fee;
  - the CLOSURE entry lines, now including the fee and payable lines;
  - that the payment is two lines of exactly the payout, recorded on the business date by someone who did not ask;
  - that a CLOSURE_PAYOUT entry belongs to a closure.

  The payable account is a control account, so manual journals cannot reach it.
- **Reconciliation.** New check CLOSURE_PAYOUTS_PAYABLE compares the payable account with the payouts approved and not
  yet paid.
- **API.**
  - `GET/PUT /api/v1/savings/closure-settings`.
  - `POST /api/v1/savings/account-closures/{id}/payment`.
  - `GET /api/v1/savings/account-closures?awaitingPayment=true`.
  - The closure request takes `bankName`, `bankAccount` and `bankAccountName`.
  - Quotes and closures show `fee`, the payout details and the payment.
- **Staff app.** The close-account panel offers M-Pesa and bank transfer when they are set up, and shows the fee. The
  Account closures page lists payouts waiting to be paid (finance and operations record the reference), flags the
  number and amount waiting, and holds the settings form. Finance and operations now see the page in the menu.

## Safe defaults (can change after deployment)
- **Fee:** 0 by default. It is flat (no percentage) and charged on transfer and cash closures as well. Member exits
  (ADR-0042) charge no closure fee.
- **M-Pesa:** payouts are paid from the M-Pesa portal and recorded, as for credit refunds (ADR-0071). Automatic B2C
  sending needs approval to connect to the live network, so it is not built.
- **Bank:** one bank account per institution; per-branch bank accounts are a separate backlog item.
- **No cancel after approval:** the account is already closed. A payout that cannot be paid waits in payable,
  reconciled and flagged, until finance pays it. Returning it to the member is decided case by case, by a manual
  process outside this flow.

## Consequences
- **Visibility:** money owed to members after a closure is visible, reconciled every end of day, and cannot leave the
  payable account other than through a recorded payment.
- **Not built:** there is no monitoring alert yet for payouts waiting many days. The page and the reconciliation list
  them.
