-- =============================================================================
-- Tests for V50__savings_account_closure.sql, run as mfi_app (TEST-ONLY tenant D). Member 901 holds 2000000901
-- (5,000) and 2000000902; member 902 holds 2000000903. No interest has accrued.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\set tD '''00000000-0000-0000-0000-0000000000d4'''

BEGIN;
SET LOCAL app.tenant_id = :tD;
INSERT INTO savings.till_session (tenant_id, session_id, till_id, teller, business_date)
VALUES (:tD::uuid, 'd4800000-0000-0000-0000-000000000001', 'd4000000-0000-0000-0000-000000000001', 'user:teller-c', '2026-12-10');
COMMIT;

-- AC1 AC5: where the money may go; an account is not closed by hand.
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, payout_account_id,
        requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'x1', 'ad000000-0000-0000-0000-000000000001', 'Member asked',
            'TRANSFER', 'ad000000-0000-0000-0000-000000000003', 'user:teller-c');
    RAISE EXCEPTION 'TEST FAILED AC1a: paid to another member';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_PAYOUT_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, session_id,
        requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'x2', 'ad000000-0000-0000-0000-000000000001', 'Member asked',
            'CASH', 'd4800000-0000-0000-0000-000000000001', 'user:someone-else');
    RAISE EXCEPTION 'TEST FAILED AC1b: cash from another teller''s till';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_TILL%' THEN RAISE; END IF;
  END;
  BEGIN
    SET CONSTRAINTS ALL IMMEDIATE;
    UPDATE savings.deposit_account SET status = 'CLOSED' WHERE account_id = 'ad000000-0000-0000-0000-000000000001';
    RAISE EXCEPTION 'TEST FAILED AC5a: closed by hand';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_CLOSE_UNAPPROVED%' THEN RAISE; END IF;
  END;
END $$;

-- AC1 AC6: a cash closure on 902 waits, so the till cannot close; it is cancelled.
BEGIN;
SET LOCAL app.tenant_id = :tD;
INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, session_id, requested_by)
VALUES (:tD::uuid, 'dc000000-0000-0000-0000-000000000002', 'c-902', 'ad000000-0000-0000-0000-000000000002', 'Member asked',
        'CASH', 'd4800000-0000-0000-0000-000000000001', 'user:teller-c');
INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, payout_account_id,
    requested_by)
VALUES (:tD::uuid, 'dc000000-0000-0000-0000-000000000001', 'c-901', 'ad000000-0000-0000-0000-000000000001',
        'Member consolidating accounts', 'TRANSFER', 'ad000000-0000-0000-0000-000000000002', 'user:teller-c');
COMMIT;
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    UPDATE savings.till_session SET status = 'CLOSED', counted_amount = 0, expected_amount = 0
     WHERE session_id = 'd4800000-0000-0000-0000-000000000001';
    RAISE EXCEPTION 'TEST FAILED AC6: till closed with a cash closure waiting';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_SESSION_PENDING%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, session_id,
        requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'x3', 'ad000000-0000-0000-0000-000000000002', 'Again',
            'CASH', 'd4800000-0000-0000-0000-000000000001', 'user:teller-c');
    RAISE EXCEPTION 'TEST FAILED AC1c: two open requests';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.account_closure SET status = 'CANCELLED', decided_by = 'user:teller-c', decided_at = now()
     WHERE closure_id = 'dc000000-0000-0000-0000-000000000002';
    RAISE EXCEPTION 'TEST FAILED AC2a: cancelled without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE savings.account_closure SET status = 'CANCELLED', decided_by = 'user:teller-c', decided_at = now(),
         decision_reason = 'Member changed their mind'
   WHERE closure_id = 'dc000000-0000-0000-0000-000000000002';
END $$;

-- AC2 AC4: approval by the asker, wrong figures, and a wrong posting are refused.
CREATE FUNCTION pg_temp.post(p_key text, p_to_member numeric, p_elsewhere numeric) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE e uuid := gen_random_uuid();
BEGIN
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (tenancy.current_tenant(), e, p_key, '2026-12-10', 'CLOSURE', 'closure', 'user:bm-d');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code, subledger_account_id) VALUES
    (tenancy.current_tenant(), e, 1, '2111-TD-SAV', 'D', 5000, 'KES', 'TD1', 'ad000000-0000-0000-0000-000000000001'),
    (tenancy.current_tenant(), e, 2, '2111-TD-SAV', 'C', p_to_member, 'KES', 'TD1', 'ad000000-0000-0000-0000-000000000002');
  IF p_elsewhere > 0 THEN
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code)
    VALUES (tenancy.current_tenant(), e, 3, '3000-TD-CAPITAL', 'C', p_elsewhere, 'KES', 'TD1');
  END IF;
  RETURN e;
END $$;

DO $$
DECLARE e uuid;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:teller-c', decided_at = now(),
           business_date = '2026-12-10', balance = 5000, interest_gross = 0, interest_tax = 0, payout = 5000
     WHERE closure_id = 'dc000000-0000-0000-0000-000000000001';
    RAISE EXCEPTION 'TEST FAILED AC2b: approved by the asker';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:bm-d', decided_at = now(),
           business_date = '2026-12-10', balance = 5000, interest_gross = 12.5, interest_tax = 1.88, payout = 5010.62
     WHERE closure_id = 'dc000000-0000-0000-0000-000000000001';
    RAISE EXCEPTION 'TEST FAILED AC2c: interest that never accrued';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_FIGURES%' THEN RAISE; END IF;
  END;
  BEGIN
    e := pg_temp.post('closure-bad', 4900, 100);
    UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:bm-d', decided_at = now(),
           business_date = '2026-12-10', balance = 5000, interest_gross = 0, interest_tax = 0, payout = 5000, entry_id = e
     WHERE closure_id = 'dc000000-0000-0000-0000-000000000001';
    UPDATE savings.deposit_account SET status = 'CLOSED' WHERE account_id = 'ad000000-0000-0000-0000-000000000001';
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED AC4a: 100 of the payout went elsewhere';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_POSTING%' THEN RAISE; END IF;
  END;
  BEGIN
    e := gen_random_uuid();
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (tenancy.current_tenant(), e, 'closure-stray', '2026-12-10', 'CLOSURE', 'closure', 'user:bm-d');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (tenancy.current_tenant(), e, 1, '1001-TD-VAULT', 'D', 10, 'KES', 'TD1'),
      (tenancy.current_tenant(), e, 2, '3000-TD-CAPITAL', 'C', 10, 'KES', 'TD1');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED AC4b: a CLOSURE entry with no closure';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_POSTING%' THEN RAISE; END IF;
  END;
END $$;

-- The real approval: 5,000 moves to 2000000902 and 2000000901 closes at zero.
BEGIN;
SET LOCAL app.tenant_id = :tD;
DO $$
DECLARE e uuid := pg_temp.post('closure-901', 5000, 0);
BEGIN
  UPDATE savings.account_closure SET status = 'APPROVED', decided_by = 'user:bm-d', decided_at = now(),
         business_date = '2026-12-10', balance = 5000, interest_gross = 0, interest_tax = 0, payout = 5000, entry_id = e
   WHERE closure_id = 'dc000000-0000-0000-0000-000000000001';
  UPDATE savings.deposit_account SET status = 'CLOSED' WHERE account_id = 'ad000000-0000-0000-0000-000000000001';
END $$;
COMMIT;

DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  IF (SELECT ledger_balance FROM savings.account_balance WHERE account_id = 'ad000000-0000-0000-0000-000000000002') <> 5000
     OR (SELECT ledger_balance FROM savings.account_balance WHERE account_id = 'ad000000-0000-0000-0000-000000000001') <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED AC4c: the money moved';
  END IF;
  BEGIN
    UPDATE savings.account_closure SET decision_reason = 'changed' WHERE closure_id = 'dc000000-0000-0000-0000-000000000001';
    RAISE EXCEPTION 'TEST FAILED AC2d: decided closure changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM savings.account_closure WHERE closure_id = 'dc000000-0000-0000-0000-000000000001';
    RAISE EXCEPTION 'TEST FAILED AC2e: closure deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    SET CONSTRAINTS ALL IMMEDIATE;
    UPDATE savings.deposit_account SET status = 'ACTIVE' WHERE account_id = 'ad000000-0000-0000-0000-000000000001';
    RAISE EXCEPTION 'TEST FAILED AC5b: reopened';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_CLOSE_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.account_closure (tenant_id, closure_id, idempotency_key, account_id, reason, payout_method, payout_account_id,
        requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'x4', 'ad000000-0000-0000-0000-000000000002', 'Into the closed one',
            'TRANSFER', 'ad000000-0000-0000-0000-000000000001', 'user:teller-c');
    RAISE EXCEPTION 'TEST FAILED AC1d: paid into a closed account';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'CLOSURE_PAYOUT_ACCOUNT%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS AC1 AC2 AC4 AC5 AC6 one savings account closes only when a second person approves, paying exactly its balance and interest to the member
