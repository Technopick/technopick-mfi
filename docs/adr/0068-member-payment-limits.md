# ADR-0068: Daily limits on payments members start by USSD or in the app

Status: accepted (2026-12-12). Backlog item 13.

## Context
Members start M-Pesa payment prompts to their own phone, for their own accounts and loans, from USSD (ADR-0034) and the
member API (ADR-0033). The only limit so far was 3 prompts per 10 minutes. A member therefore had no daily ceiling: not
on the number of prompts (which can be used to harass the registered phone if a PIN leaks), not on the total asked for,
and not on a single amount (a mistyped extra zero). USSD is protected only by a 4-digit PIN, so it warrants a tighter
allowance than the app.

## Decision
- **Limits.** Per tenant, a supervisor sets:
  - the most one prompt may ask for;
  - per channel (USSD and app), per member and calendar day in the tenant's time zone: the most prompts, and the most
    money asked for.

  | Limit | Default |
  |---|---|
  | One prompt | 150,000 |
  | USSD, per member per day | 150,000 and 5 prompts |
  | App, per member per day | 300,000 and 10 prompts |

  A day's limit of 0 prompts switches that channel's payments off. Limits are changed, never removed (V61 ML2).
- **Counting.** The channel comes from who asked (`ussd:` or `member:`). Every prompt counts towards the number. Only
  prompts that have not failed count towards the money, so a cancelled prompt does not use up the allowance.
- **Enforcement.** The database refuses a member prompt over any limit (`MEMBER_PAYMENT_LIMIT`). It takes a
  transaction lock per member first, so two prompts at once cannot both slip under the limit (ML3). The service checks
  first and answers in plain words:
  - USSD: "You can pay up to KES X more today", or "You have reached today's limit".
  - App: 409, with the reason.

  Refusals appear among the member's USSD events.
- **Visibility.** Members see what they may still pay in the app (`GET /api/v1/member/payment-limits`). Staff see the
  limits and supervisors change them, on the PIN requests page. Prompts started by staff are not limited here.

## Consequences
- A leaked PIN, or a mistyped amount, is bounded per day.
- The default numbers are placeholders until the institution's channel policy is set. They should follow the M-Pesa
  limits of the institution's paybill and the risk appetite for USSD.
- Limits are per member, not per account. Members with several loans share one daily allowance per channel.
