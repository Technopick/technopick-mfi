# ADR-0076: Insider and off-balance-sheet registers for Form 8

Status: accepted (2026-12-13). Follow-up to ADR-0064 (financial statement forms 6 to 8).

## Context
Form 8 (other disclosures) has two parts the platform did not record:
- part 2, insider loans and advances to directors and employees;
- part 3, off-balance-sheet items: guarantees and commitments, and other contingent liabilities.

Until now Form 8 showed both as "not recorded" and asked finance to fill them in by hand.

Section 35 of the Sacco Societies Act lets a Sacco lend to its employees and board members only on the same terms as
other members. The Act also bars directors, officers and employees from guaranteeing loans made by the Sacco.

## Decision
- **Insider register (V69).**
  - Finance or a supervisor records a member as DIRECTOR (a member of the board or supervisory committee) or EMPLOYEE.
    The entry gives the position, a reason or source, and the date the member became an insider. That date cannot be
    after the business date.
  - A different finance user or supervisor confirms it, or rejects it with a reason.
  - A confirmed entry is ended with its last day, no later than the business date, and a reason.
  - What was recorded never changes, and nothing is deleted.
  - Each member has at most one open entry per category.
- **Off-balance-sheet register (V69).**
  - Finance records an item: guarantee or commitment, or other contingent liability. The item has a description,
    counterparty, reference (unique among open items), amount in the base currency, and start date.
  - Confirming, rejecting and ending work as for insiders. A new amount is recorded as a new item.
- **Form 8.**
  - Part 2, at each date (current and prior year), is the outstanding principal of the loans of members who were
    confirmed insiders on that date, taken from that day's end-of-day snapshot.
  - A member who is both a director and an employee is counted once, as a director.
  - Part 3 is the confirmed items open on that date.
  - The notes say how the figures are built, warn when no insiders are registered, and say how many entries wait for
    confirmation. Waiting entries are not counted.
  - The register's signatures (ADR-0063) protect a submitted form: a later backdated entry changes the figures, so the
    signatures no longer match.
- **Insiders as guarantors.** A pledge by a registered insider (pending, or confirmed and current) is refused by the
  database (INSIDER_GUARANTOR). Finance can allow it with a setting, which is off by default. The insider list shows each
  insider's loans at the last closed day and how many loans they guarantee, so existing pledges can be reviewed.
- **API.**
  - `GET/POST /api/v1/regulatory/insiders` and `/off-balance-items` (`?all=true` includes ended and rejected entries).
  - `POST .../{id}/confirm`, `/reject` and `/end`.
  - `GET/PUT /api/v1/regulatory/insider-settings`.
- **Staff app.** A new "Insiders and contingencies" page for finance and supervisors has record forms, confirm, reject
  and end actions, and the guarantee setting.

## Safe defaults (can change after deployment)
- **Insider loans:** only outstanding principal counts. Accrued interest, undrawn approved loans and insider deposits
  are not included. Family members and companies linked to insiders are not registered as separate categories.
- **Terms:** whether insider loans are on terms no more favourable than other members' is not checked automatically.
  The register makes such loans visible for that review.
- **Who maintains the registers:** finance and supervisors maintain the insider register; finance records
  off-balance-sheet items.
- **Commitments:** approved loans not yet disbursed are not added automatically to guarantees and commitments.

## Consequences
- **Form 8:** it can now be prepared without manual figures, once the registers are kept up to date.
- **SASRA insider lending reports:** these are separate non-periodic reports and are not built. The register is the
  base for them.
