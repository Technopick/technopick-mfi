# ADR-0064: SASRA Forms 6 to 8, statement mapping and the pre-closing trial balance

Status: accepted (2026-12-12). Backlog item 9.

## Context
The Sacco Societies (Deposit-taking Sacco Business) Regulations 2010 (LN 95/2010), Second Schedule, ask for:
- Form 6, statement of financial position: annual, due within three months of the year end.
- Form 7, statement of comprehensive income: monthly within 15 days, and annual.
- Form 8, other disclosures: annual.

Each shows the current and the prior year, in KSh '000. After the year-end close (ADR-0059) the income and expense
accounts are zero, and the year's surplus sits in retained earnings. Read naively, that hides the year's result that
Form 6 line 13.2 and Form 7 must show.

## Decision
- **Pre-closing basis.** The forms, and the trial balance when `preClosing=true`, leave out the YEAR_END entries dated
  in the reported year. As a result, 13.2 is the year's surplus and 13.1 is the earlier years' retained earnings. The
  ordinary trial balance is unchanged.
- **Statement lines (V57).** `ledger.statement_line` holds every leaf line of Forms 6 and 7, with the account classes
  each line accepts and its sign. Totals, sub-totals and 13.2 are computed, not mapped.
- **Statement mapping.** Finance maps each account to one line in `ledger.statement_mapping`. A database trigger refuses
  an account whose class the line does not accept (STATEMENT_MAPPING_CLASS), so a balance-sheet account cannot reach
  Form 7. Accounts that hold balances but are not mapped are listed on the form. Form 6 says whether it balances.
  Form 7 says whether line 14 agrees with the ledger's net income.
- **Signs.** A debit-positive line under a credit-normal heading shows negative. Examples: the loan-loss allowance
  (4.2) and recoveries (6.2), which reduce the charge.
- **Form 8** is built from the prudential return (ADR-0047/0063) for both dates: non-performing loans, capital ratios,
  liquidity and investment limits. The platform does not record insider loans or off-balance-sheet items. They are
  shown as "not recorded", with a note, rather than as zero.
- **Register.** The register (ADR-0063) accepts FORM6, FORM7 and FORM8. Forms 6 and 8 are accepted only for 31 December
  and are due at the end of the third month after it. Form 7 is accepted for any closed month end and is due on the
  15th. Database constraints enforce the same rules.

## Consequences
- Finance must map accounts once, and again when it opens new ones. Until then, the forms say what is missing.
- The prior-year column is empty in a tenant's first year on the platform. Opening balances migrated as journals give
  the column its figures.
- Insider lending (Form 8 part 2) and off-balance-sheet items (part 3) remain to be recorded. They are on the backlog.
