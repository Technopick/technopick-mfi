-- =============================================================================
-- Tests for V49__forced_till_count.sql, run as mfi_app after till_limits_test.sql (TEST-ONLY tenant D, till
-- TD1-T1, whose earlier session is closed). A till left open by its teller is counted by someone else.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\set tD '''00000000-0000-0000-0000-0000000000d4'''

-- Writes a note-by-note count (1,000s, then 1s) of whatever the till holds, as count number p_no.
CREATE FUNCTION pg_temp.count_lines(p_session uuid, p_no int) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE cash numeric := savings.till_cash('00000000-0000-0000-0000-0000000000d4', 'd4000000-0000-0000-0000-000000000001');
BEGIN
  INSERT INTO savings.till_count_line (tenant_id, session_id, count_no, denomination, quantity) VALUES
    ('00000000-0000-0000-0000-0000000000d4', p_session, p_no, 1000, floor(cash / 1000)),
    ('00000000-0000-0000-0000-0000000000d4', p_session, p_no, 1, cash - 1000 * floor(cash / 1000));
  RETURN cash;
END $$;

BEGIN;
SET LOCAL app.tenant_id = :tD;
INSERT INTO savings.till_session (tenant_id, session_id, till_id, teller, business_date)
VALUES (:tD::uuid, 'd4700000-0000-0000-0000-000000000001', 'd4000000-0000-0000-0000-000000000001', 'user:teller-e', '2026-12-10');
COMMIT;

-- FC1 FC2 FC3: a forced count needs a reason, notes, and a review.
DO $$
DECLARE
  s uuid := 'd4700000-0000-0000-0000-000000000001';
  cash numeric;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  cash := savings.till_cash('00000000-0000-0000-0000-0000000000d4', 'd4000000-0000-0000-0000-000000000001');
  BEGIN
    UPDATE savings.till_session SET status = 'CLOSING', counted_amount = cash, expected_amount = cash,
           counted_by = 'user:sup-e' WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC1a: forced count without a reason';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_FORCED_REASON%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.till_session SET status = 'CLOSED', counted_amount = cash, expected_amount = cash,
           counted_by = 'user:sup-e', forced_reason = 'Teller left without closing' WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC2a: forced count closed without review';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_FORCED_REVIEW%' THEN RAISE; END IF;
  END;
  BEGIN
    SET CONSTRAINTS ALL IMMEDIATE;
    UPDATE savings.till_session SET status = 'CLOSING', counted_amount = cash, expected_amount = cash,
           counted_by = 'user:sup-e', forced_reason = 'Teller left without closing' WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC3: forced count without notes';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_FORCED_LINES%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.till_session SET status = 'CLOSED', counted_amount = cash, expected_amount = cash,
           forced_reason = 'why not' WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC1b: the teller''s own count with a forced reason';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_FORCED_REASON%' THEN RAISE; END IF;
  END;
END $$;

-- A level forced count by sup-e, note by note.
BEGIN;
SET LOCAL app.tenant_id = :tD;
DO $$
DECLARE cash numeric := pg_temp.count_lines('d4700000-0000-0000-0000-000000000001', 1);
BEGIN
  UPDATE savings.till_session SET status = 'CLOSING', counted_amount = cash, expected_amount = cash,
         counted_by = 'user:sup-e', forced_reason = 'Teller left without closing; counted with the branch accountant'
   WHERE session_id = 'd4700000-0000-0000-0000-000000000001';
END $$;
COMMIT;

DO $$
DECLARE
  s uuid := 'd4700000-0000-0000-0000-000000000001';
  r savings.till_session%ROWTYPE;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  SELECT * INTO r FROM savings.till_session WHERE session_id = s;
  IF r.status <> 'CLOSING' OR r.variance <> 0 OR r.counted_by <> 'user:sup-e' OR r.count_no <> 1 THEN
    RAISE EXCEPTION 'TEST FAILED FC2b: a level forced count waits (% % % %)', r.status, r.variance, r.counted_by, r.count_no;
  END IF;
  BEGIN
    UPDATE savings.till_session SET counted_by = 'user:sup-f' WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC4a: counter changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_SESSION_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.till_session SET status = 'CLOSED', variance_approved_by = 'user:sup-e', variance_reason = 'All in order'
     WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC2c: the counter closed their own forced count';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_FORCED_APPROVER%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.till_session SET status = 'CLOSED', variance_approved_by = 'user:teller-e', variance_reason = 'All in order'
     WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC2d: the teller closed a forced count';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TILL_FORCED_APPROVER%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE savings.till_session SET status = 'CLOSED', variance_approved_by = 'user:sup-f' WHERE session_id = s;
    RAISE EXCEPTION 'TEST FAILED FC2e: closed without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- sent back: the counter is cleared
  UPDATE savings.till_session SET status = 'OPEN', counted_amount = NULL, expected_amount = NULL, close_requested_at = NULL
   WHERE session_id = s;
  SELECT * INTO r FROM savings.till_session WHERE session_id = s;
  IF r.counted_by IS NOT NULL OR r.forced_reason IS NOT NULL THEN
    RAISE EXCEPTION 'TEST FAILED FC4b: a recount keeps the counter';
  END IF;
END $$;

-- Count 2 by sup-f; closed by sup-e, who did not make this count.
BEGIN;
SET LOCAL app.tenant_id = :tD;
DO $$
DECLARE cash numeric := pg_temp.count_lines('d4700000-0000-0000-0000-000000000001', 2);
BEGIN
  UPDATE savings.till_session SET status = 'CLOSING', counted_amount = cash, expected_amount = cash,
         counted_by = 'user:sup-f', forced_reason = 'Recount without the teller'
   WHERE session_id = 'd4700000-0000-0000-0000-000000000001';
  UPDATE savings.till_session SET status = 'CLOSED', variance_approved_by = 'user:sup-e',
         variance_reason = 'Second count agrees with the ledger'
   WHERE session_id = 'd4700000-0000-0000-0000-000000000001';
END $$;
COMMIT;
DO $$
DECLARE r savings.till_session%ROWTYPE;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  SELECT * INTO r FROM savings.till_session WHERE session_id = 'd4700000-0000-0000-0000-000000000001';
  IF r.status <> 'CLOSED' OR r.count_no <> 2 OR r.counted_by <> 'user:sup-f' OR r.variance_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'TEST FAILED FC2f: closed after review (% % %)', r.status, r.count_no, r.counted_by;
  END IF;
  IF (SELECT count(*) FROM savings.till_count_line WHERE session_id = r.session_id) <> 4 THEN
    RAISE EXCEPTION 'TEST FAILED FC3b: both counts kept';
  END IF;
END $$;
\echo PASS FC1 FC2 FC3 FC4 a till left open is counted note by note by someone else, with a reason, and closed only by a third person
