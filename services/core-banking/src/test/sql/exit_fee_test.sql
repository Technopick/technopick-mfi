-- =============================================================================
-- Tests for V76__exit_fee.sql, run as mfi_app on TEST-ONLY tenant A (exit settings from member_exit_test.sql).
-- The posting of a fee is tested end to end in MemberExitIntegrationTest. Everything here is rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
DO $$
DECLARE r record;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', true);
  -- XF1: no fee by default; a fee needs an account, and that account must be active, postable INCOME
  SELECT * INTO r FROM membership.exit_settings;
  IF r.exit_fee <> 0 OR r.gl_exit_fee_income IS NOT NULL THEN RAISE EXCEPTION 'TEST FAILED XF1a: %', r; END IF;
  BEGIN
    UPDATE membership.exit_settings SET exit_fee = 500;
    RAISE EXCEPTION 'TEST FAILED XF1b: fee without an account';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE membership.exit_settings SET exit_fee = 500, gl_exit_fee_income = r.gl_refunds_payable;
    RAISE EXCEPTION 'TEST FAILED XF1c: fee to a liability';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'EXIT_FEE_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE membership.exit_settings SET exit_fee = 100001, gl_exit_fee_income = '4200-FEE-WITHDRAWAL';
    RAISE EXCEPTION 'TEST FAILED XF1d: fee above 100,000';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE membership.exit_settings SET exit_fee = 500, gl_exit_fee_income = '4200-FEE-WITHDRAWAL';

  -- XF2: only an approved exit carries a fee; earlier exits carry 0
  IF EXISTS (SELECT 1 FROM membership.exit_request WHERE exit_fee <> 0) THEN
    RAISE EXCEPTION 'TEST FAILED XF2a: an earlier exit carries a fee';
  END IF;
  BEGIN
    INSERT INTO membership.exit_request (tenant_id, exit_id, idempotency_key, customer_id, reason, requested_on, notice_days,
        earliest_exit_date, requested_by, exit_fee, gl_exit_fee_income)
    SELECT tenancy.current_tenant(), gen_random_uuid(), 'xf-req', c.customer_id, 'Moving away (TEST-ONLY)', b.current_date_,
           s.notice_days, b.current_date_ + s.notice_days, 'user:officer', 500, '4200-FEE-WITHDRAWAL'
      FROM customer.customer c, tenancy.business_date b, membership.exit_settings s
     WHERE c.status = 'ACTIVE' ORDER BY c.customer_number LIMIT 1;
    RAISE EXCEPTION 'TEST FAILED XF2b: a requested exit carries a fee';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  RAISE NOTICE 'exit_fee_test: XF1-XF2 passed';
END $$;
ROLLBACK;
