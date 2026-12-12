-- =============================================================================
-- Tests for V62__savings_rate_schedules_and_tax_exemptions.sql, as mfi_app on tenant A at the end of the suite.
-- Product SAVT has a flat 7.3% rate, a 1,000 minimum and 15% withholding tax (savings_interest_test.sql).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- SR1 SR2: proposals start pending after the business date, carry 1 to 10 tiers, are decided by someone else, never change.
DO $$
DECLARE today date; r1 uuid := gen_random_uuid(); r2 uuid := gen_random_uuid(); r3 uuid := gen_random_uuid(); i int;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  BEGIN
    INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'SAVT', today, 'Board resolution 12 of 2026', 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SR1a: a rate effective on the business date';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_RATE_DATE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
    VALUES (tenancy.current_tenant(), r1, 'SAVT', today + 5, 'Board resolution 12 of 2026', 'user:fin-1');
    SET CONSTRAINTS savings.product_rate_tiers IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED SR1b: a schedule without tiers';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_RATE_TIERS%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS savings.product_rate_tiers DEFERRED;
  BEGIN
    INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
    VALUES (tenancy.current_tenant(), r1, 'SAVT', today + 5, 'Board resolution 12 of 2026', 'user:fin-1');
    FOR i IN 1..11 LOOP
      INSERT INTO savings.product_rate_tier VALUES (tenancy.current_tenant(), r1, i * 1000, 1);
    END LOOP;
    SET CONSTRAINTS savings.product_rate_tiers IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED SR1c: a schedule with 11 tiers';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_RATE_TIERS%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS savings.product_rate_tiers DEFERRED;
  -- tiers: below 500 nothing; 500 earns 2%; 10,000 earns 5%; 100,000 earns 8%
  INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
  VALUES (tenancy.current_tenant(), r1, 'SAVT', today + 5, 'Board resolution 12 of 2026', 'user:fin-1');
  INSERT INTO savings.product_rate_tier VALUES (tenancy.current_tenant(), r1, 500, 2), (tenancy.current_tenant(), r1, 10000, 5),
      (tenancy.current_tenant(), r1, 100000, 8);
  BEGIN
    INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
    VALUES (tenancy.current_tenant(), r2, 'SAVT', today + 9, 'A second proposal at once', 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SR1d: two pending schedules for one product';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.product_rate SET status = 'APPROVED', decided_by = 'user:fin-1' WHERE rate_id = r1;
    RAISE EXCEPTION 'TEST FAILED SR2a: the proposer approved';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.product_rate SET effective_from = today + 6 WHERE rate_id = r1;
    RAISE EXCEPTION 'TEST FAILED SR2b: the proposal changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_RATE_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM savings.product_rate WHERE rate_id = r1;
    RAISE EXCEPTION 'TEST FAILED SR2c: a schedule deleted';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;
  -- before approval the product's flat rate and minimum still apply
  IF savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 5, 40000) <> 7.3
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 5, 999) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED SR3a: a pending schedule changed the rate';
  END IF;
  UPDATE savings.product_rate SET status = 'APPROVED', decided_by = 'user:sup-1' WHERE rate_id = r1;
  BEGIN
    INSERT INTO savings.product_rate_tier VALUES (tenancy.current_tenant(), r1, 200000, 9);
    RAISE EXCEPTION 'TEST FAILED SR2d: a tier added after approval';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_RATE_FINAL%' THEN RAISE; END IF;
  END;
  -- SR3: the old rate until the date; from it, the whole balance at the tier it reaches
  IF savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 4, 40000) <> 7.3
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 5, 499.99) <> 0
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 5, 500) <> 2
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 5, 9999.99) <> 2
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 6, 40000) <> 5
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 6, 250000) <> 8
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 6, 0) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED SR3b: tiered rate';
  END IF;
  IF NOT savings.product_earns(tenancy.current_tenant(), 'SAVT', today + 5) THEN
    RAISE EXCEPTION 'TEST FAILED SR3c: product_earns';
  END IF;
  -- a later all-zero schedule stops interest from its date; then it is cancelled before taking effect
  INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
  VALUES (tenancy.current_tenant(), r2, 'SAVT', today + 20, 'Suspend interest pending review', 'user:fin-1');
  INSERT INTO savings.product_rate_tier VALUES (tenancy.current_tenant(), r2, 0, 0);
  UPDATE savings.product_rate SET status = 'APPROVED', decided_by = 'user:sup-1' WHERE rate_id = r2;
  IF savings.product_earns(tenancy.current_tenant(), 'SAVT', today + 20)
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 20, 40000) <> 0
     OR savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 19, 40000) <> 5 THEN
    RAISE EXCEPTION 'TEST FAILED SR3d: the latest schedule in force wins';
  END IF;
  BEGIN
    UPDATE savings.product_rate SET status = 'CANCELLED', cancelled_by = 'user:fin-1' WHERE rate_id = r2;
    RAISE EXCEPTION 'TEST FAILED SR2e: cancelled without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE savings.product_rate SET status = 'CANCELLED', cancelled_by = 'user:fin-1', cancel_reason = 'Review closed' WHERE rate_id = r2;
  IF savings.rate_for(tenancy.current_tenant(), 'SAVT', today + 20, 40000) <> 5 THEN
    RAISE EXCEPTION 'TEST FAILED SR2f: a cancelled schedule still applies';
  END IF;
  -- a pending proposal whose date passes cannot be approved; it is rejected with a reason
  INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
  VALUES (tenancy.current_tenant(), r3, 'SAVT', today + 30, 'Rate cut from next quarter', 'user:fin-1');
  INSERT INTO savings.product_rate_tier VALUES (tenancy.current_tenant(), r3, 0, 4);
  BEGIN
    UPDATE savings.product_rate SET status = 'REJECTED', decided_by = 'user:sup-1' WHERE rate_id = r3;
    RAISE EXCEPTION 'TEST FAILED SR2g: rejected without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE savings.product_rate SET status = 'REJECTED', decided_by = 'user:sup-1', decision_reason = 'Not approved by board' WHERE rate_id = r3;
  BEGIN
    UPDATE savings.product_rate SET status = 'APPROVED', decision_reason = NULL WHERE rate_id = r3;
    RAISE EXCEPTION 'TEST FAILED SR2h: a rejected schedule approved';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_RATE_FINAL%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS SR1 SR2 rate schedules: after the business date, 1 to 10 tiers, one pending, maker-checker, fixed once proposed, cancel before the date
\echo PASS SR3 the latest approved schedule in force sets the rate for the whole balance by tier; before any, the flat rate and minimum

-- SR3: the accrual check takes the rate from the schedule (an accrual at another rate is refused outside EOD as before).
DO $$
DECLARE src text;
BEGIN
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'savings.check_interest_accrual'::regproc;
  IF src NOT LIKE '%savings.rate_for(%' OR src LIKE '%p.interest_min_balance%' THEN
    RAISE EXCEPTION 'TEST FAILED SR3e: accrual check does not use rate_for';
  END IF;
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'savings.check_interest_posting'::regproc;
  IF src NOT LIKE '%savings.tax_rate_for(%' THEN RAISE EXCEPTION 'TEST FAILED TX2a: posting check'; END IF;
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'membership.guard_exit_account'::regproc;
  IF src NOT LIKE '%savings.tax_rate_for(%' THEN RAISE EXCEPTION 'TEST FAILED TX2b: exit check'; END IF;
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'savings.guard_account_closure'::regproc;
  IF src NOT LIKE '%savings.tax_rate_for(%' THEN RAISE EXCEPTION 'TEST FAILED TX2c: closure check'; END IF;
END $$;
\echo PASS SR3 TX2 accrual, posting, exit and closure checks use the rate and tax in force

-- TX1 TX2: withholding tax exemptions.
DO $$
DECLARE today date; acct uuid := 'aa000000-0000-0000-0000-0000000000d1'; cust uuid; x uuid := gen_random_uuid(); y uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  SELECT customer_id INTO cust FROM savings.deposit_account WHERE account_id = acct;
  IF savings.tax_rate_for(tenancy.current_tenant(), acct, today) <> 15 THEN
    RAISE EXCEPTION 'TEST FAILED TX2d: product tax rate expected without an exemption';
  END IF;
  BEGIN
    INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, certificate_ref, reason, valid_from, valid_to, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), cust, 'KRA-EX-1', 'Registered charity', today, today - 1, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED TX1a: validity ends before it starts';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, certificate_ref, reason, valid_from, valid_to, requested_by)
  VALUES (tenancy.current_tenant(), x, cust, 'KRA-EX-1', 'Registered charity exemption', today - 10, today + 100, 'user:fin-1');
  IF savings.tax_rate_for(tenancy.current_tenant(), acct, today) <> 15 THEN
    RAISE EXCEPTION 'TEST FAILED TX1b: a pending exemption applied';
  END IF;
  BEGIN
    INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, certificate_ref, reason, valid_from, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), cust, 'KRA-EX-2', 'A second open request', today, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED TX1c: two open exemptions for one member';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.tax_exemption SET status = 'ACTIVE', decided_by = 'user:fin-1' WHERE exemption_id = x;
    RAISE EXCEPTION 'TEST FAILED TX1d: the requester approved';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE savings.tax_exemption SET status = 'ACTIVE', decided_by = 'user:sup-1' WHERE exemption_id = x;
  IF savings.tax_rate_for(tenancy.current_tenant(), acct, today) <> 0
     OR savings.tax_rate_for(tenancy.current_tenant(), acct, today - 11) <> 15
     OR savings.tax_rate_for(tenancy.current_tenant(), acct, today + 101) <> 15 THEN
    RAISE EXCEPTION 'TEST FAILED TX2e: exemption validity';
  END IF;
  BEGIN
    UPDATE savings.tax_exemption SET valid_to = today + 500 WHERE exemption_id = x;
    RAISE EXCEPTION 'TEST FAILED TX1e: an exemption extended';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TAX_EXEMPTION_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.tax_exemption SET status = 'REVOKED', revoked_by = 'user:sup-1', revoked_on = today - 3, revoke_reason = 'Certificate withdrawn'
     WHERE exemption_id = x;
    RAISE EXCEPTION 'TEST FAILED TX1f: revoked from a past date';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TAX_EXEMPTION_REVOKE%' THEN RAISE; END IF;
  END;
  UPDATE savings.tax_exemption SET status = 'REVOKED', revoked_by = 'user:sup-1', revoked_on = today, revoke_reason = 'Certificate withdrawn'
   WHERE exemption_id = x;
  IF savings.tax_rate_for(tenancy.current_tenant(), acct, today - 1) <> 0 OR savings.tax_rate_for(tenancy.current_tenant(), acct, today) <> 15 THEN
    RAISE EXCEPTION 'TEST FAILED TX1g: revocation applies from the business date';
  END IF;
  -- after revocation a new request may be made, and rejected with a reason
  INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, certificate_ref, reason, valid_from, requested_by)
  VALUES (tenancy.current_tenant(), y, cust, 'KRA-EX-3', 'Renewed charity certificate', today, 'user:fin-1');
  UPDATE savings.tax_exemption SET status = 'REJECTED', decided_by = 'user:sup-1', decision_reason = 'Certificate not verified' WHERE exemption_id = y;
  BEGIN
    DELETE FROM savings.tax_exemption WHERE exemption_id = y;
    RAISE EXCEPTION 'TEST FAILED TX1h: an exemption deleted';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;
END $$;
\echo PASS TX1 TX2 tax exemptions: maker-checker, one open per member, fixed once requested, valid dates, revoked from the business date

-- Tenant B cannot see tenant A's schedules or exemptions.
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000b2', false);
  IF (SELECT count(*) FROM savings.product_rate) + (SELECT count(*) FROM savings.product_rate_tier)
     + (SELECT count(*) FROM savings.tax_exemption) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED SR4: tenant B sees tenant A rates';
  END IF;
END $$;
\echo PASS SR4 tenant B cannot see tenant A rate schedules, tiers or exemptions
