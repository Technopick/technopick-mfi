# ADR-0058: The institution's calendar of closed days

- Status: Accepted (increment 58, 2026-12-12). Changes ADR-0020 (loan end of day) and ADR-0035 (SMS reminders).

## Context
Loan due dates, penalties, arrears and "instalment missed" messages counted calendar days only. A member whose
instalment fell due on a public holiday or on a day the branch is closed could not pay at the branch that day, yet
was in arrears the next morning, sent a missed-payment SMS and charged penalties a day early.

## Decision
- **Per-tenant calendar:** public holidays, entered by operations or a supervisor, and whether Saturdays and Sundays
  are closed, set by a supervisor. Both weekend days are open by default, and no holidays are preloaded, so nothing
  changes until the institution enters its calendar. Gazetted dates (including moving ones such as Eid) vary year to
  year, so they are entered, not computed.
- **Holidays are added or removed only for dates after the business date**, at most two years ahead, and removal
  needs a reason. Past days never change, so penalties and arrears already recorded stay explained. Holidays are never
  deleted.
- **Pay-by date:** `tenancy.next_business_day` gives the first open day on or after a due date. An instalment due on
  a closed day may be paid on that next open day:
  - arrears and days past due count from the pay-by date;
  - penalty grace days count from the pay-by date, in the end-of-day planner and in the database's penalty rule;
  - the "instalment missed" SMS is sent the morning after the pay-by date (the "due in 3 days" message is unchanged).
- **Unchanged:** contractual due dates, schedules and interest (which accrues to the contractual due date), and end of
  day, which still runs every calendar day because interest and savings accrue daily.
- Staff app: a Calendar page (operations, branch managers, supervisors).

## Consequences
- With no calendar entered, every result is as before; existing tests are unchanged.
- Changing the weekend setting applies from the next end of day, also to instalments already overdue (their days
  past due may drop by up to two days once).

## Not chosen
- Moving due dates in new schedules off closed days: it changes period lengths and interest, and the pay-by rule gives
  the member the same protection without that.

## Needs sign-off
The holidays each year and who enters them; whether the branch is closed on Saturdays or Sundays; whether arrears
reporting to SASRA should count from the contractual date instead.
