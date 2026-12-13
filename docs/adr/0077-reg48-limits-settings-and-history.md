# ADR-0077: Reg 48 investment limits as settings, and a kept history of prudential settings

Status: accepted (2026-12-13). Follow-up to ADR-0063 (Form 5 investment return) and ADR-0030 (prudential settings).

## Context
Form 5 and the prudential return check investments and non-earning assets against the Reg 48 limits. V56 stored four
limits in the prudential settings, with defaults from LN 95/2010:
- land and buildings: at most 5% of total assets;
- non-earning assets, land and buildings included: at most 10% of total assets;
- financial investments: at most 40% of core capital;
- financial investments: at most 5% of total deposits.

Neither the settings API nor the staff app could change these limits. The prudential settings could also be changed by
one finance user, and no record was kept of earlier values. Those values decide what certified returns say.

## Decision
- **Limits are settings.**
  - `PrudentialSettingsView` shows the four limits.
  - `PUT /api/v1/regulatory/settings` accepts them. Each is optional: a limit left out keeps its current value, which is
    the regulation's value until it is first saved. Existing clients keep working.
  - Each limit is a percentage from 0 to 100 with at most two decimals.
  - The land and buildings limit cannot be above the non-earning assets limit, which includes land and buildings. Both
    the service and a database constraint check this (V70).
- **History (V70).** A database trigger records every insert or change of a tenant's prudential settings. Each record
  has who, when, and each setting that differed, with its value before and after; on the first save the "before" value
  is empty. Saving unchanged values records nothing.
  - The history table is written only by that trigger, which runs as the schema owner. The application role can only
    read it, and a trigger refuses any update or delete.
  - `GET /api/v1/regulatory/settings/history` returns the latest 200 changes to finance and supervisors.
- **Staff app.** The Prudential settings page shows the four limits and edits them with the other settings. A new
  "Changes to the settings" section lists the history in readable names.
- **Returns.** A return already prepared in the register keeps the figures it was prepared with (ADR-0063). If a limit
  changes before both signatures, the figures no longer match and the second signature is refused.

## Safe defaults (can change after deployment)
- **Defaults:** the LN 95/2010 values until compliance confirms them.
- **Approval:** one FINANCE user changes the settings, as before. A second-person approval for regulatory settings
  could be added later if compliance wants it. The history makes every change visible either way.

## Consequences
- **Visibility:** a regulator or auditor can see when each prudential setting changed, who changed it, and what it was
  before.
