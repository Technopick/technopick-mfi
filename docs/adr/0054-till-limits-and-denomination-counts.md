# ADR-0054: Till cash limits and note-by-note counts

- Status: Accepted (increment 54, 2026-12-10). Extends ADR-0018 (teller tills).

## Context
Tills could hold any amount of cash, so the cash-in-till insurance cover and branch policy had nothing
behind them. A closing count was a single total, so a supervisor approving a difference had no record of
what was actually in the drawer, and a recount left no trace of the first count.

## Decision
- **A cash limit per till, set by a SUPERVISOR** (`savings.till_limit`):
  - a positive amount in the till's currency;
  - changed, never removed;
  - each change recorded in the audit trail and as a `TillLimitSet` event.
  Branch managers, who approve vault transfers, cannot change it.
- **The vault never fills a till above its limit.** The application refuses the request, counting the
  transfers still waiting, and checks again at approval. The database refuses to post a vault-to-till
  transfer that leaves the till above its limit (`TILL_LIMIT_EXCEEDED`), whoever calls it.
- **Members' deposits are never refused because of the limit.** The teller sees how far the till is
  over and is told to return cash to the vault. Supervisors and branch managers see every till's cash
  against its limit.
- **Denominations are reference data per currency**: Kenya shilling notes 1000, 500, 200, 100 and 50 and
  coins 20, 10, 5 and 1, as in circulation.
- **A closing count may be given note by note.** Each count of a session gets a number from the database.
  The lines are written with the count, only in the currency's notes and coins, and never change. They
  must add up exactly to the counted cash. A recount writes a new set, so every count stays on record.
  The staff app always counts note by note. The API still accepts a total alone, for other clients and
  existing integrations; where a total is also given, the two must agree.

## Consequences
- Database tests (3) and an API test cover:
  - the limit set and refused for others;
  - transfers refused, counting the pending ones;
  - a lowered limit stopping a waiting transfer;
  - a deposit taking the till over, shown to the teller and supervisors;
  - wrong notes, repeated notes and disagreeing totals refused;
  - a count, recount and close with both counts kept.
  The browser journey now counts the till note by note.
- Not covered:
  - limits in the onboarding definition file (set them on the Teller page after onboarding);
  - vault limits and vault counts;
  - an alert for tills left over their limit;
  - forced close of tills left open.

## Needs sign-off
The limit per till (insurer's cash-in-till cover), and whether the vault limit and head-office cash
orders are needed for the pilot.
