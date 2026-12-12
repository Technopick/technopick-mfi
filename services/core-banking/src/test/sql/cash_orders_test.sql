-- =============================================================================
-- Tests for V65__head_office_cash_orders.sql, as mfi_app on tenant D (its vault holds cash). Everything is rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
SET LOCAL app.tenant_id = '00000000-0000-0000-0000-0000000000d4';

DO $$
DECLARE
  v_today date; v_branch text; v_ccy text; v_vault_gl text; v_cash numeric; v_till_gl text;
  o uuid := gen_random_uuid(); e1 uuid := gen_random_uuid(); e2 uuid := gen_random_uuid(); bad uuid := gen_random_uuid();
  f uuid := gen_random_uuid(); e3 uuid := gen_random_uuid();
BEGIN
  SELECT current_date_ INTO v_today FROM tenancy.business_date;
  SELECT b.branch_code, b.currency, b.gl_cash, savings.vault_cash(b.tenant_id, b.branch_code, b.currency)
    INTO v_branch, v_ccy, v_vault_gl, v_cash FROM savings.branch_cash_account b
   ORDER BY savings.vault_cash(b.tenant_id, b.branch_code, b.currency) DESC LIMIT 1;
  IF v_cash IS NULL OR v_cash < 1000 THEN RAISE EXCEPTION 'TEST SETUP CO: tenant D needs a vault holding at least 1,000'; END IF;
  SELECT gl_cash INTO v_till_gl FROM savings.till LIMIT 1;
  INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
    (tenancy.current_tenant(), '1190-CIT-TEST', 'Cash in transit (test)', 'ASSET', v_ccy),
    (tenancy.current_tenant(), '1060-BANK-CO-TEST', 'Bank (cash orders test)', 'ASSET', v_ccy),
    (tenancy.current_tenant(), '2999-LIAB-TEST', 'A liability (test)', 'LIABILITY', v_ccy);

  -- CO1: settings need two different, fresh, plain asset accounts
  BEGIN
    INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
        gl_cash_in_transit, gl_bank, requested_by, business_date)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'co-0', v_branch, v_ccy, 'TO_BANK', 500, 'Vault above its limit',
        '1190-CIT-TEST', '1060-BANK-CO-TEST', 'user:bm-1', v_today);
    RAISE EXCEPTION 'TEST FAILED CO1a: an order before the settings';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.cash_order_settings (tenant_id, gl_cash_in_transit, gl_bank, updated_by)
    VALUES (tenancy.current_tenant(), '2999-LIAB-TEST', '1060-BANK-CO-TEST', 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED CO1b: a liability as cash in transit';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.cash_order_settings (tenant_id, gl_cash_in_transit, gl_bank, updated_by)
    VALUES (tenancy.current_tenant(), '1190-CIT-TEST', v_vault_gl, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED CO1c: the vault as the bank';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_ACCOUNT%' THEN RAISE; END IF;
  END;
  INSERT INTO savings.cash_order_settings (tenant_id, gl_cash_in_transit, gl_bank, updated_by)
  VALUES (tenancy.current_tenant(), '1190-CIT-TEST', '1060-BANK-CO-TEST', 'user:fin-1');
  IF NOT ledger.is_control_account(tenancy.current_tenant(), '1190-CIT-TEST') THEN
    RAISE EXCEPTION 'TEST FAILED CO1d: cash in transit is a control account';
  END IF;
  BEGIN
    DELETE FROM savings.cash_order_settings;
    RAISE EXCEPTION 'TEST FAILED CO1e: settings removed';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;

  -- CO2 CO3: the order, one open per branch and direction, decided by someone else
  INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
      gl_cash_in_transit, gl_bank, requested_by, business_date)
  VALUES (tenancy.current_tenant(), o, 'co-1', v_branch, v_ccy, 'TO_BANK', 1000, 'Vault above its insured limit',
      '1190-CIT-TEST', '1060-BANK-CO-TEST', 'user:bm-1', v_today);
  BEGIN
    INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
        gl_cash_in_transit, gl_bank, requested_by, business_date)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'co-2', v_branch, v_ccy, 'TO_BANK', 10, 'A second open order',
        '1190-CIT-TEST', '1060-BANK-CO-TEST', 'user:bm-1', v_today);
    RAISE EXCEPTION 'TEST FAILED CO2a: two open orders';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.cash_order SET status = 'APPROVED', decided_by = 'user:bm-1' WHERE order_id = o;
    RAISE EXCEPTION 'TEST FAILED CO3a: approved by the requester';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.cash_order SET amount = 2000 WHERE order_id = o;
    RAISE EXCEPTION 'TEST FAILED CO3b: order changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_FINAL%' THEN RAISE; END IF;
  END;
  UPDATE savings.cash_order SET status = 'APPROVED', decided_by = 'user:ops-1' WHERE order_id = o;

  -- CO4: dispatch must move exactly the amount out of the vault into cash in transit
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), bad, 'co-bad', v_today, 'CASH_ORDER', 'co', 'user:bm-1');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), bad, 1, '1190-CIT-TEST', 'D', 900, v_ccy, v_branch),
      (tenancy.current_tenant(), bad, 2, v_vault_gl, 'C', 900, v_ccy, v_branch);
    UPDATE savings.cash_order SET status = 'DISPATCHED', dispatched_by = 'user:bm-1', dispatch_date = v_today,
           dispatch_reference = 'SEAL-001', dispatch_entry_id = bad WHERE order_id = o;
    SET CONSTRAINTS savings.cash_order_posted IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED CO4a: dispatch of the wrong amount';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_POSTING%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), bad, 'co-stray', v_today, 'CASH_ORDER', 'co', 'user:bm-1');
    SET CONSTRAINTS ledger.journal_entry_cash_order IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED CO6a: a CASH_ORDER entry without an order';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_POSTING%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (tenancy.current_tenant(), e1, 'co-d1', v_today, 'CASH_ORDER', 'co', 'user:bm-1');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (tenancy.current_tenant(), e1, 1, '1190-CIT-TEST', 'D', 1000, v_ccy, v_branch),
    (tenancy.current_tenant(), e1, 2, v_vault_gl, 'C', 1000, v_ccy, v_branch);
  UPDATE savings.cash_order SET status = 'DISPATCHED', dispatched_by = 'user:bm-1', dispatch_date = v_today,
         dispatch_reference = 'SEAL-001', dispatch_entry_id = e1 WHERE order_id = o;
  SET CONSTRAINTS savings.cash_order_posted, ledger.journal_entry_cash_order IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  IF savings.vault_cash(tenancy.current_tenant(), v_branch, v_ccy) <> v_cash - 1000 THEN
    RAISE EXCEPTION 'TEST FAILED CO4b: vault cash after dispatch';
  END IF;
  BEGIN
    UPDATE savings.cash_order SET status = 'CANCELLED', cancelled_by = 'user:bm-1', cancel_reason = 'Changed our mind' WHERE order_id = o;
    RAISE EXCEPTION 'TEST FAILED CO3c: a dispatched order cancelled';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_FINAL%' THEN RAISE; END IF;
  END;

  -- CO5: received by someone other than the dispatcher, into the bank
  BEGIN
    UPDATE savings.cash_order SET status = 'RECEIVED', received_by = 'user:bm-1', receive_date = v_today,
           receive_reference = 'SLIP-77', receive_entry_id = e2, received_amount = 1000 WHERE order_id = o;
    RAISE EXCEPTION 'TEST FAILED CO5a: received by the dispatcher';
  EXCEPTION WHEN check_violation OR foreign_key_violation THEN NULL;
  END;
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (tenancy.current_tenant(), e2, 'co-r1', v_today, 'CASH_ORDER', 'co', 'user:fin-1');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (tenancy.current_tenant(), e2, 1, '1060-BANK-CO-TEST', 'D', 1000, v_ccy, v_branch),
    (tenancy.current_tenant(), e2, 2, '1190-CIT-TEST', 'C', 1000, v_ccy, v_branch);
  UPDATE savings.cash_order SET status = 'RECEIVED', received_by = 'user:fin-1', receive_date = v_today,
         receive_reference = 'SLIP-77', receive_entry_id = e2, received_amount = 1000 WHERE order_id = o;
  SET CONSTRAINTS savings.cash_order_posted, ledger.journal_entry_cash_order IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    UPDATE savings.cash_order SET receive_reference = 'SLIP-78' WHERE order_id = o;
    RAISE EXCEPTION 'TEST FAILED CO6b: a received order changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_FINAL%' THEN RAISE; END IF;
  END;

  -- CD2: the settings are saved again (days only) once the account is in use
  INSERT INTO savings.cash_order_settings (tenant_id, gl_cash_in_transit, gl_bank, max_transit_days, updated_by)
  VALUES (tenancy.current_tenant(), '1190-CIT-TEST', '1060-BANK-CO-TEST', 3, 'user:fin-1')
  ON CONFLICT (tenant_id) DO UPDATE SET max_transit_days = EXCLUDED.max_transit_days;
  -- CO4: banking more than the vault holds is refused
  INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
      gl_cash_in_transit, gl_bank, requested_by, business_date)
  VALUES (tenancy.current_tenant(), f, 'co-3', v_branch, v_ccy, 'TO_BANK', v_cash, 'Bank everything that is left',
      '1190-CIT-TEST', '1060-BANK-CO-TEST', 'user:bm-1', v_today);
  UPDATE savings.cash_order SET status = 'APPROVED', decided_by = 'user:ops-1' WHERE order_id = f;
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), e3, 'co-d3', v_today, 'CASH_ORDER', 'co', 'user:bm-1');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e3, 1, '1190-CIT-TEST', 'D', v_cash, v_ccy, v_branch),
      (tenancy.current_tenant(), e3, 2, v_vault_gl, 'C', v_cash, v_ccy, v_branch);
    UPDATE savings.cash_order SET status = 'DISPATCHED', dispatched_by = 'user:bm-1', dispatch_date = v_today,
           dispatch_reference = 'SEAL-002', dispatch_entry_id = e3 WHERE order_id = f;
    SET CONSTRAINTS savings.cash_order_posted IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED CO4c: vault overdrawn';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_VAULT%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  UPDATE savings.cash_order SET status = 'CANCELLED', cancelled_by = 'user:bm-1', cancel_reason = 'Only part of it is spare'
   WHERE order_id = f;

  -- CD1 (V67): 500 ordered for the vault, 480 arrives: the 20 short goes to the branch's shortage account, with a reason
  DECLARE g uuid := gen_random_uuid(); e4 uuid := gen_random_uuid(); e5 uuid := gen_random_uuid(); e6 uuid := gen_random_uuid();
          v_short text; v_over text; v_before numeric;
  BEGIN
    SELECT gl_shortage, gl_overage INTO v_short, v_over FROM savings.branch_cash_account WHERE branch_code = v_branch AND currency = v_ccy;
    IF v_short IS NULL THEN RAISE EXCEPTION 'TEST SETUP CD: the vault needs a shortage account'; END IF;
    v_before := savings.vault_cash(tenancy.current_tenant(), v_branch, v_ccy);
    INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
        gl_cash_in_transit, gl_bank, requested_by, business_date)
    VALUES (tenancy.current_tenant(), g, 'co-4', v_branch, v_ccy, 'FROM_BANK', 500, 'Cash for month-end withdrawals',
        '1190-CIT-TEST', '1060-BANK-CO-TEST', 'user:ops-1', v_today);
    UPDATE savings.cash_order SET status = 'APPROVED', decided_by = 'user:sup-1' WHERE order_id = g;
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), e4, 'co-d4', v_today, 'CASH_ORDER', 'co', 'user:ops-1');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e4, 1, '1190-CIT-TEST', 'D', 500, v_ccy, v_branch),
      (tenancy.current_tenant(), e4, 2, '1060-BANK-CO-TEST', 'C', 500, v_ccy, v_branch);
    UPDATE savings.cash_order SET status = 'DISPATCHED', dispatched_by = 'user:ops-1', dispatch_date = v_today,
           dispatch_reference = 'WDL-1', dispatch_entry_id = e4 WHERE order_id = g;
    IF (SELECT count(*) FROM savings.cash_orders_overdue(tenancy.current_tenant())) <> 0 THEN
      RAISE EXCEPTION 'TEST FAILED CD2a: dispatched today is not overdue';
    END IF;
    BEGIN
      UPDATE savings.cash_order SET status = 'RECEIVED', received_by = 'user:bm-1', receive_date = v_today,
             receive_reference = 'VR-1', receive_entry_id = e5, received_amount = 480 WHERE order_id = g;
      RAISE EXCEPTION 'TEST FAILED CD1a: a difference without a reason';
    EXCEPTION WHEN check_violation OR foreign_key_violation THEN NULL;
    END;
    BEGIN
      INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
      VALUES (tenancy.current_tenant(), e5, 'co-r5', v_today, 'CASH_ORDER', 'co', 'user:bm-1');
      INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
        (tenancy.current_tenant(), e5, 1, v_vault_gl, 'D', 480, v_ccy, v_branch),
        (tenancy.current_tenant(), e5, 2, '1190-CIT-TEST', 'C', 480, v_ccy, v_branch);
      UPDATE savings.cash_order SET status = 'RECEIVED', received_by = 'user:bm-1', receive_date = v_today,
             receive_reference = 'VR-1', receive_entry_id = e5, received_amount = 480,
             difference_reason = 'One bundle of KES 20 notes missing' WHERE order_id = g;
      SET CONSTRAINTS savings.cash_order_posted IMMEDIATE;
      RAISE EXCEPTION 'TEST FAILED CD1b: the shortage left in cash in transit';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'CASH_ORDER_POSTING%' THEN RAISE; END IF;
    END;
    SET CONSTRAINTS ALL DEFERRED;
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), e6, 'co-r6', v_today, 'CASH_ORDER', 'co', 'user:bm-1');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e6, 1, v_vault_gl, 'D', 480, v_ccy, v_branch),
      (tenancy.current_tenant(), e6, 2, v_short, 'D', 20, v_ccy, v_branch),
      (tenancy.current_tenant(), e6, 3, '1190-CIT-TEST', 'C', 500, v_ccy, v_branch);
    UPDATE savings.cash_order SET status = 'RECEIVED', received_by = 'user:bm-1', receive_date = v_today,
           receive_reference = 'VR-1', receive_entry_id = e6, received_amount = 480,
           difference_reason = 'One bundle of KES 20 notes missing' WHERE order_id = g;
    SET CONSTRAINTS savings.cash_order_posted, ledger.journal_entry_cash_order IMMEDIATE;
    SET CONSTRAINTS ALL DEFERRED;
    IF savings.vault_cash(tenancy.current_tenant(), v_branch, v_ccy) <> v_before + 480 THEN
      RAISE EXCEPTION 'TEST FAILED CD1c: the vault gains what arrived';
    END IF;
  END;
  BEGIN
    DELETE FROM savings.cash_order WHERE order_id = f;
    RAISE EXCEPTION 'TEST FAILED CO6c: an order deleted';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;
END $$;
\echo PASS CO1 CO2 CO3 CO4 CO5 CO6 CD1 CD2 cash orders: settings, one open order, maker-checker, exact dispatch and receipt postings, vault never overdrawn, final once done; a difference on receipt needs a reason and goes to the shortage account; nothing overdue on the day of dispatch
ROLLBACK;

BEGIN;
SET LOCAL app.tenant_id = '00000000-0000-0000-0000-0000000000a1';
DO $$
BEGIN
  IF (SELECT count(*) FROM savings.cash_order) + (SELECT count(*) FROM savings.cash_order_settings) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED CO7: tenant isolation';
  END IF;
END $$;
ROLLBACK;
\echo PASS CO7 tenant A sees no cash orders of tenant D
