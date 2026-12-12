-- =============================================================================
-- Tests for V59__mpesa_statement_posting_and_overdue.sql, as mfi_app on tenant A at the end of the suite.
-- Uses its own TEST-ONLY paybill 600222; the statement is for tenant A's business date T (an open period).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- SP0: paybill, accounts and a statement with two charges (15, 18) and a transfer to the bank (1,000).
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; today date;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
    (t, '1122-SP-CLEARING', 'TEST posting paybill clearing', 'ASSET', 'KES'),
    (t, '2902-SP-SUSPENSE', 'TEST posting suspense', 'LIABILITY', 'KES'),
    (t, '5311-SP-CHARGES', 'TEST M-Pesa charges', 'EXPENSE', 'KES'),
    (t, '1050-SP-BANK', 'TEST bank account', 'ASSET', 'KES'),
    (t, '4901-SP-INCOME', 'TEST income', 'INCOME', 'KES');
  INSERT INTO payments.mpesa_paybill (tenant_id, short_code, branch_code, gl_clearing, gl_suspense)
  VALUES (t, '600222', 'NBO01', '1122-SP-CLEARING', '2902-SP-SUSPENSE');
  INSERT INTO payments.statement_upload (tenant_id, upload_id, account_kind, short_code, gl_clearing, statement_date, file_name,
      file_sha256, line_count, opening_balance, closing_balance, total_paid_in, total_withdrawn, balance_chain_ok, uploaded_by)
  VALUES (t, 'b9ec0000-0000-0000-0000-000000000001', 'PAYBILL', '600222', '1122-SP-CLEARING', today, 'sp.csv', repeat('c', 64),
          3, 2000, 967, 0, 1033, true, 'user:fin-1');
  INSERT INTO payments.statement_line (tenant_id, upload_id, line_no, receipt_no, completed_at, details, txn_status, paid_in, withdrawn,
      category, status, exception_code) VALUES
    (t, 'b9ec0000-0000-0000-0000-000000000001', 1, 'SPC0000001', now(), 'Pay Bill Charge', 'Completed', 0, 15, 'CHARGE', 'EXCEPTION', 'NOT_IN_LEDGER'),
    (t, 'b9ec0000-0000-0000-0000-000000000001', 2, 'SPC0000002', now(), 'Pay Bill Charge', 'Completed', 0, 18, 'CHARGE', 'EXCEPTION', 'NOT_IN_LEDGER'),
    (t, 'b9ec0000-0000-0000-0000-000000000001', 3, 'SPT0000001', now(), 'Funds transfer to bank', 'Completed', 0, 1000, 'TRANSFER', 'EXCEPTION', 'NOT_IN_LEDGER');
END $$;
\echo PASS SP0 TEST-ONLY paybill 600222 with a statement of two charges and a bank transfer

-- SP1: settings - an expense account for charges, an asset account (not the clearing account) for the bank; no control accounts.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  BEGIN
    INSERT INTO payments.statement_posting_settings (tenant_id, account_kind, short_code, gl_charges, gl_bank, set_by)
    VALUES (t, 'PAYBILL', '600222', '4901-SP-INCOME', '1050-SP-BANK', 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP1a: income account for charges';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO payments.statement_posting_settings (tenant_id, account_kind, short_code, gl_charges, gl_bank, set_by)
    VALUES (t, 'PAYBILL', '600222', '5311-SP-CHARGES', '1122-SP-CLEARING', 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP1b: clearing account as the bank';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO payments.statement_posting_settings (tenant_id, account_kind, short_code, gl_charges, gl_bank, set_by)
    VALUES (t, 'PAYBILL', '600222', '5311-SP-CHARGES', '1200-LOANS-PRINCIPAL', 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP1c: control account as the bank';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO payments.statement_posting_settings (tenant_id, account_kind, short_code, gl_charges, gl_bank, set_by)
    VALUES (t, 'PAYBILL', '699999', '5311-SP-CHARGES', '1050-SP-BANK', 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP1d: unknown short code';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_SETTINGS%' THEN RAISE; END IF;
  END;
  INSERT INTO payments.statement_posting_settings (tenant_id, account_kind, short_code, gl_charges, gl_bank, set_by)
  VALUES (t, 'PAYBILL', '600222', '5311-SP-CHARGES', '1050-SP-BANK', 'user:fin-1');
END $$;
\echo PASS SP1 posting settings take an expense account and a bank account, never control or clearing accounts

-- SP2: a posting is one two-line MPESA_STATEMENT entry on the statement date against the configured account,
--      accounting for exactly its lines; one per category; no funding on a paybill.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; u uuid := 'b9ec0000-0000-0000-0000-000000000001'; today date;
        e uuid;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  -- against the bank account instead of the charges account
  BEGIN
    e := gen_random_uuid();
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'sp-wrong-acc', today, 'MPESA_STATEMENT', 'sp', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '1050-SP-BANK', 'D', 33, 'KES', 'NBO01'), (t, e, 2, '1122-SP-CLEARING', 'C', 33, 'KES', 'NBO01');
    INSERT INTO payments.statement_posting (tenant_id, upload_id, category, entry_id, gl_counter, amount, line_count, posted_by)
    VALUES (t, u, 'CHARGE', e, '1050-SP-BANK', -33, 2, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP2a: charges against the bank account';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_ACCOUNT%' THEN RAISE; END IF;
  END;
  -- another source
  BEGIN
    e := gen_random_uuid();
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'sp-wrong-src', today, 'MANUAL', 'sp', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '5311-SP-CHARGES', 'D', 33, 'KES', 'NBO01'), (t, e, 2, '1122-SP-CLEARING', 'C', 33, 'KES', 'NBO01');
    INSERT INTO payments.statement_posting (tenant_id, upload_id, category, entry_id, gl_counter, amount, line_count, posted_by)
    VALUES (t, u, 'CHARGE', e, '5311-SP-CHARGES', -33, 2, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP2b: a manual entry as a statement posting';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_ENTRY%' THEN RAISE; END IF;
  END;
  -- the right entry, but only one of the two charges linked
  BEGIN
    e := gen_random_uuid();
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'sp-short', today, 'MPESA_STATEMENT', 'sp', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '5311-SP-CHARGES', 'D', 33, 'KES', 'NBO01'), (t, e, 2, '1122-SP-CLEARING', 'C', 33, 'KES', 'NBO01');
    INSERT INTO payments.statement_posting (tenant_id, upload_id, category, entry_id, gl_counter, amount, line_count, posted_by)
    VALUES (t, u, 'CHARGE', e, '5311-SP-CHARGES', -33, 2, 'user:fin-1');
    UPDATE payments.statement_line SET status = 'RESOLVED', resolution = 'LINKED_JOURNAL', journal_entry_id = e,
           resolution_note = 'Posted from the statement (TEST)', resolved_by = 'user:fin-1', resolved_at = now()
     WHERE upload_id = u AND line_no = 1;
    SET CONSTRAINTS payments.statement_posting_lines IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED SP2c: posting with a line missing';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_LINES%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  -- funding on a paybill
  BEGIN
    e := gen_random_uuid();
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'sp-funding', today, 'MPESA_STATEMENT', 'sp', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '1122-SP-CLEARING', 'D', 10, 'KES', 'NBO01'), (t, e, 2, '1050-SP-BANK', 'C', 10, 'KES', 'NBO01');
    INSERT INTO payments.statement_posting (tenant_id, upload_id, category, entry_id, gl_counter, amount, line_count, posted_by)
    VALUES (t, u, 'FUNDING', e, '1050-SP-BANK', 10, 1, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP2d: funding on a paybill';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_ACCOUNT%' THEN RAISE; END IF;
  END;
  -- the charges, properly
  e := 'b9ec0000-0000-0000-0000-0000000000e1';
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES (t, e, 'sp-charges', today, 'MPESA_STATEMENT', 'sp', 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (t, e, 1, '5311-SP-CHARGES', 'D', 33, 'KES', 'NBO01'), (t, e, 2, '1122-SP-CLEARING', 'C', 33, 'KES', 'NBO01');
  INSERT INTO payments.statement_posting (tenant_id, upload_id, category, entry_id, gl_counter, amount, line_count, posted_by)
  VALUES (t, u, 'CHARGE', e, '5311-SP-CHARGES', -33, 2, 'user:fin-1');
  UPDATE payments.statement_line SET status = 'RESOLVED', resolution = 'LINKED_JOURNAL', journal_entry_id = e,
         resolution_note = 'Posted from the statement (TEST)', resolved_by = 'user:fin-1', resolved_at = now()
   WHERE upload_id = u AND line_no IN (1, 2);
  SET CONSTRAINTS ALL IMMEDIATE;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    INSERT INTO payments.statement_posting (tenant_id, upload_id, category, entry_id, gl_counter, amount, line_count, posted_by)
    VALUES (t, u, 'CHARGE', e, '5311-SP-CHARGES', -33, 2, 'user:fin-1');
    RAISE EXCEPTION 'TEST FAILED SP2e: a second charges posting';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    DELETE FROM payments.statement_posting WHERE upload_id = u;
    RAISE EXCEPTION 'TEST FAILED SP2f: posting deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
\echo PASS SP2 a posting is one MPESA_STATEMENT entry against the configured account, exactly its lines, once per category

-- SP3: a statement with a standing posting cannot be withdrawn; the reversal mirrors the posting; then it can.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; u uuid := 'b9ec0000-0000-0000-0000-000000000001'; today date;
        e uuid := 'b9ec0000-0000-0000-0000-0000000000e1'; r uuid := 'b9ec0000-0000-0000-0000-0000000000e2'; x uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  BEGIN
    UPDATE payments.statement_line SET active = false WHERE upload_id = u AND active;
    UPDATE payments.statement_upload SET status = 'WITHDRAWN', withdrawn_by = 'user:fin-1', withdrawn_at = now(),
           note = 'Wrong file uploaded (TEST)' WHERE upload_id = u;
    RAISE EXCEPTION 'TEST FAILED SP3a: withdrawn with a standing posting';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTINGS_STANDING%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, x, 'sp-not-rev', today, 'MPESA_STATEMENT', 'sp', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, x, 1, '1122-SP-CLEARING', 'D', 33, 'KES', 'NBO01'), (t, x, 2, '5311-SP-CHARGES', 'C', 33, 'KES', 'NBO01');
    UPDATE payments.statement_posting SET reversal_entry_id = x, reversed_by = 'user:fin-1', reversed_at = now() WHERE entry_id = e;
    RAISE EXCEPTION 'TEST FAILED SP3b: reversal not linked to the posting';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_REVERSAL%' THEN RAISE; END IF;
  END;
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor, reverses_entry_id)
  VALUES (t, r, 'sp-rev', today, 'MPESA_STATEMENT', 'sp', 'test', e);
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    (t, r, 1, '1122-SP-CLEARING', 'D', 33, 'KES', 'NBO01'), (t, r, 2, '5311-SP-CHARGES', 'C', 33, 'KES', 'NBO01');
  UPDATE payments.statement_posting SET reversal_entry_id = r, reversed_by = 'user:fin-1', reversed_at = now() WHERE entry_id = e;
  BEGIN
    UPDATE payments.statement_posting SET reversed_by = 'user:fin-2' WHERE entry_id = e;
    RAISE EXCEPTION 'TEST FAILED SP3c: reversal changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_POSTING_FINAL%' THEN RAISE; END IF;
  END;
  UPDATE payments.statement_line SET active = false WHERE upload_id = u AND active;
  UPDATE payments.statement_upload SET status = 'WITHDRAWN', withdrawn_by = 'user:fin-1', withdrawn_at = now(),
         note = 'Wrong file uploaded (TEST)' WHERE upload_id = u;
  IF payments.clearing_balance(t, '1122-SP-CLEARING', today) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED SP3d: clearing balance % after the reversal', payments.clearing_balance(t, '1122-SP-CLEARING', today);
  END IF;
END $$;
\echo PASS SP3 a statement is withdrawn only after its postings are reversed by their mirror entries

-- SP4: overdue days - counted from track_from up to grace_days before the last closed day, until signed off.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; last_closed date; n int; s text;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT max(business_date) INTO last_closed FROM ledger.eod_run WHERE status = 'COMPLETED';
  -- no settings and no live statement for 600222: nothing tracked
  SELECT count(*) INTO n FROM payments.statement_days_overdue(t) WHERE short_code = '600222';
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED SP4a: % untracked days reported', n; END IF;
  INSERT INTO payments.statement_alert_settings (tenant_id, grace_days, track_from, set_by) VALUES (t, 1, last_closed - 3, 'user:fin-1');
  SELECT count(*), string_agg(COALESCE(upload_status, '-'), ',') INTO n, s FROM payments.statement_days_overdue(t) WHERE short_code = '600222';
  IF n <> 3 OR s <> '-,-,-' THEN RAISE EXCEPTION 'TEST FAILED SP4b: % days (%) with grace 1', n, s; END IF;
  UPDATE payments.statement_alert_settings SET grace_days = 2 WHERE tenant_id = t;
  SELECT count(*) INTO n FROM payments.statement_days_overdue(t) WHERE short_code = '600222';
  IF n <> 2 THEN RAISE EXCEPTION 'TEST FAILED SP4c: % days with grace 2', n; END IF;
  BEGIN
    UPDATE payments.statement_alert_settings SET grace_days = 0 WHERE tenant_id = t;
    RAISE EXCEPTION 'TEST FAILED SP4d: grace of 0 days';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- an uploaded but unsigned day is still overdue, and says so
  INSERT INTO payments.statement_upload (tenant_id, upload_id, account_kind, short_code, gl_clearing, statement_date, file_name,
      file_sha256, line_count, opening_balance, closing_balance, total_paid_in, total_withdrawn, balance_chain_ok, uploaded_by)
  VALUES (t, gen_random_uuid(), 'PAYBILL', '600222', '1122-SP-CLEARING', last_closed - 3, 'sp-old.csv', repeat('7', 64),
          0, 0, 0, 0, 0, true, 'user:fin-1');
  SELECT count(*) INTO n FROM payments.statement_days_overdue(t) WHERE short_code = '600222' AND upload_status = 'OPEN';
  IF n <> 1 THEN RAISE EXCEPTION 'TEST FAILED SP4e: the uploaded day is not shown as OPEN'; END IF;
  -- the monitoring snapshot carries the count
  SELECT count(*) INTO n FROM ops.health_snapshot() WHERE metric = 'mpesa_statement_days_overdue' AND value >= 2;
  IF n < 1 THEN RAISE EXCEPTION 'TEST FAILED SP4f: snapshot has no overdue statement days'; END IF;
  IF current_setting('app.tenant_id', true) <> t::text THEN RAISE EXCEPTION 'TEST FAILED SP4g: snapshot changed the tenant'; END IF;
  -- another tenant sees none of it
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000b2', false);
  SELECT count(*) INTO n FROM payments.statement_posting;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED SP4h: another tenant sees % postings', n; END IF;
  SELECT count(*) INTO n FROM payments.statement_posting_settings;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED SP4i: another tenant sees % settings', n; END IF;
END $$;
\echo PASS SP4 statement days are overdue after the grace period until signed off, and show in the monitoring snapshot
