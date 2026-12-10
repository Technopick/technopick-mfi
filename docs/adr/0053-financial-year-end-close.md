# ADR-0053: Financial year-end close

- Status: Accepted (increment 53, 2026-12-10). Completes ADR-0025 (manual journals and period close) and
  ADR-0026 (financial statements).

## Context
Income and expense accounts accumulated from the first posting. The balance sheet showed their net as
"earnings not yet closed to equity", and nothing moved a finished year's result into retained earnings.
Sacco financial years end on 31 December, and a pilot would reach its first one within weeks. Auditors
need the year's figures to stay as audited, and next year's income statement must start at zero.

## Decision
- **The financial year is the calendar year**, with no setting. Changing it later would be a new decision.
- **Closing needs every month of the year closed**, and every earlier year that has months closed first.
  Audit adjustments go into December while it is still open, using manual journals with maker-checker.
  Finance then closes December and asks to close the year.
- **Maker-checker.** FINANCE asks, naming the retained earnings account. The account must be an active,
  postable equity account in the institution's currency, and not a control account. The request records
  every income and expense balance at 31 December, per branch and account. FINANCE or a SUPERVISOR who
  did not ask approves it, or rejects it with a reason. One open request at a time; one posted close per year.
- **One closing entry, dated 31 December, source YEAR_END.** Branch by branch it brings every income and
  expense account to zero. The net goes to retained earnings: a credit for a surplus, a debit for a
  deficit. It is the only posting a closed month ever accepts.
- **The database proves it** (V46):
  - the listed balances equal the books at 31 December;
  - the totals equal the lines;
  - the entry is the approved close's own;
  - it touches no other account;
  - afterwards every income and expense balance at 31 December is zero;
  - it can never be reversed;
  - closes are never changed or deleted.
- **Statements**:
  - The income statement leaves out YEAR_END entries, so a year's statement shows what the year earned.
  - The balance sheet needs no change: after the close the year's result is in retained earnings and
    "earnings not yet closed" is zero.
  - The prudential return reads balances, so the closed result counts as retained earnings, provided
    that account is mapped to that line.
- A year with no income or expense balances closes without an entry.

## Consequences
- Proven by database tests (setup refusals, exact lines, only the approved entry into closed December,
  income and expenses zeroed, final, a surplus in one branch and a deficit in another) and by an API test.
  The API test closes 34 real nights to 31 December 2026, closes the months, then rejects one request
  and approves a second. The income statement is unchanged and the balance sheet still balances.
- The trial balance on 31 December shows balances after the close.
- Not covered:
  - appropriations of the surplus to statutory reserves and dividends; these are manual journals
    (decision for finance);
  - a different financial year end;
  - a pre-closing trial balance view;
  - a browser journey across a year end.

## Needs sign-off
The retained earnings account per institution. Who may approve (FINANCE or a SUPERVISOR now). How
statutory reserve appropriations (Sacco Societies Act) are booked after the close.
