# ADR-0074: Cash order differences and cash in transit too long

Status: accepted (2026-12-13). Follow-up to ADR-0072 (head-office cash orders).

## Context
Cash orders (ADR-0072) required the amount received to equal the amount sent, and nothing flagged cash that never
arrived. In practice a bank sometimes counts less (or more) than the sealed bag says, and a bag can be delayed or lost.

## Decision
- **Amount counted on receipt.** The person confirming receipt (still not the dispatcher) records the amount counted.
  - If it differs from the amount sent, a reason of at least 10 characters is required.
  - The receipt entry moves the amount counted into the bank (TO_BANK) or vault (FROM_BANK) and takes the whole
    amount sent out of cash in transit.
  - A shortage is debited, or an overage credited, to the branch's shortage or overage account (the ones used for
    till and vault counts, ADR-0018/0055). A branch without that account cannot record a difference.
- **Database checks (V67).** Each entry's lines and amounts, two lines without a difference and three with one;
  received amount and reason. Cash in transit still reconciles to zero once the order is received.
- **Overdue cash in transit.** Finance sets how many days cash may stay in transit (default 2, from 1 to 30), counted
  on the business date from the dispatch date.
  - Orders past that are listed by `savings.cash_orders_overdue`, marked overdue on the Cash orders page with a
    banner, and published as the monitoring figure `cash_orders_in_transit_overdue`.
  - Alert `MfiCashInTransitOverdue` (warning after an hour), with a runbook entry: call the branch and the carrier;
    record the receipt if the cash arrived; otherwise treat it as a possible loss.
- **API.**
  - The receipt takes `receivedAmount` and `differenceReason` (both optional when the amounts agree).
  - Settings take `maxTransitDays` and return the overdue count.
  - Orders show `daysInTransit`, `overdue`, `receivedAmount` and `differenceReason`.

## Safe defaults (can change after deployment)
- **Who decides a difference:** it is recorded by the person confirming receipt; no second approval beyond the
  dispatcher/receiver separation. A threshold above which a supervisor must confirm the difference can be added.
- **Lost cash:** a bag that never arrives stays in transit (and keeps alerting). Writing it off is a manual journal
  decision by finance; cash in transit is a control account, so it would need a dedicated write-off step, not built
  yet.
