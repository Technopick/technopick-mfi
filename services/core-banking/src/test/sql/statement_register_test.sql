-- =============================================================================
-- Tests for V53__statement_register.sql, run as mfi_app after account_closure_test.sql (TEST-ONLY tenant D:
-- account 2000000902 received 5,000 on 2026-12-10 when 2000000901 was closed).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

DO $$
DECLARE
  t uuid := '00000000-0000-0000-0000-0000000000d4';
  a uuid := 'ad000000-0000-0000-0000-000000000002';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  -- SR3: figures that do not match the ledger are refused
  BEGIN
    INSERT INTO savings.statement_issue (tenant_id, reference, account_id, period_from, period_to, opening_balance, total_debits,
        total_credits, closing_balance, line_count, pages, sha256, channel, issued_by)
    VALUES (t, 'ST-AAAAAAAAAA', a, '2026-12-01', '2026-12-10', 0, 0, 50000, 50000, 1, 1, repeat('a', 64), 'STAFF', 'user:teller');
    RAISE EXCEPTION 'TEST FAILED SR3: a statement showing 50,000 for 5,000';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'STATEMENT_FIGURES%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO savings.statement_issue (tenant_id, reference, account_id, period_from, period_to, opening_balance, total_debits,
        total_credits, closing_balance, line_count, pages, sha256, channel, issued_by)
    VALUES (t, 'ST-AAAAAAAAAA', a, '2026-12-01', '2026-12-10', 0, 0, 5000, 4000, 1, 1, repeat('a', 64), 'STAFF', 'user:teller');
    RAISE EXCEPTION 'TEST FAILED SR1a: closing balance that does not add up';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- SR1: the true figures are recorded
  INSERT INTO savings.statement_issue (tenant_id, reference, account_id, period_from, period_to, opening_balance, total_debits,
      total_credits, closing_balance, line_count, pages, sha256, channel, issued_by)
  VALUES (t, 'ST-AAAAAAAAAA', a, '2026-12-01', '2026-12-10', 0, 0, 5000, 5000, 1, 1, repeat('a', 64), 'STAFF', 'user:teller');
  BEGIN
    INSERT INTO savings.statement_issue (tenant_id, reference, account_id, period_from, period_to, opening_balance, total_debits,
        total_credits, closing_balance, line_count, pages, sha256, channel, issued_by)
    VALUES (t, 'ST-BBBBBBBBBB', a, '2026-12-01', '2026-12-10', 0, 0, 5000, 5000, 1, 1, repeat('a', 64), 'STAFF', 'user:teller');
    RAISE EXCEPTION 'TEST FAILED SR1b: two issues with one fingerprint';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  -- SR2
  BEGIN
    UPDATE savings.statement_issue SET pages = 2 WHERE reference = 'ST-AAAAAAAAAA';
    RAISE EXCEPTION 'TEST FAILED SR2a: changed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    DELETE FROM savings.statement_issue WHERE reference = 'ST-AAAAAAAAAA';
    RAISE EXCEPTION 'TEST FAILED SR2b: deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
\echo PASS SR1 SR2 SR3 issued statements are registered with ledger-checked figures and a fingerprint, and never change
