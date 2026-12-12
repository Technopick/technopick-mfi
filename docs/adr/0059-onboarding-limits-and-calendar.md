# ADR-0059: Till cash limits and the calendar in the onboarding file

- Status: Accepted (increment 59, 2026-12-12). Extends ADR-0047 (onboarding), ADR-0054 (till limits) and ADR-0058
  (calendar).

## Context
A new institution came out of onboarding with no till cash limits and no calendar. Both had to be entered by hand
after go-live by one supervisor, outside the reviewed file, so the first days could run with tills that the vault
could fill without limit and with instalments falling due on public holidays counted as late.

## Decision
- The definition file gains two optional parts, checked with the rest of the file and reported together:
  - `tills[].max_cash`: an amount above zero, set by the file's reviewer (recorded as `onboarding:<reviewer>`). A
    till without one is a warning, not an error.
  - `calendar`: `saturday_closed`, `sunday_closed` (true or false, open by default) and `holidays[]` of `date`
    (after the go-live date, within two years, one per date) and `name`. No holidays is a warning.
- `onboarding.apply` writes the limits, the weekend settings and the holidays in the same transaction as everything
  else, so a dry run proves them against the database's own rules (V51 holiday rules, V47 limit rules).
- The existing checks are kept unchanged (`onboarding.validate_base`); the new checks sit beside them and
  `onboarding.validate` returns both.
- Holidays are not preloaded or computed: the preparer copies them from the gazette, and the reviewer checks them.
  The TEST-ONLY example carries fixed-date 2027 holidays marked "check the gazette".
- Vault limits are not part of the file because vault limits do not exist yet (backlog item 12).

## Consequences
- Files without the new parts still apply, with two kinds of warning.
