# ADR-0062: Statutory reserve and other appropriations after the year-end close

- Status: Accepted (increment 62, 2026-12-12). Extends ADR-0053 (year-end close) and ADR-0030 (prudential returns).

## Context
The year-end close (ADR-0053) moves the year's result into retained earnings. The first annual accounts also need
the result appropriated. The Co-operative Societies Rules 2004, rule 37(1), require one-fifth of any net surplus
to be paid into the reserve fund; rule 37(3) forbids withdrawals from it without the Commissioner's written consent
(the Act, section 47, leaves the share to the Rules and by-laws). Other appropriations (general or education reserves,
honoraria) follow board or general meeting resolutions. None of this could be booked except by manual journal, with
no check on the statutory share and nothing stopping a later withdrawal.

## Decision
- **Settings** (finance): the statutory reserve account (an active, postable equity account of its own in the
  institution's currency; not a control or retained earnings account) and the share of the net surplus, default
  20%, from 0 to 100 so that a by-law asking for more can be served. The account cannot change once an
  appropriation is posted.
- **Request** (finance), for a year with a posted close: the close's net result and retained earnings account are
  copied; lines are the statutory reserve (exactly one, at least the share of a surplus rounded up to the cent),
  other reserves (equity accounts) and payables (liability accounts), never control accounts, retained earnings or
  the statutory reserve under another purpose; a resolution reference (5 to 300 characters); the branch to post in.
  The total cannot exceed what retained earnings holds. One open request; one posted appropriation per year.
- **Approval** (finance or a supervisor who did not ask): one APPROPRIATION entry on the business date, debiting
  retained earnings by the total and crediting each line, in the chosen branch. It is posted in the open period, not
  into the closed December, because appropriations are usually approved after the audit and the general meeting.
- **Database rules (V55)**: everything above, plus: the entry must equal the approved appropriation line for line;
  after it retained earnings is not below zero; an APPROPRIATION entry exists only for a posted appropriation and is
  never reversed; requests and lines never change and lines cannot be added later; **the statutory reserve account
  is never debited by any posting** (rule 37(3)). Credits by other routes (for example the opening balance by a
  maker-checker manual journal) remain possible.
- **Prudential returns**: the reserve counts towards core capital once finance maps its account to the return line
  (existing mapping, ADR-0030).

## Consequences
- Statutory reserve transfers are checked against the Rules every year and withdrawals are impossible in the system.
  A withdrawal with the Commissioner's written consent would need an administrator procedure outside the application,
  which is intentional.
- Dividends stay a separate run (ADR-0040); their source account is chosen there.
- Not done: appropriations into the closed December (dated 31 December); a statement of changes in equity.
