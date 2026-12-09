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
    UPDATE pg_temp.mig_tb SET credit = '97951.25' WHERE account_code = '3300-RETAINED-EARNINGS' AND branch = 'HQ01';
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

-- ---------- MG2L damaged loan files: every problem at once (changes rolled back) ----------
DO $$
DECLARE
  m jsonb := (SELECT mf.m FROM mf);
  msgs text;
  e text;
  expected text[] := ARRAY[
    'interest_accrued 400.00 is more than this system accrues on the instalment by the cut-over date (333.68',
    'interest_paid 10.00 is more than interest_accrued 0',
    'loan L-502: the instalments'' principal totals 5999.00 but the loan''s principal is 6000.00',
    'loan L-503: instalments must be numbered 1 to 6 without gaps',
    'loan L-501 instalment 8: due 2027-02-10, which is not after 2027-02-15',
    'a member cannot guarantee their own loan',
    'savings account A-1005 holds 3400.25 but guarantees on it total 5000.00',
    'member M006 is not KYC-verified; a borrower must be verified',
    'product NOPE is not an approved loan product of the tenant',
    'unpaid loan fees are not migrated',
    'loan L-510 is fully repaid; repaid loans stay in the old system',
    '1210-INTEREST-RECEIVABLE branch HQ01: the loan files give',
    'a penalty on an instalment not yet overdue at the cut-over date'];
BEGIN
  BEGIN
    UPDATE pg_temp.mig_installment SET interest_accrued = '400.00' WHERE legacy_loan = 'L-501' AND installment_no = '6';
    UPDATE pg_temp.mig_installment SET interest_paid = '10.00' WHERE legacy_loan = 'L-501' AND installment_no = '7';
    UPDATE pg_temp.mig_installment SET due_date = '2027-02-10' WHERE legacy_loan = 'L-501' AND installment_no = '8';
    UPDATE pg_temp.mig_installment SET penalty_charged = '50' WHERE legacy_loan = 'L-501' AND installment_no = '9';
    UPDATE pg_temp.mig_installment SET principal = '999.00' WHERE legacy_loan = 'L-502' AND installment_no = '6';
    UPDATE pg_temp.mig_installment SET installment_no = '7' WHERE legacy_loan = 'L-503' AND installment_no = '4';
    UPDATE pg_temp.mig_loan SET product = 'NOPE' WHERE legacy_loan = 'L-503';
    UPDATE pg_temp.mig_guarantor SET amount = '5000.00' WHERE legacy_loan = 'L-501';
    INSERT INTO pg_temp.mig_guarantor (legacy_loan, legacy_guarantor, legacy_account, amount, consent_reference)
    VALUES ('L-502', 'M002', 'A-1002', '100.00', 'CONSENT-TEST-X');
    INSERT INTO pg_temp.mig_loan (legacy_loan, legacy_member, product, branch, principal, disbursed_on, credit)
    VALUES ('L-509', 'M006', 'DHARURA', 'HQ01', '1000.00', '2026-12-01', ''), ('L-510', 'M005', 'DHARURA', 'HQ01', '1000.00', '2026-11-01', '');
    INSERT INTO pg_temp.mig_installment (legacy_loan, installment_no, due_date, principal, interest, principal_paid, interest_paid,
           interest_accrued, penalty_charged, penalty_paid)
    VALUES ('L-509', '1', '2027-02-01', '1000.00', '10.00', '', '', '', '', ''),
           ('L-510', '1', '2026-12-01', '1000.00', '10.00', '1000.00', '10.00', '10.00', '', '');
    INSERT INTO pg_temp.mig_tb (account_code, branch, debit, credit) VALUES ('1220-FEE-RECEIVABLE', 'HQ01', '50.00', NULL);
    SELECT string_agg(item || ': ' || message, E'\n') INTO msgs FROM migration.validate(m) WHERE severity = 'ERROR';
    RAISE EXCEPTION USING ERRCODE = 'TT001';
  EXCEPTION WHEN SQLSTATE 'TT001' THEN NULL;  -- every change above is rolled back
  END;
  FOREACH e IN ARRAY expected LOOP
    IF msgs IS NULL OR position(e IN msgs) = 0 THEN RAISE EXCEPTION 'TEST FAILED MG2L missing "%" in:%', e, E'\n' || coalesce(msgs, '(none)'); END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_temp.mig_loan) <> 3 THEN RAISE EXCEPTION 'TEST FAILED MG2L changes not rolled back'; END IF;
END $$;
\echo PASS MG2L loan files damaged thirteen ways report every problem together

-- ---------- MG3 dry run: everything made and proved, nothing kept ----------
DO $$
DECLARE
  s jsonb;
  t uuid := (SELECT tenant_id FROM tenancy.tenant WHERE code = 'TEST-MAVUNO');
BEGIN
  s := migration.apply((SELECT mf.m FROM mf), NULL, 'admin (TEST)', true);
  IF (s->>'members')::int <> 6 OR (s->>'savings_total')::numeric <> 109650.75 OR (s->>'shares_total')::numeric <> 18000
     OR (s->>'entries')::int <> 24 OR (s->>'loans')::int <> 3 OR (s->>'loans_principal_outstanding')::numeric <> 63479.69
     OR (s->>'guarantees')::int <> 2 OR NOT (s->>'trial_balance_agrees')::boolean THEN
    RAISE EXCEPTION 'TEST FAILED MG3 %', s;
  END IF;
  PERFORM set_config('app.tenant_id', t::text, true);
  -- the administrator is not subject to row security, so every check names the tenant
  IF EXISTS (SELECT 1 FROM customer.customer WHERE tenant_id = t) OR EXISTS (SELECT 1 FROM ledger.journal_entry WHERE tenant_id = t)
     OR EXISTS (SELECT 1 FROM migration.clearing WHERE tenant_id = t) OR EXISTS (SELECT 1 FROM shares.share_transaction WHERE tenant_id = t)
     OR EXISTS (SELECT 1 FROM lending.loan WHERE tenant_id = t) OR EXISTS (SELECT 1 FROM savings.account_hold WHERE tenant_id = t) THEN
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

-- ---------- MG7 the loans as applied ----------
DO $$
DECLARE
  t uuid := (SELECT tenant_id FROM tenancy.tenant WHERE code = 'TEST-MAVUNO');
  bad text;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  SELECT string_agg(x.problem, '; ') INTO bad FROM (
    SELECT 'loan numbers ' || string_agg(legacy_loan || '=' || loan_number, ',' ORDER BY legacy_loan) AS problem FROM migration.loan_map
     WHERE tenant_id = t HAVING string_agg(legacy_loan || '=' || loan_number, ',' ORDER BY legacy_loan)
                                <> 'L-501=LN27-0000001,L-502=LN27-0000002,L-503=LN27-0000003'
    UNION ALL SELECT 'loan ' || l.loan_number || ' ' || l.status || ' outstanding ' || lending.loan_principal_outstanding(t, l.loan_id)
      FROM lending.loan l JOIN migration.loan_map mm USING (tenant_id, loan_id)
     WHERE l.tenant_id = t AND (l.status <> 'ACTIVE' OR lending.loan_principal_outstanding(t, l.loan_id)
           <> CASE mm.legacy_loan WHEN 'L-501' THEN 36295.45 WHEN 'L-502' THEN 4000.00 ELSE 23184.24 END)
    UNION ALL SELECT 'disbursed_on' FROM migration.loan_map WHERE tenant_id = t AND legacy_loan = 'L-501' AND disbursed_on <> date '2026-07-15'
    UNION ALL SELECT 'application ' || a.status || ' ' || a.submitted_by || ' ' || a.decided_by FROM lending.loan_application a
     WHERE a.tenant_id = t AND (a.status <> 'APPROVED' OR a.submitted_by <> 'migration:Migration analyst (TEST)'
           OR a.decided_by <> 'migration:Finance manager (TEST)' OR a.loan_id IS NULL)
    UNION ALL SELECT 'guarantees ' || count(*) FROM lending.loan_guarantee g JOIN savings.account_hold h ON h.tenant_id = g.tenant_id AND h.hold_id = g.hold_id
     WHERE g.tenant_id = t AND g.status = 'PLEDGED' AND h.status = 'ACTIVE' AND h.kind = 'EARMARK' HAVING count(*) <> 2
    UNION ALL SELECT 'opening accruals ' || sum(amount) FROM lending.loan_accrual WHERE tenant_id = t AND business_date = date '2027-01-03'
     HAVING sum(amount) <> 4133.13 + 243.87 + 1063.46 OR sum(amount - recognized_earlier) <> sum(amount)
    UNION ALL SELECT 'opening penalty' WHERE NOT EXISTS (SELECT 1 FROM lending.penalty_charge WHERE tenant_id = t AND amount = 200
           AND installment_no = 2 AND business_date = date '2027-01-03')
    UNION ALL SELECT 'repayments ' || count(*) FROM lending.repayment WHERE tenant_id = t AND channel = 'MIGRATION' HAVING count(*) <> 3
    UNION ALL SELECT 'credit ' || lending.loan_credit(t, l.loan_id) FROM lending.loan l JOIN migration.loan_map mm USING (tenant_id, loan_id)
     WHERE l.tenant_id = t AND mm.legacy_loan = 'L-501' AND lending.loan_credit(t, l.loan_id) <> 150
    UNION ALL SELECT 'interest receivable ' || lending.loan_interest_receivable(t, l.loan_id) FROM lending.loan l JOIN migration.loan_map mm USING (tenant_id, loan_id)
     WHERE l.tenant_id = t AND mm.legacy_loan = 'L-502' AND lending.loan_interest_receivable(t, l.loan_id) <> 123.87
    UNION ALL SELECT 'penalty unpaid ' || lending.loan_penalty_unpaid(t, l.loan_id) FROM lending.loan l JOIN migration.loan_map mm USING (tenant_id, loan_id)
     WHERE l.tenant_id = t AND mm.legacy_loan = 'L-503' AND lending.loan_penalty_unpaid(t, l.loan_id) <> 200
    UNION ALL SELECT 'ledger ' || account_code || '/' || branch_code || ' ' || net FROM (
        SELECT account_code, branch_code, sum(CASE side WHEN 'D' THEN amount ELSE -amount END) AS net FROM ledger.journal_line
         WHERE tenant_id = t AND account_code IN ('1200-LOANS-PRINCIPAL', '1210-INTEREST-RECEIVABLE', '1230-PENALTY-RECEIVABLE', '2400-LOAN-OVERPAYMENTS')
         GROUP BY 1, 2) x
     WHERE net <> CASE account_code || '/' || branch_code WHEN '1200-LOANS-PRINCIPAL/HQ01' THEN 40295.45 WHEN '1200-LOANS-PRINCIPAL/NKR01' THEN 23184.24
                   WHEN '1210-INTEREST-RECEIVABLE/HQ01' THEN 457.55 WHEN '1210-INTEREST-RECEIVABLE/NKR01' THEN 235.70
                   WHEN '1230-PENALTY-RECEIVABLE/NKR01' THEN 200.00 WHEN '2400-LOAN-OVERPAYMENTS/HQ01' THEN -150.00 ELSE 0 END
    UNION ALL SELECT 'available A-1005 ' || b.available_balance FROM migration.account_map am JOIN savings.account_balance b USING (tenant_id, account_id)
     WHERE am.tenant_id = t AND am.legacy_account = 'A-1005' AND b.available_balance <> 400.25) x;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'TEST FAILED MG7 %', bad; END IF;
  BEGIN
    DELETE FROM migration.loan_map WHERE tenant_id = t;
    RAISE EXCEPTION 'TEST FAILED MG7 a loan map row was deleted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MIGRATION_IMMUTABLE%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS MG7 loans arrive active with schedules, accruals and penalties to the cut-over, repayments, credit and guarantees; books agree

-- ---------- MG8 once the run is recorded the opening rules are closed again ----------
DO $$
DECLARE
  t uuid := (SELECT tenant_id FROM tenancy.tenant WHERE code = 'TEST-MAVUNO');
  ln uuid;
  e uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  SELECT loan_id INTO ln FROM migration.loan_map WHERE tenant_id = t AND legacy_loan = 'L-501';
  IF migration.in_progress(t) THEN RAISE EXCEPTION 'TEST FAILED MG8 still in progress'; END IF;
  BEGIN  -- a migration-looking penalty after the run
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'migration:loan:' || ln || ':PENALTY:9', date '2027-01-04', 'MIGRATION', 'test', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '1230-PENALTY-RECEIVABLE', 'D', 50, 'KES', 'HQ01'), (t, e, 2, '1300-BANK', 'C', 50, 'KES', 'HQ01');
    INSERT INTO lending.penalty_charge (tenant_id, loan_id, installment_no, business_date, amount, entry_id)
    VALUES (t, ln, 9, date '2027-01-03', 50, e);
    RAISE EXCEPTION 'TEST FAILED MG8 an opening penalty was accepted after the run';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'EOD_WRONG_DATE%' THEN RAISE; END IF;
  END;
  BEGIN  -- a migration-keyed entry to the clearing account after the run
    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    VALUES (t, e, 'migration:late', date '2027-01-04', 'MIGRATION', 'test', 'test');
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
      (t, e, 1, '3900-OPENING-BALANCES', 'D', 50, 'KES', 'HQ01'), (t, e, 2, '1300-BANK', 'C', 50, 'KES', 'HQ01');
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE EXCEPTION 'TEST FAILED MG8 a migration entry posted to the clearing account after the run';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'MIGRATION_CLEARING_DIRECT_POSTING%' THEN RAISE; END IF;
  END;
  BEGIN  -- new lending is within the product's limits again
    INSERT INTO lending.loan (tenant_id, loan_id, loan_number, customer_ref, customer_id, product_version_id, branch_code, currency,
           principal, term_months, created_by, approved_by)
    SELECT t, gen_random_uuid(), 'LN27-9999999', c.customer_number, c.customer_id, l.product_version_id, 'HQ01', 'KES', 1, 1, 'a', 'b'
      FROM lending.loan l JOIN customer.customer c USING (tenant_id, customer_id) WHERE l.tenant_id = t AND l.loan_id = ln;
    RAISE EXCEPTION 'TEST FAILED MG8 a loan outside the product limits was made after the run';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'LENDING_OUTSIDE_PRODUCT_LIMITS%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS MG8 after the run, opening records, clearing postings and loans outside product limits are refused again

-- ---------- MG6 the application role sees the number maps of its own tenant only, and cannot migrate ----------
SELECT set_config('test.migrated_tenant', tenant_id::text, false) FROM tenancy.tenant WHERE code = 'TEST-MAVUNO' \g /dev/null
SET ROLE mfi_app;
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', true);
  IF EXISTS (SELECT 1 FROM migration.member_map) THEN RAISE EXCEPTION 'TEST FAILED MG6 another tenant sees the map'; END IF;
  PERFORM set_config('app.tenant_id', current_setting('test.migrated_tenant'), true);
  IF (SELECT count(*) FROM migration.member_map) <> 6 THEN RAISE EXCEPTION 'TEST FAILED MG6 the tenant does not see its map'; END IF;
  IF (SELECT count(*) FROM migration.loan_map) <> 3 THEN RAISE EXCEPTION 'TEST FAILED MG6 the tenant does not see its loan map'; END IF;
  BEGIN
    PERFORM migration.apply('{}'::jsonb, NULL, 'app', true);
    RAISE EXCEPTION 'TEST FAILED MG6 the application role can migrate';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;
\echo PASS MG6 the number maps are visible only to their tenant, and the application role cannot migrate
