-- =============================================================================
-- Tests for V69__insider_and_off_balance_registers.sql, run as mfi_app (TEST-ONLY tenant D: members td-cust-1 and
-- td-cust-2 from the runner).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

DO $$
DECLARE
  d date;
  c1 uuid;
  c2 uuid;
  i1 uuid := gen_random_uuid();
  i2 uuid := gen_random_uuid();
  i3 uuid := gen_random_uuid();
  o1 uuid := gen_random_uuid();
  o2 uuid := gen_random_uuid();
  r record;
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', false);
  SELECT current_date_ INTO d FROM tenancy.business_date;
  SELECT customer_id INTO c1 FROM customer.customer ORDER BY customer_number LIMIT 1;
  SELECT customer_id INTO c2 FROM customer.customer WHERE customer_id <> c1 ORDER BY customer_number LIMIT 1;

  -- IR1: start PENDING, no later than the business date; decided by someone else; one open entry per member and category
  BEGIN
    INSERT INTO membership.insider (tenant_id, insider_id, customer_id, category, position, reason, from_date, recorded_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), c1, 'DIRECTOR', 'Chair', 'Elected at the AGM', d + 1, 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED IR1a: a start date after the business date';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_DATE%' THEN RAISE; END IF;
  END;
  INSERT INTO membership.insider (tenant_id, insider_id, customer_id, category, position, reason, from_date, recorded_by) VALUES
    (tenancy.current_tenant(), i1, c1, 'DIRECTOR', 'Chair', 'Elected at the AGM', d - 30, 'user:fin-d'),
    (tenancy.current_tenant(), i2, c1, 'EMPLOYEE', 'Accountant', 'Employed as accountant', d - 30, 'user:fin-d'),
    (tenancy.current_tenant(), i3, c2, 'EMPLOYEE', 'Teller', 'Employed as teller', d - 10, 'user:fin-d');
  BEGIN
    INSERT INTO membership.insider (tenant_id, insider_id, customer_id, category, position, reason, from_date, recorded_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), c1, 'DIRECTOR', 'Vice chair', 'Second entry', d, 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED IR1b: two open entries for one member and category';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE membership.insider SET status = 'ACTIVE', decided_by = 'user:fin-d' WHERE insider_id = i1;
    RAISE EXCEPTION 'TEST FAILED IR1c: confirmed by the person who recorded it';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- pending entries are not insiders yet
  IF EXISTS (SELECT 1 FROM membership.insiders_on(tenancy.current_tenant(), d)) THEN
    RAISE EXCEPTION 'TEST FAILED IR2a: a pending entry counted';
  END IF;
  UPDATE membership.insider SET status = 'ACTIVE', decided_by = 'user:sup-d' WHERE insider_id IN (i1, i2);
  UPDATE membership.insider SET status = 'REJECTED', decided_by = 'user:sup-d', decision_reason = 'Not employed' WHERE insider_id = i3;
  BEGIN
    UPDATE membership.insider SET position = 'Chairperson' WHERE insider_id = i1;
    RAISE EXCEPTION 'TEST FAILED IR1d: a recorded entry changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE membership.insider SET status = 'ACTIVE', decided_by = 'user:fin-2', decision_reason = NULL WHERE insider_id = i3;
    RAISE EXCEPTION 'TEST FAILED IR1e: a rejected entry revived';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_FINAL%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM membership.insider WHERE insider_id = i3;
    RAISE EXCEPTION 'TEST FAILED IR1f: an entry deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;  -- the application role cannot delete; the trigger refuses anyone else
  END;

  -- IR2: a member both director and employee counts once, as a director
  SELECT count(*) AS n, min(category) AS cat INTO r FROM membership.insiders_on(tenancy.current_tenant(), d);
  IF r.n <> 1 OR r.cat <> 'DIRECTOR' THEN
    RAISE EXCEPTION 'TEST FAILED IR2b: % insiders, first %', r.n, r.cat;
  END IF;
  SELECT * INTO r FROM membership.insider_loans(tenancy.current_tenant(), d) WHERE category = 'DIRECTOR';
  IF r.members <> 1 OR r.outstanding_principal <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED IR2c: director figures % members, %', r.members, r.outstanding_principal;
  END IF;

  -- IR1: ended with a last day no later than the business date; counted up to and including it
  BEGIN
    UPDATE membership.insider SET status = 'ENDED', ended_by = 'user:fin-d', last_day = d + 1, end_reason = 'Term ended' WHERE insider_id = i1;
    RAISE EXCEPTION 'TEST FAILED IR1g: ended after the business date';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'INSIDER_DATE%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE membership.insider SET status = 'ENDED', ended_by = 'user:fin-d', last_day = d - 5 WHERE insider_id = i1;
    RAISE EXCEPTION 'TEST FAILED IR1h: ended without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE membership.insider SET status = 'ENDED', ended_by = 'user:fin-d', last_day = d - 5, end_reason = 'Term ended at the AGM'
   WHERE insider_id = i1;
  IF (SELECT category FROM membership.insiders_on(tenancy.current_tenant(), d - 5)) <> 'DIRECTOR'
     OR (SELECT category FROM membership.insiders_on(tenancy.current_tenant(), d)) <> 'EMPLOYEE'
     OR EXISTS (SELECT 1 FROM membership.insiders_on(tenancy.current_tenant(), d - 31)) THEN
    RAISE EXCEPTION 'TEST FAILED IR2d: insiders by date';
  END IF;

  -- OB1: recorded PENDING, decided by someone else, never changed
  INSERT INTO ledger.off_balance_item (tenant_id, item_id, category, description, counterparty, reference, amount, currency, from_date,
      recorded_by) VALUES
    (tenancy.current_tenant(), o1, 'GUARANTEE_COMMITMENT', 'Bank guarantee for office lease', 'Test Landlord Ltd', 'BG-001', 250000, 'KES',
     d - 20, 'user:fin-d'),
    (tenancy.current_tenant(), o2, 'OTHER_CONTINGENT', 'Pending court claim by a supplier', 'Test Supplier', 'HCCC-12', 80000, 'KES',
     d - 3, 'user:fin-d');
  BEGIN
    INSERT INTO ledger.off_balance_item (tenant_id, item_id, category, description, counterparty, reference, amount, currency, from_date,
        recorded_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'OTHER_CONTINGENT', 'Nothing at all', 'Nobody', 'X-0', 0, 'KES', d, 'user:fin-d');
    RAISE EXCEPTION 'TEST FAILED OB1a: an item of 0';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  IF (SELECT sum(amount) FROM ledger.off_balance_totals(tenancy.current_tenant(), d, 'KES')) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED OB2a: pending items counted';
  END IF;
  UPDATE ledger.off_balance_item SET status = 'ACTIVE', decided_by = 'user:sup-d' WHERE item_id IN (o1, o2);
  BEGIN
    UPDATE ledger.off_balance_item SET amount = 1 WHERE item_id = o1;
    RAISE EXCEPTION 'TEST FAILED OB1b: amount changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'OFF_BALANCE_FINAL%' THEN RAISE; END IF;
  END;
  UPDATE ledger.off_balance_item SET status = 'ENDED', ended_by = 'user:fin-d', last_day = d - 1, end_reason = 'Claim withdrawn'
   WHERE item_id = o2;

  -- OB2: totals by date
  IF (SELECT amount FROM ledger.off_balance_totals(tenancy.current_tenant(), d, 'KES') WHERE category = 'GUARANTEE_COMMITMENT') <> 250000
     OR (SELECT amount FROM ledger.off_balance_totals(tenancy.current_tenant(), d, 'KES') WHERE category = 'OTHER_CONTINGENT') <> 0
     OR (SELECT amount FROM ledger.off_balance_totals(tenancy.current_tenant(), d - 2, 'KES') WHERE category = 'OTHER_CONTINGENT') <> 80000
     OR (SELECT sum(amount) FROM ledger.off_balance_totals(tenancy.current_tenant(), d - 25, 'KES')) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED OB2b: off-balance totals by date';
  END IF;
END $$;
\echo PASS IR1 IR2 OB1 OB2 insider and off-balance-sheet registers: maker-checker, never changed, counted by date
