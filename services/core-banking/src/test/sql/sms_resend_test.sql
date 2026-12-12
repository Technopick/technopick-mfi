-- =============================================================================
-- Tests for V54__teller_sms_and_resend.sql, as mfi_app.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- RS1: a resend is a new message identical to a failed original (same member, phone, template, text), queued
--      by staff with a reason; one at a time; never of a resend, of a message that has not failed, of a PIN
--      setup message or of one that failed more than 3 days ago; at most 3; what it copies never changes.
DO $$
DECLARE c uuid; m uuid := gen_random_uuid(); p uuid := gen_random_uuid(); r1 uuid := gen_random_uuid(); r2 uuid;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', true);
  SELECT customer_id INTO c FROM customer.customer WHERE status = 'ACTIVE' ORDER BY customer_number LIMIT 1;
  INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
      status, not_before, created_by)
  VALUES (tenancy.current_tenant(), m, 'teller:RS1', c, '254700000011', 'TELLER_WITHDRAWAL', 'SECURITY', 'en',
      'Test: Cash withdrawal of KES 300.00.', 'QUEUED', clock_timestamp(), 'user:teller-1'),
         (tenancy.current_tenant(), p, 'pin:ready:RS1', c, '254700000011', 'PIN_SETUP_READY', 'SECURITY', 'en',
      'Test: PIN setup ready.', 'QUEUED', clock_timestamp(), 'user:bm-1');
  -- not failed yet
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1a', customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'phone back on' FROM notify.sms_message WHERE message_id = m;
    RAISE EXCEPTION 'TEST FAILED RS1a: resent before it failed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: only a failed%' THEN RAISE; END IF;
  END;
  UPDATE notify.sms_message SET status = 'DISPATCHED', attempts = 1, claimed_at = clock_timestamp() WHERE message_id IN (m, p);
  UPDATE notify.sms_message SET status = 'FAILED', failed_at = clock_timestamp(), last_error = 'handset off' WHERE message_id IN (m, p);
  -- different text, different phone, no reason, not staff
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1b', customer_id, msisdn, template, category, language, 'Test: KES 3.00.', 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'phone back on' FROM notify.sms_message WHERE message_id = m;
    RAISE EXCEPTION 'TEST FAILED RS1b: text changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: a resend goes to the same phone%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1c', customer_id, '254700000099', template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'phone back on' FROM notify.sms_message WHERE message_id = m;
    RAISE EXCEPTION 'TEST FAILED RS1c: another phone';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: a resend goes to the same phone%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1d', customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, NULL FROM notify.sms_message WHERE message_id = m;
    RAISE EXCEPTION 'TEST FAILED RS1d: no reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1e', customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'provider:mpesa', message_id, 'automatic' FROM notify.sms_message WHERE message_id = m;
    RAISE EXCEPTION 'TEST FAILED RS1e: not staff';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: a resend is queued by%' THEN RAISE; END IF;
  END;
  -- PIN setup messages are not resent
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1f', customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'phone back on' FROM notify.sms_message WHERE message_id = p;
    RAISE EXCEPTION 'TEST FAILED RS1f: PIN setup resent';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: a PIN setup%' THEN RAISE; END IF;
  END;
  -- a good resend, then not a second while it is on its way, not a resend of a resend
  INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
      status, not_before, created_by, resend_of, resend_reason)
  SELECT tenant_id, r1, 'resend:RS1:1', customer_id, msisdn, template, category, language, body, 'QUEUED',
         clock_timestamp(), 'user:ops-1', message_id, 'phone back on' FROM notify.sms_message WHERE message_id = m;
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1:2', customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'again' FROM notify.sms_message WHERE message_id = m;
    RAISE EXCEPTION 'TEST FAILED RS1g: two resends on their way';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: a resend of this message is already on its way%' THEN RAISE; END IF;
  END;
  UPDATE notify.sms_message SET status = 'DISPATCHED', attempts = 1, claimed_at = clock_timestamp() WHERE message_id = r1;
  UPDATE notify.sms_message SET status = 'FAILED', failed_at = clock_timestamp() WHERE message_id = r1;
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1h', customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'again' FROM notify.sms_message WHERE message_id = r1;
    RAISE EXCEPTION 'TEST FAILED RS1h: resend of a resend';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: resend the original%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE notify.sms_message SET resend_reason = 'something else' WHERE message_id = r1;
    RAISE EXCEPTION 'TEST FAILED RS1i: reason changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_%' THEN RAISE; END IF;
  END;
  -- second and third resends allowed after failures; a fourth is refused
  FOR i IN 2..3 LOOP
    r2 := gen_random_uuid();
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, r2, 'resend:RS1:' || i, customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'again' FROM notify.sms_message WHERE message_id = m;
    UPDATE notify.sms_message SET status = 'DISPATCHED', attempts = 1, claimed_at = clock_timestamp() WHERE message_id = r2;
    UPDATE notify.sms_message SET status = 'FAILED', failed_at = clock_timestamp() WHERE message_id = r2;
  END LOOP;
  BEGIN
    INSERT INTO notify.sms_message (tenant_id, message_id, dedupe_key, customer_id, msisdn, template, category, language, body,
        status, not_before, created_by, resend_of, resend_reason)
    SELECT tenant_id, gen_random_uuid(), 'resend:RS1:4', customer_id, msisdn, template, category, language, body, 'QUEUED',
           clock_timestamp(), 'user:ops-1', message_id, 'again' FROM notify.sms_message WHERE message_id = m;
    RAISE EXCEPTION 'TEST FAILED RS1j: fourth resend';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SMS_RESEND: this message has been resent 3 times%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS RS1 a failed SMS is resent only as an identical copy by staff with a reason, one at a time, at most 3 times
