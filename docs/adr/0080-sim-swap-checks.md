# ADR-0080: SIM-swap checks before M-Pesa loan payouts and PIN setups

Status: accepted (2026-12-13). Waits on an outside provider for production use (backlog tier 5).

## Context
In Kenya, a common fraud is to take over a member's phone number with a new SIM card. Two things in the platform then
reach the fraudster:
- an M-Pesa loan payout sent to the member's registered number (ADR-0012);
- a PIN setup or reset, whose window lets whoever holds the number choose the member's USSD PIN (ADR-0034).

Mobile networks and aggregators can say when a number's SIM last changed, but no provider has been chosen. The
platform side needs to be ready, off by default, with the provider added later.

## Decision
- **Settings (V73).**
  - A supervisor switches checks on or off for the institution and sets the hold period.
  - Checks are off by default. The hold period defaults to 7 days and can be 1 to 90.
  - A change applies to approvals made afterwards. Checks already recorded keep their hold period.
- **When a check is made.** With checks on, approving a B2C loan payout or a PIN setup records one check for the phone,
  in the same transaction. A deferred constraint trigger refuses the approval at commit if no check was recorded.
- **Answers.**
  - The integration runtime claims waiting checks from core (`/api/v1/integration/sim-swap-checks/due`). A claim with no
    answer is offered again after two minutes.
  - It asks the provider and reports either the last SIM change it knows of (or none), or a failure.
  - The outcome follows from the dates, and the database checks it:
    - CLEAR when there is no change within the hold period;
    - HELD (RECENT_SWAP) when there is one;
    - HELD (CHECK_FAILED) at the third failure.
  - The phone number is erased from the check once it has an outcome. Only the masked number stays.
- **What waits.**
  - A payout is not handed to the integration runtime until its check is CLEAR or RELEASED. The database also refuses
    to dispatch it before then.
  - A PIN window still opens at approval, but the database refuses the PIN choice until the check allows it. USSD tells
    the member to try again in a few minutes, or that setup is on hold and to visit the branch, in English or Swahili.
    The new USSD events are `SIM_SWAP_PENDING` and `SIM_SWAP_HELD`.
- **Holds.**
  - A branch manager, supervisor or operations person releases or blocks a held check with a reason of at least 10
    characters. They cannot be the person who asked for or approved the action; the API and the database both refuse
    this.
  - Releasing a payout sends it. Releasing a PIN setup lets the member choose a PIN.
  - Blocking a payout fails it with result code SIM_SWAP; no money is sent and the loan stays approved, so it can be
    paid another way. Blocking a PIN setup locks the PIN, so only a new approved setup opens it again.
  - Checks are never changed after a decision and never deleted.
- **Module boundary.** The checks live in a new `simswap` module. Payments and member each supply a `SimSwapOutcomes`
  handler, so `simswap` depends on neither and the module graph stays free of cycles.
- **Integration runtime.**
  - `SimSwapChecker` runs on a timer (`sim-swap-checker`) and talks to a `SimSwapProvider`.
  - The only provider built is a TEST-ONLY simulator, which answers from the number's last two digits.
  - Settings are `MFI_SIM_SWAP_ENABLED` (default false) and `MFI_SIM_SWAP_PROVIDER` (default none).
  - In production the startup checks refuse the simulator. They also refuse checks switched on with no provider.
- **Monitoring.**
  - The health snapshot (changed in place) publishes `mfi_sim_swap_checks_waiting` (no answer after 15 minutes) and
    `mfi_sim_swap_holds`.
  - Alerts MfiSimSwapCheckWaiting (after 15 more minutes) and MfiSimSwapHold (after 30 minutes) are warnings, each with
    a promtool test and a runbook section.
- **Staff app.** A new page, "SIM-swap checks", is open to branch managers, supervisors and operations. It shows the
  settings (a supervisor changes them), a warning when anything is held, and the checks with Release and Block.

## Safe defaults (can change after deployment)
- **Off** until a provider is connected and approved, and a supervisor switches checks on.
- **Hold period:** 7 days.
- **Provider failure:** three failed attempts hold the action. It is never let through on a failure.
- **Not checked:**
  - USSD logins with an existing PIN;
  - staff-recorded M-Pesa refunds and closure payouts, which staff send by hand from the M-Pesa portal.

## Consequences
- With checks on and no provider answering, every payout and PIN setup waits. The startup checks and the
  MfiSimSwapCheckWaiting alert make this visible.
- A SIM change after the check but before the member chooses a PIN is not caught. The window lasts 24 hours by
  default.
- The real provider's adapter (Safaricom or an aggregator) is a new `SimSwapProvider`. It needs its credentials in the
  secret store and approval before it connects to a live network.
