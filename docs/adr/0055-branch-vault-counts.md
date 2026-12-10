# ADR-0055: Branch vault counts

- Status: Accepted (increment 55, 2026-12-10). Extends ADR-0018 (teller tills) and ADR-0054 (till counts).

## Context
Tills were counted at every close, but nothing checked the branch vault itself. Its balance was whatever
the ledger said after transfers to and from tills, so cash missing from the vault would go unnoticed until
an audit. Branch cash policy and the insurer expect the vault to be counted, by more than one person,
with the result recorded.

## Decision
- **A vault count is note by note.** It is written with its lines, in the currency's real notes and coins
  only, and they must add up exactly to the counted cash (`VAULT_COUNT_LINES`, `VAULT_COUNT_TOTAL`).
  Lines are written only while the count waits, and never change.
- **The expected figure is the ledger's**, taken by the database when the count is written
  (`savings.vault_cash`), on the business date. Only one count per branch vault waits at a time.
- **One person counts, another decides.** A teller, branch manager or supervisor counts. A branch manager
  or supervisor who did not count confirms or rejects. A rejection, or a confirmation with a difference,
  needs a reason; a level count can be confirmed without one.
- **A count can be confirmed only on its own business date and only while the vault is unchanged.** If
  any cash moved through the vault after the count, confirming is refused (`VAULT_COUNT_MOVED`, 409) and the
  count must be rejected and done again. This keeps the posted difference equal to what was actually found.
- **A confirmed difference is posted at once**, as a `VAULT_COUNT` journal entry dated the count's date:
  a shortage debits the branch shortage account and credits the vault; an overage debits the vault and
  credits the overage account. The database requires exactly this entry for a confirmed count with a
  difference and refuses any `VAULT_COUNT` entry that no confirmed count names (`VAULT_COUNT_POSTING`).
- Counts, decisions and lines are never deleted; `VaultCounted` and `VaultCountConfirmed` events are
  written to the outbox.
- The Teller page shows a "Branch vaults" section: each vault's cash by the ledger and its last confirmed
  count, the note grid (shared with the till close), counts waiting, and earlier counts.

## Consequences
- Database tests (2 new, 208 in all) and an API test cover the rules above, including a confirmation
  refused after a till transfer moved the vault.
- After a confirmed count the vault balance equals the cash found.
- Not covered:
  - a required count frequency or an alert for vaults not counted;
  - vault cash limits and head-office cash orders;
  - dual custody (two keys) at the moment of counting, which is a branch procedure, not a system record.

## Needs sign-off
How often vaults must be counted, and who may count (the default allows tellers).
