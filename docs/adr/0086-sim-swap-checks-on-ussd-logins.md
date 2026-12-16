# ADR-0086: SIM-swap checks on USSD logins

Status: accepted (2026-12-16). Follow-up to ADR-0080 (SIM-swap checks before M-Pesa loan payouts and PIN setups).
Waits on an outside provider for production use, like ADR-0080.

## Context
ADR-0080 checks for a recent SIM change before a loan payout or a PIN setup, but not when a member logs in on USSD with
the PIN they already have. Someone who takes over the number and knows or guesses the PIN could then see balances,
statements and loans, and send payment prompts.

## Decision
- **Settings (V79).**
  - A supervisor also switches on "Also check USSD logins" and sets how long a clear login check lasts.
  - Login checks are off by default and apply only while SIM-swap checks are on. A clear check lasts 24 hours by
    default, and can be 1 to 168.
- **When a check is made.**
  - With login checks on, a member dialling in starts a login check for their phone at the welcome screen, so the
    answer is often back by the time they type their PIN.
  - A check is not started when the member already has a valid clear or released one, or one waiting or on hold. Each
    member has at most one open login check; the database refuses a second.
- **After a correct PIN.**
  - A login check that is clear (answered within the validity) or released (decided within the validity) lets the
    member in.
  - A waiting check: "We are still checking your phone line. Please dial again in a few minutes." (English or
    Swahili).
  - A held check: the member is told that mobile banking is on hold and to visit the branch.
  - The events are `SIM_SWAP_PENDING` and `SIM_SWAP_HELD` with detail `login`.
  - A wrong PIN is handled as before and never reaches the check.
- **Database gate.** The database refuses to mark a USSD session's PIN as verified unless a login check allows it.
- **Answers and holds** work exactly as in ADR-0080: CLEAR, HELD (RECENT_SWAP or CHECK_FAILED), released or blocked
  with a reason by a branch manager, supervisor or operations person.
  - The member counts as the one who asked for the login (`ussd:<member number>`); no staff approved it.
  - Releasing lets the member log in for the validity. Blocking locks the member's PIN, so only a new approved PIN
    setup lets them in again.
- **What a login check guards.** Each check has a row in `member.ussd_login_check` (member and session), never changed
  or deleted. The app role cannot update or delete these rows.
- **Staff app.** The SIM-swap checks page has "Also check USSD logins" and "A clear login check lasts (hours)" in the
  settings, and shows "USSD login for member …" in the list.
- Monitoring needs no change: login checks count in `mfi_sim_swap_checks_waiting` and `mfi_sim_swap_holds`.

## Safe defaults
- **Off** until a supervisor switches it on, and only with SIM-swap checks on.
- **A clear check lasts 24 hours,** so a member waits for a check at most once a day.

## Consequences
- With login checks on and no provider answering, members cannot log in on USSD. The startup checks, the
  MfiSimSwapCheckWaiting alert and the setting being off by default guard against this.
- The first login of the day may ask the member to dial again if the provider is slow.
