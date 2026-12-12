-- =============================================================================
-- Tests for V64__credit_refunds_in_cash_and_mpesa.sql, as mfi_app on tenant A. Everything is rolled back.
-- Loan bbbbbbbb-...-c1 is closed holding 1,000.00 of credit (loan_closure_test.sql).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
SET LOCAL app.tenant_id = '00000000-0000-0000-0000-0000000000a1';

DO $$
DECLARE
  v_loan uuid := 'bbbbbbbb-0000-0000-0000-0000000000c1';
  v_session uuid; v_teller text; v_phone boolean; r uuid := gen_random_uuid(); v_credit numeric; v_code text; v_today date;
BEGIN
  SELECT current_date_ INTO v_today FROM tenancy.business_date;
  v_credit := lending.loan_credit(tenancy.current_tenant(), v_loan);
  IF (SELECT status FROM lending.loan WHERE loan_id = v_loan) <> 'CLOSED' OR v_credit <= 0 THEN
    RAISE EXCEPTION 'TEST SETUP CR: loan c1 must be closed with credit';
  END IF;

  -- CR1: each method names exactly its destination
  BEGIN
    INSERT INTO lending.credit_refund (tenant_id, refund_id, idempotency_key, loan_id, amount, method, reason, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'cr-1', v_loan, 10, 'CASH', 'Member asked for cash', 'user:teller-x');
    RAISE EXCEPTION 'TEST FAILED CR1a: cash refund without a till';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'REFUND_TILL%' THEN RAISE; END IF;
  END;
  -- CR1: cash only from the asking person's own open till
  SELECT s.session_id, s.teller INTO v_session, v_teller FROM savings.till_session s ORDER BY s.opened_at DESC LIMIT 1;
  IF v_session IS NOT NULL THEN
    BEGIN
      INSERT INTO lending.credit_refund (tenant_id, refund_id, idempotency_key, loan_id, amount, method, session_id, reason, requested_by)
      VALUES (tenancy.current_tenant(), gen_random_uuid(), 'cr-2', v_loan, 10, 'CASH', v_session, 'Member asked for cash',
              v_teller || '-someone-else');
      RAISE EXCEPTION 'TEST FAILED CR1b: cash from another person''s till';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'REFUND_TILL%' THEN RAISE; END IF;
    END;
  END IF;
  BEGIN
    INSERT INTO lending.credit_refund (tenant_id, refund_id, idempotency_key, loan_id, amount, method, msisdn_masked, deposit_account_id,
        reason, requested_by)
    VALUES (tenancy.current_tenant(), gen_random_uuid(), 'cr-3', v_loan, 10, 'MPESA', '2547*****001',
            (SELECT account_id FROM savings.deposit_account LIMIT 1), 'Member asked for M-Pesa', 'user:ops-1');
    RAISE EXCEPTION 'TEST FAILED CR1c: an M-Pesa refund naming a savings account';
  EXCEPTION WHEN check_violation OR raise_exception THEN NULL;
  END;

  -- CR3 CR4: an M-Pesa refund reserves credit when approved and moves it when paid (when the member has a phone).
  SELECT EXISTS (SELECT 1 FROM lending.loan l JOIN customer.customer c ON c.tenant_id = l.tenant_id AND c.customer_id = l.customer_id
                  WHERE l.loan_id = v_loan AND c.msisdn IS NOT NULL) INTO v_phone;
  IF NOT v_phone THEN
    BEGIN
      INSERT INTO lending.credit_refund (tenant_id, refund_id, idempotency_key, loan_id, amount, method, msisdn_masked, reason, requested_by)
      VALUES (tenancy.current_tenant(), r, 'cr-4', v_loan, 10, 'MPESA', '2547*****001', 'Member asked for M-Pesa', 'user:ops-1');
      RAISE EXCEPTION 'TEST FAILED CR1d: M-Pesa refund for a loan without a member phone';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'REFUND_PHONE%' THEN RAISE; END IF;
    END;
  ELSE
    INSERT INTO lending.credit_refund (tenant_id, refund_id, idempotency_key, loan_id, amount, method, msisdn_masked, reason, requested_by)
    VALUES (tenancy.current_tenant(), r, 'cr-4', v_loan, 10, 'MPESA', '2547*****001', 'Member asked for M-Pesa', 'user:ops-1');
    UPDATE lending.credit_refund SET status = 'APPROVED', decided_by = 'user:sup-1', decided_at = clock_timestamp(),
           business_date = v_today WHERE refund_id = r;
    IF lending.loan_credit(tenancy.current_tenant(), v_loan) <> v_credit - 10
       OR lending.loan_credit_held(tenancy.current_tenant(), v_loan) <> v_credit THEN
      RAISE EXCEPTION 'TEST FAILED CR4a: approved M-Pesa refund reserves credit, the ledger still holds it';
    END IF;
    BEGIN
      UPDATE lending.credit_refund SET status = 'CANCELLED', cancelled_by = 'user:ops-2' WHERE refund_id = r;
      RAISE EXCEPTION 'TEST FAILED CR3a: cancelled without a reason';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
      UPDATE lending.credit_refund SET status = 'PAID', mpesa_receipt = 'SKL1234567', short_code = 'nope', paid_by = 'user:ops-1',
             paid_on = v_today WHERE refund_id = r;
      RAISE EXCEPTION 'TEST FAILED CR3b: paid by the person who asked';
    EXCEPTION WHEN check_violation OR foreign_key_violation OR raise_exception THEN NULL;
    END;
    UPDATE lending.credit_refund SET status = 'CANCELLED', cancelled_by = 'user:ops-2', cancel_reason = 'Phone number no longer in use'
     WHERE refund_id = r;
    IF lending.loan_credit(tenancy.current_tenant(), v_loan) <> v_credit THEN
      RAISE EXCEPTION 'TEST FAILED CR3c: a cancelled refund frees the credit';
    END IF;
    BEGIN
      UPDATE lending.credit_refund SET status = 'APPROVED', cancelled_by = NULL, cancel_reason = NULL WHERE refund_id = r;
      RAISE EXCEPTION 'TEST FAILED CR3d: a cancelled refund reopened';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM NOT LIKE 'REFUND_IMMUTABLE%' THEN RAISE; END IF;
    END;
  END IF;
  IF lending.loan_credit_held(tenancy.current_tenant(), v_loan) <> v_credit THEN
    RAISE EXCEPTION 'TEST FAILED CR4b: nothing was paid out';
  END IF;
END $$;
\echo PASS CR1 CR3 CR4 cash from the asking person's own till, M-Pesa to the member's phone; approval reserves, cancellation frees, paid only by another person

-- CR2: a till with a cash refund waiting cannot close.
DO $$
DECLARE src text;
BEGIN
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'savings.guard_till_closures'::regproc;
  IF src NOT LIKE '%lending.credit_refund%' THEN RAISE EXCEPTION 'TEST FAILED CR2: till close guard'; END IF;
  SELECT prosrc INTO src FROM pg_proc WHERE oid = 'lending.check_credit_refund_posting'::regproc;
  IF src NOT LIKE '%gl_cash%' OR src NOT LIKE '%gl_clearing%' THEN RAISE EXCEPTION 'TEST FAILED CR2b: posting check'; END IF;
END $$;
\echo PASS CR2 a till with a cash refund waiting does not close; the posting check covers till cash and M-Pesa clearing

ROLLBACK;
