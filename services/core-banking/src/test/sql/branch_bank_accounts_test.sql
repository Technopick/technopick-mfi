-- =============================================================================
-- Tests for V71__branch_bank_accounts.sql, run as mfi_app (TEST-ONLY tenant D, branch TD1; closure settings use
-- 1075-TD-BANK-CL from the closure payout test; cash order settings are set here).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

DO $$
DECLARE
  d date;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  SELECT current_date_ INTO d FROM tenancy.business_date;
  INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
    (tenancy.current_tenant(), '1080-TD-BANK-BR', 'TEST bank account of branch TD1', 'ASSET', 'KES'),
    (tenancy.current_tenant(), '1191-CIT-BB', 'TEST cash in transit', 'ASSET', 'KES'),
    (tenancy.current_tenant(), '1061-BANK-BB', 'TEST institution bank for cash orders', 'ASSET', 'KES');
  INSERT INTO savings.cash_order_settings (tenant_id, gl_cash_in_transit, gl_bank, updated_by)
  VALUES (tenancy.current_tenant(), '1191-CIT-BB', '1061-BANK-BB', 'user:fin-d');

  -- BB1: before any branch account, the institution's accounts apply
  IF savings.bank_account_for(tenancy.current_tenant(), 'TD1', 'CASH_ORDER') IS DISTINCT FROM '1061-BANK-BB'
     OR savings.bank_account_for(tenancy.current_tenant(), 'TD1', 'CLOSURE') IS DISTINCT FROM '1075-TD-BANK-CL' THEN
    RAISE EXCEPTION 'TEST FAILED BB1a: institution accounts not used';
  END IF;
  -- BB1: not a vault, not a control account (cash in transit)
  BEGIN
    INSERT INTO savings.branch_bank_account (tenant_id, branch_code, gl_bank, updated_by)
    VALUES (tenancy.current_tenant(), 'TD1', '1001-TD-VAULT', 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED BB1b: the vault as the branch bank';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'BRANCH_BANK_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.branch_bank_account (tenant_id, branch_code, gl_bank, updated_by)
    VALUES (tenancy.current_tenant(), 'TD1', '1191-CIT-BB', 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED BB1c: cash in transit as the branch bank';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'BRANCH_BANK_ACCOUNT%' THEN RAISE; END IF;
  END;
  INSERT INTO savings.branch_bank_account (tenant_id, branch_code, gl_bank, updated_by)
  VALUES (tenancy.current_tenant(), 'TD1', '1080-TD-BANK-BR', 'user:fin-d');
  IF savings.bank_account_for(tenancy.current_tenant(), 'TD1', 'CASH_ORDER') IS DISTINCT FROM '1080-TD-BANK-BR'
     OR savings.bank_account_for(tenancy.current_tenant(), 'TD1', 'CLOSURE') IS DISTINCT FROM '1080-TD-BANK-BR' THEN
    RAISE EXCEPTION 'TEST FAILED BB1d: the branch account not used';
  END IF;

  -- BB2: a cash order asked for now must use the branch's account
  BEGIN
    INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
        gl_cash_in_transit, gl_bank, requested_by, business_date)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'bb-1', 'TD1', 'KES', 'TO_BANK', 100, 'Bank the excess cash',
        '1191-CIT-BB', '1061-BANK-BB', 'user:bm-1', d);
    RAISE EXCEPTION 'TEST FAILED BB2a: an order with the institution''s bank while the branch has its own';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CASH_ORDER_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.cash_order (tenant_id, order_id, idempotency_key, branch_code, currency, direction, amount, reason,
        gl_cash_in_transit, gl_bank, requested_by, business_date)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'bb-2', 'TD1', 'KES', 'TO_BANK', 100, 'Bank the excess cash',
        '1191-CIT-BB', '1080-TD-BANK-BR', 'user:bm-1', d);
    RAISE EXCEPTION 'BB2_ACCEPTED';  -- undo the order: only the check matters here
  EXCEPTION
    WHEN unique_violation THEN NULL;  -- an order is already open: the bank check passed before the index refused it
    WHEN raise_exception THEN
      IF SQLERRM <> 'BB2_ACCEPTED' THEN RAISE; END IF;
  END;

  -- BB1: back to the institution's account; never deleted
  UPDATE savings.branch_bank_account SET gl_bank = NULL, updated_by = 'user:fin-2' WHERE branch_code = 'TD1';
  IF savings.bank_account_for(tenancy.current_tenant(), 'TD1', 'CASH_ORDER') IS DISTINCT FROM '1061-BANK-BB' THEN
    RAISE EXCEPTION 'TEST FAILED BB1e: not back on the institution account';
  END IF;
  BEGIN
    DELETE FROM savings.branch_bank_account WHERE branch_code = 'TD1';
    RAISE EXCEPTION 'TEST FAILED BB1f: a branch account row deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- BB3: both changes kept with before and after; the history cannot be changed
  IF (SELECT array_agg(COALESCE(gl_bank_from, '-') || '>' || COALESCE(gl_bank_to, '-') || '@' || changed_by ORDER BY change_no)
        FROM savings.branch_bank_account_change WHERE branch_code = 'TD1')
     <> ARRAY['->1080-TD-BANK-BR@user:fin-d', '1080-TD-BANK-BR>-@user:fin-2'] THEN
    RAISE EXCEPTION 'TEST FAILED BB3a: history %', (SELECT array_agg(gl_bank_to) FROM savings.branch_bank_account_change);
  END IF;
  BEGIN
    UPDATE savings.branch_bank_account_change SET changed_by = 'x';
    RAISE EXCEPTION 'TEST FAILED BB3b: history changed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
\echo PASS BB1 BB2 BB3 branch bank accounts: checked, used by cash orders and closures, every change kept
