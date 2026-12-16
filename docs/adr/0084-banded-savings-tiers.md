# ADR-0084: Banded savings rate tiers

Status: accepted (2026-12-16). Follow-up to ADR-0069 (savings rates that change from a date, tiered by balance).

## Context
ADR-0069's tiers apply to the whole balance: the tier the balance reaches sets the rate for all of it. Many Saccos
instead pay by band, where each slice of the balance earns its own tier's rate. The two give different interest. For
example, with tiers of 2% from 0 and 7.3% from 10,000, a balance of 20,000 earns 4.00 a day under whole-balance tiers
and about 2.55 under banded tiers.

## Decision
- **How the tiers apply (V77).** A rate schedule says how its tiers apply, and this is fixed once proposed:
  - `WHOLE_BALANCE` (the default, as before);
  - `BANDED`.
- **The banded amount.** `savings.banded_daily` gives a banded day's exact interest:
  - the sum over tiers of the slice above the tier's minimum and below the next tier's minimum, times the tier's rate,
    divided by 36,500 and rounded to 10 places;
  - a balance below the lowest tier earns nothing;
  - the result is null when the schedule in force is not banded.
- **Accruals.**
  - `savings.interest_accrual` keeps the banded amount in `banded_exact`. The generated `daily_exact` uses it when
    present; it was dropped and re-added, and existing rows recompute identically.
  - For a banded schedule, the accrual's `rate` is the highest rate among the tiers the balance reaches (`rate_for`).
  - The accrual check (redefined) requires `banded_exact` to be exactly the banded amount, or null when the schedule is
    not banded. It rounds the period from the exact amounts as before, so interest credits, closures and exits need no
    change.
  - End of day takes the banded amount from the database.
- **API and staff app.** `tierMethod` on a proposal (default WHOLE_BALANCE) and on each schedule. The Savings rates page
  has "How the tiers apply" in the proposal form, and says "banded: each slice of the balance earns its own tier's
  rate" on banded schedules.

## Safe defaults
- Existing and new schedules are whole-balance unless finance chooses banded.
- A product's flat rate (no schedule) is unchanged.
