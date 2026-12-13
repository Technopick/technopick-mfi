-- =============================================================================
-- Tests for V73__sim_swap_checks.sql, run as mfi_app (TEST-ONLY tenant A, two members made here).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

DO $$
DECLARE
  base uuid; m1 uuid := gen_random_uuid(); m2 uuid := gen_random_uuid();
  s1 uuid := gen_random_uuid(); s2 uuid := gen_random_uuid(); s0 uuid := gen_random_uuid();
  k1 uuid := gen_random_uuid(); k2 uuid := gen_random_uuid();
  h text := '$2a$10$N9qo8uLOickgx2ZMRZoMyeIjZAgcfl7p92ldGxad68LJZdL17lhWy';
  r record;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  SELECT customer_id INTO base FROM customer.customer WHERE status = 'ACTIVE' ORDER BY customer_number LIMIT 1;
  INSERT INTO customer.customer (tenant_id, customer_id, customer_number, idempotency_key, first_name, last_name, date_of_birth,
      id_type, id_number, msisdn, branch_code, consent_version, consent_at, created_by)
  SELECT tenancy.current_tenant(), x.id, customer.next_customer_number(2026), x.k, 'Swap', x.k, date '1990-01-01',
      'NATIONAL_ID', x.idn, x.phone, c.branch_code, 'DPA-2026-01', now(), 'sw:officer'
    FROM customer.customer c,
         (VALUES (m1, 'sw-member-1', '39998001', '254799998001'), (m2, 'sw-member-2', '39998002', '254799998002')) x(id, k, idn, phone)
   WHERE c.customer_id = base;
  UPDATE customer.customer SET status = 'ACTIVE', verified_by = 'sw:manager', verification_note = 'SIM-swap test member, TEST ONLY'
   WHERE customer_id IN (m1, m2);

  -- SW1: the defaults are off and 7 days; with checks off no check can be recorded
  SELECT * INTO r FROM member.effective_sim_swap_settings(tenancy.current_tenant());
  IF r.enabled OR r.hold_days <> 7 OR NOT r.is_default THEN
    RAISE EXCEPTION 'TEST FAILED SW1a: defaults %', r;
  END IF;
  INSERT INTO member.pin_setup (tenant_id, setup_id, idempotency_key, customer_id, kind, reason, requested_by)
  VALUES (tenancy.current_tenant(), s0, 'sw-0', m1, 'FIRST', 'TEST-ONLY setup before checks', 'user:teller-sw');
  BEGIN
    INSERT INTO member.sim_swap_check (tenant_id, check_id, purpose, subject_id, reference, msisdn, msisdn_masked, hold_days,
        requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'PIN_SETUP', s0, 'SW', '254799998001', '2547*****001', 7, 'user:sup-sw');
    RAISE EXCEPTION 'TEST FAILED SW1b: check recorded with checks off';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_OFF%' THEN RAISE; END IF;
  END;
  UPDATE member.pin_setup SET status = 'REJECTED', decided_by = 'user:sup-sw', decided_at = clock_timestamp(),
         decision_reason = 'TEST-ONLY' WHERE setup_id = s0;
  INSERT INTO member.sim_swap_settings (tenant_id, enabled, hold_days, set_by)
  VALUES (tenancy.current_tenant(), true, 7, 'user:sup-sw');

  -- SW2: with checks on, an approval that records no check is refused at commit
  INSERT INTO member.pin_setup (tenant_id, setup_id, idempotency_key, customer_id, kind, reason, requested_by)
  VALUES (tenancy.current_tenant(), s1, 'sw-1', m1, 'FIRST', 'TEST-ONLY setup with checks on', 'user:teller-sw');
  BEGIN
    UPDATE member.pin_setup SET status = 'APPROVED', decided_by = 'user:sup-sw', decided_at = clock_timestamp() WHERE setup_id = s1;
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED SW2a: approval without a check';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_CHECK_REQUIRED%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    INSERT INTO member.sim_swap_check (tenant_id, check_id, purpose, subject_id, reference, msisdn, msisdn_masked, hold_days,
        requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'PIN_SETUP', s1, 'SW', '254799998001', '2547*****001', 30, 'user:sup-sw');
    RAISE EXCEPTION 'TEST FAILED SW2b: a hold period other than the one in force';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_INVALID%' THEN RAISE; END IF;
  END;
  UPDATE member.pin_setup SET status = 'APPROVED', decided_by = 'user:sup-sw', decided_at = clock_timestamp() WHERE setup_id = s1;
  INSERT INTO member.sim_swap_check (tenant_id, check_id, purpose, subject_id, reference, msisdn, msisdn_masked, hold_days,
      requested_by)
  VALUES (tenancy.current_tenant(), k1, 'PIN_SETUP', s1, 'SW-1', '254799998001', '2547*****001', 7, 'user:sup-sw');
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  INSERT INTO member.pin (tenant_id, customer_id, status, setup_id, setup_expires_at)
  VALUES (tenancy.current_tenant(), m1, 'SETUP_OPEN', s1, clock_timestamp() + interval '1 day');

  -- SW3: the member cannot choose a PIN while the check waits for an answer
  BEGIN
    UPDATE member.pin SET status = 'ACTIVE', pin_hash = h, pin_set_at = clock_timestamp() WHERE customer_id = m1;
    RAISE EXCEPTION 'TEST FAILED SW3: PIN chosen while the check is pending';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_HOLD%' THEN RAISE; END IF;
  END;

  -- SW4: the outcome follows from the dates
  BEGIN
    UPDATE member.sim_swap_check SET status = 'CLEAR', provider = 'TEST-ONLY', last_swap_at = clock_timestamp() - interval '2 days'
     WHERE check_id = k1;
    RAISE EXCEPTION 'TEST FAILED SW4a: a recent SIM change reported clear';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_OUTCOME%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE member.sim_swap_check SET status = 'HELD', hold_reason = 'RECENT_SWAP', provider = 'TEST-ONLY',
           last_swap_at = clock_timestamp() - interval '40 days' WHERE check_id = k1;
    RAISE EXCEPTION 'TEST FAILED SW4b: an old SIM change held';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_OUTCOME%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE member.sim_swap_check SET status = 'HELD', hold_reason = 'RECENT_SWAP', provider = 'TEST-ONLY',
           last_swap_at = clock_timestamp() + interval '3 days' WHERE check_id = k1;
    RAISE EXCEPTION 'TEST FAILED SW4c: a SIM change in the future';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_INVALID%' THEN RAISE; END IF;
  END;
  UPDATE member.sim_swap_check SET status = 'HELD', hold_reason = 'RECENT_SWAP', provider = 'TEST-ONLY',
         last_swap_at = clock_timestamp() - interval '2 days' WHERE check_id = k1;
  SELECT * INTO r FROM member.sim_swap_check WHERE check_id = k1;
  IF r.msisdn IS NOT NULL OR r.result_at IS NULL THEN
    RAISE EXCEPTION 'TEST FAILED SW4d: phone kept or no result time %', r;
  END IF;
  BEGIN
    UPDATE member.pin SET status = 'ACTIVE', pin_hash = h, pin_set_at = clock_timestamp() WHERE customer_id = m1;
    RAISE EXCEPTION 'TEST FAILED SW4e: PIN chosen while held';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_HOLD%' THEN RAISE; END IF;
  END;

  -- SW5: release needs a third person and a reason; then the PIN can be chosen
  BEGIN
    UPDATE member.sim_swap_check SET status = 'RELEASED', decided_by = 'user:sup-sw', decided_at = clock_timestamp(),
           decision_reason = 'Member came in with ID and the new SIM' WHERE check_id = k1;
    RAISE EXCEPTION 'TEST FAILED SW5a: approver released the hold';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_FOUR_EYES%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE member.sim_swap_check SET status = 'RELEASED', decided_by = 'user:ops-sw', decided_at = clock_timestamp(),
           decision_reason = 'ok' WHERE check_id = k1;
    RAISE EXCEPTION 'TEST FAILED SW5b: release without a reason';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_REASON%' THEN RAISE; END IF;
  END;
  UPDATE member.sim_swap_check SET status = 'RELEASED', decided_by = 'user:ops-sw', decided_at = clock_timestamp(),
         decision_reason = 'Member came in with ID and the new SIM' WHERE check_id = k1;
  UPDATE member.pin SET status = 'ACTIVE', pin_hash = h, pin_set_at = clock_timestamp() WHERE customer_id = m1;
  BEGIN
    UPDATE member.sim_swap_check SET decision_reason = 'Changed my mind about this one' WHERE check_id = k1;
    RAISE EXCEPTION 'TEST FAILED SW5c: decided check changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_FINAL%' THEN RAISE; END IF;
  END;

  -- SW6: failures count to three, then hold; blocking locks the PIN window
  INSERT INTO member.pin_setup (tenant_id, setup_id, idempotency_key, customer_id, kind, reason, requested_by)
  VALUES (tenancy.current_tenant(), s2, 'sw-2', m2, 'FIRST', 'TEST-ONLY setup, provider failing', 'user:teller-sw');
  UPDATE member.pin_setup SET status = 'APPROVED', decided_by = 'user:sup-sw', decided_at = clock_timestamp() WHERE setup_id = s2;
  INSERT INTO member.sim_swap_check (tenant_id, check_id, purpose, subject_id, reference, msisdn, msisdn_masked, hold_days,
      requested_by)
  VALUES (tenancy.current_tenant(), k2, 'PIN_SETUP', s2, 'SW-2', '254799998002', '2547*****002', 7, 'user:sup-sw');
  INSERT INTO member.pin (tenant_id, customer_id, status, setup_id, setup_expires_at)
  VALUES (tenancy.current_tenant(), m2, 'SETUP_OPEN', s2, clock_timestamp() + interval '1 day');
  UPDATE member.sim_swap_check SET claimed_at = clock_timestamp() WHERE check_id = k2;
  UPDATE member.sim_swap_check SET attempts = 1, last_failure = 'TEST-ONLY timeout' WHERE check_id = k2;
  BEGIN
    UPDATE member.sim_swap_check SET attempts = 3, last_failure = 'skip' WHERE check_id = k2;
    RAISE EXCEPTION 'TEST FAILED SW6a: attempts skipped';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_INVALID%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE member.sim_swap_check SET status = 'HELD', hold_reason = 'CHECK_FAILED', attempts = 2, last_failure = 'early'
     WHERE check_id = k2;
    RAISE EXCEPTION 'TEST FAILED SW6b: held for failures too early';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_INVALID%' THEN RAISE; END IF;
  END;
  UPDATE member.sim_swap_check SET attempts = 2, last_failure = 'TEST-ONLY timeout' WHERE check_id = k2;
  UPDATE member.sim_swap_check SET status = 'HELD', hold_reason = 'CHECK_FAILED', attempts = 3, last_failure = 'TEST-ONLY timeout'
   WHERE check_id = k2;
  UPDATE member.sim_swap_check SET status = 'BLOCKED', decided_by = 'user:ops-sw', decided_at = clock_timestamp(),
         decision_reason = 'Member says they never changed their SIM' WHERE check_id = k2;
  BEGIN
    UPDATE member.pin SET status = 'ACTIVE', pin_hash = h, pin_set_at = clock_timestamp() WHERE customer_id = m2;
    RAISE EXCEPTION 'TEST FAILED SW6c: PIN chosen after a block';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SIM_SWAP_HOLD%' THEN RAISE; END IF;
  END;
  UPDATE member.pin SET status = 'LOCKED', locked_at = clock_timestamp() WHERE customer_id = m2;

  -- SW7: checks are never deleted; the snapshot counts the open ones
  BEGIN
    DELETE FROM member.sim_swap_check WHERE check_id = k2;
    RAISE EXCEPTION 'TEST FAILED SW7a: check deleted';
  EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
    IF SQLSTATE = 'P0001' AND SQLERRM NOT LIKE 'SIM_SWAP_IMMUTABLE%' THEN RAISE; END IF;
  END;
  UPDATE member.sim_swap_settings SET enabled = false, set_by = 'user:sup-sw' WHERE tenant_id = tenancy.current_tenant();
  RAISE NOTICE 'sim_swap_checks_test: SW1-SW7 passed';
END $$;

-- SW7: the health snapshot carries both figures for every tenant
DO $$
DECLARE n int;
BEGIN
  SELECT count(*) INTO n FROM ops.health_snapshot() WHERE metric IN ('sim_swap_checks_waiting', 'sim_swap_holds');
  IF n <> 2 * (SELECT count(DISTINCT tenant_code) FROM ops.health_snapshot()) OR n = 0 THEN
    RAISE EXCEPTION 'TEST FAILED SW7b: % SIM-swap figures', n;
  END IF;
END $$;
