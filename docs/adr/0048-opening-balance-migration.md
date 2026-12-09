# ADR-0048: Migrating members, savings and share balances from the previous system

- Status: Accepted (increment 48, 2026-12-09). No real institution's data has been migrated. Running
  loans are the next increment.

## Context
An institution moving to the platform brings members, savings balances, share holdings and a general
ledger. Opening balances must agree with the old trial balance to the cent, per branch, and the new
subledgers (savings accounts, the share register) must agree with their control accounts from the first
day. A migration is done once, under pressure, by people who are not the platform team; it must be
reviewable, repeatable in rehearsal and impossible to half-apply.

## Decision
- **Five files per cut-over** (`technopick-migration/v1`): a manifest, members, savings, shares and the
  old trial balance by branch. Prepared by one person, reviewed by another, who signs off the combined
  SHA-256 of the files. Files are loaded into session-only tables; no staging data stays in the database.
- **Validation in the database** (`migration.validate`), every problem at once: formats, Kenyan phone
  numbers normalised to `254…`, adults only, unique legacy numbers and identity documents, branches and
  products of the tenant, whole shares at par, accounts in the chart, each branch balanced, savings
  totals equal to the trial balance per control account and branch, share holdings equal to share
  capital per branch. Balances that belong to records rather than to the trial balance (till cash, loan
  accounts, interest payable, M-Pesa suspense, fixed deposits and the like) are refused with what to do.
- **Only a fresh tenant** (no members, no postings, no earlier run), once.
- **Each amount is its own two-line entry against one EQUITY clearing account**, source `MIGRATION`:
  savings opening with a subledger line, shares with an `OPENING` share transaction (new kind; the
  database checks it credits share capital and debits clearing by the same amount, once per member),
  and each other trial balance line. Small entries keep every existing per-entry check cheap.
- **Two proofs before commit**: the clearing account is zero in every branch, and the ledger equals the
  old trial balance per account and branch. Deferred constraints are forced first, so every database
  rule has run.
- **The clearing account is protected afterwards**: it is a control account, and a constraint trigger
  lets only migration entries post to it.
- **Dry run by default**: the same work inside a savepoint that is always rolled back.
- **Members not verified in the old system** are created PENDING_VERIFICATION and cannot have accounts.
  Verified members are created by the preparer and verified by the reviewer, with a note naming the old
  system and the file hash, so maker-checker on customers holds.
- **Old-to-new number maps** and the run record are kept and cannot be changed; the application role
  can read its own tenant's maps and cannot migrate.

## Consequences
- The old system must be cleaned before cut-over (interest posted, suspense cleared, tills counted).
- Corrections after applying go through normal reviewed journals; re-migration needs a new tenant.
- Not covered: running loans and their schedules, fixed deposits, guarantors, dividends declared but
  unpaid, member documents and photos, transaction history (stays in the old system for enquiries).
