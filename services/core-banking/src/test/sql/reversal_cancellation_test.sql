-- =============================================================================
-- Tests for V75__reversal_cancellation.sql, run as mfi_app on TEST-ONLY tenant A. Everything is rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
DO $$
DECLARE
  t uuid := '00000000-0000-0000-0000-0000000000a1'; today date;
  j uuid := gen_random_uuid(); p uuid := gen_random_uuid(); e uuid := gen_random_uuid();
  c1 uuid := gen_random_uuid(); c2 uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  -- a posted journal reversing in five days, and a pending one
  INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on)
  VALUES (t, j, 'rc-posted', today, 'Accrued audit fee (TEST-ONLY)', 'user:fin1', today + 5),
         (t, p, 'rc-pending', today, 'Accrued rent, not yet posted (TEST-ONLY)', 'user:fin1', today + 5);
  INSERT INTO ledger.manual_journal_line (tenant_id, journal_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (t, j, 1, '4200-FEE-WITHDRAWAL', 'D', 300, 'KES', 'NBO01'), (t, j, 2, '1120-MPESA-C2B-CLEARING', 'C', 300, 'KES', 'NBO01'),
    (t, p, 1, '4200-FEE-WITHDRAWAL', 'D', 100, 'KES', 'NBO01'), (t, p, 2, '1120-MPESA-C2B-CLEARING', 'C', 100, 'KES', 'NBO01');
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (t, e, 'rc-posted', today, 'MANUAL', 'rc', 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (t, e, 1, '4200-FEE-WITHDRAWAL', 'D', 300, 'KES', 'NBO01'), (t, e, 2, '1120-MPESA-C2B-CLEARING', 'C', 300, 'KES', 'NBO01');
  UPDATE ledger.manual_journal SET status = 'POSTED', decided_by = 'user:fin2', entry_id = e WHERE journal_id = j;

  -- RC1: a reason of 10 characters, a posted journal only, one open request
  BEGIN
    INSERT INTO ledger.reversal_cancellation (tenant_id, cancellation_id, journal_id, reason, requested_by)
    VALUES (t, gen_random_uuid(), j, 'too short', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RC1a: short reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.reversal_cancellation (tenant_id, cancellation_id, journal_id, reason, requested_by)
    VALUES (t, gen_random_uuid(), p, 'The accrual is now permanent (TEST-ONLY)', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RC1b: request on a pending journal';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'REVERSAL_CANCELLATION:%' THEN RAISE; END IF;
  END;
  INSERT INTO ledger.reversal_cancellation (tenant_id, cancellation_id, journal_id, reason, requested_by)
  VALUES (t, c1, j, 'The invoice arrived; keep the accrual (TEST-ONLY)', 'user:fin1');
  BEGIN
    INSERT INTO ledger.reversal_cancellation (tenant_id, cancellation_id, journal_id, reason, requested_by)
    VALUES (t, gen_random_uuid(), j, 'A second request for the same (TEST-ONLY)', 'user:fin3');
    RAISE EXCEPTION 'TEST FAILED RC1c: two open requests';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;

  -- RC2: four eyes, reasoned rejection, then a new request approved; nothing changes afterwards
  BEGIN
    UPDATE ledger.reversal_cancellation SET status = 'APPROVED', decided_by = 'user:fin1', decided_at = now() WHERE cancellation_id = c1;
    RAISE EXCEPTION 'TEST FAILED RC2a: requester approved';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.reversal_cancellation SET status = 'REJECTED', decided_by = 'user:fin2', decided_at = now() WHERE cancellation_id = c1;
    RAISE EXCEPTION 'TEST FAILED RC2b: rejected without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE ledger.reversal_cancellation SET status = 'REJECTED', decided_by = 'user:fin2', decided_at = now(),
         decision_reason = 'Invoice not yet seen' WHERE cancellation_id = c1;
  INSERT INTO ledger.reversal_cancellation (tenant_id, cancellation_id, journal_id, reason, requested_by)
  VALUES (t, c2, j, 'Invoice now attached; keep the accrual (TEST-ONLY)', 'user:fin1');
  UPDATE ledger.reversal_cancellation SET status = 'APPROVED', decided_by = 'user:sup1', decided_at = now() WHERE cancellation_id = c2;
  BEGIN
    UPDATE ledger.reversal_cancellation SET status = 'REJECTED', decision_reason = 'changed mind' WHERE cancellation_id = c2;
    RAISE EXCEPTION 'TEST FAILED RC2c: decision changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'REVERSAL_CANCELLATION_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM ledger.reversal_cancellation WHERE cancellation_id = c1;
    RAISE EXCEPTION 'TEST FAILED RC2d: request deleted';
  EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
    IF SQLSTATE = 'P0001' AND SQLERRM NOT LIKE 'REVERSAL_CANCELLATION_FINAL%' THEN RAISE; END IF;
  END;

  -- RC3: the cancelled reversal is never recorded
  BEGIN
    INSERT INTO ledger.manual_journal_reversal (tenant_id, journal_id, entry_id, business_date, reversed_by)
    VALUES (t, j, e, today + 5, 'test');
    RAISE EXCEPTION 'TEST FAILED RC3: cancelled reversal recorded';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MANUAL_JOURNAL_REVERSAL_CANCELLED%' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'reversal_cancellation_test: RC1-RC3 passed';
END $$;
ROLLBACK;
