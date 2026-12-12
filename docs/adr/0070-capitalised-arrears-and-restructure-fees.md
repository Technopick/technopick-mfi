# ADR-0070: Capitalised arrears and restructure fees

Status: accepted (2026-12-12). Backlog item 15 (first half).

## Context
A restructure (ADR-0037) plans the unpaid principal again but leaves overdue interest and penalties due at once. A
member who cannot pay the instalments usually cannot pay those arrears either, so SACCOs often fold them into the new
loan ("capitalise" them). Many also charge a restructure fee. Both change what the member owes under the contract and
how the loan is booked, so they must be controlled, visible and reconciled.

## Decision
- **Settings (finance).** Per institution: whether restructures may capitalise arrears (**off by default**) and the
  restructure fee. The fee is a flat amount plus a percentage (0 to 10%) of the principal outstanding, optionally
  capped, and is **0 by default**. Settings are changed, never removed.
- **Request.** A restructure request says whether to capitalise arrears. It carries the fee in force for the principal
  outstanding at the request; the database recomputes and checks the fee. Neither changes after the request.
  A prepayment can do neither.
- **Approval (the second person).** On approval, on the request date:
  - **Capitalising:** the interest accrued and not paid, and the unpaid penalties, on instalments due on or before the
    business date are paid by an `INTERNAL` repayment `CAPITALISE:<reschedule>`. Its entry is Dr loan principal,
    Cr interest receivable, Cr penalty receivable. Arrears, days past due, closure and the receivable reconciliations
    therefore all see them as paid; only principal remains overdue.
  - **Fee:** a separate entry, Dr loan principal, Cr the product's fee income account.
  - Both amounts are recorded in `lending.loan_capitalisation`, and the new schedule plans them with the unpaid principal.
- **Contract principal.** What was disbursed plus everything capitalised (`lending.loan_contract_principal`). Every
  schedule version must sum to the contract principal as of that version. Principal outstanding, end-of-day snapshots
  and the LOAN_PRINCIPAL reconciliation use it.
- **Database checks.** The database checks the repayment, its allocations, both entries' accounts and amounts, that
  nothing overdue but principal is left after capitalising, and that an approved restructure with a fee has its
  record. A `CAPITALISE:` repayment exists only for an approved restructure that asked to capitalise.
- **Interest in suspense.** Capitalising is refused while the loan holds interest in suspense (ADR-0031): interest
  that was never recognised as income must not become principal. Such loans can still be restructured without
  capitalising.
- **API and staff app.**
  - `GET`/`PUT /api/v1/lending/restructure-settings` (finance writes; officers, managers and supervisors read).
  - The reschedule request and preview carry `capitaliseArrears`. The preview shows the interest and penalties
    capitalised, the fee and the new principal; the reschedule view shows what was capitalised.
  - In the loan page's restructure panel, a "Capitalise overdue interest and penalties" box appears when allowed.
  - The Reschedules page holds the settings and is now open to finance.

## Safe defaults (can change after deployment)
- Capitalising is off and the fee is 0 until finance sets them.
- The fee is recognised as income when it is added to the loan. Under IFRS 9 a fee integral to the effective interest
  rate may need to be deferred and amortised; that would be a new posting rule, as for upfront fees (ADR-0014).
- Guarantee locks are not raised when principal grows: guarantors stay bound only for what they pledged
  (locks still fall as the loan is repaid, ADR-0044).
- Capitalised loans count as restructured (IFRS 9 stage 2 probation, ADR-0037). SASRA treatment of capitalised
  interest on non-performing loans needs compliance sign-off before capitalising is switched on.

## Consequences
- Repayment reports list capitalisation as an `INTERNAL` repayment with a `CAPITALISE:` reference; it moves no cash.
- The member sees a larger principal on the new schedule; the reschedule SMS (ADR-0037) announces it.
