# ADR-0056: Counting a till its teller left open

- Status: Accepted (increment 56, 2026-12-11). Extends ADR-0018 (teller tills) and ADR-0054 (till counts).

## Context
End of day closes only when every till session of the day is closed (V18, rule I6). Only the teller who opened a
till could count and close it. A teller who went home, fell ill or left without closing therefore stopped the whole
institution's end of day, and the only way out was a database change.

## Decision
- **A branch manager or supervisor may count a till that is still open, without its teller.** The count is note by
  note and needs a reason. The teller cannot do it, and the count is refused while transactions or vault transfers of
  that session still wait for a decision (they are decided first, as before).
- **A count without the teller is always reviewed.** It waits even when it balances. A second branch manager or
  supervisor, who is neither the teller nor the counter, accepts it with a reason or sends it back for a recount.
  An accepted difference is posted to the branch shortage or overage account as for any till count.
- **The database records who counted every count** (`counted_by`, with `forced_reason` for a count without the
  teller) and enforces the rules: reason, notes, review, and a third person to close. Who counted changes only with
  the count; a recount clears it.
- The Teller page gains a "Tills still open" section for branch managers and supervisors (what end of day waits
  for, with the count form), and the review section, now "Till counts to review", says who counted and why.
- A `TillCountedWithoutTeller` event is written for each such count.

## Not chosen
- **End of day closing open tills by itself:** the cash in the drawer is unknown until someone counts it, so an
  automatic close would post a guess.
- **Carrying an open till into the next day:** the day's teller cash would never be proved, against the rule that
  end of day closes only on counted tills.

## Consequences
- One teller can no longer stop end of day; two other people can resolve it the same evening.
- Branch procedure should require the count to be made in the presence of a second staff member and the teller to
  be told; the system records the reason, not who was present.

## Needs sign-off
Who may count without the teller (branch managers and supervisors now), and whether such counts must be reported to
head office.
