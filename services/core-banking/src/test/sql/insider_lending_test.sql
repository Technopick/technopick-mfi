-- =============================================================================
-- Tests for V74__insider_lending_controls.sql, run as mfi_app (TEST-ONLY tenant A, a member made here and product
-- version cccccccc-...-01). Everything is rolled back at the end.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
DO $$
DECLARE
  base uuid; m uuid := gen_random_uuid(); num varchar; prod varchar; d date; n int;
  pv uuid := 'cccccccc-0000-0000-0000-000000000001';
  app1 uuid := gen_random_uuid(); loan1 uuid := gen_random_uuid();
  r record;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000a1', true);
  SELECT current_date_ INTO d FROM tenancy.business_date;
  SELECT product_code INTO prod FROM lending.loan_product_version WHERE version_id = pv;
  SELECT customer_id INTO base FROM customer.customer WHERE status = 'ACTIVE' ORDER BY customer_number LIMIT 1;
  INSERT INTO customer.customer (tenant_id, customer_id, customer_number, idempotency_key, first_name, last_name, date_of_birth,
      id_type, id_number, msisdn, branch_code, consent_version, consent_at, created_by)
  SELECT tenancy.current_tenant(), m, customer.next_customer_number(2026), 'il-member', 'Insider', 'Staff', date '1988-01-01',
      'NATIONAL_ID', '39997001', '254799997001', c.branch_code, 'DPA-2026-01', now(), 'il:officer'
    FROM customer.customer c WHERE c.customer_id = base;
  UPDATE customer.customer SET status = 'ACTIVE', verified_by = 'il:manager', verification_note = 'Insider lending test, TEST ONLY'
   WHERE customer_id = m;
  SELECT customer_number INTO num FROM customer.customer WHERE customer_id = m;

  -- IL1: the sign-in has the user: form and is fixed once recorded
  BEGIN
    INSERT INTO membership.insider (tenant_id, insider_id, customer_id, category, position, reason, from_date, recorded_by, staff_login)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), m, 'EMPLOYEE', 'Credit officer', 'Employed TEST-ONLY', d, 'user:fin-il', 'emp-81');
    RAISE EXCEPTION 'TEST FAILED IL1a: sign-in without user:';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO membership.insider (tenant_id, insider_id, customer_id, category, position, reason, from_date, recorded_by, staff_login)
  VALUES (tenancy.current_tenant(), gen_random_uuid(), m, 'EMPLOYEE', 'Credit officer', 'Employed TEST-ONLY', d, 'user:fin-il', 'user:emp-81');
  BEGIN
    UPDATE membership.insider SET staff_login = 'user:someone-else' WHERE customer_id = m;
    RAISE EXCEPTION 'TEST FAILED IL1b: sign-in changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_FINAL%' THEN RAISE; END IF;
  END;

  -- IL4: a pending insider already cannot submit their own application
  BEGIN
    INSERT INTO lending.loan_application (tenant_id, application_id, idempotency_key, customer_ref, customer_id, product_version_id,
        branch_code, currency, principal, term_months, first_due_date, purpose, submitted_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'il-own', num, m, pv, 'NBO01', 'KES', 5000, 3, d + 30, 'School fees', 'user:emp-81');
    RAISE EXCEPTION 'TEST FAILED IL4a: insider submitted own application';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_OWN_LOAN%' THEN RAISE; END IF;
  END;

  -- IL2: access changes only with a reason and a kept history
  BEGIN
    UPDATE lending.loan_product SET open_to_all_members = false WHERE product_code = prod;
    RAISE EXCEPTION 'TEST FAILED IL2a: access changed without history';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'PRODUCT_ACCESS_HISTORY%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM lending.set_product_access(prod, false, 'no', 'user:fin-il');
    RAISE EXCEPTION 'TEST FAILED IL2b: no reason';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'PRODUCT_ACCESS_REASON%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM lending.set_product_access('NO-SUCH', false, 'Staff product only', 'user:fin-il');
    RAISE EXCEPTION 'TEST FAILED IL2c: unknown product';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'PRODUCT_NOT_FOUND%' THEN RAISE; END IF;
  END;
  PERFORM lending.set_product_access(prod, false, 'Staff product only (TEST-ONLY)', 'user:fin-il');

  -- IL3: an insider may not borrow on a product not open to all members
  BEGIN
    INSERT INTO lending.loan_application (tenant_id, application_id, idempotency_key, customer_ref, customer_id, product_version_id,
        branch_code, currency, principal, term_months, first_due_date, purpose, submitted_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'il-terms', num, m, pv, 'NBO01', 'KES', 5000, 3, d + 30, 'School fees', 'user:officer');
    RAISE EXCEPTION 'TEST FAILED IL3a: insider on a restricted product';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_TERMS%' THEN RAISE; END IF;
  END;
  PERFORM lending.set_product_access(prod, true, 'Open to all members again (TEST-ONLY)', 'user:fin-il');
  INSERT INTO lending.loan_application (tenant_id, application_id, idempotency_key, customer_ref, customer_id, product_version_id,
      branch_code, currency, principal, term_months, first_due_date, purpose, submitted_by)
  VALUES (tenancy.current_tenant(), app1, 'il-ok', num, m, pv, 'NBO01', 'KES', 5000, 3, d + 30, 'School fees', 'user:officer');

  -- IL4: nor approve it; IL3 again at approval
  INSERT INTO lending.loan (tenant_id, loan_id, loan_number, customer_ref, customer_id, product_version_id, branch_code, currency,
                            principal, term_months, created_by, approved_by)
  VALUES (tenancy.current_tenant(), loan1, 'LN-IL-1', num, m, pv, 'NBO01', 'KES', 5000, 3, 'user:officer', 'user:emp-81');
  BEGIN
    UPDATE lending.loan_application SET status = 'APPROVED', decided_by = 'user:emp-81', loan_id = loan1 WHERE application_id = app1;
    RAISE EXCEPTION 'TEST FAILED IL4b: insider approved own application';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_OWN_LOAN%' THEN RAISE; END IF;
  END;
  PERFORM lending.set_product_access(prod, false, 'Restricted after submission (TEST-ONLY)', 'user:fin-il');
  BEGIN
    UPDATE lending.loan_application SET status = 'APPROVED', decided_by = 'user:emp-81', loan_id = loan1 WHERE application_id = app1;
    RAISE EXCEPTION 'TEST FAILED IL3b: approved on a restricted product';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_TERMS%' THEN RAISE; END IF;
  END;
  PERFORM lending.set_product_access(prod, true, 'Open to all members again (TEST-ONLY)', 'user:fin-il');
  -- a declined application is not a loan: no insider rule applies
  UPDATE lending.loan_application SET status = 'DECLINED', decided_by = 'user:manager', decision_reason = 'TEST-ONLY'
   WHERE application_id = app1;

  SELECT count(*) INTO n FROM lending.loan_product_access_change WHERE product_code = prod;
  IF n <> 4 THEN RAISE EXCEPTION 'TEST FAILED IL2d: % history rows', n; END IF;
  BEGIN
    DELETE FROM lending.loan_product_access_change WHERE product_code = prod;
    RAISE EXCEPTION 'TEST FAILED IL2e: history deleted';
  EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
    IF SQLSTATE = 'P0001' AND SQLERRM NOT LIKE 'PRODUCT_ACCESS_HISTORY%' THEN RAISE; END IF;
  END;

  -- IL5: the report lists confirmed insiders only; the pending one is not yet in it, and no insider has a bad loan
  IF EXISTS (SELECT 1 FROM membership.insider_lending(tenancy.current_tenant(), d - 1) WHERE customer_id = m) THEN
    RAISE EXCEPTION 'TEST FAILED IL5a: a pending insider is reported';
  END IF;
  UPDATE membership.insider SET status = 'ACTIVE', decided_by = 'user:sup-il' WHERE customer_id = m;
  SELECT * INTO r FROM membership.insider_lending(tenancy.current_tenant(), d) WHERE customer_id = m;
  IF r.customer_number IS DISTINCT FROM num OR r.category <> 'EMPLOYEE' OR r.staff_login <> 'user:emp-81' OR r.loan_number IS NOT NULL THEN
    RAISE EXCEPTION 'TEST FAILED IL5b: report row %', r;
  END IF;
  IF membership.insiders_with_npl(tenancy.current_tenant()) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED IL5c: insiders with a non-performing loan';
  END IF;
  RAISE NOTICE 'insider_lending_test: IL1-IL5 passed';
END $$;
ROLLBACK;

-- IL5: the health snapshot carries the figure for every tenant
DO $$
DECLARE n int;
BEGIN
  SELECT count(*) INTO n FROM ops.health_snapshot() WHERE metric = 'insiders_with_npl';
  IF n = 0 OR n <> (SELECT count(DISTINCT tenant_code) FROM ops.health_snapshot()) THEN
    RAISE EXCEPTION 'TEST FAILED IL5d: % insider figures', n;
  END IF;
END $$;
