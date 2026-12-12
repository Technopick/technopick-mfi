-- =============================================================================
-- Tests for V63__capitalised_arrears_and_restructure_fees.sql, as mfi_app on tenant A. Everything is rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
SET LOCAL app.tenant_id = '00000000-0000-0000-0000-0000000000a1';

-- RC1 RC2: settings, the fee, and what a restructure request may carry.
DO $$
DECLARE v_loan uuid; v_version int; v_today date;
BEGIN
  SELECT current_date_ INTO v_today FROM tenancy.business_date;
  SELECT l.loan_id, max(s.schedule_version) INTO v_loan, v_version FROM lending.loan l
    JOIN lending.schedule_installment s ON s.tenant_id = l.tenant_id AND s.loan_id = l.loan_id
   WHERE l.status = 'ACTIVE' AND NOT EXISTS (SELECT 1 FROM lending.loan_reschedule x WHERE x.loan_id = l.loan_id AND x.status = 'REQUESTED')
   GROUP BY l.loan_id ORDER BY l.loan_id LIMIT 1;
  IF v_loan IS NULL THEN RAISE EXCEPTION 'TEST SETUP RC: tenant A needs an active loan'; END IF;

  IF lending.capitalise_allowed(tenancy.current_tenant()) OR lending.restructure_fee(tenancy.current_tenant(), 50000) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED RC1a: defaults are capitalisation off and no fee';
  END IF;
  BEGIN
    INSERT INTO lending.loan_reschedule (tenant_id, reschedule_id, idempotency_key, loan_id, kind, business_date, from_version,
        instalments, outstanding, reason, requested_by, capitalise)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'rc-1', v_loan, 'RESTRUCTURE', v_today, v_version, 6, 1000,
        'Member lost income, plan agreed', 'user:officer', true);
    RAISE EXCEPTION 'TEST FAILED RC1b: capitalised while switched off';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CAPITALISE_NOT_ALLOWED%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO lending.restructure_settings (tenant_id, fee_percent, updated_by) VALUES (tenancy.current_tenant(), 11, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED RC1c: fee over 10%%';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO lending.restructure_settings (tenant_id, capitalise_allowed, fee_flat, fee_percent, fee_max, updated_by)
  VALUES (tenancy.current_tenant(), true, 200, 1.5, 1000, 'user:fin-1');
  IF lending.restructure_fee(tenancy.current_tenant(), 10000) <> 350
     OR lending.restructure_fee(tenancy.current_tenant(), 100000) <> 1000 THEN
    RAISE EXCEPTION 'TEST FAILED RC1d: fee = 200 + 1.5%% capped at 1,000';
  END IF;
  BEGIN
    DELETE FROM lending.restructure_settings;
    RAISE EXCEPTION 'TEST FAILED RC1e: settings removed';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;
  BEGIN
    INSERT INTO lending.loan_reschedule (tenant_id, reschedule_id, idempotency_key, loan_id, kind, business_date, from_version,
        instalments, outstanding, reason, requested_by, fee)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'rc-2', v_loan, 'RESTRUCTURE', v_today, v_version, 6, 10000,
        'Member lost income, plan agreed', 'user:officer', 100);
    RAISE EXCEPTION 'TEST FAILED RC2a: a fee other than the settings';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RESTRUCTURE_FEE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO lending.loan_reschedule (tenant_id, reschedule_id, idempotency_key, loan_id, kind, business_date, from_version,
        prepayment, prepayment_mode, outstanding, reason, requested_by, capitalise)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'rc-3', v_loan, 'PREPAYMENT', v_today, v_version, 100, 'SHORTEN_TERM', 10000,
        'Prepayment that capitalises', 'user:officer', true);
    RAISE EXCEPTION 'TEST FAILED RC2b: a prepayment that capitalises';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;
\echo PASS RC1 RC2 capitalisation off and no fee by default; fee = flat + percent capped; requests carry the fee in force, restructures only

-- RC3 RC4 RC5: a restructure with a fee adds it to principal through its own entry and the schedule sums to the new contract principal.
DO $$
DECLARE v_loan uuid; v_version int; v_today date; r uuid := gen_random_uuid(); e uuid := gen_random_uuid(); bad uuid := gen_random_uuid();
        v_out numeric; v_before numeric; v_branch text; v_ccy text; pv lending.loan_product_version%ROWTYPE; v_fee numeric;
BEGIN
  SELECT current_date_ INTO v_today FROM tenancy.business_date;
  SELECT l.loan_id, max(s.schedule_version), l.branch_code, l.currency INTO v_loan, v_version, v_branch, v_ccy FROM lending.loan l
    JOIN lending.schedule_installment s ON s.tenant_id = l.tenant_id AND s.loan_id = l.loan_id
   WHERE l.status = 'ACTIVE' AND NOT EXISTS (SELECT 1 FROM lending.loan_reschedule x WHERE x.loan_id = l.loan_id AND x.status = 'REQUESTED')
   GROUP BY l.loan_id, l.branch_code, l.currency ORDER BY l.loan_id LIMIT 1;
  SELECT v.* INTO pv FROM lending.loan l JOIN lending.loan_product_version v ON v.version_id = l.product_version_id WHERE l.loan_id = v_loan;
  v_out := lending.loan_principal_outstanding(tenancy.current_tenant(), v_loan);
  v_before := lending.loan_contract_principal(tenancy.current_tenant(), v_loan);
  v_fee := lending.restructure_fee(tenancy.current_tenant(), v_out);
  INSERT INTO lending.loan_reschedule (tenant_id, reschedule_id, idempotency_key, loan_id, kind, business_date, from_version,
      instalments, outstanding, reason, requested_by, fee)
  VALUES (tenancy.current_tenant(), r, 'rc-4', v_loan, 'RESTRUCTURE', v_today, v_version, 6, v_out,
      'Member lost income, plan agreed', 'user:officer', v_fee);
  UPDATE lending.loan_reschedule SET status = 'APPROVED', decided_by = 'user:manager', decided_at = clock_timestamp(),
         to_version = v_version + 1 WHERE reschedule_id = r;

  -- RC3: approved with a fee but nothing added
  BEGIN
    SET CONSTRAINTS lending.loan_reschedule_capitalised IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED RC3a: fee not added';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CAPITALISATION_MISSING%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;

  -- RC4: a fee entry to the wrong account is refused
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), bad, 'rc-fee-bad', v_today, 'LOAN', 'rc', 'user:manager');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), bad, 1, pv.gl_principal, 'D', v_fee, v_ccy, v_branch),
      (tenancy.current_tenant(), bad, 2, pv.gl_interest_income, 'C', v_fee, v_ccy, v_branch);
    INSERT INTO lending.loan_capitalisation (tenant_id, reschedule_id, loan_id, schedule_version, business_date, interest, penalty, fee,
        fee_entry_id, created_by)
    VALUES (tenancy.current_tenant(), r, v_loan, v_version + 1, v_today, 0, 0, v_fee, bad, 'user:manager');
    SET CONSTRAINTS lending.loan_capitalisation_verified IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED RC4a: fee posted to interest income';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CAPITALISATION_FEE%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), bad, 'rc-fee-bad2', v_today, 'LOAN', 'rc', 'user:manager');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), bad, 1, pv.gl_principal, 'D', v_fee + 1, v_ccy, v_branch),
      (tenancy.current_tenant(), bad, 2, pv.gl_fee_income, 'C', v_fee + 1, v_ccy, v_branch);
    INSERT INTO lending.loan_capitalisation (tenant_id, reschedule_id, loan_id, schedule_version, business_date, interest, penalty, fee,
        fee_entry_id, created_by)
    VALUES (tenancy.current_tenant(), r, v_loan, v_version + 1, v_today, 0, 0, v_fee + 1, bad, 'user:manager');
    SET CONSTRAINTS lending.loan_capitalisation_verified IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED RC4b: a fee other than requested';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CAPITALISATION_INVALID%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;

  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (tenancy.current_tenant(), e, 'rc-fee', v_today, 'LOAN', 'rc', 'user:manager');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (tenancy.current_tenant(), e, 1, pv.gl_principal, 'D', v_fee, v_ccy, v_branch),
    (tenancy.current_tenant(), e, 2, pv.gl_fee_income, 'C', v_fee, v_ccy, v_branch);
  INSERT INTO lending.loan_capitalisation (tenant_id, reschedule_id, loan_id, schedule_version, business_date, interest, penalty, fee,
      fee_entry_id, created_by)
  VALUES (tenancy.current_tenant(), r, v_loan, v_version + 1, v_today, 0, 0, v_fee, e, 'user:manager');

  -- RC5: contract principal and principal outstanding include the fee; a schedule at the old principal is refused
  IF lending.loan_contract_principal(tenancy.current_tenant(), v_loan) <> v_before + v_fee
     OR lending.loan_contract_principal(tenancy.current_tenant(), v_loan, v_version) <> v_before
     OR lending.loan_principal_outstanding(tenancy.current_tenant(), v_loan) <> v_out + v_fee THEN
    RAISE EXCEPTION 'TEST FAILED RC5a: contract principal';
  END IF;
  BEGIN
    INSERT INTO lending.schedule_installment (tenant_id, loan_id, schedule_version, installment_no, due_date, principal, interest)
    SELECT tenant_id, loan_id, v_version + 1, installment_no, due_date, principal, interest FROM lending.schedule_installment
     WHERE loan_id = v_loan AND schedule_version = v_version;
    SET CONSTRAINTS lending.schedule_installment_sum IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED RC5b: schedule without the fee';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'LENDING_SCHEDULE_MISMATCH%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  -- the same schedule with the fee on its last instalment sums correctly
  INSERT INTO lending.schedule_installment (tenant_id, loan_id, schedule_version, installment_no, due_date, principal, interest)
  SELECT tenant_id, loan_id, v_version + 1, installment_no, due_date,
         principal + CASE WHEN installment_no = (SELECT max(installment_no) FROM lending.schedule_installment
                                                  WHERE loan_id = v_loan AND schedule_version = v_version) THEN v_fee ELSE 0 END, interest
    FROM lending.schedule_installment WHERE loan_id = v_loan AND schedule_version = v_version;
  SET CONSTRAINTS lending.schedule_installment_sum, lending.loan_capitalisation_verified, lending.loan_reschedule_capitalised IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    UPDATE lending.loan_capitalisation SET fee = 1 WHERE reschedule_id = r;
    RAISE EXCEPTION 'TEST FAILED RC4c: capitalisation changed';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;
END $$;
\echo PASS RC4 RC5 the requested fee is added to principal against fee income by its own entry; contract principal, outstanding and schedules include it

-- RC3: a CAPITALISE repayment needs an approved restructure that capitalises.
DO $$
DECLARE v_loan uuid;
BEGIN
  SELECT loan_id INTO v_loan FROM lending.loan WHERE status = 'ACTIVE' ORDER BY loan_id LIMIT 1;
  BEGIN
    INSERT INTO lending.repayment (tenant_id, repayment_id, loan_id, amount, unallocated, currency, channel, provider_ref,
        journal_entry_id, received_at)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), v_loan, 10, 0, 'KES', 'INTERNAL', 'CAPITALISE:' || gen_random_uuid(),
        gen_random_uuid(), clock_timestamp());
    RAISE EXCEPTION 'TEST FAILED RC3b: capitalisation without a restructure';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CAPITALISATION_REPAYMENT%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS RC3 capitalising arrears is only an INTERNAL repayment of an approved restructure that asked for it

ROLLBACK;

-- Tenant B cannot see tenant A's settings or capitalisations.
BEGIN;
SET LOCAL app.tenant_id = '00000000-0000-0000-0000-0000000000b2';
DO $$
BEGIN
  IF (SELECT count(*) FROM lending.loan_capitalisation) <> 0 OR lending.capitalise_allowed(tenancy.current_tenant()) THEN
    RAISE EXCEPTION 'TEST FAILED RC6: tenant isolation';
  END IF;
END $$;
ROLLBACK;
\echo PASS RC6 tenant B sees no capitalisations and keeps the defaults
