# ADR-0069: Savings interest rates that change from a date, tiered by balance, and withholding tax exemptions

Status: accepted (2026-12-12). Backlog item 14.

## Context
Savings interest (ADR-0018) used one flat rate and minimum balance per product, stored on the product. Changing the rate
meant editing the product, which takes effect at once, has no second approval, and leaves no record of what rate applied
on which day. SACCOs announce rate changes in advance (usually by board resolution, often from the start of a quarter)
and commonly pay higher rates on larger balances. Withholding tax was always the product's rate, but some members
(registered charities, exempt institutions) hold KRA exemption certificates and must be paid gross.

## Decision
- **Rate schedules.** Finance proposes a schedule for a savings product:
  - a start date after the business date;
  - 1 to 10 tiers, each a minimum balance (the first may be 0) and a yearly rate from 0 to 100;
  - a reason (for example the board resolution).

  A different person (finance or a supervisor) approves it before its date, or rejects it with a reason. Only one
  proposal per product may wait at a time, and only one approved schedule may start on a given date. An approved
  schedule can be cancelled, with a reason, until its date; after that a new schedule replaces it. Nothing is edited or
  deleted (V62 SR1, SR2).
- **Which rate applies.** On each day the latest approved schedule that has started applies. The whole balance earns
  the rate of the highest tier it reaches (not a blended rate per band); a balance below the first tier earns nothing.
  Before any schedule starts, the product's flat rate and minimum balance apply, so existing products keep working
  unchanged (SR3). `savings.rate_for(tenant, product, date, balance)` is the single source of the rate.
- **Enforcement.** The interest accrual check now requires the accrual's rate to equal `rate_for` on that day for the
  ledger balance (`INTEREST_ACCRUAL_MISMATCH` otherwise). End of day looks at products that can earn on the day
  (`savings.product_earns`) and accrues each account at its own tier's rate, skipping balances whose rate is 0.
- **Tax exemptions.** Finance requests an exemption for a member: certificate reference, reason, valid from and,
  optionally, valid to. A different person approves or rejects it (with a reason). One exemption per member may be
  pending or active at a time. An active exemption is revoked with a reason, from the business date of revocation;
  days before that stay exempt. Nothing is edited or deleted (TX1).
- **Which tax applies.** `savings.tax_rate_for(tenant, account, date)` is 0 on days an exemption covers and the
  product's withholding rate otherwise. The interest posting check uses it at the period end; the member exit and account
  closure checks and previews use it at the business date (TX2).
- **API.** `GET /api/v1/savings/rates` (products with their flat rate and schedules); `POST /api/v1/savings/rates`;
  `POST .../rates/{id}/approve|reject|cancel`; `GET`/`POST /api/v1/savings/tax-exemptions`;
  `POST .../tax-exemptions/{id}/approve|reject|revoke`. Finance proposes and requests; finance or a supervisor who did
  not propose decides, cancels or revokes; operations can read. Every change writes an outbox event.
- **Staff app.** A "Savings rates" page: products with their schedules and status (in force, pending, approved),
  the proposal form with tiers, decisions, and the exemptions list with request, approve, reject and revoke.

## Safe defaults (can change after deployment)
- With no schedules and no exemptions, interest and tax are exactly as before.
- Whole-balance tiering. If a SACCO's policy is banded (each slice of the balance at its own rate), that is a new
  option on the schedule, not a change to existing ones.
- An exemption covers all of a member's savings accounts. Per-account exemptions can be added if needed.
- The flat rate on the product stays as the fallback and is still changed through product setup (onboarding).

## Consequences
- The rate paid on any day can be explained from approved records, which helps with audits and member complaints.
- Fixed deposits keep their own contracted rates (ADR-0040); this does not change them.
- Exemption certificates are recorded by reference only; the certificate document itself stays in the member file.
