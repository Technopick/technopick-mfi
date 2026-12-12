# ADR-0060: PDF member statements with a statement register

- Status: Accepted (increment 60, 2026-12-12). Extends ADR-0017 (savings statements), ADR-0031 (member self-service).

## Context
Members need a statement they can take to a bank, a landlord or an embassy. Until now the statement existed only as
a screen and as JSON. A PDF anyone can edit in a few minutes is worth little unless the receiver can check it, and
the institution must be able to say later what it issued, to whom and when.

## Decision
- **Rendering**: Apache PDFBox 3.0.7 (Apache License 2.0), A4, the standard PDF font Helvetica (not embedded, so no
  font licence question). The layout lives in `core.documents.StatementPdf`, outside the savings package: amounts
  reach it as exact decimal strings and are only formatted there. Layout coordinates are the only floating-point
  numbers and never touch money. Characters Helvetica cannot draw print as "?".
- **Content**: institution, branch, member, member number, account, product, period, opening balance, every
  ledger line (date, description, money out, money in, running balance), closing balance and totals. Every page
  carries the reference and "Page x of y". A tenant whose code starts with TEST prints "TEST-ONLY - NOT A REAL
  STATEMENT" in red.
- **Register** (`savings.statement_issue`, V53): each PDF gets a reference `ST-` plus ten letters and digits from an
  unambiguous alphabet (no 0, O, 1, I), and a row records the account, period, opening, debits, credits, closing,
  line count, pages, SHA-256 of the exact bytes, channel (STAFF or MEMBER), who issued it and when. The database
  recomputes the figures from the ledger on insert (`STATEMENT_FIGURES`) and refuses updates and deletes
  (`STATEMENT_IMMUTABLE`). The PDF itself is not stored: the register holds what is needed to check it, and a lost
  copy can be issued again.
- **Checking**: staff upload a PDF (`POST /api/v1/savings/statements/verify`); it matches only if its fingerprint
  is in the register, so a file changed by one byte does not match. For a printed copy, staff look up the reference
  and compare the figures.
- **Who**: staff download from the account page (TELLER, LOAN_OFFICER, OPERATIONS, BRANCH_MANAGER, SUPERVISOR); a
  member downloads their own accounts only from the member API (`/api/v1/member/accounts/{n}/statement.pdf`;
  another member's account answers 404). Downloads are `Cache-Control: no-store`.

## Not done (later, with approval)
- A digital signature (PAdES) with the institution's key would let receivers check the file without calling the
  institution. That needs a signing key from the secret store and a key ceremony, so it waits for approval.
- A public check page for outside receivers (needs rate limits and a decision on what it may reveal).
- Statements in Kiswahili and an embedded Unicode font.

## Consequences
- Every PDF issued is accountable: who, when, for which period and with which figures.
- The register grows by one small row per download, with no personal data beyond what the ledger already holds.
