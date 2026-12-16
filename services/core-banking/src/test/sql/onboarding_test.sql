-- =============================================================================
-- Tests for V43__tenant_onboarding.sql, run by the administrator (schema owner) last, with
-- -v def=<infrastructure/onboarding/example-sacco-TEST-ONLY.json>. TEST-ONLY.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
CREATE TEMP TABLE def AS SELECT :'def'::jsonb AS d;

-- ---------- OB1 the example is clean apart from its three expected warnings ----------
DO $$
DECLARE d jsonb := (SELECT def.d FROM def);
BEGIN
  IF EXISTS (SELECT 1 FROM onboarding.validate(d) WHERE severity = 'ERROR') THEN
    RAISE EXCEPTION 'TEST FAILED OB1 errors: %', (SELECT string_agg(message, '; ') FROM onboarding.validate(d) WHERE severity = 'ERROR');
  END IF;
  IF (SELECT count(*) FROM onboarding.validate(d) WHERE severity = 'WARNING') <> 8 THEN
    RAISE EXCEPTION 'TEST FAILED OB1 warnings: %', (SELECT string_agg(message, '; ') FROM onboarding.validate(d));
  END IF;
END $$;
\echo PASS OB1 the TEST-ONLY example validates with its eight expected warnings

-- ---------- OB2 a broken definition: every problem reported at once, nothing created ----------
DO $$
DECLARE
  d jsonb := (SELECT def.d FROM def);
  msgs text;
  expected text[] := ARRAY[
    'the reviewer must be a different person from the preparer',
    'till cash account 2110-SAVINGS-CONTROL is LIABILITY; it must be ASSET',
    'account 2110-SAVINGS-CONTROL is used for savings control and till cash',
    'loan principal account 1299-NOWHERE is not in the chart of accounts',
    'savings control account 2110-SAVINGS-CONTROL must be marked subledger: true',
    'branch cash names branch MSA01, which is not in the branches list',
    'interest_rate: percent a year, 0 to 100',
    'has role CASHIER, which is not a staff role',
    'at least two staff need BRANCH_MANAGER or SUPERVISOR',
    'annual_rate: a fraction a year, 0 to 1',
    'appears 2 times'];
  e text;
BEGIN
  d := jsonb_set(d, '{reviewed_by}', d->'prepared_by');
  d := jsonb_set(d, '{tills,0,cash_account}', '"2110-SAVINGS-CONTROL"');
  d := jsonb_set(d, '{loan_products,0,accounts,principal}', '"1299-NOWHERE"');
  d := jsonb_set(d, '{chart_of_accounts,11,subledger}', 'false');  -- 2110-SAVINGS-CONTROL
  d := jsonb_set(d, '{branch_cash,1,branch}', '"MSA01"');
  d := jsonb_set(d, '{savings_products,0,interest_rate}', '"six"');            -- a word where a number belongs
  d := jsonb_set(d, '{staff,0,roles}', '["CASHIER"]');
  d := jsonb_set(d, '{staff,3,roles}', '["LOAN_OFFICER"]');
  d := jsonb_set(d, '{staff,4,roles}', '["LOAN_OFFICER"]');
  d := jsonb_set(d, '{loan_products,1,annual_rate}', '12');                     -- 1200% by mistake
  d := jsonb_set(d, '{branches}', (d->'branches') || '[{"code": "HQ01", "name": "again"}]');
  SELECT string_agg(item || ': ' || message, E'\n') INTO msgs FROM onboarding.validate(d) WHERE severity = 'ERROR';
  FOREACH e IN ARRAY expected LOOP
    IF msgs IS NULL OR position(e IN msgs) = 0 THEN RAISE EXCEPTION 'TEST FAILED OB2 missing "%" in:%', e, E'\n' || coalesce(msgs, '(none)'); END IF;
  END LOOP;
  BEGIN
    PERFORM onboarding.apply(d, repeat('a', 64), 'admin', false);
    RAISE EXCEPTION 'TEST FAILED OB2 a broken definition was applied';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'ONBOARDING_INVALID%' THEN RAISE; END IF;
  END;
  IF EXISTS (SELECT 1 FROM tenancy.tenant WHERE code = 'TEST-MAVUNO') THEN RAISE EXCEPTION 'TEST FAILED OB2 tenant created'; END IF;
END $$;
\echo PASS OB2 a broken definition reports all eleven kinds of problem together and creates nothing

-- ---------- OB3 a dry run runs every insert and check, then leaves nothing ----------
DO $$
DECLARE s jsonb;
BEGIN
  s := onboarding.apply((SELECT d FROM def), NULL, 'admin (TEST)', true);
  IF NOT (s->>'dry_run')::boolean OR (s#>>'{created,accounts}')::int <> 29 OR (s#>>'{created,loan_products}')::int <> 2
     OR jsonb_array_length(s->'staff_for_identity_provider') <> 8 THEN
    RAISE EXCEPTION 'TEST FAILED OB3 summary %', s;
  END IF;
  IF EXISTS (SELECT 1 FROM tenancy.tenant WHERE code = 'TEST-MAVUNO') OR EXISTS (SELECT 1 FROM onboarding.run) THEN
    RAISE EXCEPTION 'TEST FAILED OB3 the dry run left rows behind';
  END IF;
END $$;
\echo PASS OB3 a dry run reports what it would create and leaves nothing

-- ---------- OB4 a dry run also catches what only the database knows ----------
-- The validator does not know every database rule; the dry run runs them all. A penalty of 5% a day
-- passes the validator (it is a number) but the database allows at most 1% a day.
DO $$
DECLARE d jsonb := jsonb_set((SELECT def.d FROM def), '{loan_products,0,penalty}', '{"method": "DAILY_RATE", "daily_rate": 0.05}');
BEGIN
  BEGIN
    PERFORM onboarding.apply(d, NULL, 'admin', true);
    RAISE EXCEPTION 'TEST FAILED OB4 a 5 percent a day penalty passed the dry run';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  IF EXISTS (SELECT 1 FROM tenancy.tenant WHERE code = 'TEST-MAVUNO') THEN RAISE EXCEPTION 'TEST FAILED OB4 left a tenant'; END IF;
END $$;
\echo PASS OB4 a dry run also stops on rules only the database knows: a penalty of 5 percent a day

-- ---------- OB7 till limits and the calendar are checked with everything else ----------
DO $$
DECLARE
  x jsonb := (SELECT def.d FROM def);
  msgs text;
  expected text[] := ARRAY[
    'max_cash must be an amount above zero',
    'calendar.sunday_closed must be true or false',
    'holiday 2027-01-04: must be after the go-live date',
    'holiday 2027-05-01 appears 2 times',
    'holiday 2027-07-07: needs a name',
    'vault NKR01: max_cash must be an amount above zero',
    'default_language: must be "en" (English) or "sw" (Swahili)'];
  e text;
BEGIN
  x := jsonb_set(x, '{tills,0,max_cash}', '-5');
  x := jsonb_set(x, '{branch_cash,1,max_cash}', '0');
  x := jsonb_set(x, '{calendar,sunday_closed}', '"yes"');
  x := jsonb_set(x, '{default_language}', '"fr"');
  x := jsonb_set(x, '{calendar,holidays}', (x#>'{calendar,holidays}') || '[{"date":"2027-01-04","name":"Go-live day"},
       {"date":"2027-05-01","name":"Labour Day again"},{"date":"2027-07-07","name":"x"}]'::jsonb);
  SELECT string_agg(item || ': ' || message, E'\n') INTO msgs FROM onboarding.validate(x) WHERE severity = 'ERROR';
  FOREACH e IN ARRAY expected LOOP
    IF msgs IS NULL OR position(e IN msgs) = 0 THEN
      RAISE EXCEPTION 'TEST FAILED OB7 missing "%" in:%', e, E'\n' || coalesce(msgs, '(no errors)');
    END IF;
  END LOOP;
  x := (SELECT def.d FROM def);
  x := x #- '{tills,1,max_cash}';
  x := x #- '{calendar}';
  x := x #- '{branch_cash,0,max_cash}';
  x := x #- '{default_language}';
  IF (SELECT count(*) FROM onboarding.validate(x) WHERE severity = 'WARNING'
         AND (message LIKE 'till NKR01-T1 has no max_cash%' OR message LIKE 'no public holidays entered%'
              OR message LIKE 'vault HQ01 has no max_cash%' OR message LIKE 'not given: members without a language%')) <> 4 THEN
    RAISE EXCEPTION 'TEST FAILED OB7 warnings: %', (SELECT string_agg(message, '; ') FROM onboarding.validate(x) WHERE severity = 'WARNING');
  END IF;
END $$;
\echo PASS OB7 till and vault limits, holidays and the default language are checked with the rest of the file; missing ones are warned about

-- ---------- OB5 apply: the tenant, its books and its record; never twice ----------
DO $$
DECLARE
  s jsonb;
  t uuid;
BEGIN
  s := onboarding.apply((SELECT d FROM def), repeat('b', 64), 'admin (TEST)', false);
  t := (s->>'tenant_id')::uuid;
  IF (SELECT count(*) FROM ledger.gl_account WHERE tenant_id = t) <> 29
     OR (SELECT count(*) FROM savings.till WHERE tenant_id = t) <> 2
     OR (SELECT current_date_ FROM tenancy.business_date WHERE tenant_id = t) <> date '2027-01-04'
     OR (SELECT count(*) FROM ledger.accounting_period WHERE tenant_id = t AND status = 'OPEN') <> 3
     OR (SELECT count(*) FROM lending.loan_product_version WHERE tenant_id = t AND status = 'ACTIVE'
           AND created_by = 'onboarding:Implementation analyst (TEST)' AND approved_by = 'onboarding:Finance manager (TEST)') <> 2
     OR (SELECT requires_subledger FROM ledger.gl_account WHERE tenant_id = t AND account_code = '2110-SAVINGS-CONTROL') IS NOT TRUE
     OR (SELECT penalty_flat FROM lending.loan_product_version WHERE tenant_id = t AND product_code = 'BIASHARA') <> 200
     OR (SELECT count(*) FROM onboarding.run WHERE tenant_id = t AND file_sha256 = repeat('b', 64)) <> 1
     OR (SELECT max_cash FROM savings.till_limit l JOIN savings.till x ON x.tenant_id = l.tenant_id AND x.till_id = l.till_id
          WHERE l.tenant_id = t AND x.till_code = 'HQ01-T1') <> 500000
     OR (SELECT count(*) FROM savings.till_limit WHERE tenant_id = t AND updated_by = 'onboarding:Finance manager (TEST)') <> 2
     OR (SELECT count(*) FROM tenancy.holiday WHERE tenant_id = t AND removed_at IS NULL) <> 6
     OR (SELECT sunday_closed FROM tenancy.calendar_settings WHERE tenant_id = t) IS NOT FALSE
     OR (SELECT tenancy.next_business_day(t, date '2027-12-25')) <> date '2027-12-27'
     OR (s#>>'{created,till_limits}')::int <> 2 OR (s#>>'{created,holidays}')::int <> 6
     OR (s#>>'{created,vault_limits}')::int <> 2
     OR (SELECT max_cash FROM savings.vault_limit WHERE tenant_id = t AND branch_code = 'HQ01') <> 3000000
     OR (SELECT count(*) FROM savings.vault_limit WHERE tenant_id = t AND updated_by = 'onboarding:Finance manager (TEST)') <> 2
     OR (SELECT default_language FROM notify.language_settings WHERE tenant_id = t
          AND updated_by = 'onboarding:Finance manager (TEST)') IS DISTINCT FROM 'sw'
     OR s#>>'{created,default_language}' IS DISTINCT FROM 'sw' THEN
    RAISE EXCEPTION 'TEST FAILED OB5 created %', s;
  END IF;
  BEGIN
    PERFORM onboarding.apply((SELECT d FROM def), repeat('b', 64), 'admin (TEST)', false);
    RAISE EXCEPTION 'TEST FAILED OB5 applied twice';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%already exists%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE onboarding.run SET applied_by = 'someone else' WHERE tenant_id = t;
    RAISE EXCEPTION 'TEST FAILED OB5 the run record changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'ONBOARDING_RUN_IMMUTABLE%' THEN RAISE; END IF;
  END;
  IF current_setting('app.tenant_id', true) IS NOT NULL AND current_setting('app.tenant_id', true) <> '' THEN
    RAISE EXCEPTION 'TEST FAILED OB5 the session is left bound to %', current_setting('app.tenant_id', true);
  END IF;
END $$;
\echo PASS OB5 apply creates the tenant, books, periods, approved products, till limits, holidays, the default language and a run record; never twice; record immutable

-- ---------- OB6 the new tenant is isolated, and the application cannot onboard ----------
-- (the application role sees even tenancy.tenant only for its bound tenant, so look the id up here)
SELECT set_config('test.onboarded_tenant', tenant_id::text, false) FROM tenancy.tenant WHERE code = 'TEST-MAVUNO' \gset
SET ROLE mfi_app;
DO $$
DECLARE t uuid := current_setting('test.onboarded_tenant')::uuid;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  IF (SELECT count(*) FROM tenancy.tenant) <> 1 THEN RAISE EXCEPTION 'TEST FAILED OB6 the tenant row is not visible to itself'; END IF;
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', true);
  IF EXISTS (SELECT 1 FROM ledger.gl_account WHERE tenant_id = t) THEN RAISE EXCEPTION 'TEST FAILED OB6 another tenant sees the accounts'; END IF;
  PERFORM set_config('app.tenant_id', t::text, true);
  IF (SELECT count(*) FROM ledger.gl_account) <> 29 THEN RAISE EXCEPTION 'TEST FAILED OB6 the tenant does not see its 29 accounts'; END IF;
  BEGIN
    PERFORM onboarding.validate('{}'::jsonb);
    RAISE EXCEPTION 'TEST FAILED OB6 the application role can run onboarding';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;
\echo PASS OB6 the books of the onboarded tenant are visible only to it, and the application role cannot onboard
