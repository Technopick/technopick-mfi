-- =============================================================================
-- Tests for V61__member_payment_limits.sql, as mfi_app on tenant A at the end of the suite.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- ML1 ML2 ML3: per prompt, per channel and day, by count and by money; failed prompts free their money; staff unlimited.
DO $$
DECLARE c customer.customer%ROWTYPE; acct text; code text; n int; r uuid;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  SELECT cu.* INTO c FROM customer.customer cu
   WHERE cu.status = 'ACTIVE' AND cu.msisdn IS NOT NULL
     AND EXISTS (SELECT 1 FROM savings.deposit_account a WHERE a.customer_id = cu.customer_id)
     AND NOT EXISTS (SELECT 1 FROM payments.stk_request s WHERE s.member_customer_id = cu.customer_id)
   ORDER BY cu.customer_number LIMIT 1;
  IF c.customer_id IS NULL THEN RAISE EXCEPTION 'TEST SETUP ML: tenant A needs an active member without prompts'; END IF;
  SELECT account_number INTO acct FROM savings.deposit_account WHERE customer_id = c.customer_id ORDER BY account_number LIMIT 1;
  SELECT short_code INTO code FROM payments.mpesa_paybill ORDER BY short_code LIMIT 1;

  -- defaults: 150,000 a prompt; USSD 150,000 and 5 prompts a day; app 300,000 and 10 prompts a day
  IF (SELECT is_default FROM member.effective_payment_limits(tenancy.current_tenant())) IS NOT TRUE THEN
    RAISE EXCEPTION 'TEST FAILED ML0: tenant A already has limits';
  END IF;
  INSERT INTO member.payment_limits (tenant_id, max_per_prompt, ussd_max_per_day, ussd_max_prompts_per_day, app_max_per_day,
      app_max_prompts_per_day, set_by)
  VALUES (tenancy.current_tenant(), 1000, 1500, 3, 5000, 10, 'user:sup-1');
  BEGIN
    INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
        msisdn, msisdn_masked, description, requested_by, member_customer_id)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-big', code, acct, 1001, 'KES', c.msisdn, 'x', 'Deposit',
        'ussd:' || c.customer_number, c.customer_id);
    RAISE EXCEPTION 'TEST FAILED ML1a: a prompt over the per-prompt maximum';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MEMBER_PAYMENT_LIMIT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
        msisdn, msisdn_masked, description, requested_by, member_customer_id)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-chan', code, acct, 10, 'KES', c.msisdn, 'x', 'Deposit',
        'user:teller-1', c.customer_id);
    RAISE EXCEPTION 'TEST FAILED ML1b: a member prompt from no channel';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MEMBER_PAYMENT_CHANNEL%' THEN RAISE; END IF;
  END;
  -- USSD: 1,000 then 400 fit; 200 more would pass 1,500
  r := gen_random_uuid();
  INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
      msisdn, msisdn_masked, description, requested_by, member_customer_id)
  VALUES (tenancy.current_tenant(), r, 'ml-u1', code, acct, 1000, 'KES', c.msisdn, 'x', 'Deposit', 'ussd:' || c.customer_number, c.customer_id);
  INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
      msisdn, msisdn_masked, description, requested_by, member_customer_id)
  VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-u2', code, acct, 400, 'KES', c.msisdn, 'x', 'Deposit',
      'ussd:' || c.customer_number, c.customer_id);
  BEGIN
    INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
        msisdn, msisdn_masked, description, requested_by, member_customer_id)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-u3', code, acct, 200, 'KES', c.msisdn, 'x', 'Deposit',
        'ussd:' || c.customer_number, c.customer_id);
    RAISE EXCEPTION 'TEST FAILED ML2a: over the USSD daily amount';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MEMBER_PAYMENT_LIMIT%' THEN RAISE; END IF;
  END;
  -- the 1,000 prompt fails (member cancelled): its money is free again, but it still counts as a prompt
  UPDATE payments.stk_request SET status = 'DISPATCHED' WHERE request_id = r;
  UPDATE payments.stk_request SET status = 'FAILED', result_code = '1032', result_desc = 'Cancelled by user', msisdn = NULL
   WHERE request_id = r;
  INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
      msisdn, msisdn_masked, description, requested_by, member_customer_id)
  VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-u4', code, acct, 1000, 'KES', c.msisdn, 'x', 'Deposit',
      'ussd:' || c.customer_number, c.customer_id);
  SELECT prompts INTO n FROM member.payments_today(tenancy.current_tenant(), c.customer_id, 'USSD');
  IF n <> 3 THEN RAISE EXCEPTION 'TEST FAILED ML2b: % USSD prompts today', n; END IF;
  BEGIN
    INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
        msisdn, msisdn_masked, description, requested_by, member_customer_id)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-u5', code, acct, 1, 'KES', c.msisdn, 'x', 'Deposit',
        'ussd:' || c.customer_number, c.customer_id);
    RAISE EXCEPTION 'TEST FAILED ML2c: a fourth USSD prompt';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MEMBER_PAYMENT_LIMIT%' THEN RAISE; END IF;
  END;
  -- the app is a separate allowance
  INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
      msisdn, msisdn_masked, description, requested_by, member_customer_id)
  VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-a1', code, acct, 1000, 'KES', c.msisdn, 'x', 'Deposit',
      'member:sub-1', c.customer_id);
  -- staff prompts are not member prompts and have no limit here
  INSERT INTO payments.stk_request (tenant_id, request_id, idempotency_key, short_code, target_reference, amount, currency,
      msisdn, msisdn_masked, description, requested_by)
  VALUES (tenancy.current_tenant(), gen_random_uuid(), 'ml-s1', code, acct, 50000, 'KES', c.msisdn, 'x', 'Deposit', 'user:teller-1');
  -- limits are changed, never removed; another tenant does not see them
  BEGIN
    DELETE FROM member.payment_limits;
    RAISE EXCEPTION 'TEST FAILED ML3a: limits removed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE member.payment_limits SET ussd_max_prompts_per_day = 101;
    RAISE EXCEPTION 'TEST FAILED ML3b: 101 prompts a day';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000b2', false);
  SELECT count(*) INTO n FROM member.payment_limits;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED ML3c: another tenant sees % limits', n; END IF;
  IF (SELECT is_default FROM member.effective_payment_limits(tenancy.current_tenant())) IS NOT TRUE THEN
    RAISE EXCEPTION 'TEST FAILED ML3d: tenant B does not get the defaults';
  END IF;
END $$;
\echo PASS ML1 ML2 ML3 member prompts are limited per prompt and per channel and day; failed prompts free their money; staff prompts are not limited
