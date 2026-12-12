-- =============================================================================
-- V66 (increment 73, ADR-0073): Swahili USSD menus. The member's language (notify.member_preference, V32) now also
-- chooses the USSD language; a member who switches language from the USSD menu leaves a LANGUAGE_CHANGED event.
-- =============================================================================
ALTER TABLE member.ussd_event DROP CONSTRAINT ussd_event_event_check;
ALTER TABLE member.ussd_event ADD CONSTRAINT ussd_event_event_check
    CHECK (event IN ('NOT_REGISTERED', 'NOT_ACTIVE', 'NO_PIN', 'PIN_LOCKED', 'PIN_OK', 'PIN_WRONG', 'ID_WRONG', 'SETUP_EXPIRED',
                     'PIN_SET', 'PIN_CHANGED', 'BALANCES', 'STATEMENT', 'LOANS', 'PAYMENT_PROMPT', 'PAYMENT_REFUSED',
                     'SESSION_EXPIRED', 'LANGUAGE_CHANGED'));
