# ADR-0087: A default language per institution

Status: accepted (2026-12-16). Follow-up to ADR-0035 (SMS to members) and ADR-0073 (Swahili USSD menus).

## Context
USSD menus and SMS follow a member's own language (English or Swahili), set by staff or from the USSD menu. A member
who never chose one got English, and so did a phone that is not a member's. For institutions whose members mostly use
Swahili, staff had to set it member by member.

## Decision
- **The setting (V80).** A supervisor sets the institution's default language for members, English (`en`) or Swahili
  (`sw`), in `notify.language_settings`. Until it is set, the default is English, as before.
- **Which language applies.** `notify.member_language` gives a member's own choice when they have made one, otherwise
  the default (`notify.default_language`).
  - USSD uses it for every screen, including the screens for phones that are not registered, members who are not
    active, and session errors.
  - SMS use it when queued. Messages already queued keep their language.
  - A member's SMS preferences show the default when they have no choice of their own.
- **Members who chose a language keep it.** Choosing a language on USSD or through staff still records the member's
  own choice, which wins over the default.
- **API.** `GET /api/v1/notifications/language` (operations, supervisor) and `PUT` (supervisor).
- **Staff app.** A "Default language" section on the SMS to members page. Only a supervisor can change it.

## Safe defaults
- English until a supervisor chooses otherwise.
- The default is its own setting, separate from SMS settings, so it applies to USSD even with SMS switched off.

## Not done
- The onboarding definition file does not carry the default language yet; a supervisor sets it after onboarding.
