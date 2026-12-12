# ADR-0073: Swahili USSD menus

Status: accepted (2026-12-13). Backlog item 17 (the last Tier 4 item).

## Context
The USSD channel (ADR-0034) spoke only English, while member SMS (ADR-0035) are already sent in English or Swahili
by the member's choice (`notify.member_preference.language`). Many members, especially in rural branches, are more
at ease in Swahili.

## Decision
- **One language preference per member.** USSD uses the same preference as SMS (`en` or `sw`, English by default).
  Staff already set it on the member's SMS panel.
- **Every screen in both languages.**
  - All USSD texts live in one table (`UssdText`): the menu, balances, statement, loans, payments, PIN setup and
    change, errors and limits.
  - The English wording is unchanged. Amounts, dates and account numbers are formatted the same in both languages.
  - A unit test checks that every text has both languages with the same placeholders and fits a 178-character screen.
- **Switching language on the phone.** The main menu's option 7 reads "Kiswahili" in English and "English" in
  Swahili. Choosing it changes the member's preference, for USSD and SMS alike, records a `LANGUAGE_CHANGED` event
  (V66, shown as "Language changed" in the staff app), and ends the session with a confirmation in the new language.
- **Callers not yet known** (an unregistered phone, or a session error before the member is found) see English.
  Everything after the member is identified follows their language, including the PIN prompt, PIN setup and lock
  messages.

## Safe defaults (can change after deployment)
- English stays the default for members who have never chosen.
- **Swahili wording:** written in plain, short Kenyan Swahili. It should be reviewed by the pilot institution
  (together with the Swahili SMS wording, already on the sign-off list) before go-live. Changing a text is a one-line
  edit in `UssdText`.
- A per-institution default language (for example Swahili first) can be added later as a setting.
