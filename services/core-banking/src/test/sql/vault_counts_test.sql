-- =============================================================================
-- Tests for V48__vault_counts.sql, run as mfi_app after till_limits_test.sql on TEST-ONLY tenant D: vault
-- 1001-TD-VAULT holds 60,000.00 (100,000 less 40,000 sent to the till), business date 2026-12-10.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\set tD '''00000000-0000-0000-0000-0000000000d4'''

CREATE FUNCTION pg_temp.entry(p_key text, p_source text, p_debit text, p_credit text, p_amount numeric) RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE e uuid := gen_random_uuid();
BEGIN
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES ('00000000-0000-0000-0000-0000000000d4', e, p_key, '2026-12-10', p_source, p_key, 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    ('00000000-0000-0000-0000-0000000000d4', e, 1, p_debit, 'D', p_amount, 'KES', 'TD1'),
    ('00000000-0000-0000-0000-0000000000d4', e, 2, p_credit, 'C', p_amount, 'KES', 'TD1');
  RETURN e;
END $$;
CREATE FUNCTION pg_temp.count(p_id uuid, p_key text, p_counted numeric, p_expected numeric, p_by text, p_date date DEFAULT '2026-12-10')
RETURNS void LANGUAGE sql AS $$
  INSERT INTO savings.vault_count (tenant_id, count_id, idempotency_key, branch_code, currency, business_date, counted_amount,
                                   expected_amount, counted_by)
  VALUES ('00000000-0000-0000-0000-0000000000d4', p_id, p_key, 'TD1', 'KES', p_date, p_counted, p_expected, p_by)
$$;

-- VC1 VC2: note by note, adding up, real notes; the ledger's figure and the business date.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000d4'; c uuid := 'd4700000-0000-0000-0000-000000000099';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  IF savings.vault_cash(t, 'TD1', 'KES') <> 60000 THEN RAISE EXCEPTION 'TEST FAILED VC0: vault not 60,000'; END IF;
  BEGIN
    PERFORM pg_temp.count(c, 'vc-x1', 60000, 60000, 'user:teller-d');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED VC1a: a count without notes';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_LINES%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    PERFORM pg_temp.count(c, 'vc-x2', 60000, 60000, 'user:teller-d');
    INSERT INTO savings.vault_count_line VALUES (t, c, 1000, 59);
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED VC1b: notes not adding up';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_TOTAL: the notes and coins add up to 59000%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    PERFORM pg_temp.count(c, 'vc-x3', 60000, 60000, 'user:teller-d');
    INSERT INTO savings.vault_count_line VALUES (t, c, 300, 200);
    RAISE EXCEPTION 'TEST FAILED VC1c: a 300 note';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_DENOMINATION%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM pg_temp.count(c, 'vc-x4', 60000, 50000, 'user:teller-d');
    RAISE EXCEPTION 'TEST FAILED VC2a: expected not the ledger';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_EXPECTED: the ledger holds 60000%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM pg_temp.count(c, 'vc-x5', 60000, 60000, 'user:teller-d', '2026-12-09');
    RAISE EXCEPTION 'TEST FAILED VC2b: yesterday';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_DATE%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS VC1 VC2 vault counts are note by note, add up, use real notes, and compare with the ledger on the business date

-- A count 500 short: 59 x 1,000 + 1 x 500.
BEGIN;
SET LOCAL app.tenant_id = :tD;
SELECT pg_temp.count('d4700000-0000-0000-0000-000000000001', 'vc-1', 59500, 60000, 'user:teller-d') \gset
INSERT INTO savings.vault_count_line VALUES (:tD::uuid, 'd4700000-0000-0000-0000-000000000001', 1000, 59),
                                            (:tD::uuid, 'd4700000-0000-0000-0000-000000000001', 500, 1);
COMMIT;

-- VC3 VC4
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000d4'; c uuid := 'd4700000-0000-0000-0000-000000000001';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  BEGIN
    PERFORM pg_temp.count(gen_random_uuid(), 'vc-x6', 59500, 60000, 'user:bm-d');
    RAISE EXCEPTION 'TEST FAILED VC3a: two counts waiting';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.vault_count SET status = 'REJECTED', decided_by = 'user:teller-d', decided_at = now(), decision_reason = 'mine'
     WHERE count_id = c;
    RAISE EXCEPTION 'TEST FAILED VC3b: the counter decided';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.vault_count SET status = 'CONFIRMED', decided_by = 'user:bm-d', decided_at = now(),
           entry_id = 'd4800000-0000-0000-0000-000000000009' WHERE count_id = c;
    RAISE EXCEPTION 'TEST FAILED VC3c: a difference without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE savings.vault_count SET counted_amount = 60000 WHERE count_id = c;
    RAISE EXCEPTION 'TEST FAILED VC3d: count changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.vault_count_line VALUES (t, c, 100, 3);
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED VC3e: a note added later';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_TOTAL%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  -- cash moved since the count
  BEGIN
    PERFORM pg_temp.entry('vc-move', 'TEST', '3000-TD-CAPITAL', '1001-TD-VAULT', 1000);
    UPDATE savings.vault_count SET status = 'CONFIRMED', decided_by = 'user:bm-d', decided_at = now(), decision_reason = 'Short',
           entry_id = pg_temp.entry('vc-e1', 'VAULT_COUNT', '5200-TD-SHORT', '1001-TD-VAULT', 500) WHERE count_id = c;
    RAISE EXCEPTION 'TEST FAILED VC4a: confirmed after cash moved';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_MOVED%' THEN RAISE; END IF;
  END;
  -- the wrong difference posted
  BEGIN
    UPDATE savings.vault_count SET status = 'CONFIRMED', decided_by = 'user:bm-d', decided_at = now(), decision_reason = 'Short',
           entry_id = 'd4800000-0000-0000-0000-000000000002' WHERE count_id = c;
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, 'd4800000-0000-0000-0000-000000000002', 'vc-e2', '2026-12-10', 'VAULT_COUNT', 'x', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, 'd4800000-0000-0000-0000-000000000002', 1, '5200-TD-SHORT', 'D', 400, 'KES', 'TD1'),
      (t, 'd4800000-0000-0000-0000-000000000002', 2, '1001-TD-VAULT', 'C', 400, 'KES', 'TD1');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED VC4b: 400 posted for a 500 shortage';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_POSTING: the entry must move exactly 500.00 between the vault and the shortage account%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  -- a VAULT_COUNT entry with no count
  BEGIN
    PERFORM pg_temp.entry('vc-rogue', 'VAULT_COUNT', '5200-TD-SHORT', '1001-TD-VAULT', 500);
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED VC4c: a VAULT_COUNT entry without a count';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_POSTING: a VAULT_COUNT entry is posted only%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
END $$;

-- Confirmed by the branch manager: the 500 shortage posted.
BEGIN;
SET LOCAL app.tenant_id = :tD;
UPDATE savings.vault_count SET status = 'CONFIRMED', decided_by = 'user:bm-d', decided_at = now(),
       decision_reason = 'Shortage of 500 confirmed; reported to head office', entry_id = 'd4800000-0000-0000-0000-000000000001'
 WHERE count_id = 'd4700000-0000-0000-0000-000000000001';
INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
VALUES (:tD::uuid, 'd4800000-0000-0000-0000-000000000001', 'vault-count:1', '2026-12-10', 'VAULT_COUNT', 'vc', 'user:bm-d');
INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
  (:tD::uuid, 'd4800000-0000-0000-0000-000000000001', 1, '5200-TD-SHORT', 'D', 500, 'KES', 'TD1'),
  (:tD::uuid, 'd4800000-0000-0000-0000-000000000001', 2, '1001-TD-VAULT', 'C', 500, 'KES', 'TD1');
COMMIT;
-- A balanced count confirmed without a reason or an entry; an over count rejected.
BEGIN;
SET LOCAL app.tenant_id = :tD;
SELECT pg_temp.count('d4700000-0000-0000-0000-000000000002', 'vc-2', 59500, 59500, 'user:teller-d') \gset
INSERT INTO savings.vault_count_line VALUES (:tD::uuid, 'd4700000-0000-0000-0000-000000000002', 1000, 59),
                                            (:tD::uuid, 'd4700000-0000-0000-0000-000000000002', 500, 1);
COMMIT;
BEGIN;
SET LOCAL app.tenant_id = :tD;
UPDATE savings.vault_count SET status = 'CONFIRMED', decided_by = 'user:sup-d', decided_at = now()
 WHERE count_id = 'd4700000-0000-0000-0000-000000000002';
SELECT pg_temp.count('d4700000-0000-0000-0000-000000000003', 'vc-3', 59600, 59500, 'user:teller-d') \gset
INSERT INTO savings.vault_count_line VALUES (:tD::uuid, 'd4700000-0000-0000-0000-000000000003', 1000, 59),
       (:tD::uuid, 'd4700000-0000-0000-0000-000000000003', 500, 1), (:tD::uuid, 'd4700000-0000-0000-0000-000000000003', 100, 1);
COMMIT;
BEGIN;
SET LOCAL app.tenant_id = :tD;
UPDATE savings.vault_count SET status = 'REJECTED', decided_by = 'user:sup-d', decided_at = now(),
       decision_reason = 'A 100 note belongs to the till; count again' WHERE count_id = 'd4700000-0000-0000-0000-000000000003';
COMMIT;
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000d4';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  IF savings.vault_cash(t, 'TD1', 'KES') <> 59500
     OR (SELECT string_agg(status || ':' || variance, ',' ORDER BY idempotency_key) FROM savings.vault_count)
        <> 'CONFIRMED:-500.00,CONFIRMED:0.00,REJECTED:100.00' THEN
    RAISE EXCEPTION 'TEST FAILED VC4d: vault % / counts %', savings.vault_cash(t, 'TD1', 'KES'),
      (SELECT string_agg(status || ':' || variance, ',' ORDER BY idempotency_key) FROM savings.vault_count);
  END IF;
  BEGIN
    UPDATE savings.vault_count SET decision_reason = 'changed' WHERE idempotency_key = 'vc-1';
    RAISE EXCEPTION 'TEST FAILED VC4e: a confirmed count changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.vault_count_line VALUES (t, 'd4700000-0000-0000-0000-000000000002', 5, 1);
    RAISE EXCEPTION 'TEST FAILED VC4f: a line added to a confirmed count';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'VAULT_COUNT_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM savings.vault_count WHERE idempotency_key = 'vc-3';
    RAISE EXCEPTION 'TEST FAILED VC4g: a count deleted';
  EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
    IF SQLSTATE = 'P0001' AND SQLERRM NOT LIKE 'VAULT_COUNT_IMMUTABLE%' THEN RAISE; END IF;
  END;
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  IF EXISTS (SELECT 1 FROM savings.vault_count) OR EXISTS (SELECT 1 FROM savings.vault_count_line) THEN
    RAISE EXCEPTION 'TEST FAILED VC4h: another tenant sees vault counts';
  END IF;
END $$;
\echo PASS VC3 VC4 confirmed by a second person; the exact difference posted only while the vault is unchanged; rejections; final
