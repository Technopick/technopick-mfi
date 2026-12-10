-- =============================================================================
-- Tests for V47__till_limits_and_denominations.sql, run as mfi_app. TEST-ONLY tenant D (TEST-TILL-D), set up by
-- the runner: branch TD1 with vault 1001-TD-VAULT (100,000.00) and till TD1-T1 (1002-TD-TILL), period 2026-12 open.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\set tD '''00000000-0000-0000-0000-0000000000d4'''

CREATE FUNCTION pg_temp.move(p_key text, p_debit text, p_credit text, p_amount numeric) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE e uuid := gen_random_uuid();
BEGIN
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES ('00000000-0000-0000-0000-0000000000d4', e, p_key, '2026-12-10', 'TEST', p_key, 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    ('00000000-0000-0000-0000-0000000000d4', e, 1, p_debit, 'D', p_amount, 'KES', 'TD1'),
    ('00000000-0000-0000-0000-0000000000d4', e, 2, p_credit, 'C', p_amount, 'KES', 'TD1');
  RETURN e;
END $$;

-- TL1: a limit is a positive amount, changed but never removed; TL3: KES notes and coins.
BEGIN;
SET LOCAL app.tenant_id = :tD;
DO $$
BEGIN
  BEGIN
    INSERT INTO savings.till_limit (tenant_id, till_id, max_cash, updated_by)
    VALUES ('00000000-0000-0000-0000-0000000000d4', 'd4000000-0000-0000-0000-000000000001', 0, 'user:sup-d');
    RAISE EXCEPTION 'TEST FAILED TL1a: zero limit';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  IF (SELECT string_agg(value::int::text, ',' ORDER BY value DESC) FROM savings.denomination WHERE currency = 'KES')
     <> '1000,500,200,100,50,20,10,5,1' THEN
    RAISE EXCEPTION 'TEST FAILED TL3: KES denominations';
  END IF;
END $$;
INSERT INTO savings.till_limit (tenant_id, till_id, max_cash, updated_by)
VALUES (:tD::uuid, 'd4000000-0000-0000-0000-000000000001', 30000, 'user:sup-d');
UPDATE savings.till_limit SET max_cash = 50000, updated_by = 'user:sup-d';
COMMIT;
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    DELETE FROM savings.till_limit;
    RAISE EXCEPTION 'TEST FAILED TL1b: limit removed';
  EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
    IF SQLSTATE = 'P0001' AND SQLERRM NOT LIKE 'TILL_LIMIT_DELETE%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS TL1 TL3 till limits are positive and never removed; Kenya shilling notes and coins

-- TL2: the vault cannot fill a till above its limit; members' deposits are still taken.
BEGIN;
SET LOCAL app.tenant_id = :tD;
INSERT INTO savings.till_session (tenant_id, session_id, till_id, teller, business_date)
VALUES (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 'd4000000-0000-0000-0000-000000000001', 'user:teller-d', '2026-12-10');
INSERT INTO savings.cash_transfer (tenant_id, transfer_id, idempotency_key, session_id, direction, amount, currency, requested_by)
VALUES (:tD::uuid, 'd4600000-0000-0000-0000-000000000001', 'tl-1', 'd4500000-0000-0000-0000-000000000001', 'VAULT_TO_TILL', 40000, 'KES', 'user:teller-d'),
       (:tD::uuid, 'd4600000-0000-0000-0000-000000000002', 'tl-2', 'd4500000-0000-0000-0000-000000000001', 'VAULT_TO_TILL', 20000, 'KES', 'user:teller-d');
UPDATE savings.cash_transfer SET status = 'POSTED', decided_by = 'user:sup-d',
       journal_entry_id = pg_temp.move('tl-1', '1002-TD-TILL', '1001-TD-VAULT', 40000)
 WHERE transfer_id = 'd4600000-0000-0000-0000-000000000001';
COMMIT;
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  BEGIN
    UPDATE savings.cash_transfer SET status = 'POSTED', decided_by = 'user:sup-d',
           journal_entry_id = pg_temp.move('tl-2', '1002-TD-TILL', '1001-TD-VAULT', 20000)
     WHERE transfer_id = 'd4600000-0000-0000-0000-000000000002';
    RAISE EXCEPTION 'TEST FAILED TL2a: the vault filled the till to 60,000 against a 50,000 limit';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_LIMIT_EXCEEDED: the till would hold 60000.0000 against its limit of 50000.00%' THEN RAISE; END IF;
  END;
  -- a member's deposit of 15,000 is taken even though the till goes over
  PERFORM pg_temp.move('tl-dep', '1002-TD-TILL', '2110-TD-SAVINGS', 15000);
  IF savings.till_cash('00000000-0000-0000-0000-0000000000d4', 'd4000000-0000-0000-0000-000000000001') <> 55000 THEN
    RAISE EXCEPTION 'TEST FAILED TL2b: till cash';
  END IF;
  -- returning cash to the vault is never limited
  UPDATE savings.cash_transfer SET status = 'REJECTED', decided_by = 'user:sup-d', decision_reason = 'Over the limit'
   WHERE transfer_id = 'd4600000-0000-0000-0000-000000000002';
END $$;
\echo PASS TL2 the vault never fills a till above its limit; deposits from members are still taken

-- TL4: a count note by note; wrong denominations, wrong totals and late lines refused; a recount gets new lines.
DO $$
DECLARE s uuid := 'd4500000-0000-0000-0000-000000000001'; t uuid := '00000000-0000-0000-0000-0000000000d4';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  BEGIN
    INSERT INTO savings.till_count_line VALUES (t, s, 1, 300, 1);
    RAISE EXCEPTION 'TEST FAILED TL4a: a 300 note';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_COUNT_DENOMINATION%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.till_count_line VALUES (t, s, 2, 1000, 1);
    RAISE EXCEPTION 'TEST FAILED TL4b: lines for a later count';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_COUNT_SESSION%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.till_count_line VALUES (t, s, 1, 1000, 54), (t, s, 1, 500, 1);
    UPDATE savings.till_session SET status = 'CLOSING', counted_amount = 55000, expected_amount = 55000 WHERE session_id = s;
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED TL4c: notes add up to 54,500 but 55,000 counted';
  EXCEPTION WHEN raise_exception OR check_violation THEN
    IF SQLSTATE = 'P0001' AND SQLERRM NOT LIKE 'TILL_COUNT_TOTAL%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    INSERT INTO savings.till_count_line VALUES (t, s, 1, 1000, 54);
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED TL4d: lines without their count';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_COUNT_SESSION%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
END $$;
-- first count: 54,900 against 55,000 expected (goes to a supervisor), then sent back for a recount
BEGIN;
SET LOCAL app.tenant_id = :tD;
INSERT INTO savings.till_count_line VALUES (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 1, 1000, 54),
  (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 1, 500, 1), (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 1, 100, 4);
UPDATE savings.till_session SET status = 'CLOSING', counted_amount = 54900, expected_amount = 55000
 WHERE session_id = 'd4500000-0000-0000-0000-000000000001';
COMMIT;
BEGIN;
SET LOCAL app.tenant_id = :tD;
UPDATE savings.till_session SET status = 'OPEN', counted_amount = NULL, expected_amount = NULL
 WHERE session_id = 'd4500000-0000-0000-0000-000000000001';
INSERT INTO savings.till_count_line VALUES (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 2, 1000, 54),
  (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 2, 500, 1), (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 2, 100, 4),
  (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 2, 50, 2), (:tD::uuid, 'd4500000-0000-0000-0000-000000000001', 2, 20, 0);
UPDATE savings.till_session SET status = 'CLOSED', counted_amount = 55000, expected_amount = 55000
 WHERE session_id = 'd4500000-0000-0000-0000-000000000001';
COMMIT;
DO $$
DECLARE s uuid := 'd4500000-0000-0000-0000-000000000001'; t uuid := '00000000-0000-0000-0000-0000000000d4';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  IF (SELECT count_no FROM savings.till_session WHERE session_id = s) <> 2
     OR (SELECT string_agg(count_no || ':' || sum, ',' ORDER BY count_no) FROM (
           SELECT count_no, sum(denomination * quantity)::int AS sum FROM savings.till_count_line WHERE session_id = s GROUP BY count_no) x)
        <> '1:54900,2:55000' THEN
    RAISE EXCEPTION 'TEST FAILED TL4e: two counts kept';
  END IF;
  BEGIN
    UPDATE savings.till_count_line SET quantity = 55 WHERE session_id = s AND count_no = 2 AND denomination = 1000;
    RAISE EXCEPTION 'TEST FAILED TL4f: a count line changed';
  EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
    IF SQLSTATE = 'P0001' AND SQLERRM NOT LIKE 'TILL_COUNT_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.till_count_line VALUES (t, s, 3, 1000, 1);
    RAISE EXCEPTION 'TEST FAILED TL4g: lines after the close';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_COUNT_SESSION%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.till_session SET count_no = 5 WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED TL4h: count number changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_SESSION_%' THEN RAISE; END IF;
  END;
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  IF EXISTS (SELECT 1 FROM savings.till_count_line) OR EXISTS (SELECT 1 FROM savings.till_limit) THEN
    RAISE EXCEPTION 'TEST FAILED TL4i: another tenant sees till counts or limits';
  END IF;
END $$;
\echo PASS TL4 counts note by note add up, use real denominations, are kept per count and never change; tenant isolation
