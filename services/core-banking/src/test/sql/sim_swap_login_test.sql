-- =============================================================================
-- Tests for V79__sim_swap_login_checks.sql, run as mfi_app on TEST-ONLY tenant A. Rolled back.
-- The USSD flow, answers and the PIN lock on a block are tested in SimSwapIntegrationTest.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
DO $$
DECLARE
  t uuid := '00000000-0000-0000-0000-0000000000a1'; cust uuid; phone varchar; l1 uuid := gen_random_uuid();
  l2 uuid := gen_random_uuid(); c1 uuid := gen_random_uuid(); c2 uuid := gen_random_uuid(); sess varchar := 'SLTEST-' || left(md5(random()::text), 10);
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  SELECT customer_id, msisdn INTO cust, phone FROM customer.customer
   WHERE status = 'ACTIVE' AND msisdn ~ '^254[17][0-9]{8}$' ORDER BY customer_id LIMIT 1;
  IF cust IS NULL THEN RAISE EXCEPTION 'TEST FAILED SL0: fixtures'; END IF;
  INSERT INTO member.ussd_session (tenant_id, session_id, service_code, msisdn, customer_id) VALUES (t, sess, '*483*1#', phone, cust);

  -- SL1: off by default; login checks need checks switched on too
  IF NOT EXISTS (SELECT 1 FROM member.sim_swap_settings WHERE tenant_id = t)
     AND (SELECT checks_on OR valid_hours <> 24 FROM member.login_check_settings(t)) THEN
    RAISE EXCEPTION 'TEST FAILED SL1a: defaults';
  END IF;
  INSERT INTO member.sim_swap_settings (tenant_id, enabled, hold_days, set_by, check_logins) VALUES (t, false, 7, 'user:sl-sup', true)
  ON CONFLICT (tenant_id) DO UPDATE SET enabled = false, hold_days = 7, check_logins = true, login_valid_hours = 24;
  IF (SELECT checks_on FROM member.login_check_settings(t)) THEN RAISE EXCEPTION 'TEST FAILED SL1b: on while checks are off'; END IF;
  BEGIN
    INSERT INTO member.ussd_login_check (tenant_id, login_check_id, customer_id, session_id) VALUES (t, l1, cust, sess);
    RAISE EXCEPTION 'TEST FAILED SL1c: login check while off';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_OFF%' THEN RAISE; END IF;
  END;
  -- with login checks off, a PIN is verified as before
  INSERT INTO member.ussd_session (tenant_id, session_id, service_code, msisdn, customer_id)
  VALUES (t, sess || '-OFF', '*483*1#', phone, cust);
  UPDATE member.ussd_session SET pin_verified = true WHERE session_id = sess || '-OFF';
  BEGIN
    UPDATE member.sim_swap_settings SET login_valid_hours = 200 WHERE tenant_id = t;
    RAISE EXCEPTION 'TEST FAILED SL1d: validity over 168 hours';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE member.sim_swap_settings SET enabled = true WHERE tenant_id = t;

  -- SL3: no login check, no login
  BEGIN
    UPDATE member.ussd_session SET pin_verified = true WHERE session_id = sess;
    RAISE EXCEPTION 'TEST FAILED SL3a: login without a check';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_HOLD%' THEN RAISE; END IF;
  END;

  -- SL2: a login check with its SIM-swap check; one open at a time
  INSERT INTO member.ussd_login_check (tenant_id, login_check_id, customer_id, session_id) VALUES (t, l1, cust, sess);
  INSERT INTO member.sim_swap_check (tenant_id, check_id, purpose, subject_id, reference, msisdn, msisdn_masked, hold_days, requested_by)
  SELECT t, c1, 'USSD_LOGIN', l1, customer_number, phone, '2547*****000', 7, 'ussd:' || customer_number
    FROM customer.customer WHERE customer_id = cust;
  BEGIN
    INSERT INTO member.ussd_login_check (tenant_id, login_check_id, customer_id, session_id) VALUES (t, l2, cust, sess);
    RAISE EXCEPTION 'TEST FAILED SL2a: two open login checks';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_OPEN%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE member.ussd_login_check SET session_id = 'other' WHERE login_check_id = l1;
    RAISE EXCEPTION 'TEST FAILED SL2b: login check changed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;  -- the app role cannot update or delete them at all
  END;
  IF (SELECT requested_by FROM member.sim_swap_subject_people(t, 'USSD_LOGIN', l1)) NOT LIKE 'ussd:%' THEN
    RAISE EXCEPTION 'TEST FAILED SL2c: the member asks for the login';
  END IF;
  -- still pending: no login
  BEGIN
    UPDATE member.ussd_session SET pin_verified = true WHERE session_id = sess;
    RAISE EXCEPTION 'TEST FAILED SL3b: login while pending';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_HOLD%' THEN RAISE; END IF;
  END;
  -- held, then released by a person: login allowed
  UPDATE member.sim_swap_check SET status = 'HELD', hold_reason = 'RECENT_SWAP', provider = 'TEST-ONLY simulator',
         last_swap_at = clock_timestamp() - interval '2 days' WHERE check_id = c1;
  IF member.ussd_login_allowed(t, cust) THEN RAISE EXCEPTION 'TEST FAILED SL3c: held allows a login'; END IF;
  UPDATE member.sim_swap_check SET status = 'RELEASED', decided_by = 'user:sl-ops', decided_at = clock_timestamp(),
         decision_reason = 'Member came in with ID and the new SIM receipt' WHERE check_id = c1;
  UPDATE member.ussd_session SET pin_verified = true WHERE session_id = sess;

  -- a short validity is accepted, and a fresh clear check allows a login
  UPDATE member.sim_swap_settings SET login_valid_hours = 1 WHERE tenant_id = t;
  INSERT INTO member.ussd_login_check (tenant_id, login_check_id, customer_id, session_id) VALUES (t, l2, cust, sess);
  INSERT INTO member.sim_swap_check (tenant_id, check_id, purpose, subject_id, reference, msisdn, msisdn_masked, hold_days, requested_by)
  SELECT t, c2, 'USSD_LOGIN', l2, customer_number, phone, '2547*****000', 7, 'ussd:' || customer_number
    FROM customer.customer WHERE customer_id = cust;
  UPDATE member.sim_swap_check SET status = 'CLEAR', provider = 'TEST-ONLY simulator', last_swap_at = NULL WHERE check_id = c2;
  IF NOT member.ussd_login_allowed(t, cust) THEN RAISE EXCEPTION 'TEST FAILED SL3d: fresh clear check'; END IF;
END $$;
\echo PASS SL1 SL2 SL3 SIM-swap login checks: off by default, one open per member, fixed, login only after a clear or released check
ROLLBACK;
