-- =============================================================================
-- Tests for V55__appropriations.sql, run as mfi_app on TEST-ONLY tenant C after the year-end tests:
-- 2025 closed with a surplus of 700, 2026 with 3,350 (retained earnings 4,050), business date 2027-01-02.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- AP1 AP2 AP3: settings and requests
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9'; c26 uuid;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT close_id INTO c26 FROM ledger.year_end_close WHERE fiscal_year = 2026 AND status = 'POSTED';
  -- no request before the settings
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    VALUES (t, gen_random_uuid(), 'ap-0', 2026, c26, '3100-YE-RETAINED', 'YE1', 'KES', 3350, '3500-YE-STATUTORY', 20, 670, 1, 670,
        'Board resolution 1', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED AP1a: request without settings';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_SETTINGS%' THEN RAISE; END IF;
  END;
  -- the reserve is an equity account of its own in KES
  BEGIN
    INSERT INTO ledger.appropriation_settings (tenant_id, statutory_reserve_account, updated_by) VALUES (t, '3400-YE-USD', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED AP1b: USD reserve';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.appropriation_settings (tenant_id, statutory_reserve_account, updated_by) VALUES (t, '3100-YE-RETAINED', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED AP1c: retained earnings as reserve';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.appropriation_settings (tenant_id, statutory_reserve_account, updated_by) VALUES (t, '3900-YE-CONTROL', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED AP1d: control account as reserve';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_SETTINGS%' THEN RAISE; END IF;
  END;
  INSERT INTO ledger.appropriation_settings (tenant_id, statutory_reserve_account, updated_by) VALUES (t, '3500-YE-STATUTORY', 'user:fin1');
  -- a year not closed
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    VALUES (t, gen_random_uuid(), 'ap-1', 2027, c26, '3100-YE-RETAINED', 'YE1', 'KES', 3350, '3500-YE-STATUTORY', 20, 670, 1, 670,
        'Board resolution 1', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED AP1e: open year';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_YEAR_OPEN%' THEN RAISE; END IF;
  END;
  -- a wrong statutory minimum
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    VALUES (t, gen_random_uuid(), 'ap-2', 2026, c26, '3100-YE-RETAINED', 'YE1', 'KES', 3350, '3500-YE-STATUTORY', 20, 600, 1, 600,
        'Board resolution 1', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED AP1f: minimum understated';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;

-- AP2: too little to the statutory reserve is refused at commit
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9'; c26 uuid; a uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT close_id INTO c26 FROM ledger.year_end_close WHERE fiscal_year = 2026 AND status = 'POSTED';
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    VALUES (t, a, 'ap-3', 2026, c26, '3100-YE-RETAINED', 'YE1', 'KES', 3350, '3500-YE-STATUTORY', 20, 670, 2, 900,
        'Board resolution 1', 'user:fin1');
    INSERT INTO ledger.appropriation_line (tenant_id, appropriation_id, line_no, purpose, account_code, amount, narrative) VALUES
      (t, a, 1, 'STATUTORY_RESERVE', '3500-YE-STATUTORY', 600, 'Statutory reserve'),
      (t, a, 2, 'OTHER_RESERVE', '3600-YE-EDUCATION', 300, 'Education fund');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED AP2a: 600 of a 3,350 surplus to the statutory reserve';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_STATUTORY_SHORT%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  -- wrong accounts for the purposes
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    VALUES (t, a, 'ap-4', 2026, c26, '3100-YE-RETAINED', 'YE1', 'KES', 3350, '3500-YE-STATUTORY', 20, 670, 1, 670,
        'Board resolution 1', 'user:fin1');
    INSERT INTO ledger.appropriation_line (tenant_id, appropriation_id, line_no, purpose, account_code, amount, narrative) VALUES
      (t, a, 1, 'STATUTORY_RESERVE', '3600-YE-EDUCATION', 670, 'Statutory reserve');
    RAISE EXCEPTION 'TEST FAILED AP2b: statutory line to another account';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_ACCOUNT%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    VALUES (t, a, 'ap-5', 2026, c26, '3100-YE-RETAINED', 'YE1', 'KES', 3350, '3500-YE-STATUTORY', 20, 670, 2, 870,
        'Board resolution 1', 'user:fin1');
    INSERT INTO ledger.appropriation_line (tenant_id, appropriation_id, line_no, purpose, account_code, amount, narrative) VALUES
      (t, a, 1, 'STATUTORY_RESERVE', '3500-YE-STATUTORY', 670, 'Statutory reserve'),
      (t, a, 2, 'OTHER_RESERVE', '2700-YE-HONORARIA', 200, 'Honoraria as a reserve');
    RAISE EXCEPTION 'TEST FAILED AP2c: a reserve to a liability account';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_ACCOUNT%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS AP1 AP2 appropriations need the settings, a closed year, the right accounts and at least the statutory share

-- AP3 AP4: a good request is posted exactly by a second person; lines cannot be added later
BEGIN;
DO $$ BEGIN PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000c9', true); END $$;
INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
    branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
SELECT tenant_id, 'ab000000-0000-0000-0000-000000002026', 'ap-good', 2026, close_id, '3100-YE-RETAINED', 'YE1', 'KES', 3350,
       '3500-YE-STATUTORY', 20, 670, 3, 1170, 'AGM 2027 resolution 4 (TEST)', 'user:fin1'
  FROM ledger.year_end_close WHERE fiscal_year = 2026 AND status = 'POSTED';
INSERT INTO ledger.appropriation_line (tenant_id, appropriation_id, line_no, purpose, account_code, amount, narrative) VALUES
  ('00000000-0000-0000-0000-0000000000c9', 'ab000000-0000-0000-0000-000000002026', 1, 'STATUTORY_RESERVE', '3500-YE-STATUTORY', 670, 'Statutory reserve 20%'),
  ('00000000-0000-0000-0000-0000000000c9', 'ab000000-0000-0000-0000-000000002026', 2, 'OTHER_RESERVE', '3600-YE-EDUCATION', 300, 'Education fund'),
  ('00000000-0000-0000-0000-0000000000c9', 'ab000000-0000-0000-0000-000000002026', 3, 'PAYABLE', '2700-YE-HONORARIA', 200, 'Honoraria');
COMMIT;
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9'; a uuid := 'ab000000-0000-0000-0000-000000002026'; e uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  BEGIN
    INSERT INTO ledger.appropriation_line (tenant_id, appropriation_id, line_no, purpose, account_code, amount, narrative)
    VALUES (t, a, 4, 'OTHER_RESERVE', '3700-YE-GENERAL', 50, 'Added later');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED AP3a: line added later';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_TOTAL_MISMATCH%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    UPDATE ledger.appropriation SET status = 'POSTED', decided_by = 'user:fin1', decided_at = now(), entry_id = e WHERE appropriation_id = a;
    RAISE EXCEPTION 'TEST FAILED AP3b: requester approved';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.appropriation SET total = 1000 WHERE appropriation_id = a;
    RAISE EXCEPTION 'TEST FAILED AP3c: request changed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_IMMUTABLE%' THEN RAISE; END IF;
  END;
  -- an entry that is not exactly the appropriation
  BEGIN
    UPDATE ledger.appropriation SET status = 'POSTED', decided_by = 'user:fin2', decided_at = now(), entry_id = e WHERE appropriation_id = a;
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'ap-entry-bad', '2027-01-02', 'APPROPRIATION', 'ap', 'user:fin2');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '3100-YE-RETAINED', 'D', 1170, 'KES', 'YE1'), (t, e, 2, '3500-YE-STATUTORY', 'C', 970, 'KES', 'YE1'),
      (t, e, 3, '2700-YE-HONORARIA', 'C', 200, 'KES', 'YE1');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED AP4a: entry differs from the appropriation';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_POSTING_MISMATCH%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  -- an APPROPRIATION entry of its own
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, gen_random_uuid(), 'ap-entry-direct', '2027-01-02', 'APPROPRIATION', 'ap', 'user:fin2');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED AP4b: direct APPROPRIATION entry';
  EXCEPTION WHEN raise_exception THEN
    -- the entry has no lines either; whichever deferred rule runs first refuses it
    IF SQLERRM NOT LIKE 'APPROPRIATION_DIRECT_POSTING%' AND SQLERRM NOT LIKE 'LEDGER_%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
END $$;
BEGIN;
DO $$ BEGIN PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000c9', true); END $$;
UPDATE ledger.appropriation SET status = 'POSTED', decided_by = 'user:fin2', decided_at = now(),
       entry_id = 'ae000000-0000-0000-0000-000000002026' WHERE appropriation_id = 'ab000000-0000-0000-0000-000000002026';
INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
VALUES ('00000000-0000-0000-0000-0000000000c9', 'ae000000-0000-0000-0000-000000002026', 'ap-entry', '2027-01-02', 'APPROPRIATION', 'ap', 'user:fin2');
INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
  ('00000000-0000-0000-0000-0000000000c9', 'ae000000-0000-0000-0000-000000002026', 1, '3100-YE-RETAINED', 'D', 1170, 'KES', 'YE1'),
  ('00000000-0000-0000-0000-0000000000c9', 'ae000000-0000-0000-0000-000000002026', 2, '3500-YE-STATUTORY', 'C', 670, 'KES', 'YE1'),
  ('00000000-0000-0000-0000-0000000000c9', 'ae000000-0000-0000-0000-000000002026', 3, '3600-YE-EDUCATION', 'C', 300, 'KES', 'YE1'),
  ('00000000-0000-0000-0000-0000000000c9', 'ae000000-0000-0000-0000-000000002026', 4, '2700-YE-HONORARIA', 'C', 200, 'KES', 'YE1');
COMMIT;
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9'; e uuid := gen_random_uuid(); a uuid := gen_random_uuid(); c25 uuid;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  IF ledger.credit_balance(t, '3100-YE-RETAINED') <> 2880 OR ledger.credit_balance(t, '3500-YE-STATUTORY') <> 670 THEN
    RAISE EXCEPTION 'TEST FAILED AP4c: balances after posting';
  END IF;
  -- a second appropriation of 2026
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    SELECT t, gen_random_uuid(), 'ap-again', 2026, close_id, '3100-YE-RETAINED', 'YE1', 'KES', 3350, '3500-YE-STATUTORY', 20, 670, 1, 670,
        'Board resolution 9', 'user:fin1' FROM ledger.year_end_close WHERE fiscal_year = 2026 AND status = 'POSTED';
    RAISE EXCEPTION 'TEST FAILED AP4d: appropriated twice';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_DONE%' THEN RAISE; END IF;
  END;
  -- more than retained earnings holds (2025: 4,140 against 2,880 left)
  SELECT close_id INTO c25 FROM ledger.year_end_close WHERE fiscal_year = 2025 AND status = 'POSTED';
  BEGIN
    INSERT INTO ledger.appropriation (tenant_id, appropriation_id, idempotency_key, fiscal_year, close_id, retained_earnings_account,
        branch_code, currency, net_result, statutory_account, statutory_pct, statutory_minimum, lines, total, resolution, requested_by)
    VALUES (t, a, 'ap-2025', 2025, c25, '3100-YE-RETAINED', 'YE1', 'KES', 700, '3500-YE-STATUTORY', 20, 140, 2, 4140,
        'Board resolution 2', 'user:fin1');
    INSERT INTO ledger.appropriation_line (tenant_id, appropriation_id, line_no, purpose, account_code, amount, narrative) VALUES
      (t, a, 1, 'STATUTORY_RESERVE', '3500-YE-STATUTORY', 140, 'Statutory reserve'),
      (t, a, 2, 'OTHER_RESERVE', '3700-YE-GENERAL', 4000, 'General reserve');
    UPDATE ledger.appropriation SET status = 'POSTED', decided_by = 'user:fin2', decided_at = now(), entry_id = e WHERE appropriation_id = a;
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'ap-entry-2025', '2027-01-02', 'APPROPRIATION', 'ap', 'user:fin2');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '3100-YE-RETAINED', 'D', 4140, 'KES', 'YE1'), (t, e, 2, '3500-YE-STATUTORY', 'C', 140, 'KES', 'YE1'),
      (t, e, 3, '3700-YE-GENERAL', 'C', 4000, 'KES', 'YE1');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED AP4e: appropriated more than retained earnings';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_EXCEEDS_EARNINGS%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
END $$;
\echo PASS AP3 AP4 an appropriation never changes, is posted exactly by a second person, once a year, within retained earnings

-- AP5: nothing is taken out of the statutory reserve; the entry is final; the account is fixed
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9'; e uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'ap-withdraw', '2027-01-02', 'MANUAL', 'ap', 'user:fin2');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '3500-YE-STATUTORY', 'D', 100, 'KES', 'YE1'), (t, e, 2, '1001-YE-CASH', 'C', 100, 'KES', 'YE1');
    RAISE EXCEPTION 'TEST FAILED AP5a: withdrawal from the statutory reserve';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'STATUTORY_RESERVE_WITHDRAWAL%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, reverses_entry_id, actor)
    VALUES (t, gen_random_uuid(), 'ap-reverse', '2027-01-02', 'REVERSAL', 'ap', 'ae000000-0000-0000-0000-000000002026', 'user:fin2');
    RAISE EXCEPTION 'TEST FAILED AP5b: appropriation reversed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE ledger.appropriation_settings SET statutory_reserve_account = '3700-YE-GENERAL' WHERE tenant_id = t;
    RAISE EXCEPTION 'TEST FAILED AP5c: reserve account changed after posting';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'APPROPRIATION_SETTINGS%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM ledger.appropriation WHERE tenant_id = t;
    RAISE EXCEPTION 'TEST FAILED AP5d: deleted';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;
  -- another tenant sees none of it
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  IF EXISTS (SELECT 1 FROM ledger.appropriation) OR EXISTS (SELECT 1 FROM ledger.appropriation_settings) THEN
    RAISE EXCEPTION 'TEST FAILED AP5e: another tenant sees appropriations';
  END IF;
END $$;
\echo PASS AP5 the statutory reserve is never debited, appropriations are final, the reserve account is fixed once used
