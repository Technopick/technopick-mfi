# ADR-0085: Withholding tax exemptions for one savings account

Status: accepted (2026-12-16). Follow-up to ADR-0069 (withholding tax exemptions per member).

## Context
ADR-0069 exempts a member from withholding tax on the interest of all their savings accounts. Some exemptions
cover only one account, for example a pension or a group account held under a member's number, while the member's
other savings stay taxed.

## Decision
- **Which accounts (V78).** An exemption names one of the member's savings accounts, or none, which means all the
  member's accounts as before.
  - The account must belong to the member and must not be closed when the exemption is asked for.
  - The account never changes once requested, like the rest of the request.
- **No overlap.**
  - At most one open (pending or active) exemption per account.
  - An open exemption for all accounts excludes any account exemption for that member, and the other way round.
  - The database holds a per-member lock while it checks, so two requests at once cannot both pass.
- **Tax in force.** `savings.tax_rate_for` is 0 for an account only under an exemption for all the member's accounts
  or for that account. Interest credits, account closures and member exits already use this function, so they need
  no change.
- **API and staff app.**
  - `accountNumber` is optional on a request, and is shown on each exemption (missing means all accounts).
  - The Savings rates page has "Account number (empty for all the member's accounts)" in the request form and a
    "Covers" column.

## Safe defaults
- Existing exemptions cover all the member's accounts, as before.
- A request without an account number behaves exactly as before.

## Open for the institution
- Which certificates are accepted for an account-only exemption.
