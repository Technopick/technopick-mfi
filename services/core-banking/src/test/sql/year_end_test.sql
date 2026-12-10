-- =============================================================================
-- Tests for V46__year_end_close.sql, run as mfi_app. TEST-ONLY tenant C (TEST-YE-C), set up by the runner:
-- periods 2025-12 .. 2027-01, 2025-12 and 2026-01..11 closed, 2026-12 open, business date 2027-01-02.
--   2025 (YE1): interest income 1000.00, staff expense 300.00
--   2026 (YE1): interest 5000.00, fees 700.00, staff 2000.00
--        (YE2): interest 1200.00, fees -50.00 (a refund), staff 1500.00
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\set tC '''00000000-0000-0000-0000-0000000000c9'''

-- YE1: 2026 cannot be closed while December is open; YE2: retained earnings must be a plain equity account in KES.
BEGIN;
SET LOCAL app.tenant_id = :tC;
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9';
BEGIN
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES (t, gen_random_uuid(), 'ye-x1', 2026, '2026-12-31', '3100-YE-RETAINED', 'KES', 0, 0, 0, 0, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED YE1a: 2026 closed with December open';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_PERIODS_OPEN: months still open in 2026: 2026-12%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES (t, gen_random_uuid(), 'ye-x2', 2027, '2027-12-31', '3100-YE-RETAINED', 'KES', 0, 0, 0, 0, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED YE1b: a year without December';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_PERIODS_OPEN: December 2027%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES (t, gen_random_uuid(), 'ye-x3', 2025, '2025-12-31', '1001-YE-CASH', 'KES', 0, 0, 0, 0, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED YE2a: an asset as retained earnings';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_ACCOUNT_INVALID%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES (t, gen_random_uuid(), 'ye-x4', 2025, '2025-12-31', '3900-YE-CONTROL', 'KES', 0, 0, 0, 0, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED YE2b: a control account as retained earnings';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_ACCOUNT_INVALID: 3900-YE-CONTROL is a control account%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES (t, gen_random_uuid(), 'ye-x5', 2025, '2025-12-31', '3400-YE-USD', 'USD', 0, 0, 0, 0, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED YE2c: retained earnings in USD';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_CURRENCY%' THEN RAISE; END IF;
  END;
END $$;
COMMIT;
\echo PASS YE1 YE2 a year closes only once all its months are; retained earnings is a plain equity account in the base currency

-- YE3: the request must list exactly the books at 31 December.
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000c9', false);
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES ('00000000-0000-0000-0000-0000000000c9', 'ce000000-0000-0000-0000-000000000099', 'ye-short', 2025, '2025-12-31',
            '3100-YE-RETAINED', 'KES', 1, 1000, 0, 1000, 'user:fin1');
    INSERT INTO ledger.year_end_close_line VALUES
      ('00000000-0000-0000-0000-0000000000c9', 'ce000000-0000-0000-0000-000000000099', 'YE1', '4100-YE-INTEREST', 'INCOME', 'KES', 1000);
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED YE3a: a close leaving out an expense';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_LINES_MISMATCH: 5100-YE-STAFF in branch YE1 is 300.0000 on the books%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES ('00000000-0000-0000-0000-0000000000c9', 'ce000000-0000-0000-0000-000000000098', 'ye-tot', 2025, '2025-12-31',
            '3100-YE-RETAINED', 'KES', 2, 1000, 200, 800, 'user:fin1');
    INSERT INTO ledger.year_end_close_line SELECT '00000000-0000-0000-0000-0000000000c9', 'ce000000-0000-0000-0000-000000000098', b.*
      FROM ledger.year_end_balances('00000000-0000-0000-0000-0000000000c9', '2025-12-31', NULL) b;
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED YE3b: totals not those of the lines';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_TOTAL_MISMATCH%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
END $$;
\echo PASS YE3 a close lists exactly the income and expense balances at 31 December, with matching totals

-- The 2025 request, as the application makes it.
BEGIN;
SET LOCAL app.tenant_id = :tC;
INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
    currency, lines, total_income, total_expenses, net_result, requested_by)
VALUES (:tC::uuid, 'ce000000-0000-0000-0000-000000002025', 'ye-2025', 2025, '2025-12-31', '3100-YE-RETAINED', 'KES', 2, 1000, 300, 700,
        'user:fin1');
INSERT INTO ledger.year_end_close_line SELECT :tC::uuid, 'ce000000-0000-0000-0000-000000002025', b.*
  FROM ledger.year_end_balances(:tC::uuid, '2025-12-31', NULL) b;
COMMIT;

-- YE4 / YE5: one open request; maker-checker; only the approved close's own, exact entry posts into closed December.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES (t, gen_random_uuid(), 'ye-2025-b', 2025, '2025-12-31', '3100-YE-RETAINED', 'KES', 0, 0, 0, 0, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED YE4a: two open requests';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.year_end_close SET status = 'REJECTED', decided_by = 'user:fin1', decided_at = now(), decision_reason = 'mine'
     WHERE close_id = 'ce000000-0000-0000-0000-000000002025';
    RAISE EXCEPTION 'TEST FAILED YE4b: the requester decided';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.year_end_close SET lines = 3 WHERE close_id = 'ce000000-0000-0000-0000-000000002025';
    RAISE EXCEPTION 'TEST FAILED YE4c: a request changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_IMMUTABLE%' THEN RAISE; END IF;
  END;
  -- a YEAR_END entry nobody approved
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, 'ee000000-0000-0000-0000-000000000001', 'ye-rogue', '2025-12-31', 'YEAR_END', 'c', 'user:fin2');
    RAISE EXCEPTION 'TEST FAILED YE5a: unapproved YEAR_END entry';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_DIRECT_POSTING%' THEN RAISE; END IF;
  END;
  -- an ordinary posting into closed December
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, 'ee000000-0000-0000-0000-000000000002', 'ye-late', '2025-12-31', 'MANUAL', 'c', 'user:fin2');
    RAISE EXCEPTION 'TEST FAILED YE5b: posting into a closed month';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'LEDGER_PERIOD_CLOSED%' THEN RAISE; END IF;
  END;
  -- the approved close's entry also moving cash
  BEGIN
    UPDATE ledger.year_end_close SET status = 'POSTED', decided_by = 'user:fin2', decided_at = now(),
           entry_id = 'ee000000-0000-0000-0000-000000000003' WHERE close_id = 'ce000000-0000-0000-0000-000000002025';
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, 'ee000000-0000-0000-0000-000000000003', 'ye-cash', '2025-12-31', 'YEAR_END', 'c', 'user:fin2');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, 'ee000000-0000-0000-0000-000000000003', 1, '4100-YE-INTEREST', 'D', 1000, 'KES', 'YE1'),
      (t, 'ee000000-0000-0000-0000-000000000003', 2, '5100-YE-STAFF', 'C', 300, 'KES', 'YE1'),
      (t, 'ee000000-0000-0000-0000-000000000003', 3, '3100-YE-RETAINED', 'C', 600, 'KES', 'YE1'),
      (t, 'ee000000-0000-0000-0000-000000000003', 4, '1001-YE-CASH', 'C', 100, 'KES', 'YE1');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED YE5c: closing entry moved cash';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_POSTING_MISMATCH%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
  -- the approved close's entry leaving income behind
  BEGIN
    UPDATE ledger.year_end_close SET status = 'POSTED', decided_by = 'user:fin2', decided_at = now(),
           entry_id = 'ee000000-0000-0000-0000-000000000004' WHERE close_id = 'ce000000-0000-0000-0000-000000002025';
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, 'ee000000-0000-0000-0000-000000000004', 'ye-part', '2025-12-31', 'YEAR_END', 'c', 'user:fin2');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, 'ee000000-0000-0000-0000-000000000004', 1, '4100-YE-INTEREST', 'D', 900, 'KES', 'YE1'),
      (t, 'ee000000-0000-0000-0000-000000000004', 2, '5100-YE-STAFF', 'C', 300, 'KES', 'YE1'),
      (t, 'ee000000-0000-0000-0000-000000000004', 3, '3100-YE-RETAINED', 'C', 600, 'KES', 'YE1');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED YE5d: closing entry left income behind';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_NOT_ZEROED%' THEN RAISE; END IF;
  END;
  SET CONSTRAINTS ALL DEFERRED;
END $$;

BEGIN;
SET LOCAL app.tenant_id = :tC;
UPDATE ledger.year_end_close SET status = 'POSTED', decided_by = 'user:fin2', decided_at = now(),
       entry_id = 'ee000000-0000-0000-0000-000000002025' WHERE close_id = 'ce000000-0000-0000-0000-000000002025';
INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
VALUES (:tC::uuid, 'ee000000-0000-0000-0000-000000002025', 'year-end:2025', '2025-12-31', 'YEAR_END', 'year-end:2025', 'user:fin2');
INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002025', 1, '4100-YE-INTEREST', 'D', 1000, 'KES', 'YE1'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002025', 2, '5100-YE-STAFF', 'C', 300, 'KES', 'YE1'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002025', 3, '3100-YE-RETAINED', 'C', 700, 'KES', 'YE1');
COMMIT;
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  IF EXISTS (SELECT 1 FROM ledger.year_end_balances(t, '2025-12-31', NULL)) THEN
    RAISE EXCEPTION 'TEST FAILED YE5e: income or expenses left at 2025-12-31';
  END IF;
  IF (SELECT sum(CASE side WHEN 'C' THEN amount ELSE -amount END) FROM ledger.journal_line
       WHERE account_code = '3100-YE-RETAINED') <> 700 THEN
    RAISE EXCEPTION 'TEST FAILED YE5f: retained earnings not 700';
  END IF;
  BEGIN
    INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
        currency, lines, total_income, total_expenses, net_result, requested_by)
    VALUES (t, gen_random_uuid(), 'ye-2025-again', 2025, '2025-12-31', '3100-YE-RETAINED', 'KES', 0, 0, 0, 0, 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED YE4d: a year closed twice';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_ALREADY_CLOSED%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE ledger.year_end_close SET decision_reason = 'later' WHERE close_id = 'ce000000-0000-0000-0000-000000002025';
    RAISE EXCEPTION 'TEST FAILED YE4e: a posted close changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_IMMUTABLE%' THEN RAISE; END IF;
  END;
  -- the closing entry is never reversed, even in an open month
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, reverses_entry_id, actor)
    VALUES (t, 'ee000000-0000-0000-0000-000000000005', 'ye-undo', '2026-12-31', 'REVERSAL', 'c',
            'ee000000-0000-0000-0000-000000002025', 'user:fin2');
    RAISE EXCEPTION 'TEST FAILED YE5g: closing entry reversed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'YEAR_END_FINAL%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS YE4 YE5 maker-checker; only the exact entry of the approved close posts into closed December; income and expenses end at zero; final

-- 2026: December closed; a request rejected (with a reason) and asked again; two branches, a deficit in one.
BEGIN;
SET LOCAL app.tenant_id = :tC;
UPDATE ledger.accounting_period SET status = 'CLOSED', closed_by = 'user:fin1' WHERE period_id = '2026-12';
INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
    currency, lines, total_income, total_expenses, net_result, requested_by)
VALUES (:tC::uuid, 'ce000000-0000-0000-0000-00000000a026', 'ye-2026-a', 2026, '2026-12-31', '3100-YE-RETAINED', 'KES', 6, 6850, 3500, 3350,
        'user:fin1');
INSERT INTO ledger.year_end_close_line SELECT :tC::uuid, 'ce000000-0000-0000-0000-00000000a026', b.*
  FROM ledger.year_end_balances(:tC::uuid, '2026-12-31', NULL) b;
COMMIT;
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000c9', false);
  BEGIN
    UPDATE ledger.year_end_close SET status = 'REJECTED', decided_by = 'user:fin2', decided_at = now(), decision_reason = ' '
     WHERE close_id = 'ce000000-0000-0000-0000-00000000a026';
    RAISE EXCEPTION 'TEST FAILED YE4f: rejected without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;
BEGIN;
SET LOCAL app.tenant_id = :tC;
UPDATE ledger.year_end_close SET status = 'REJECTED', decided_by = 'user:fin2', decided_at = now(),
       decision_reason = 'Audit adjustments still to come' WHERE close_id = 'ce000000-0000-0000-0000-00000000a026';
INSERT INTO ledger.year_end_close (tenant_id, close_id, idempotency_key, fiscal_year, year_end, retained_earnings_account,
    currency, lines, total_income, total_expenses, net_result, requested_by)
VALUES (:tC::uuid, 'ce000000-0000-0000-0000-000000002026', 'ye-2026-b', 2026, '2026-12-31', '3100-YE-RETAINED', 'KES', 6, 6850, 3500, 3350,
        'user:fin1');
INSERT INTO ledger.year_end_close_line SELECT :tC::uuid, 'ce000000-0000-0000-0000-000000002026', b.*
  FROM ledger.year_end_balances(:tC::uuid, '2026-12-31', NULL) b;
COMMIT;

BEGIN;
SET LOCAL app.tenant_id = :tC;
UPDATE ledger.year_end_close SET status = 'POSTED', decided_by = 'user:fin2', decided_at = now(),
       entry_id = 'ee000000-0000-0000-0000-000000002026' WHERE close_id = 'ce000000-0000-0000-0000-000000002026';
INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
VALUES (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 'year-end:2026', '2026-12-31', 'YEAR_END', 'year-end:2026', 'user:fin2');
INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 1, '4100-YE-INTEREST', 'D', 5000, 'KES', 'YE1'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 2, '4200-YE-FEES', 'D', 700, 'KES', 'YE1'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 3, '5100-YE-STAFF', 'C', 2000, 'KES', 'YE1'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 4, '3100-YE-RETAINED', 'C', 3700, 'KES', 'YE1'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 5, '4100-YE-INTEREST', 'D', 1200, 'KES', 'YE2'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 6, '4200-YE-FEES', 'C', 50, 'KES', 'YE2'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 7, '5100-YE-STAFF', 'C', 1500, 'KES', 'YE2'),
  (:tC::uuid, 'ee000000-0000-0000-0000-000000002026', 8, '3100-YE-RETAINED', 'D', 350, 'KES', 'YE2');
COMMIT;
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000c9';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  IF EXISTS (SELECT 1 FROM ledger.year_end_balances(t, '2026-12-31', NULL)) THEN
    RAISE EXCEPTION 'TEST FAILED YE6a: income or expenses left at 2026-12-31';
  END IF;
  IF (SELECT string_agg(branch_code || '=' || held, ',' ORDER BY branch_code) FROM (
        SELECT branch_code, sum(CASE side WHEN 'C' THEN amount ELSE -amount END)::numeric(19,2) AS held FROM ledger.journal_line
         WHERE account_code = '3100-YE-RETAINED' GROUP BY branch_code) x) <> 'YE1=4400.00,YE2=-350.00' THEN
    RAISE EXCEPTION 'TEST FAILED YE6b: retained earnings per branch';
  END IF;
  IF (SELECT string_agg(status, ',' ORDER BY requested_at) FROM ledger.year_end_close WHERE fiscal_year = 2026) <> 'REJECTED,POSTED' THEN
    RAISE EXCEPTION 'TEST FAILED YE6c: 2026 history';
  END IF;
  -- another tenant sees none of it
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', false);
  IF EXISTS (SELECT 1 FROM ledger.year_end_close) OR EXISTS (SELECT 1 FROM ledger.year_end_close_line) THEN
    RAISE EXCEPTION 'TEST FAILED YE6d: another tenant sees year-end closes';
  END IF;
END $$;
\echo PASS YE6 two branches closed to retained earnings (YE1 surplus 3700, YE2 deficit 350); rejection needs a reason; tenant isolation
