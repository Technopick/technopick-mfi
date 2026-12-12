-- =============================================================================
-- Tests for V60__vault_limits_and_count_frequency.sql, as mfi_app at the end of the suite: limits on tenant D's vault
-- (cash from vault_counts_test.sql), count frequency on tenant A (which has closed business days).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- VL1: a vault limit is a positive amount for a real vault; changed, never removed or moved.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000d4'; b varchar; c char(3); cash numeric; n numeric; code varchar;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT x.code INTO code FROM tenancy.tenant x WHERE x.tenant_id = t;
  SELECT branch_code, currency INTO b, c FROM savings.branch_cash_account
   ORDER BY savings.vault_cash(tenant_id, branch_code, currency) DESC, branch_code LIMIT 1;
  IF b IS NULL THEN RAISE EXCEPTION 'TEST FAILED VL0: tenant D has no branch vault'; END IF;
  cash := savings.vault_cash(t, b, c);
  BEGIN
    INSERT INTO savings.vault_limit (tenant_id, branch_code, currency, max_cash, updated_by) VALUES (t, b, c, 0, 'user:sup-1');
    RAISE EXCEPTION 'TEST FAILED VL1a: zero limit';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO savings.vault_limit (tenant_id, branch_code, currency, max_cash, updated_by) VALUES (t, 'NOPE1', c, 10, 'user:sup-1');
    RAISE EXCEPTION 'TEST FAILED VL1b: limit for a vault that does not exist';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  INSERT INTO savings.vault_limit (tenant_id, branch_code, currency, max_cash, updated_by)
  VALUES (t, b, c, GREATEST(cash, 0) + 1000, 'user:sup-1');
  SELECT value INTO n FROM ops.health_snapshot() WHERE tenant_code = code AND metric = 'vaults_over_limit';
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED VL1c: % vaults over limit with room to spare', n; END IF;
  IF cash > 0.01 THEN
    UPDATE savings.vault_limit SET max_cash = 0.01, updated_by = 'user:sup-2' WHERE branch_code = b AND currency = c;
    SELECT value INTO n FROM ops.health_snapshot() WHERE tenant_code = code AND metric = 'vaults_over_limit';
    IF n <> 1 THEN RAISE EXCEPTION 'TEST FAILED VL1d: vault holding % over a 0.01 limit counted %', cash, n; END IF;
  ELSE
    RAISE EXCEPTION 'TEST FAILED VL1d: the vault holds only %', cash;
  END IF;
  BEGIN
    UPDATE savings.vault_limit SET branch_code = 'NOPE1' WHERE branch_code = b AND currency = c;
    RAISE EXCEPTION 'TEST FAILED VL1e: limit moved to another vault';
  EXCEPTION WHEN raise_exception OR foreign_key_violation THEN
    IF SQLERRM LIKE 'TEST FAILED%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM savings.vault_limit WHERE branch_code = b;
    RAISE EXCEPTION 'TEST FAILED VL1f: limit removed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
\echo PASS VL1 vault limits are positive, for real vaults, changed but never moved or removed, and counted when exceeded

-- VL2: counts are due every N closed days from the last confirmed count (or from track_from).
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; last_closed date; n int; bad int;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  SELECT max(business_date) INTO last_closed FROM ledger.eod_run WHERE status = 'COMPLETED';
  IF last_closed IS NULL THEN RAISE EXCEPTION 'TEST FAILED VL2: tenant A has no closed day'; END IF;
  BEGIN
    INSERT INTO savings.vault_count_policy (tenant_id, every_days, set_by) VALUES (t, 0, 'user:sup-1');
    RAISE EXCEPTION 'TEST FAILED VL2a: every 0 days';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO savings.vault_count_policy (tenant_id, every_days, track_from, set_by) VALUES (t, 1, last_closed - 5, 'user:sup-1');
  -- never counted: due the day after track_from - 1, so six closed days overdue by now
  SELECT count(*) FILTER (WHERE overdue_days <> 6), count(*) INTO bad, n
    FROM savings.vault_count_due(t) WHERE last_counted IS NULL;
  IF n = 0 OR bad > 0 THEN RAISE EXCEPTION 'TEST FAILED VL2b: % of % never-counted vaults not 6 days overdue', bad, n; END IF;
  -- counted vaults: due every_days after their last confirmed count
  SELECT count(*) INTO bad FROM savings.vault_count_due(t)
   WHERE last_counted IS NOT NULL AND due_by <> last_counted + 1;
  IF bad > 0 THEN RAISE EXCEPTION 'TEST FAILED VL2c: % counted vaults with the wrong due date', bad; END IF;
  SELECT count(*) INTO n FROM savings.vault_counts_overdue(t);
  IF n = 0 THEN RAISE EXCEPTION 'TEST FAILED VL2d: nothing overdue with a daily count'; END IF;
  SELECT value INTO bad FROM ops.health_snapshot() WHERE tenant_code = 'TEST-MFB-A' AND metric = 'vault_counts_overdue';
  IF bad <> n THEN RAISE EXCEPTION 'TEST FAILED VL2e: snapshot % against % overdue', bad, n; END IF;
  -- monthly from the last closed day: nothing is due yet
  UPDATE savings.vault_count_policy SET every_days = 31, track_from = last_closed WHERE tenant_id = t;
  SELECT count(*) INTO n FROM savings.vault_counts_overdue(t) WHERE last_counted IS NULL;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED VL2f: % never-counted vaults overdue on a monthly count', n; END IF;
END $$;
\echo PASS VL2 vault counts fall due every N closed days from the last confirmed count, or from the start of tracking

-- VL3: the snapshot carries the three figures for every tenant; another tenant sees none of tenant A's settings.
DO $$
DECLARE n int;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000b2', false);
  SELECT count(*) INTO n FROM ops.health_snapshot()
   WHERE metric IN ('tills_over_limit', 'vaults_over_limit', 'vault_counts_overdue');
  IF n <> 3 * (SELECT count(DISTINCT tenant_code) FROM ops.health_snapshot()) THEN
    RAISE EXCEPTION 'TEST FAILED VL3a: % rows for the three figures', n;
  END IF;
  SELECT count(*) INTO n FROM savings.vault_limit;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED VL3b: another tenant sees % vault limits', n; END IF;
  SELECT count(*) INTO n FROM savings.vault_count_policy;
  IF n <> 0 THEN RAISE EXCEPTION 'TEST FAILED VL3c: another tenant sees % policies', n; END IF;
END $$;
\echo PASS VL3 the monitoring snapshot carries tills and vaults over limit and overdue vault counts; settings stay per tenant
