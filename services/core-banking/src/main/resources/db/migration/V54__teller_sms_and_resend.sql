-- =============================================================================
-- V54: SMS for teller cash, and resending failed SMS (ADR-0061)
-- -----------------------------------------------------------------------------
-- * TELLER_DEPOSIT (TRANSACTIONAL: respects the member's payment-alert choice) and TELLER_WITHDRAWAL
--   (SECURITY: always sent, a fraud control) are written in the posting transaction.
-- * sms_settings.teller_alerts switches both off for an institution (on by default).
-- * A failed message is never changed; staff resend it as a NEW message linked by resend_of, with a
--   reason. The database checks that the copy is identical (same member, phone, template, language and
--   text), that the original FAILED within the last 3 days, that it is not a PIN setup message (the setup
--   window expires: ask for a new setup instead), that no other resend of it is still on its way, and that
--   it is resent at most 3 times.
-- =============================================================================

ALTER TABLE notify.sms_settings ADD COLUMN teller_alerts boolean NOT NULL DEFAULT true;

ALTER TABLE notify.sms_message DROP CONSTRAINT sms_message_template_check;
ALTER TABLE notify.sms_message ADD CONSTRAINT sms_message_template_check
    CHECK (template IN ('PAYMENT_LOAN', 'PAYMENT_SAVINGS', 'LOAN_DUE_SOON', 'LOAN_MISSED', 'PIN_SETUP_READY', 'PIN_SET',
                        'PIN_CHANGED', 'PIN_LOCKED', 'LOAN_RESCHEDULED', 'TELLER_DEPOSIT', 'TELLER_WITHDRAWAL'));

ALTER TABLE notify.sms_message
    ADD COLUMN resend_of     uuid,
    ADD COLUMN resend_reason varchar(300),
    ADD CONSTRAINT sms_message_resend_fk FOREIGN KEY (tenant_id, resend_of) REFERENCES notify.sms_message (tenant_id, message_id),
    ADD CONSTRAINT sms_message_resend_reason CHECK ((resend_of IS NULL) = (resend_reason IS NULL)
        AND (resend_reason IS NULL OR length(btrim(resend_reason)) >= 3));
CREATE INDEX sms_message_resend ON notify.sms_message (tenant_id, resend_of) WHERE resend_of IS NOT NULL;

CREATE FUNCTION notify.guard_sms_resend() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    o notify.sms_message;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF (NEW.resend_of, NEW.resend_reason) IS DISTINCT FROM (OLD.resend_of, OLD.resend_reason) THEN
            RAISE EXCEPTION 'SMS_IMMUTABLE: what a resend copies never changes' USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.resend_of IS NULL THEN
        RETURN NEW;
    END IF;
    -- One resend at a time per original: serialise on the original's row.
    SELECT * INTO o FROM notify.sms_message WHERE tenant_id = NEW.tenant_id AND message_id = NEW.resend_of FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'SMS_RESEND: the original message does not exist' USING ERRCODE = 'P0001';
    END IF;
    IF o.resend_of IS NOT NULL THEN
        RAISE EXCEPTION 'SMS_RESEND: resend the original message, not a resend of it' USING ERRCODE = 'P0001';
    END IF;
    IF o.status <> 'FAILED' THEN
        RAISE EXCEPTION 'SMS_RESEND: only a failed message is resent (this one is %)', o.status USING ERRCODE = 'P0001';
    END IF;
    IF o.template = 'PIN_SETUP_READY' THEN
        RAISE EXCEPTION 'SMS_RESEND: a PIN setup message is not resent; ask for a new PIN setup' USING ERRCODE = 'P0001';
    END IF;
    IF COALESCE(o.failed_at, o.created_at) < clock_timestamp() - interval '3 days' THEN
        RAISE EXCEPTION 'SMS_RESEND: the message failed more than 3 days ago and would no longer be timely' USING ERRCODE = 'P0001';
    END IF;
    IF (NEW.customer_id, NEW.msisdn, NEW.template, NEW.category, NEW.language, NEW.body)
       IS DISTINCT FROM (o.customer_id, o.msisdn, o.template, o.category, o.language, o.body) THEN
        RAISE EXCEPTION 'SMS_RESEND: a resend goes to the same phone with the same text' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status <> 'QUEUED' OR NEW.created_by NOT LIKE 'user:%' THEN
        RAISE EXCEPTION 'SMS_RESEND: a resend is queued by a member of staff' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM notify.sms_message r WHERE r.tenant_id = NEW.tenant_id AND r.resend_of = o.message_id
                AND r.status IN ('QUEUED', 'DISPATCHED')) THEN
        RAISE EXCEPTION 'SMS_RESEND: a resend of this message is already on its way' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM notify.sms_message r WHERE r.tenant_id = NEW.tenant_id AND r.resend_of = o.message_id
                AND r.status IN ('SENT', 'DELIVERED')) THEN
        RAISE EXCEPTION 'SMS_RESEND: a resend of this message has already been sent' USING ERRCODE = 'P0001';
    END IF;
    IF (SELECT count(*) FROM notify.sms_message r WHERE r.tenant_id = NEW.tenant_id AND r.resend_of = o.message_id) >= 3 THEN
        RAISE EXCEPTION 'SMS_RESEND: this message has been resent 3 times already' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER sms_message_resend BEFORE INSERT OR UPDATE ON notify.sms_message
    FOR EACH ROW EXECUTE FUNCTION notify.guard_sms_resend();
