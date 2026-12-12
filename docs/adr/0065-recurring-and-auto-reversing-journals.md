# ADR-0065: Recurring and auto-reversing journals

Status: accepted (2026-12-12). Backlog item 10.

## Context
Finance books month-end accruals: audit fees, rent, utilities and staff costs that have been incurred but not yet billed.
Each accrual has to come out again in the new month, when the invoice is paid. Many are the same every month. Until now
finance keyed each one, and its reversal, as a separate manual journal with maker-checker (ADR-0025). That is slow, and a
forgotten reversal double-counts an expense.

## Decision
- **Auto-reversing journals.** A manual journal may carry a reversal date.
  - The date must be after the journal's own date and within 366 days of it.
  - At the close of that date, end of day posts one `MANUAL_REVERSAL` entry that mirrors the journal line for line.
  - The entry is linked to the original through the ledger's existing `reverses_entry_id`. The ledger's own mirror
    check and its once-only rule (V1) then apply as well.
  - A journal whose reversal date has passed before it is approved cannot be posted. It is rejected and proposed again.
- **Recurring journals.** A template holds balanced lines on non-control accounts and a schedule:
  - every 1, 3, 6 or 12 months, counted from the start month;
  - on a day of the month, where 31 means the last day and a shorter month uses its last day;
  - from a start date (not before the business date) to an optional end date;
  - optionally reversed the next day.

  Finance proposes a template. A different finance user or a supervisor activates or rejects it. Either can end an
  active template, with a reason.
- **Posting an occurrence.** At the close of each occurrence date, end of day posts the template's journal as an ordinary
  manual journal:
  - requested by the template's proposer and decided by its approver, so the person who approved the template is on
    record for every posting;
  - dated the occurrence date, with exactly the template's lines;
  - at most one journal per template and date.

  Every manual journal rule still applies: open period, no control accounts, the entry equal to the lines. The database
  (V58) checks the occurrence date, the lines, the requester, the approver and the reversal date.
- **When a posting fails.** An occurrence or reversal that cannot be posted (for example, an account blocked since) is
  recorded in `ledger.scheduled_journal_failure` and listed in the staff app, and end of day carries on. A reversal is
  tried again at every close. A missed occurrence is not caught up: finance posts a manual journal if it is still needed.
- **Missed dates.** Occurrence dates before a template is activated are not posted.
- **Unchanged rule.** Nothing is ever changed or deleted. To stop a scheduled reversal, post a correcting journal.

## Consequences
- Month-end accruals take one approval per template instead of two approvals every month, and reversals cannot be
  forgotten.
- A month cannot be closed until its last day has been closed, so every occurrence and reversal due in a month is in
  that month's figures.
- A scheduled reversal cannot be cancelled once its journal is posted. A cancel step with maker-checker can be added
  later if finance asks for it.
- Amounts are fixed per template. Variable accruals, such as a percentage of a balance, remain manual journals.
