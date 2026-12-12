# ADR-0067: Vault cash limits, a required vault count frequency, and alerts for tills and vaults over their limits

Status: accepted (2026-12-12). Backlog item 12.

## Context
Tills have cash limits (ADR-0054), and the vault never fills a till above its limit. A till can still go over through
member deposits, which are never refused; it was flagged on the teller page but alerted nobody. Branch vaults had no
limit at all, although their insurance cover is finite. Vault counts with a second person existed (ADR-0055), but
nothing required them to happen, so a vault could go uncounted indefinitely.

## Decision
- **Vault limits.**
  - A supervisor sets the most cash a branch vault should hold.
  - The limit is never removed, only changed, and stays with its vault (V60 VL1).
  - Unlike till top-ups, nothing is refused: cash returned from tills has to go somewhere. A vault over its limit is
    shown on the teller page with the excess ("bank the excess") and alerted.
  - The onboarding file accepts `branch_cash[].max_cash`, set by the file's reviewer, and warns when it is missing.
- **Count frequency.**
  - Each vault must have a confirmed count every N closed business days: 7 by default, 1 to 31, set by a supervisor.
  - Tracking runs from a "track from" date, or else the tenant's first closed day.
  - A vault is overdue when its due date (last confirmed count + N, or track-from - 1 + N) is on or before the last
    closed day (VL2).
  - The teller page shows the due date and how many days a count is overdue.
- **Alerts.** The monitoring snapshot gains three figures (VL3), each with an alert and a runbook entry:

  | Figure | Alert | Severity | Fires after |
  |---|---|---|---|
  | `tills_over_limit` | `MfiTillOverLimit` | warning | 30 minutes |
  | `vaults_over_limit` | `MfiVaultOverLimit` | warning | 30 minutes |
  | `vault_counts_overdue` | `MfiVaultCountOverdue` | warning | 1 hour |

## Consequences
- The insurer's cover for tills and safes is visible and alerted, without ever stopping a member's deposit or a till's
  return of cash.
- The default of a count every 7 closed days is deliberately loose, so that new tenants are not flooded with alerts.
  The institution's cash policy (often a daily count) should set it at go-live, with "track from" at the go-live date.
- Head-office cash orders, which would let a branch bank its excess or request cash through the system, remain on the
  backlog (item 16).
