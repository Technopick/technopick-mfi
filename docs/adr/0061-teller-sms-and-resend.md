# ADR-0061: SMS for teller cash, and resending failed SMS

- Status: Accepted (increment 61, 2026-12-12). Extends ADR-0035 (SMS to members) and ADR-0017/0018 (teller cash).

## Context
Members got an SMS for M-Pesa payments but not for cash at the counter. A cash withdrawal the member did not make
(a teller or someone with the member's ID acting alone) went unnoticed until the member next checked a statement.
Separately, an SMS that failed permanently (handset off for days, provider outage) stayed failed: staff had no way to
send it again, and a member asking at the branch could not be helped.

## Decision
- **Teller alerts**: when a teller deposit or withdrawal posts (straight away, or when a supervisor approves a large
  one), an SMS is written in the same transaction, after the journal entry. It carries the amount, masked account,
  branch, time, a short reference (`T` + 9 characters of the transaction id, also shown to the teller) and the new
  ledger balance. Nothing is written while a withdrawal waits for approval. As with all SMS, a failure to queue never
  undoes the posting.
- **Withdrawals always go**: TELLER_WITHDRAWAL is a SECURITY message, so a member's "no payment alerts" choice does
  not stop it (it is a fraud control and ends "Not you? Call your branch at once."). TELLER_DEPOSIT is TRANSACTIONAL
  and respects the choice.
- **Switch**: `sms_settings.teller_alerts`, on by default, changed by a supervisor with the other SMS settings. Old
  clients that do not send it leave it unchanged.
- **Resend**: a failed message is never changed. Staff resend it as a new message linked by `resend_of`, with a
  reason, which the database checks:
  - same member, phone, template, language and text as the original (a resend cannot be redirected to a new number:
    a changed phone needs the normal KYC update first);
  - the original FAILED within the last 3 days (later it would no longer be timely);
  - not a PIN setup message (the setup window expires; ask for a new setup);
  - queued by a member of staff (`user:`), one at a time, never once a copy has been sent, at most 3 times;
  - a resend is never resent itself, and what it copies never changes.
- **Who**: one message from the member's page or the SMS page by a branch manager, operations or a supervisor;
  several at once (up to 200, each checked on its own, refusals listed) from the SMS page by operations or a
  supervisor, typically after a provider outage.

## Consequences
- Every teller cash movement is now visible to the member within minutes when SMS is on.
- More SMS cost per member (one per counter transaction); the switch lets an institution turn it off.
- Resends are fully traceable: who, why, and which original.
- Not done: alerts for transfers between accounts and closures (no teller cash), and an automatic resend after an
  outage (kept manual so staff decide what is still timely).
