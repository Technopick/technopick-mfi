# Runbook: closing the financial year (ADR-0053)

The financial year runs from 1 January to 31 December. Closing it moves every income and expense balance
into retained earnings, branch by branch, with one entry dated 31 December. It cannot be undone, so it
is done once the auditors are satisfied.

## Before
1. End of day has closed 31 December, so the business date is in January. January must be open:
   Accounting periods, "Open next month", in good time.
2. Post audit adjustments into December as manual journals while December is still open. Each needs a
   second finance user to post it.
3. Agree the retained earnings account with finance and the auditors. It must be an equity account of its
   own: not share capital, not a migration clearing account, and with no subledger. Map it to "Retained
   earnings" on the Prudential returns setup page.
4. Close every month of the year that is still open, December last (Accounting periods). A month whose
   reconciliation shows differences needs a closing note.

## Closing
1. Staff app, General ledger, Year-end close: enter the year and choose Show. The page shows:
   - each branch's income, expenses and surplus or deficit;
   - anything that stops the close: months still open, an earlier year not yet closed, or balances in
     another currency or on blocked accounts.
2. A finance user enters the retained earnings account and requests the close. The request records every
   balance; "Download balances" gives the list for the audit file.
3. Another finance user or a supervisor checks the figures against the audited accounts. They then either:
   - choose "Approve and post", which posts the closing entry ("Closing entry" link); or
   - reject with a reason (for example "auditors' adjustments still to come"). Post the adjustments, then
     request again.

## After
- The income statement for the year still shows the year's figures. The balance sheet at 31 December
  shows the result in retained earnings, and "earnings not yet closed" is 0.00.
- The trial balance at 31 December shows income and expense accounts at zero (after the close).
- Book appropriations (statutory reserve, dividends) as manual journals from retained earnings, in an
  open month. Use the dividend run for dividends to members.
- A year closes once. If a mistake is found later, correct it with a manual journal in an open month
  (a prior-year adjustment to retained earnings), approved like any other.
