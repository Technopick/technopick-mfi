# ADR-0088: The default member language in the onboarding file

Status: accepted (2026-12-16). Follow-up to ADR-0047 (onboarding a new institution) and ADR-0087 (a default
language per institution).

## Context
ADR-0087 lets a supervisor set the institution's default language for members, but only after onboarding. Until then a
new institution answers members in English, and a Swahili-first Sacco would need a supervisor to change it before the
first member dials in.

## Decision
- The onboarding definition file may carry `default_language` at the top level: `en` (English) or `sw` (Swahili).
- It is checked with the rest of the file (V81). Any other value is an error reported with all the others; a file
  without one gets a warning that members without a language of their own will get English.
- Apply writes it as the institution's default language in the same transaction, recorded as set by
  `onboarding:<reviewer>`, so a dry run proves it. The apply summary reports it as `created.default_language`.
- The TEST-ONLY example file sets Swahili. The TEST-ONLY end-to-end file leaves it out, so the browser journeys stay in
  English.

## Safe defaults
- Optional: a file without it onboards as before, in English.
- A supervisor can change it afterwards (ADR-0087).
