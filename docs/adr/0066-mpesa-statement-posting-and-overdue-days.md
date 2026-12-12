# ADR-0066: Posting M-Pesa charges and bank transfers from the statement; statement days not signed off

Status: accepted (2026-12-12). Backlog item 11.

## Context
Statement reconciliation (ADR-0038) leaves every M-Pesa charge, every sweep from the paybill to the bank and every top-up
of the B2C account as an exception. Finance must book a manual journal for these lines and link them to it, every day
and for every short code: two people's time for amounts M-Pesa already states. Nothing also warned anyone when a day's
statement had not been uploaded or signed off, so a missing reconciliation could go unnoticed until month end.

## Decision
- **Posting settings.** For each paybill and B2C account, finance sets:
  - the expense account for M-Pesa charges;
  - the bank account that transfers go to, or that funding comes from;
  - whether posting happens automatically at upload (off by default).

  Both accounts must be active and postable, in the tenant's currency, and not control accounts. The bank account
  cannot be the clearing account. The database checks this (V59 P1).
- **Posting.** The open CHARGE, TRANSFER and FUNDING lines that are not in the ledger are posted:
  - as one `MPESA_STATEMENT` entry per category (funding only on B2C accounts);
  - dated the statement date;
  - between the clearing account and the configured account, for the net of the lines;
  - with those lines resolved and linked to the entry.

  This happens at upload when auto-post is on, or when finance asks ("Post charges and transfers"). The database checks
  every posting (V59 P2): the account matches the settings, the entry has exactly two lines, the date and the source are
  right, and the linked lines add up to it. The existing link check (V35 R4) applies too. A statement whose month is
  closed, or whose lines in one category net to zero, is left for finance to handle by hand.
- **Control.** Sign-off stays with a second person, who is neither the uploader nor whoever resolved lines (including by
  posting them). The postings are shown on the statement for that review.
- **Withdrawal.** Withdrawing a statement first reverses its postings, dated the business date. Each reversal is linked
  to its posting by the ledger's own `reverses_entry_id`. The database refuses to withdraw a statement while a posting
  stands (P3).
- **Overdue days.** A day is overdue for an active M-Pesa account once a set number of days (the grace, default 2) have
  closed after it and no statement for it is signed off.
  - Days are counted from a "track from" date set by finance, or else from the account's first statement.
  - Days are listed on the statements page with "not uploaded" or "uploaded, not signed off".
  - The count is published as `mfi_mpesa_statement_days_overdue`.
  - Alert `MfiMpesaStatementOverdue` (warning, after an hour) points to the runbook.

## Consequences
- Charges and bank sweeps no longer need manual journals. Finance resolves only what is really unexplained.
- Categorisation still depends on the statement's wording ("charge", "transfer", "to bank"). The posted entries are
  reviewed at sign-off, and a wrongly posted statement is withdrawn, which reverses the postings.
- A transfer between M-Pesa sub-accounts would be posted against the bank account. Finance should keep auto-post off for
  an account until its statements have been checked against a real export.
- The alert counts days from the first statement. At go-live, finance sets "track from" so that every day after it is
  expected to have a statement.
