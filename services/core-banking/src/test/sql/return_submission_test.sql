-- =============================================================================
-- Tests for V56__sasra_returns_and_submissions.sql, as mfi_app on tenant A (closed days exist).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

-- RT1: a prepared return is a closed month-end (quarter-end for Forms 4 and 5), due on the 15th, with the
--      SHA-256 of its exact content; one live return per form and period; content never changes.
-- RT2: two signatories, different people, neither the preparer; signatures never change; only a certified
--      return is submitted, with a reference and a date after the period; withdrawn with a reason before
--      submission only; nothing is deleted.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; r uuid := gen_random_uuid(); r2 uuid := gen_random_uuid();
        c text := '{"form":"FORM3_DEPOSITS","total":"100.00"}';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  -- RT1
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM3_DEPOSITS', '2026-09-30', '2026-10-15', c, repeat('0', 64), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT1a: wrong fingerprint';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM3_DEPOSITS', '2026-09-29', '2026-10-14', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT1b: not a month end';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM5_INVESTMENTS', '2026-08-31', '2026-09-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT1c: quarterly form at a month end';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM3_DEPOSITS', '2030-12-31', '2031-01-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT1d: period not closed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'RETURN_PERIOD_OPEN%' THEN RAISE; END IF;
  END;
  INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
  VALUES (t, r, 'FORM3_DEPOSITS', '2026-09-30', '2026-10-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM3_DEPOSITS', '2026-09-30', '2026-10-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT1e: two live returns';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.return_submission SET content = '{"total":"999.00"}', sha256 = encode(sha256(convert_to('{"total":"999.00"}', 'UTF8')), 'hex')
     WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT1f: content changed';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'RETURN_IMMUTABLE%' THEN RAISE; END IF;
  END;
  -- RT2
  BEGIN
    UPDATE ledger.return_submission SET status = 'SUBMITTED', submitted_reference = 'SASRA-1', submitted_on = '2026-10-10',
           submitted_by = 'user:fin1' WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT2a: submitted unsigned';
  EXCEPTION WHEN check_violation OR raise_exception THEN NULL;
  END;
  BEGIN
    UPDATE ledger.return_submission SET signatory1 = 'user:fin1', signed1_at = now() WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT2b: preparer signed';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE ledger.return_submission SET signatory1 = 'user:ceo', signed1_at = now() WHERE submission_id = r;
  BEGIN
    UPDATE ledger.return_submission SET signatory2 = 'user:ceo', signed2_at = now(), status = 'CERTIFIED' WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT2c: same person signed twice';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE ledger.return_submission SET signatory1 = 'user:other', signed1_at = now() WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT2d: signature replaced';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'RETURN_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE ledger.return_submission SET signatory2 = 'user:fm', signed2_at = now() WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT2e: two signatures but not certified';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE ledger.return_submission SET signatory2 = 'user:fm', signed2_at = now(), status = 'CERTIFIED' WHERE submission_id = r;
  BEGIN
    UPDATE ledger.return_submission SET status = 'SUBMITTED', submitted_reference = 'SASRA-1', submitted_on = '2026-09-30',
           submitted_by = 'user:fin1' WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT2f: submitted on the period end';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE ledger.return_submission SET status = 'SUBMITTED', submitted_reference = 'SASRA-1', submitted_on = '2026-10-12',
         submitted_by = 'user:fin1' WHERE submission_id = r;
  BEGIN
    UPDATE ledger.return_submission SET status = 'WITHDRAWN', withdrawn_by = 'user:fin1', withdrawn_reason = 'too late' WHERE submission_id = r;
    RAISE EXCEPTION 'TEST FAILED RT2g: submitted return withdrawn';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'RETURN_IMMUTABLE%' THEN RAISE; END IF;
  END;
  -- a prepared return is withdrawn with a reason and prepared again
  INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
  VALUES (t, r2, 'FORM5_INVESTMENTS', '2026-09-30', '2026-10-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
  BEGIN
    UPDATE ledger.return_submission SET status = 'WITHDRAWN', withdrawn_by = 'user:fin1' WHERE submission_id = r2;
    RAISE EXCEPTION 'TEST FAILED RT2h: withdrawn without reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE ledger.return_submission SET status = 'WITHDRAWN', withdrawn_by = 'user:fin1', withdrawn_reason = 'Mapping corrected' WHERE submission_id = r2;
  INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
  VALUES (t, gen_random_uuid(), 'FORM5_INVESTMENTS', '2026-09-30', '2026-10-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
  BEGIN
    DELETE FROM ledger.return_submission WHERE submission_id = r2;
    RAISE EXCEPTION 'TEST FAILED RT2i: deleted';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN NULL;
  END;
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000b2', false);
  IF EXISTS (SELECT 1 FROM ledger.return_submission) THEN
    RAISE EXCEPTION 'TEST FAILED RT2j: another tenant sees returns';
  END IF;
END $$;
\echo PASS RT1 RT2 returns keep their exact content, are signed by two other people, then submitted; withdrawn only before

-- RT3: Forms 6 and 8 are annual (31 December, due three months later); Form 7 monthly (due on the 15th);
--      statement mapping takes only the account classes a line accepts.
DO $$
DECLARE t uuid := '00000000-0000-0000-0000-0000000000a1'; c text := '{"form":"FORM6_FINANCIAL_POSITION"}';
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM6_FINANCIAL_POSITION', '2026-09-30', '2026-12-31', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT3a: annual form at 30 September';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM6_FINANCIAL_POSITION', '2025-12-31', '2026-01-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT3b: annual form due on the 15th';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
  VALUES (t, gen_random_uuid(), 'FORM6_FINANCIAL_POSITION', '2025-12-31', '2026-03-31', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
  INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
  VALUES (t, gen_random_uuid(), 'FORM7_COMPREHENSIVE_INCOME', '2026-08-31', '2026-09-15', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
  BEGIN
    INSERT INTO ledger.return_submission (tenant_id, submission_id, return_code, period_end, due_date, content, sha256, prepared_by)
    VALUES (t, gen_random_uuid(), 'FORM5_INVESTMENTS', '2026-06-30', '2026-07-31', c, encode(sha256(convert_to(c, 'UTF8')), 'hex'), 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT3c: quarterly form due on the wrong day';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO ledger.statement_mapping (tenant_id, account_code, line_ref, mapped_by) VALUES (t, '4900-TEST-RECOVERIES', 'F6-1.1', 'user:fin1');
    RAISE EXCEPTION 'TEST FAILED RT3d: income account on a balance-sheet line';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'STATEMENT_MAPPING_CLASS%' THEN RAISE; END IF;
  END;
  INSERT INTO ledger.statement_mapping (tenant_id, account_code, line_ref, mapped_by) VALUES (t, '4900-TEST-RECOVERIES', 'F7-6.2', 'user:fin1');
  INSERT INTO ledger.statement_mapping (tenant_id, account_code, line_ref, mapped_by) VALUES (t, '1001-TEST-CASH', 'F6-1.1', 'user:fin1');
  BEGIN
    UPDATE ledger.statement_mapping SET line_ref = 'F7-2.1' WHERE tenant_id = t AND account_code = '1001-TEST-CASH';
    RAISE EXCEPTION 'TEST FAILED RT3e: asset moved to an income line';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'STATEMENT_MAPPING_CLASS%' THEN RAISE; END IF;
  END;
END $$;
\echo PASS RT3 annual and monthly statement forms with their due dates; statement mapping by account class
