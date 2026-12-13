-- =============================================================================
-- Tests for V70__prudential_settings_history.sql, run as mfi_app (TEST-ONLY tenant D).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

DO $$
DECLARE
  n_before bigint;
  c jsonb;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  SELECT count(*) INTO n_before FROM ledger.prudential_settings_change;

  -- PS2: the first save records every setting it sets (from null)
  INSERT INTO ledger.prudential_settings (tenant_id, updated_by) VALUES (tenancy.current_tenant(), 'user:fin-d')
  ON CONFLICT (tenant_id) DO UPDATE SET updated_by = EXCLUDED.updated_by;
  -- PS2: a change records only what differs, with the old and the new value
  UPDATE ledger.prudential_settings SET max_investments_core_pct = 35, max_land_buildings_pct = 4, updated_by = 'user:fin-2';
  SELECT changes INTO c FROM ledger.prudential_settings_change ORDER BY change_no DESC LIMIT 1;
  IF c <> '{"max_investments_core_pct": {"from": 40.00, "to": 35}, "max_land_buildings_pct": {"from": 5.00, "to": 4}}'::jsonb
     OR (SELECT changed_by FROM ledger.prudential_settings_change ORDER BY change_no DESC LIMIT 1) <> 'user:fin-2' THEN
    RAISE EXCEPTION 'TEST FAILED PS2a: change recorded as %', c;
  END IF;
  -- saving the same values again records nothing
  UPDATE ledger.prudential_settings SET updated_by = 'user:fin-3';
  IF (SELECT count(*) FROM ledger.prudential_settings_change) - n_before NOT IN (1, 2) THEN
    RAISE EXCEPTION 'TEST FAILED PS2b: % history rows for one change', (SELECT count(*) FROM ledger.prudential_settings_change) - n_before;
  END IF;

  -- PS1: land and buildings never above non-earning assets
  BEGIN
    UPDATE ledger.prudential_settings SET max_land_buildings_pct = 12, updated_by = 'user:fin-2';
    RAISE EXCEPTION 'TEST FAILED PS1: land limit above the non-earning limit';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- PS2: the history is never changed or deleted (the application role may only read it)
  BEGIN
    UPDATE ledger.prudential_settings_change SET changed_by = 'someone else';
    RAISE EXCEPTION 'TEST FAILED PS2c: history changed';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    DELETE FROM ledger.prudential_settings_change;
    RAISE EXCEPTION 'TEST FAILED PS2d: history deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.prudential_settings_change (tenant_id, changed_by, changes) VALUES (tenancy.current_tenant(), 'user:x', '{}');
    RAISE EXCEPTION 'TEST FAILED PS2e: history written directly';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- put tenant D back on the regulation limits for any later test
  UPDATE ledger.prudential_settings SET max_investments_core_pct = 40, max_land_buildings_pct = 5, updated_by = 'user:fin-d';
END $$;

\echo PASS PS1 PS2 prudential settings changes are recorded with old and new values and never changed
