-- =============================================================================
-- Tests for V58__recurring_and_reversing_journals.sql, as mfi_app on tenant A (its business date T lies
-- in an open period).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- RJ1: occurrence dates.
DO $$
BEGIN
  IF NOT ledger.recurring_due('2026-01-31', 1, 31, NULL, '2026-11-30') THEN RAISE EXCEPTION 'TEST FAILED RJ1a: 30 Nov is the last day'; END IF;
  IF ledger.recurring_due('2026-01-31', 1, 31, NULL, '2026-11-29') THEN RAISE EXCEPTION 'TEST FAILED RJ1b: 29 Nov is not'; END IF;
  IF NOT ledger.recurring_due('2026-11-01', 1, 30, NULL, '2027-02-28') THEN RAISE EXCEPTION 'TEST FAILED RJ1c: February clamps'; END IF;
  IF NOT ledger.recurring_due('2026-01-15', 3, 15, NULL, '2026-04-15') THEN RAISE EXCEPTION 'TEST FAILED RJ1d: quarterly'; END IF;
  IF ledger.recurring_due('2026-01-15', 3, 15, NULL, '2026-05-15') THEN RAISE EXCEPTION 'TEST FAILED RJ1e: off-quarter'; END IF;
  IF ledger.recurring_due('2026-01-20', 1, 15, NULL, '2026-01-15') THEN RAISE EXCEPTION 'TEST FAILED RJ1f: before the start'; END IF;
  IF ledger.recurring_due('2026-01-15', 1, 15, '2026-03-31', '2026-04-15') THEN RAISE EXCEPTION 'TEST FAILED RJ1g: after the end'; END IF;
  IF NOT ledger.recurring_due('2026-01-15', 12, 15, NULL, '2027-01-15') THEN RAISE EXCEPTION 'TEST FAILED RJ1h: yearly'; END IF;
END $$;
\echo PASS RJ1 occurrence dates by interval, clamped day, start and end

-- RJ2: templates - start not before today, balanced, no control accounts, a different person activates,
--      rejection needs a reason, the request never changes, nothing deleted.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; today date; r uuid := gen_random_uuid(); x uuid;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  BEGIN
    INSERT INTO ledger.recurring_journal (tenant_id, recurring_id, idempotency_key, narrative, interval_months, day_of_month, start_date, requested_by)
    VALUES (t, gen_random_uuid(), 'rj-past', 'Monthly rent accrual for testing', 1, 1, today - 1, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RJ2a: start before the business date';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_SCHEDULE%' THEN RAISE; END IF;
  END;
  BEGIN
    x := gen_random_uuid();
    INSERT INTO ledger.recurring_journal (tenant_id, recurring_id, idempotency_key, narrative, interval_months, day_of_month, start_date, requested_by)
    VALUES (t, x, 'rj-unbal', 'Monthly rent accrual for testing', 1, 1, today, 'user:fin1');
    INSERT INTO ledger.recurring_journal_line (tenant_id, recurring_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, x, 1, '4200-FEE-WITHDRAWAL', 'D', 100, 'KES', 'NBO01'), (t, x, 2, '1120-MPESA-C2B-CLEARING', 'C', 90, 'KES', 'NBO01');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED RJ2b: unbalanced template';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MANUAL_JOURNAL_UNBALANCED%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    x := gen_random_uuid();
    INSERT INTO ledger.recurring_journal (tenant_id, recurring_id, idempotency_key, narrative, interval_months, day_of_month, start_date, requested_by)
    VALUES (t, x, 'rj-ctl', 'Monthly rent accrual for testing', 1, 1, today, 'user:fin1');
    INSERT INTO ledger.recurring_journal_line (tenant_id, recurring_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, x, 1, '1200-LOANS-PRINCIPAL', 'D', 100, 'KES', 'NBO01');
    RAISE EXCEPTION 'TEST FAILED RJ2c: control account';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MANUAL_JOURNAL_CONTROL_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.recurring_journal (tenant_id, recurring_id, idempotency_key, narrative, interval_months, day_of_month, start_date, requested_by)
    VALUES (t, gen_random_uuid(), 'rj-int', 'Every two months for testing', 2, 1, today, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RJ2d: interval of 2 months';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- the template used below: daily-matching schedule for T, reversed the next day
  INSERT INTO ledger.recurring_journal (tenant_id, recurring_id, idempotency_key, narrative, interval_months, day_of_month, start_date,
      reverse_next_day, requested_by)
  VALUES (t, r, 'rj-ok', 'Monthly audit fee accrual (TEST-ONLY)', 1, extract(day FROM today)::int, today, true, 'user:fin1');
  INSERT INTO ledger.recurring_journal_line (tenant_id, recurring_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (t, r, 1, '4200-FEE-WITHDRAWAL', 'D', 300, 'KES', 'NBO01'), (t, r, 2, '1120-MPESA-C2B-CLEARING', 'C', 300, 'KES', 'NBO01');
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    UPDATE ledger.recurring_journal SET status = 'ACTIVE', decided_by = 'user:fin1' WHERE recurring_id = r;
    RAISE EXCEPTION 'TEST FAILED RJ2e: requester activated';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.recurring_journal SET status = 'REJECTED', decided_by = 'user:fin2' WHERE recurring_id = r;
    RAISE EXCEPTION 'TEST FAILED RJ2f: rejected without reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- a journal from a template that is not active
  BEGIN
    INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on,
        recurring_id, occurrence_date)
    VALUES (t, gen_random_uuid(), 'rj-early', today, 'Monthly audit fee accrual (TEST-ONLY)', 'user:fin1', today + 1, r, today);
    RAISE EXCEPTION 'TEST FAILED RJ2g: journal from a pending template';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_OCCURRENCE%' THEN RAISE; END IF;
  END;
  UPDATE ledger.recurring_journal SET status = 'ACTIVE', decided_by = 'user:fin2' WHERE recurring_id = r;
  BEGIN
    UPDATE ledger.recurring_journal SET day_of_month = 1 WHERE recurring_id = r;
    RAISE EXCEPTION 'TEST FAILED RJ2h: schedule changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.recurring_journal_line (tenant_id, recurring_id, line_no, account_code, side, amount, currency, branch_code)
    VALUES (t, r, 3, '4200-FEE-WITHDRAWAL', 'D', 1, 'KES', 'NBO01');
    RAISE EXCEPTION 'TEST FAILED RJ2i: line added to an active template';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM ledger.recurring_journal_line WHERE recurring_id = r;
    RAISE EXCEPTION 'TEST FAILED RJ2j: template line deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    DELETE FROM ledger.recurring_journal WHERE recurring_id = r;
    RAISE EXCEPTION 'TEST FAILED RJ2k: template deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
\echo PASS RJ2 templates are balanced, start today or later, and are activated by a different person; never changed or deleted

-- RJ3: an occurrence is one journal per template and date, exactly the template, posted as its approver.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; today date; r uuid; j uuid := gen_random_uuid(); e uuid := gen_random_uuid();
        j2 uuid := gen_random_uuid(); e2 uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  SELECT recurring_id INTO r FROM ledger.recurring_journal WHERE idempotency_key = 'rj-ok';
  BEGIN
    INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on,
        recurring_id, occurrence_date)
    VALUES (t, gen_random_uuid(), 'rj-norev', today, 'Monthly audit fee accrual (TEST-ONLY)', 'user:fin1', NULL, r, today);
    RAISE EXCEPTION 'TEST FAILED RJ3a: reversal date dropped';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_OCCURRENCE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on,
        recurring_id, occurrence_date)
    VALUES (t, gen_random_uuid(), 'rj-who', today, 'Monthly audit fee accrual (TEST-ONLY)', 'user:fin9', today + 1, r, today);
    RAISE EXCEPTION 'TEST FAILED RJ3b: another requester';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_OCCURRENCE%' THEN RAISE; END IF;
  END;
  -- different lines are refused at posting
  BEGIN
    INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on,
        recurring_id, occurrence_date)
    VALUES (t, j2, 'rj-diff', today, 'Monthly audit fee accrual (TEST-ONLY)', 'user:fin1', today + 1, r, today);
    INSERT INTO ledger.manual_journal_line (tenant_id, journal_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, j2, 1, '4200-FEE-WITHDRAWAL', 'D', 301, 'KES', 'NBO01'), (t, j2, 2, '1120-MPESA-C2B-CLEARING', 'C', 301, 'KES', 'NBO01');
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e2, 'rj-diff', today, 'MANUAL', 'rj', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e2, 1, '4200-FEE-WITHDRAWAL', 'D', 301, 'KES', 'NBO01'), (t, e2, 2, '1120-MPESA-C2B-CLEARING', 'C', 301, 'KES', 'NBO01');
    UPDATE ledger.manual_journal SET status = 'POSTED', decided_by = 'user:fin2', entry_id = e2 WHERE journal_id = j2;
    RAISE EXCEPTION 'TEST FAILED RJ3c: lines differ from the template';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_OCCURRENCE%' THEN RAISE; END IF;
  END;
  -- the real occurrence
  INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on,
      recurring_id, occurrence_date)
  VALUES (t, j, 'rj-occ', today, 'Monthly audit fee accrual (TEST-ONLY)', 'user:fin1', today + 1, r, today);
  INSERT INTO ledger.manual_journal_line (tenant_id, journal_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (t, j, 1, '4200-FEE-WITHDRAWAL', 'D', 300, 'KES', 'NBO01'), (t, j, 2, '1120-MPESA-C2B-CLEARING', 'C', 300, 'KES', 'NBO01');
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (t, e, 'rj-occ', today, 'MANUAL', 'rj', 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (t, e, 1, '4200-FEE-WITHDRAWAL', 'D', 300, 'KES', 'NBO01'), (t, e, 2, '1120-MPESA-C2B-CLEARING', 'C', 300, 'KES', 'NBO01');
  BEGIN
    UPDATE ledger.manual_journal SET status = 'POSTED', decided_by = 'user:fin3', entry_id = e WHERE journal_id = j;
    RAISE EXCEPTION 'TEST FAILED RJ3d: posted by someone other than the approver';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'RECURRING_JOURNAL_OCCURRENCE%' THEN RAISE; END IF;
  END;
  UPDATE ledger.manual_journal SET status = 'POSTED', decided_by = 'user:fin2', entry_id = e WHERE journal_id = j;
  BEGIN
    INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on,
        recurring_id, occurrence_date)
    VALUES (t, gen_random_uuid(), 'rj-occ2', today, 'Monthly audit fee accrual (TEST-ONLY)', 'user:fin1', today + 1, r, today);
    RAISE EXCEPTION 'TEST FAILED RJ3e: second journal for one occurrence';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.manual_journal SET reverse_on = today + 2 WHERE journal_id = j;
    RAISE EXCEPTION 'TEST FAILED RJ3f: reversal date changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MANUAL_JOURNAL_FINAL%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS RJ3 one journal per occurrence, exactly the template, posted as its approver, never changed

-- RJ4: reversal dates; the reversal mirrors the journal on or after its date; once; never changed.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; today date; j uuid; e uuid := gen_random_uuid(); e2 uuid := gen_random_uuid();
        e3 uuid := gen_random_uuid(); n int;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  SELECT journal_id INTO j FROM ledger.manual_journal WHERE idempotency_key = 'rj-occ';
  BEGIN
    INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on)
    VALUES (t, gen_random_uuid(), 'rj-same', today, 'Reverses on its own date (TEST-ONLY)', 'user:fin1', today);
    RAISE EXCEPTION 'TEST FAILED RJ4a: reversal on the journal date';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.manual_journal (tenant_id, journal_id, idempotency_key, business_date, narrative, requested_by, reverse_on)
    VALUES (t, gen_random_uuid(), 'rj-far', today, 'Reverses far too late (TEST-ONLY)', 'user:fin1', today + 400);
    RAISE EXCEPTION 'TEST FAILED RJ4b: reversal more than 366 days later';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- too early: an entry dated today, before reverse_on
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'rj-rev-early', today, 'MANUAL_REVERSAL', 'rj', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '4200-FEE-WITHDRAWAL', 'C', 300, 'KES', 'NBO01'), (t, e, 2, '1120-MPESA-C2B-CLEARING', 'D', 300, 'KES', 'NBO01');
    INSERT INTO ledger.manual_journal_reversal (tenant_id, journal_id, entry_id, business_date, reversed_by) VALUES (t, j, e, today, 'test');
    RAISE EXCEPTION 'TEST FAILED RJ4c: reversed before its date';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MANUAL_JOURNAL_REVERSAL%' THEN RAISE; END IF;
  END;
  -- not a mirror: same sides as the journal
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e2, 'rj-rev-same', today + 1, 'MANUAL_REVERSAL', 'rj', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e2, 1, '4200-FEE-WITHDRAWAL', 'D', 300, 'KES', 'NBO01'), (t, e2, 2, '1120-MPESA-C2B-CLEARING', 'C', 300, 'KES', 'NBO01');
    INSERT INTO ledger.manual_journal_reversal (tenant_id, journal_id, entry_id, business_date, reversed_by) VALUES (t, j, e2, today + 1, 'test');
    RAISE EXCEPTION 'TEST FAILED RJ4d: reversal that does not mirror';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MANUAL_JOURNAL_REVERSAL%' AND SQLERRM NOT LIKE 'LEDGER_PERIOD_CLOSED%' THEN RAISE; END IF;
  END;
  -- the mirror, dated reverse_on (when its period is open)
  IF EXISTS (SELECT 1 FROM ledger.accounting_period WHERE status = 'OPEN' AND today + 1 BETWEEN start_date AND end_date) THEN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e3, 'rj-rev', today + 1, 'MANUAL_REVERSAL', 'rj', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e3, 1, '4200-FEE-WITHDRAWAL', 'C', 300, 'KES', 'NBO01'), (t, e3, 2, '1120-MPESA-C2B-CLEARING', 'D', 300, 'KES', 'NBO01');
    INSERT INTO ledger.manual_journal_reversal (tenant_id, journal_id, entry_id, business_date, reversed_by) VALUES (t, j, e3, today + 1, 'test');
    BEGIN
      UPDATE ledger.manual_journal_reversal SET reversed_by = 'x' WHERE journal_id = j;
      RAISE EXCEPTION 'TEST FAILED RJ4e: reversal changed';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
    SELECT count(*) INTO n FROM ledger.manual_journal_reversal WHERE journal_id = j;
    IF n <> 1 THEN RAISE EXCEPTION 'TEST FAILED RJ4f: % reversals', n; END IF;
  ELSE
    RAISE NOTICE 'RJ4: the day after % is not in an open period; mirror posting checked by the API test', today;
  END IF;
END $$;
\echo PASS RJ4 a reversal mirrors its journal, on or after its date, once, never changed

-- RJ5: failures are kept; tenant isolation.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; n int;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  INSERT INTO ledger.scheduled_journal_failure (tenant_id, kind, ref_id, business_date, reason)
  VALUES (t, 'REVERSAL', gen_random_uuid(), '2026-12-01', 'account closed (TEST-ONLY)');
  BEGIN
    DELETE FROM ledger.scheduled_journal_failure;
    RAISE EXCEPTION 'TEST FAILED RJ5a: failure deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000b2', false);
  SELECT count(*) INTO n FROM ledger.recurring_journal;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED RJ5b: another tenant sees % templates', n; END IF;
  SELECT count(*) INTO n FROM ledger.scheduled_journal_failure;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED RJ5c: another tenant sees % failures', n; END IF;
END $$;
\echo PASS RJ5 failures are kept and every table is isolated by tenant
