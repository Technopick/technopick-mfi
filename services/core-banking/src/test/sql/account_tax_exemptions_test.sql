-- =============================================================================
-- Tests for V78__account_tax_exemptions.sql, run as mfi_app on TEST-ONLY tenant A. Rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
DO $$
DECLARE
  t uuid := '00000000-0000-0000-0000-0000000000a1'; today date; cust uuid; other uuid;
  a1 uuid; a2 uuid; foreign_acct uuid; x uuid := gen_random_uuid(); y uuid := gen_random_uuid(); z uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  -- a member with two open accounts and no open exemption (TEST-ONLY fixtures)
  SELECT a.customer_id INTO cust FROM savings.deposit_account a
   WHERE a.status <> 'CLOSED' AND a.customer_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM savings.tax_exemption e WHERE e.customer_id = a.customer_id AND e.status IN ('PENDING', 'ACTIVE'))
   GROUP BY a.customer_id HAVING count(*) >= 2 ORDER BY a.customer_id LIMIT 1;
  IF cust IS NULL THEN
    -- give a member a second account from the first one's product, branch and control account
    SELECT a.customer_id INTO cust FROM savings.deposit_account a
     WHERE a.status <> 'CLOSED' AND a.customer_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM savings.tax_exemption e WHERE e.customer_id = a.customer_id AND e.status IN ('PENDING', 'ACTIVE'))
     ORDER BY a.customer_id LIMIT 1;
    INSERT INTO savings.deposit_account (tenant_id, account_id, account_number, customer_ref, product_code, currency, branch_code,
                                         gl_control_account, opened_on, customer_id)
    SELECT t, gen_random_uuid(), 'AXTEST-' || left(md5(random()::text), 8), a.customer_ref, a.product_code, a.currency, a.branch_code,
           a.gl_control_account, today, a.customer_id
      FROM savings.deposit_account a WHERE a.customer_id = cust AND a.status <> 'CLOSED' LIMIT 1;
  END IF;
  SELECT account_id INTO a1 FROM savings.deposit_account WHERE customer_id = cust AND status <> 'CLOSED' ORDER BY account_id LIMIT 1;
  SELECT account_id INTO a2 FROM savings.deposit_account WHERE customer_id = cust AND status <> 'CLOSED' AND account_id <> a1
   ORDER BY account_id LIMIT 1;
  SELECT account_id, customer_id INTO foreign_acct, other FROM savings.deposit_account
   WHERE customer_id IS NOT NULL AND customer_id <> cust AND status <> 'CLOSED'
     AND NOT EXISTS (SELECT 1 FROM savings.tax_exemption e WHERE e.customer_id = deposit_account.customer_id AND e.status IN ('PENDING', 'ACTIVE'))
   ORDER BY account_id LIMIT 1;
  IF a2 IS NULL OR foreign_acct IS NULL THEN RAISE EXCEPTION 'TEST FAILED AX0: fixtures'; END IF;

  -- AX1: only the member's own account
  BEGIN
    INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, account_id, certificate_ref, reason, valid_from, requested_by)
    VALUES (t, gen_random_uuid(), cust, foreign_acct, 'KRA-AX-0', 'Pension account exemption (TEST-ONLY)', today, 'user:ax-fin');
    RAISE EXCEPTION 'TEST FAILED AX1a: another member''s account';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TAX_EXEMPTION_ACCOUNT%' THEN RAISE; END IF;
  END;

  -- AX3: an exemption for account 1 leaves account 2 taxed
  INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, account_id, certificate_ref, reason, valid_from, requested_by)
  VALUES (t, x, cust, a1, 'KRA-AX-1', 'Pension account exemption (TEST-ONLY)', today - 5, 'user:ax-fin');
  UPDATE savings.tax_exemption SET status = 'ACTIVE', decided_by = 'user:ax-sup' WHERE exemption_id = x;
  IF savings.tax_rate_for(t, a1, today) <> 0 THEN RAISE EXCEPTION 'TEST FAILED AX3a: exempt account taxed'; END IF;
  IF savings.tax_rate_for(t, a2, today) = 0 AND (SELECT p.withholding_tax_rate FROM savings.deposit_account a
        JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code WHERE a.account_id = a2) > 0 THEN
    RAISE EXCEPTION 'TEST FAILED AX3b: the other account became exempt';
  END IF;

  -- AX1: the account never changes
  BEGIN
    UPDATE savings.tax_exemption SET account_id = a2 WHERE exemption_id = x;
    RAISE EXCEPTION 'TEST FAILED AX1b: account changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TAX_EXEMPTION_FINAL%' THEN RAISE; END IF;
  END;

  -- AX2: a second open exemption for the same account, or a member-wide one, is refused; another account is fine
  BEGIN
    INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, account_id, certificate_ref, reason, valid_from, requested_by)
    VALUES (t, gen_random_uuid(), cust, a1, 'KRA-AX-2', 'Pension account exemption (TEST-ONLY)', today, 'user:ax-fin');
    RAISE EXCEPTION 'TEST FAILED AX2a: two open exemptions for one account';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, certificate_ref, reason, valid_from, requested_by)
    VALUES (t, gen_random_uuid(), cust, 'KRA-AX-3', 'Charity exemption for all (TEST-ONLY)', today, 'user:ax-fin');
    RAISE EXCEPTION 'TEST FAILED AX2b: member-wide over an account exemption';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TAX_EXEMPTION_OVERLAP%' THEN RAISE; END IF;
  END;
  INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, account_id, certificate_ref, reason, valid_from, requested_by)
  VALUES (t, y, cust, a2, 'KRA-AX-4', 'Second account exemption (TEST-ONLY)', today, 'user:ax-fin');

  -- a member-wide exemption excludes account exemptions for that member
  INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, certificate_ref, reason, valid_from, requested_by)
  VALUES (t, z, other, 'KRA-AX-5', 'Charity exemption for all (TEST-ONLY)', today, 'user:ax-fin');
  BEGIN
    INSERT INTO savings.tax_exemption (tenant_id, exemption_id, customer_id, account_id, certificate_ref, reason, valid_from, requested_by)
    VALUES (t, gen_random_uuid(), other, foreign_acct, 'KRA-AX-6', 'Account exemption (TEST-ONLY)', today, 'user:ax-fin');
    RAISE EXCEPTION 'TEST FAILED AX2c: account exemption under a member-wide one';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'TAX_EXEMPTION_OVERLAP%' THEN RAISE; END IF;
  END;
  UPDATE savings.tax_exemption SET status = 'ACTIVE', decided_by = 'user:ax-sup' WHERE exemption_id = z;
  IF savings.tax_rate_for(t, foreign_acct, today) <> 0 THEN RAISE EXCEPTION 'TEST FAILED AX3c: member-wide exemption'; END IF;

  -- AX3: revoked from today, account 1 is taxed again today
  UPDATE savings.tax_exemption SET status = 'REVOKED', revoked_by = 'user:ax-sup', revoked_on = today, revoke_reason = 'Account moved'
   WHERE exemption_id = x;
  IF savings.tax_rate_for(t, a1, today - 1) <> 0 OR savings.tax_rate_for(t, a1, today) = 0 AND (SELECT p.withholding_tax_rate
        FROM savings.deposit_account a JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code
       WHERE a.account_id = a1) > 0 THEN
    RAISE EXCEPTION 'TEST FAILED AX3d: revocation';
  END IF;
END $$;
\echo PASS AX1 AX2 AX3 account tax exemptions: own open account, fixed once asked, no overlap with member-wide, tax per account
ROLLBACK;
