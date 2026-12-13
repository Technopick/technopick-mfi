# ADR-0081: Insider lending controls and the insider lending report

Status: accepted (2026-12-13). Follow-up to ADR-0076 (insider and off-balance-sheet registers).

## Context
Section 35 of the Sacco Societies Act lets a Sacco lend to its employees and directors only on the conditions that
apply to other members, never on more favourable terms. Insiders must also not take part in deciding their own loans.
The insider register (ADR-0076) recorded who the insiders are, and kept them from guaranteeing loans, but nothing
stopped:
- an insider borrowing on a product other members cannot take;
- an employee who signs in to the platform submitting or approving their own application.

SASRA's circular SASRA/GG/3/2026 of 24 November 2026 also tells Saccos not to keep any insider who has a
non-performing loan.

## Decision
- **Sign-in (V74).** An insider entry may record the insider's own sign-in (`user:<login>`). It is fixed once recorded,
  like the rest of the entry.
- **Products open to all members.**
  - Every loan product is open to all members by default.
  - Finance can mark a product as not open to all members, with a reason. It is changed only through
    `lending.set_product_access`, and the database keeps every change; the history is never changed or deleted.
- **Rules, enforced by the database** on loan applications at submission and again at approval:
  - `INSIDER_TERMS`: a member who is an insider may borrow only on a product open to all members.
  - `INSIDER_OWN_LOAN`: an insider never submits or approves their own application.
  - "Insider" here means a register entry, pending or confirmed, that is current on the business date. The duty starts
    when the role does, not when the entry is confirmed.
- **Report.**
  - `membership.insider_lending` lists every confirmed insider on a closed day, with each loan outstanding in that day's
    end-of-day snapshot: product and whether it is open to all, rate, principal, outstanding, arrears, days past due,
    classification and whether the loan is non-performing.
  - It also shows who submitted and approved the loan, and flags an approval by the insider's own sign-in.
  - API: `GET /api/v1/regulatory/insider-lending?date=` for finance and supervisors. Without a date it uses the last
    closed day.
  - Product access: `GET /api/v1/regulatory/loan-product-access` (finance and supervisors) and
    `PUT /api/v1/regulatory/loan-product-access/{code}` (finance only).
- **Monitoring.** The health snapshot (changed in place) publishes `mfi_insiders_with_npl`: current insiders with a
  substandard, doubtful or loss loan at the last closed day. Alert MfiInsiderNonPerformingLoan is a warning after an
  hour, with a promtool test and a runbook section.
- **Staff app.** The Insiders and contingencies page has:
  - the sign-in field on the insider form;
  - the insider lending report, with a closed-day picker and CSV download, non-performing loans first, and a warning;
  - a "Loan products open to all members" table, where finance restricts or opens a product with a reason.

## Safe defaults (can change after deployment)
- All products are open to all members, so nothing changes until finance restricts one.
- Loans made before a product was restricted are not changed. The report counts them (`restrictedProductLoans`) for a
  person to review.
- A non-performing insider loan raises a warning only. The board decides what happens; nothing is blocked.

## Consequences and limits
- An insider is only recognised as an insider once they are in the register.
- Their own application is only recognised if their sign-in is recorded.
- Individual terms beyond the product (for example a waived fee) are not modelled here, because the platform takes
  rates and fees from the product.
- Board approval of insider loans and limits on total insider lending are not built. They wait on the pilot's policy.
