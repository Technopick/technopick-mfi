-- =============================================================================
-- Tests for V68__closure_payouts_and_fees.sql, run as mfi_app (TEST-ONLY tenant D). Account 2000000902 (member 901)
-- holds 5,000 from the V50 test; 2000000903 (member 902, phone registered) holds nothing.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\set tD '''00000000-0000-0000-0000-0000000000d4'''

BEGIN;
SET LOCAL app.tenant_id = :tD;
INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
 (:tD::uuid, '2975-TD-CLOSE-PAY', 'TEST closure payouts payable', 'LIABILITY', 'KES'),
 (:tD::uuid, '1075-TD-BANK-CL', 'TEST bank (closure payouts)', 'ASSET', 'KES'),
 (:tD::uuid, '4600-TD-CLOSE-FEE', 'TEST closure fees', 'INCOME', 'KES'),
 (:tD::uuid, '1115-TD-B2C', 'TEST B2C clearing', 'ASSET', 'KES');
INSERT INTO payments.mpesa_b2c_account (tenant_id, short_code, branch_code, gl_clearing) VALUES (:tD::uuid, '600955', 'TD1', '1115-TD-B2C');
COMMIT;

-- CP1: the settings' accounts are checked.
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    INSERT INTO savings.closure_settings (tenant_id, gl_payouts_payable, updated_by)
    VALUES (tenancy.current_tenant(), '1075-TD-BANK-CL', 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED CP1a: an asset as payouts payable';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.closure_settings (tenant_id, gl_payouts_payable, gl_bank, updated_by)
    VALUES (tenancy.current_tenant(), '2975-TD-CLOSE-PAY', '1001-TD-VAULT', 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED CP1b: the vault as the bank';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.closure_settings (tenant_id, gl_payouts_payable, fee, updated_by)
    VALUES (tenancy.current_tenant(), '2975-TD-CLOSE-PAY', 100, 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED CP1c: a fee with no income account';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO savings.closure_settings (tenant_id, gl_payouts_payable, updated_by)
    VALUES (tenancy.current_tenant(), '3000-TD-CAPITAL', 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED CP1d: equity as payouts payable';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_ACCOUNT%' THEN RAISE; END IF;
  END;
  INSERT INTO savings.closure_settings (tenant_id, gl_payouts_payable, gl_bank, fee, gl_fee_income, updated_by)
  VALUES (tenancy.current_tenant(), '2975-TD-CLOSE-PAY', '1075-TD-BANK-CL', 100, '4600-TD-CLOSE-FEE', 'user:fin-d');
  IF NOT ledger.is_control_account(tenancy.current_tenant(), '2975-TD-CLOSE-PAY') THEN
    RAISE EXCEPTION 'TEST FAILED CP5a: payouts payable is not a control account';
  END IF;
  -- saved again unchanged (the account is now the one in use)
  INSERT INTO savings.closure_settings (tenant_id, gl_payouts_payable, gl_bank, fee, gl_fee_income, updated_by)
  VALUES (tenancy.current_tenant(), '2975-TD-CLOSE-PAY', '1075-TD-BANK-CL', 100, '4600-TD-CLOSE-FEE', 'user:fin-d')
  ON CONFLICT (tenant_id) DO UPDATE SET fee = EXCLUDED.fee;
END $$;

-- CP2: requests must use the settings in force; M-Pesa needs the member's phone (member 902 has one).
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, bank_name,
        bank_account, bank_account_name, gl_payouts_payable, gl_bank, fee_set, gl_fee_income, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'cp-x1', 'ad000000-0000-0000-0000-000000000002', 'Moving to a bank',
            'BANK', 'Test Bank', '0123456789', 'Test Member', '2975-TD-CLOSE-PAY', '1075-TD-BANK-CL', 0, NULL, 'user:teller-c');
    RAISE EXCEPTION 'TEST FAILED CP2a: closure fee left out';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_FEE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, bank_name,
        bank_account, bank_account_name, gl_payouts_payable, gl_bank, fee_set, gl_fee_income, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'cp-x2', 'ad000000-0000-0000-0000-000000000002', 'Moving to a bank',
            'BANK', 'Test Bank', '0123456789', 'Test Member', '2975-TD-CLOSE-PAY', '1001-TD-VAULT', 100, '4600-TD-CLOSE-FEE',
            'user:teller-c');
    RAISE EXCEPTION 'TEST FAILED CP2b: paid from an account other than the bank in the settings';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, bank_name,
        bank_account, bank_account_name, gl_payouts_payable, gl_bank, fee_set, gl_fee_income, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'cp-x3', 'ad000000-0000-0000-0000-000000000002', 'Moving to a bank',
            'BANK', 'Test Bank', '01 23', 'Test Member', '2975-TD-CLOSE-PAY', '1075-TD-BANK-CL', 100, '4600-TD-CLOSE-FEE',
            'user:teller-c');
    RAISE EXCEPTION 'TEST FAILED CP2c: a bank account number with spaces';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method,
        gl_payouts_payable, fee_set, gl_fee_income, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'cp-x4', 'ad000000-0000-0000-0000-000000000003', 'Member asked',
            'MPESA', '2975-TD-CLOSE-PAY', 100, '4600-TD-CLOSE-FEE', 'user:teller-c');
    RAISE EXCEPTION 'TEST FAILED CP2d: M-Pesa without the phone it goes to';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

BEGIN;
SET LOCAL app.tenant_id = :tD;
INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, bank_name,
    bank_account, bank_account_name, gl_payouts_payable, gl_bank, fee_set, gl_fee_income, requested_by)
VALUES (:tD::uuid, 'dc000000-0000-0000-0000-000000000011', 'cp-bank', 'ad000000-0000-0000-0000-000000000002', 'Moving to a bank',
        'BANK', 'Test Bank', '0123456789', 'Test Member', '2975-TD-CLOSE-PAY', '1075-TD-BANK-CL', 100, '4600-TD-CLOSE-FEE',
        'user:teller-c');
INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, msisdn_masked,
    gl_payouts_payable, fee_set, gl_fee_income, requested_by)
VALUES (:tD::uuid, 'dc000000-0000-0000-0000-000000000012', 'cp-mpesa', 'ad000000-0000-0000-0000-000000000003', 'Member asked',
        'MPESA', '2547*****902', '2975-TD-CLOSE-PAY', 100, '4600-TD-CLOSE-FEE', 'user:teller-c');
COMMIT;

-- CP3: the fee is never more than the account pays out: 2000000903 holds nothing, so nothing is charged or paid.
DO $$
DECLARE v_i numeric; v_t numeric;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  v_i := membership.unposted_interest(tenancy.current_tenant(), 'ad000000-0000-0000-0000-000000000003');
  IF v_i <> 0 OR (SELECT ledger_balance FROM savings.account_balance WHERE account_id = 'ad000000-0000-0000-0000-000000000003') <> 0 THEN
    RAISE EXCEPTION 'TEST SETUP: 2000000903 was expected to be empty';
  END IF;
  BEGIN
    UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:bm-d', decided_at = now(),
           business_date = (SELECT current_date_ FROM tenancy.business_date), balance = 0, interest_gross = 0, interest_tax = 0,
           fee = 100, payout = -100
     WHERE closure_id = 'dc000000-0000-0000-0000-000000000012';
    RAISE EXCEPTION 'TEST FAILED CP3a: a fee larger than the payout';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_FEE%' THEN RAISE; END IF;
  END;
  UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:bm-d', decided_at = now(),
         business_date = (SELECT current_date_ FROM tenancy.business_date), balance = 0, interest_gross = 0, interest_tax = 0,
         fee = 0, payout = 0
   WHERE closure_id = 'dc000000-0000-0000-0000-000000000012';
  UPDATE savings.deposit_account SET status = 'CLOSED' WHERE account_id = 'ad000000-0000-0000-0000-000000000003';
  SET CONSTRAINTS ALL IMMEDIATE;
  BEGIN
    UPDATE savings.account_closure SET paid_reference = 'SKL1A2B3C4', short_code = '600955', paid_by = 'user:fin-d',
           paid_on = (SELECT current_date_ FROM tenancy.business_date), payment_entry_id = gen_random_uuid()
     WHERE closure_id = 'dc000000-0000-0000-0000-000000000012';
    RAISE EXCEPTION 'TEST FAILED CP4a: a payment recorded for a payout of nothing';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

-- CP3: the bank closure of 2000000902 - balance, interest less tax and the fee, the payout to payouts payable.
CREATE FUNCTION pg_temp.approve_bank(p_key text, p_to_payable_short numeric) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  e uuid := gen_random_uuid();
  d date := (SELECT current_date_ FROM tenancy.business_date);
  b numeric := (SELECT ledger_balance FROM savings.account_balance WHERE account_id = 'ad000000-0000-0000-0000-000000000002');
  i numeric := membership.unposted_interest(tenancy.current_tenant(), 'ad000000-0000-0000-0000-000000000002');
  t numeric;
  v_fee numeric;
  n int := 2;
BEGIN
  t := round(i * savings.tax_rate_for(tenancy.current_tenant(), 'ad000000-0000-0000-0000-000000000002', d) / 100, 2);
  v_fee := LEAST(100, b + i - t);
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (tenancy.current_tenant(), e, p_key, d, 'CLOSURE', 'closure', 'user:bm-d');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code, subledger_account_id) VALUES
    (tenancy.current_tenant(), e, 1, '2111-TD-SAV', 'D', b, 'KES', 'TD1', 'ad000000-0000-0000-0000-000000000002'),
    (tenancy.current_tenant(), e, 2, '4600-TD-CLOSE-FEE', 'C', v_fee, 'KES', 'TD1', NULL),
    (tenancy.current_tenant(), e, 3, '2975-TD-CLOSE-PAY', 'C', b + i - t - v_fee - p_to_payable_short, 'KES', 'TD1', NULL);
  IF i > 0 THEN
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e, 4, '2120-TD-INTPAY', 'D', i, 'KES', 'TD1');
  END IF;
  IF t > 0 THEN
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e, 5, '2960-TD-WHT', 'C', t, 'KES', 'TD1');
  END IF;
  IF p_to_payable_short > 0 THEN
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e, 6, '3000-TD-CAPITAL', 'C', p_to_payable_short, 'KES', 'TD1');
  END IF;
  UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:bm-d', decided_at = now(), business_date = d,
         balance = b, interest_gross = i, interest_tax = t, fee = v_fee, payout = b + i - t - v_fee, entry_id = e
   WHERE closure_id = 'dc000000-0000-0000-0000-000000000011';
  UPDATE savings.deposit_account SET status = 'CLOSED' WHERE account_id = 'ad000000-0000-0000-0000-000000000002';
  RETURN e;
END $$;

DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    PERFORM pg_temp.approve_bank('cp-bad', 100);
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED CP3b: 100 of the payout went elsewhere';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_POSTING%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:bm-d', decided_at = now(),
           business_date = (SELECT current_date_ FROM tenancy.business_date), balance = 5000,
           interest_gross = membership.unposted_interest(tenancy.current_tenant(), account_id),
           interest_tax = round(membership.unposted_interest(tenancy.current_tenant(), account_id)
                                * savings.tax_rate_for(tenancy.current_tenant(), account_id,
                                                       (SELECT current_date_ FROM tenancy.business_date)) / 100, 2),
           fee = 50, payout = 5000 + membership.unposted_interest(tenancy.current_tenant(), account_id)
                 - round(membership.unposted_interest(tenancy.current_tenant(), account_id)
                         * savings.tax_rate_for(tenancy.current_tenant(), account_id,
                                                (SELECT current_date_ FROM tenancy.business_date)) / 100, 2) - 50
     WHERE closure_id = 'dc000000-0000-0000-0000-000000000011';
    RAISE EXCEPTION 'TEST FAILED CP3c: a fee other than the one asked with';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_FEE%' THEN RAISE; END IF;
  END;
END $$;

BEGIN;
SET LOCAL app.tenant_id = :tD;
SELECT pg_temp.approve_bank('cp-902', 0) IS NOT NULL AS approved \gset
COMMIT;

-- CP4 CP5: the payout waits in payouts payable until finance records the bank payment.
CREATE FUNCTION pg_temp.pay(p_key text, p_amount numeric, p_by text, p_date date) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE e uuid := gen_random_uuid();
BEGIN
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (tenancy.current_tenant(), e, p_key, (SELECT current_date_ FROM tenancy.business_date), 'CLOSURE_PAYOUT', 'closure', p_by);
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (tenancy.current_tenant(), e, 1, '2975-TD-CLOSE-PAY', 'D', p_amount, 'KES', 'TD1'),
    (tenancy.current_tenant(), e, 2, '1075-TD-BANK-CL', 'C', p_amount, 'KES', 'TD1');
  UPDATE savings.account_closure SET paid_reference = 'FT26TEST0001', paid_by = p_by, paid_on = p_date, payment_entry_id = e
   WHERE closure_id = 'dc000000-0000-0000-0000-000000000011';
END $$;

DO $$
DECLARE v_payout numeric; v_payable numeric; e uuid;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  SELECT payout INTO v_payout FROM savings.account_closure WHERE closure_id = 'dc000000-0000-0000-0000-000000000011';
  SELECT COALESCE(sum(CASE side WHEN 'C' THEN amount ELSE -amount END), 0) INTO v_payable FROM ledger.journal_line
   WHERE account_code = '2975-TD-CLOSE-PAY';
  IF v_payable <> v_payout OR v_payout <= 0
     OR (SELECT fee FROM savings.account_closure WHERE closure_id = 'dc000000-0000-0000-0000-000000000011') <> 100 THEN
    RAISE EXCEPTION 'TEST FAILED CP3d: payable % for a payout of %', v_payable, v_payout;
  END IF;
  BEGIN
    PERFORM pg_temp.pay('cp-pay-asker', v_payout, 'user:teller-c', (SELECT current_date_ FROM tenancy.business_date));
    RAISE EXCEPTION 'TEST FAILED CP4b: paid by the person who asked';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    PERFORM pg_temp.pay('cp-pay-date', v_payout, 'user:fin-d', (SELECT current_date_ FROM tenancy.business_date) - 1);
    RAISE EXCEPTION 'TEST FAILED CP4c: payment recorded for another day';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_PAYMENT%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM pg_temp.pay('cp-pay-short', v_payout - 1, 'user:fin-d', (SELECT current_date_ FROM tenancy.business_date));
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED CP4d: payment of less than the payout';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_PAYOUT_POSTING%' THEN RAISE; END IF;
  END;
  BEGIN
    e := gen_random_uuid();
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), e, 'cp-stray', (SELECT current_date_ FROM tenancy.business_date), 'CLOSURE_PAYOUT', 'x', 'user:fin-d');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e, 1, '1075-TD-BANK-CL', 'D', 10, 'KES', 'TD1'),
      (tenancy.current_tenant(), e, 2, '3000-TD-CAPITAL', 'C', 10, 'KES', 'TD1');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED CP4e: a CLOSURE_PAYOUT entry with no closure';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_PAYOUT_POSTING%' THEN RAISE; END IF;
  END;
END $$;

BEGIN;
SET LOCAL app.tenant_id = :tD;
SELECT pg_temp.pay('cp-pay', (SELECT payout FROM savings.account_closure WHERE closure_id = 'dc000000-0000-0000-0000-000000000011'),
                   'user:fin-d', (SELECT current_date_ FROM tenancy.business_date)) IS NULL AS paid \gset
COMMIT;

DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  IF (SELECT COALESCE(sum(CASE side WHEN 'C' THEN amount ELSE -amount END), 0) FROM ledger.journal_line
       WHERE account_code = '2975-TD-CLOSE-PAY') <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED CP5b: payouts payable not cleared by the payment';
  END IF;
  BEGIN
    UPDATE savings.account_closure SET paid_reference = 'FT26TEST0002' WHERE closure_id = 'dc000000-0000-0000-0000-000000000011';
    RAISE EXCEPTION 'TEST FAILED CP4f: payment changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.account_closure SET reason = 'changed' WHERE closure_id = 'dc000000-0000-0000-0000-000000000012';
    RAISE EXCEPTION 'TEST FAILED CP4g: approved closure changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_IMMUTABLE%' THEN RAISE; END IF;
  END;
END $$;
-- PO1 PO2 (V72): the waiting days are 1 to 60; nothing paid or approved today is overdue
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    UPDATE savings.closure_settings SET max_payout_days = 0;
    RAISE EXCEPTION 'TEST FAILED PO1: 0 days allowed';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  IF (SELECT max_payout_days FROM savings.closure_settings) <> 5
     OR EXISTS (SELECT 1 FROM savings.closure_payouts_overdue(tenancy.current_tenant())) THEN
    RAISE EXCEPTION 'TEST FAILED PO2: default days or an overdue payout';
  END IF;
END $$;
\echo PASS CP1 CP2 CP3 CP4 CP5 closures pay out by bank or M-Pesa through payouts payable, with a closure fee never above the payout; PO1 PO2 waiting days and overdue payouts
