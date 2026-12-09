-- =============================================================================
-- Tests for V44__opening_balance_migration.sql, run by the administrator after onboarding_test.sql
-- (which onboards TEST-MAVUNO). The runner has called migration.prepare(), loaded the four CSV files of
-- infrastructure/migration/example-TEST-ONLY into this session, and set -v manifest. TEST-ONLY.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
CREATE TEMP TABLE mf AS SELECT :'manifest'::jsonb AS m;

-- finance sets up share capital in the app before migrating (done here directly, TEST-ONLY)
SELECT set_config('app.tenant_id', tenant_id::text, false) FROM tenancy.tenant WHERE code = 'TEST-MAVUNO' \g /dev/null
INSERT INTO shares.share_settings (tenant_id, par_value, minimum_holding, gl_share_capital, gl_dividend_source, gl_dividends_payable,
       gl_dividend_tax, dividend_tax_rate, updated_by)
SELECT tenancy.current_tenant(), 100, 1000, '3100-SHARE-CAPITAL', '3300-RETAINED-EARNINGS', '2410-DIVIDENDS-PAYABLE', '2420-WHT-DIVIDENDS', 5,
       'user:finance (TEST)';
SELECT set_config('app.tenant_id', '', false) \g /dev/null

-- ---------- MG1 the example: no errors, two warnings ----------
DO $$
DECLARE m jsonb := (SELECT mf.m FROM mf);
BEGIN
  IF EXISTS (SELECT 1 FROM migration.validate(m) WHERE severity = 'ERROR') THEN
    RAISE EXCEPTION 'TEST FAILED MG1 %', (SELECT string_agg(item || ': ' || message, '; ') FROM migration.validate(m) WHERE severity = 'ERROR');
  END IF;
  IF (SELECT count(*) FROM migration.validate(m) WHERE severity = 'WARNING') <> 2 THEN
    RAISE EXCEPTION 'TEST FAILED MG1 warnings %', (SELECT string_agg(message, '; ') FROM migration.validate(m));
  END IF;
END $$;
\echo PASS MG1 the TEST-ONLY files validate with their two expected warnings

-- ---------- MG2 damaged files: every problem at once (changes rolled back) ----------
DO $$
DECLARE
  m jsonb := jsonb_set((SELECT mf.m FROM mf), '{reviewed_by}', (SELECT mf.m->'prepared_by' FROM mf));
  msgs text;
  e text;
  expected text[] := ARRAY[
    'the reviewer must be a different person from the preparer',
    'members.csv line 2: phone 0812000001 is not a Kenyan mobile number',
    'members.csv line 3: under 18',
    'NATIONAL_ID 21000003 belongs to 2 members',
    'savings.csv line 2: member M999 is not in members.csv',
    'member M006 is not KYC-verified',
    'negative balance on a product without overdraft',
    'shares.csv line 5: amount 1050 is not a whole number of shares of 100',
    'debits and credits differ by 1.00',
    'branch HQ01 is out by 501.00',
    'till cash; count the tills into the vault',
    'savings in 2110-SAVINGS-CONTROL branch NKR01: accounts total',
    'share capital 3100-SHARE-CAPITAL branch HQ01: holdings of members of the branch total 8050',
    'balance 1,250.50 is not an amount'];
BEGIN
  BEGIN
    UPDATE pg_temp.mig_member SET phone = '0812000001' WHERE legacy_number = 'M001';
    UPDATE pg_temp.mig_member SET date_of_birth = '2015-01-01' WHERE legacy_number = 'M002';
    UPDATE pg_temp.mig_member SET id_number = '21000003' WHERE legacy_number = 'M004';
    UPDATE pg_temp.mig_savings SET legacy_member = 'M999' WHERE legacy_account = 'A-1001';
    UPDATE pg_temp.mig_savings SET legacy_member = 'M006' WHERE legacy_account = 'A-1005';
    UPDATE pg_temp.mig_savings SET balance = '-50.00' WHERE legacy_account = 'A-1004';
    UPDATE pg_temp.mig_savings SET balance = '1,250.50' WHERE legacy_account = 'A-1002';
    UPDATE pg_temp.mig_share SET amount = '1050' WHERE legacy_member = 'M005';
    UPDATE pg_temp.mig_tb SET credit = '57348.25' WHERE account_code = '3300-RETAINED-EARNINGS';
    INSERT INTO pg_temp.mig_tb (account_code, branch, debit, credit) VALUES ('1001-TILL-HQ01-01', 'HQ01', '500.00', NULL),
                                                                          ('1300-BANK', 'NKR01', NULL, '500.00');
    SELECT string_agg(item || ': ' || message, E'\n') INTO msgs FROM migration.validate(m) WHERE severity = 'ERROR';
    RAISE EXCEPTION USING ERRCODE = 'TT001';
  EXCEPTION WHEN SQLSTATE 'TT001' THEN NULL;  -- every change above is rolled back
  END;
  FOREACH e IN ARRAY expected LOOP
    IF msgs IS NULL OR position(e IN msgs) = 0 THEN RAISE EXCEPTION 'TEST FAILED MG2 missing "%" in:%', e, E'\n' || coalesce(msgs, '(none)'); END IF;
  END LOOP;
  BEGIN
    PERFORM migration.apply(m, repeat('a', 64), 'admin', false);
    RAISE EXCEPTION 'TEST FAILED MG2 applied with errors';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MIGRATION_INVALID%' THEN RAISE; END IF;
  END;
  IF (SELECT count(*) FROM pg_temp.mig_member WHERE phone = '0712000001') <> 1 THEN RAISE EXCEPTION 'TEST FAILED MG2 changes not rolled back'; END IF;
END $$;
\echo PASS MG2 files damaged fourteen ways report every problem together; nothing is applied

-- ---------- MG3 dry run: everything made and proved, nothing kept ----------
DO $$
DECLARE
  s jsonb;
  t uuid := (SELECT tenant_id FROM tenancy.tenant WHERE code = 'TEST-MAVUNO');
BEGIN
  s := migration.apply((SELECT mf.m FROM mf), NULL, 'admin (TEST)', true);
  IF (s->>'members')::int <> 6 OR (s->>'savings_total')::numeric <> 109650.75 OR (s->>'shares_total')::numeric <> 18000
     OR (s->>'entries')::int <> 13 OR NOT (s->>'trial_balance_agrees')::boolean THEN
    RAISE EXCEPTION 'TEST FAILED MG3 %', s;
  END IF;
  PERFORM set_config('app.tenant_id', t::text, true);
  -- the administrator is not subject to row security, so every check names the tenant
  IF EXISTS (SELECT 1 FROM customer.customer WHERE tenant_id = t) OR EXISTS (SELECT 1 FROM ledger.journal_entry WHERE tenant_id = t)
     OR EXISTS (SELECT 1 FROM migration.clearing WHERE tenant_id = t) OR EXISTS (SELECT 1 FROM shares.share_transaction WHERE tenant_id = t) THEN
    RAISE EXCEPTION 'TEST FAILED MG3 the dry run left rows';
  END IF;
END $$;
\echo PASS MG3 a dry run creates and proves everything, then leaves nothing

-- ---------- MG4 apply: members, accounts, balances, holdings, proofs, record ----------
DO $$
DECLARE
  s jsonb;
  t uuid := (SELECT tenant_id FROM tenancy.tenant WHERE code = 'TEST-MAVUNO');
BEGIN
  s := migration.apply((SELECT mf.m FROM mf), repeat('c', 64), 'admin (TEST)', false);
  PERFORM set_config('app.tenant_id', t::text, true);
  IF (SELECT count(*) FROM customer.customer WHERE tenant_id = t AND status = 'ACTIVE' AND verified_by = 'migration:Finance manager (TEST)'
        AND created_by = 'migration:Migration analyst (TEST)' AND verification_note LIKE 'Verified in LegacySacco 4.2 (TEST)%') <> 5
     OR (SELECT count(*) FROM customer.customer WHERE tenant_id = t AND status = 'PENDING_VERIFICATION') <> 1
     OR (SELECT msisdn FROM customer.customer c JOIN migration.member_map mm USING (tenant_id, customer_id) WHERE mm.tenant_id = t AND mm.legacy_number = 'M004') <> '254112000004'
     OR (SELECT b.ledger_balance FROM migration.account_map am JOIN savings.account_balance b USING (tenant_id, account_id)
          WHERE am.tenant_id = t AND am.legacy_account = 'A-1002') <> 1250.50
     OR (SELECT status FROM migration.account_map am JOIN savings.deposit_account a USING (tenant_id, account_id) WHERE am.tenant_id = t AND am.legacy_account = 'A-1004') <> 'DORMANT'
     OR (SELECT shares.holding(t, customer_id, NULL) FROM migration.member_map WHERE tenant_id = t AND legacy_number = 'M003') <> 10000
     OR (SELECT count(*) FROM shares.share_transaction WHERE tenant_id = t AND kind = 'OPENING') <> 4
     OR (SELECT count(*) FROM migration.member_map WHERE tenant_id = t) <> 6 OR (SELECT count(*) FROM migration.account_map WHERE tenant_id = t) <> 5
     OR (SELECT count(*) FROM migration.run WHERE tenant_id = t AND files_sha256 = repeat('c', 64)) <> 1 THEN
    RAISE EXCEPTION 'TEST FAILED MG4 % / %', s, (SELECT string_agg(customer_number || ' ' || status, ', ') FROM customer.customer WHERE tenant_id = t);
  END IF;
  -- the clearing account is zero in every branch; savings control equals the accounts; share capital equals the register
  IF EXISTS (SELECT 1 FROM ledger.journal_line WHERE tenant_id = t AND account_code = '3900-OPENING-BALANCES' GROUP BY branch_code
              HAVING sum(CASE side WHEN 'D' THEN amount ELSE -amount END) <> 0)
     OR (SELECT -sum(CASE side WHEN 'D' THEN amount ELSE -amount END) FROM ledger.journal_line WHERE tenant_id = t AND account_code = '2110-SAVINGS-CONTROL')
        <> (SELECT sum(ledger_balance) FROM savings.account_balance WHERE tenant_id = t)
     OR (SELECT -sum(CASE side WHEN 'D' THEN amount ELSE -amount END) FROM ledger.journal_line WHERE tenant_id = t AND account_code = '3100-SHARE-CAPITAL')
        <> (SELECT sum(amount) FROM shares.share_transaction WHERE tenant_id = t) THEN
    RAISE EXCEPTION 'TEST FAILED MG4 books do not agree';
  END IF;
  BEGIN
    PERFORM migration.apply((SELECT mf.m FROM mf), repeat('c', 64), 'admin (TEST)', false);
    RAISE EXCEPTION 'TEST FAILED MG4 applied twice';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%already has members%' OR SQLERRM NOT LIKE '%already been migrated%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM migration.member_map WHERE tenant_id = t AND legacy_number = 'M001';
    RAISE EXCEPTION 'TEST FAILED MG4 a number map row was deleted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MIGRATION_IMMUTABLE%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS MG4 apply brings members, accounts, balances and holdings; the clearing account is zero in each branch; once only; records immutable

-- ---------- MG5 after the migration: the clearing account takes no other posting ----------
DO $$
DECLARE
  t uuid := (SELECT tenant_id FROM tenancy.tenant WHERE code = 'TEST-MAVUNO');
  e uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  IF NOT ledger.is_control_account(t, '3900-OPENING-BALANCES') THEN RAISE EXCEPTION 'TEST FAILED MG5 not a control account'; END IF;
  BEGIN
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'test:mg5', date '2027-01-04', 'MANUAL', 'test', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '3900-OPENING-BALANCES', 'D', 100, 'KES', 'HQ01'), (t, e, 2, '1300-BANK', 'C', 100, 'KES', 'HQ01');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED MG5 a manual entry posted to the clearing account';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MIGRATION_CLEARING_DIRECT_POSTING%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS MG5 after the migration nothing else can post to the opening balance clearing account

-- ---------- MG6 the application role sees the number maps of its own tenant only, and cannot migrate ----------
SELECT set_config('test.migrated_tenant', tenant_id::text, false) FROM tenancy.tenant WHERE code = 'TEST-MAVUNO' \g /dev/null
SET ROLE mfi_app;
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', true);
  IF EXISTS (SELECT 1 FROM migration.member_map) THEN RAISE EXCEPTION 'TEST FAILED MG6 another tenant sees the map'; END IF;
  PERFORM set_config('app.tenant_id', current_setting('test.migrated_tenant'), true);
  IF (SELECT count(*) FROM migration.member_map) <> 6 THEN RAISE EXCEPTION 'TEST FAILED MG6 the tenant does not see its map'; END IF;
  BEGIN
    PERFORM migration.apply('{}'::jsonb, NULL, 'app', true);
    RAISE EXCEPTION 'TEST FAILED MG6 the application role can migrate';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;
\echo PASS MG6 the number maps are visible only to their tenant, and the application role cannot migrate
