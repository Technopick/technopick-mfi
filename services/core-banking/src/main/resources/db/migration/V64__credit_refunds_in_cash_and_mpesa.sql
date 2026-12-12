-- =============================================================================
-- V64 (increment 71, ADR-0071): refunds of loan credit in cash or by M-Pesa.
--
--   CR1 a refund of credit on a closed loan is paid to one of the member's savings accounts (V29), in cash from
--       the asking person's open till at the loan's branch, or by M-Pesa to the member's registered phone
--   CR2 one person asks, another approves or rejects; savings and cash refunds are paid at approval (one entry from
--       the loan's overpayment account to the savings account or to the till's cash account); a till with a cash
--       refund waiting is not closed
--   CR3 an approved M-Pesa refund reserves the credit until it is paid: finance or operations (not the person who
--       asked) records the M-Pesa receipt and the B2C account it was paid from on the business date, which posts
--       one entry from the overpayment account to that account's clearing account; or it is cancelled with a reason,
--       which frees the credit; nothing is changed afterwards or deleted
--   CR4 credit available for refunds excludes approved, unpaid M-Pesa refunds; the overpayment reconciliation counts
--       credit still held, i.e. until the refund is paid
-- =============================================================================

ALTER TABLE lending.credit_refund ALTER COLUMN deposit_account_id DROP NOT NULL;
ALTER TABLE lending.credit_refund DROP CONSTRAINT credit_refund_method_check;
ALTER TABLE lending.credit_refund ADD CONSTRAINT credit_refund_method_check CHECK (method IN ('SAVINGS', 'CASH', 'MPESA'));
ALTER TABLE lending.credit_refund DROP CONSTRAINT credit_refund_status_check;
ALTER TABLE lending.credit_refund ADD CONSTRAINT credit_refund_status_check
    CHECK (status IN ('REQUESTED', 'APPROVED', 'REJECTED', 'PAID', 'CANCELLED'));
ALTER TABLE lending.credit_refund
    ADD COLUMN session_id     uuid,
    ADD COLUMN msisdn_masked  varchar(16),
    ADD COLUMN short_code     varchar(12),
    ADD COLUMN mpesa_receipt  varchar(20) CHECK (mpesa_receipt ~ '^[A-Z0-9]{10}$'),
    ADD COLUMN paid_by        varchar(100),
    ADD COLUMN paid_at        timestamptz,
    ADD COLUMN paid_on        date,
    ADD COLUMN cancelled_by   varchar(100),
    ADD COLUMN cancelled_at   timestamptz,
    ADD COLUMN cancel_reason  varchar(300),
    ADD FOREIGN KEY (tenant_id, session_id) REFERENCES savings.till_session (tenant_id, session_id),
    ADD FOREIGN KEY (tenant_id, short_code) REFERENCES payments.mpesa_b2c_account (tenant_id, short_code);
-- V29's "entry iff approved" becomes: an entry iff the money has moved
DO $$
DECLARE c text;
BEGIN
    FOR c IN SELECT conname FROM pg_constraint WHERE conrelid = 'lending.credit_refund'::regclass AND contype = 'c'
               AND (pg_get_constraintdef(oid) LIKE '%entry_id IS NOT NULL%' OR pg_get_constraintdef(oid) LIKE '%business_date IS NOT NULL%')
    LOOP
        EXECUTE format('ALTER TABLE lending.credit_refund DROP CONSTRAINT %I', c);
    END LOOP;
END $$;
ALTER TABLE lending.credit_refund
    ADD CONSTRAINT credit_refund_entry CHECK ((entry_id IS NOT NULL) = (status = 'PAID' OR (status = 'APPROVED' AND method <> 'MPESA'))),
    ADD CONSTRAINT credit_refund_approved_date CHECK ((business_date IS NOT NULL) = (status IN ('APPROVED', 'PAID', 'CANCELLED'))),
    ADD CONSTRAINT credit_refund_destination CHECK ((method = 'SAVINGS') = (deposit_account_id IS NOT NULL)
                                                   AND (method = 'CASH') = (session_id IS NOT NULL)
                                                   AND (method = 'MPESA') = (msisdn_masked IS NOT NULL)),
    ADD CONSTRAINT credit_refund_paid CHECK ((status = 'PAID') = (mpesa_receipt IS NOT NULL AND short_code IS NOT NULL
                                             AND paid_by IS NOT NULL AND paid_on IS NOT NULL)),
    ADD CONSTRAINT credit_refund_payer CHECK (paid_by IS NULL OR paid_by <> requested_by),
    ADD CONSTRAINT credit_refund_cancelled CHECK ((status = 'CANCELLED') = (cancelled_by IS NOT NULL)
                                                  AND (status <> 'CANCELLED' OR (cancel_reason IS NOT NULL AND length(btrim(cancel_reason)) >= 3))),
    ADD CONSTRAINT credit_refund_mpesa_states CHECK (status NOT IN ('PAID', 'CANCELLED') OR method = 'MPESA');
CREATE UNIQUE INDEX credit_refund_receipt ON lending.credit_refund (tenant_id, mpesa_receipt) WHERE mpesa_receipt IS NOT NULL;
CREATE INDEX credit_refund_session_idx ON lending.credit_refund (tenant_id, session_id) WHERE session_id IS NOT NULL;

-- CR4: credit still held on the loan (the ledger's view): less refunds already paid out.
CREATE FUNCTION lending.loan_credit_held(p_tenant uuid, p_loan uuid) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE((SELECT sum(unallocated)
                         - COALESCE(sum(amount) FILTER (WHERE channel = 'INTERNAL' AND provider_ref LIKE 'CREDIT:%'), 0)
                       FROM lending.repayment WHERE tenant_id = p_tenant AND loan_id = p_loan), 0)
         - COALESCE((SELECT sum(amount) FROM lending.credit_refund
                      WHERE tenant_id = p_tenant AND loan_id = p_loan AND entry_id IS NOT NULL), 0)
$$;
GRANT EXECUTE ON FUNCTION lending.loan_credit_held(uuid, uuid) TO mfi_app;

CREATE OR REPLACE FUNCTION lending.loan_credit(p_tenant uuid, p_loan uuid) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE((SELECT sum(unallocated)
                         - COALESCE(sum(amount) FILTER (WHERE channel = 'INTERNAL' AND provider_ref LIKE 'CREDIT:%'), 0)
                       FROM lending.repayment WHERE tenant_id = p_tenant AND loan_id = p_loan), 0)
         - COALESCE((SELECT sum(amount) FROM lending.credit_refund
                      WHERE tenant_id = p_tenant AND loan_id = p_loan AND status IN ('APPROVED', 'PAID')), 0)  -- V64 CR4: reserved or paid
$$;

CREATE OR REPLACE FUNCTION lending.check_credit_refund() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_loan lending.loan%ROWTYPE;
    v_account savings.deposit_account%ROWTYPE;
    v_today date;
    t record;
    b payments.mpesa_b2c_account%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'REFUND_IMMUTABLE: refunds are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' AND NEW.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'REFUND_NOT_ALLOWED: a refund starts as a request' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF (NEW.loan_id, NEW.amount, NEW.method, NEW.deposit_account_id, NEW.session_id, NEW.msisdn_masked, NEW.reason,
            NEW.requested_by, NEW.idempotency_key)
           IS DISTINCT FROM (OLD.loan_id, OLD.amount, OLD.method, OLD.deposit_account_id, OLD.session_id, OLD.msisdn_masked,
                             OLD.reason, OLD.requested_by, OLD.idempotency_key) THEN
            RAISE EXCEPTION 'REFUND_IMMUTABLE: only the decision and the payment are recorded later' USING ERRCODE = 'P0001';
        END IF;
        IF OLD.status = 'REQUESTED' AND NEW.status IN ('APPROVED', 'REJECTED') THEN
            NULL;
        ELSIF OLD.status = 'APPROVED' AND OLD.method = 'MPESA' AND NEW.status IN ('PAID', 'CANCELLED')
              AND (NEW.decided_by, NEW.decided_at, NEW.decision_reason, NEW.business_date)
                  IS NOT DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_reason, OLD.business_date) THEN
            IF NEW.status = 'PAID' THEN
                SELECT * INTO b FROM payments.mpesa_b2c_account WHERE tenant_id = NEW.tenant_id AND short_code = NEW.short_code;
                SELECT * INTO v_loan FROM lending.loan WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id;
                IF NOT b.active OR b.currency <> v_loan.currency OR NEW.paid_on IS DISTINCT FROM v_today THEN
                    RAISE EXCEPTION 'REFUND_MPESA_ACCOUNT: record the payment on the business date from an active % B2C account',
                        v_loan.currency USING ERRCODE = 'P0001';
                END IF;
                NEW.paid_at := clock_timestamp();
            ELSE
                NEW.cancelled_at := clock_timestamp();
            END IF;
            RETURN NEW;
        ELSE
            RAISE EXCEPTION 'REFUND_IMMUTABLE: a % % refund cannot become %', OLD.status, OLD.method, NEW.status USING ERRCODE = 'P0001';
        END IF;
    END IF;
    SELECT * INTO v_loan FROM lending.loan WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id;
    IF NEW.status IN ('REQUESTED', 'APPROVED') THEN
        IF v_loan.status <> 'CLOSED' THEN
            RAISE EXCEPTION 'REFUND_NOT_ALLOWED: only credit on a closed loan is refunded (loan is %)', v_loan.status
                USING ERRCODE = 'P0001';
        END IF;
        IF NEW.method = 'SAVINGS' THEN
            SELECT * INTO v_account FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.deposit_account_id;
            IF v_loan.customer_id IS NULL OR v_account.customer_id IS DISTINCT FROM v_loan.customer_id
               OR v_account.status IS DISTINCT FROM 'ACTIVE' OR v_account.currency IS DISTINCT FROM v_loan.currency THEN
                RAISE EXCEPTION 'REFUND_ACCOUNT_INVALID: % must be an active % savings account of the same member',
                    v_account.account_number, v_loan.currency USING ERRCODE = 'P0001';
            END IF;
        ELSIF NEW.method = 'CASH' THEN
            SELECT s.status, s.teller, l.branch_code, l.currency INTO t FROM savings.till_session s
              JOIN savings.till l ON l.tenant_id = s.tenant_id AND l.till_id = s.till_id
             WHERE s.tenant_id = NEW.tenant_id AND s.session_id = NEW.session_id;
            IF t.status IS DISTINCT FROM 'OPEN' OR t.teller <> NEW.requested_by OR t.branch_code <> v_loan.branch_code
               OR t.currency <> v_loan.currency THEN
                RAISE EXCEPTION 'REFUND_TILL: cash is paid from the asking person''s open till at %', v_loan.branch_code
                    USING ERRCODE = 'P0001';
            END IF;
        ELSIF v_loan.customer_id IS NULL OR NOT EXISTS (SELECT 1 FROM customer.customer c
                  WHERE c.tenant_id = NEW.tenant_id AND c.customer_id = v_loan.customer_id AND c.msisdn IS NOT NULL) THEN
            RAISE EXCEPTION 'REFUND_PHONE: the member has no registered phone for M-Pesa' USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION lending.check_credit_refund_posting() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_overpayment text;
    v_target text;
    v_target_account uuid;
    v_out numeric;
    v_in numeric;
BEGIN
    IF NEW.entry_id IS NULL THEN
        IF NEW.status = 'APPROVED' AND lending.loan_credit(NEW.tenant_id, NEW.loan_id) < 0 THEN
            RAISE EXCEPTION 'REFUND_EXCEEDS_CREDIT: refund % leaves the loan''s credit at %', NEW.amount,
                lending.loan_credit(NEW.tenant_id, NEW.loan_id) USING ERRCODE = 'P0001';
        END IF;
        RETURN NULL;
    END IF;
    IF lending.loan_credit(NEW.tenant_id, NEW.loan_id) < 0 THEN
        RAISE EXCEPTION 'REFUND_EXCEEDS_CREDIT: refund % leaves the loan''s credit at %', NEW.amount,
            lending.loan_credit(NEW.tenant_id, NEW.loan_id) USING ERRCODE = 'P0001';
    END IF;
    SELECT v.gl_overpayment INTO v_overpayment FROM lending.loan l
      JOIN lending.loan_product_version v ON v.tenant_id = l.tenant_id AND v.version_id = l.product_version_id
     WHERE l.tenant_id = NEW.tenant_id AND l.loan_id = NEW.loan_id;
    IF NEW.method = 'SAVINGS' THEN
        SELECT gl_control_account, NEW.deposit_account_id INTO v_target, v_target_account FROM savings.deposit_account
         WHERE tenant_id = NEW.tenant_id AND account_id = NEW.deposit_account_id;
    ELSIF NEW.method = 'CASH' THEN
        SELECT l.gl_cash INTO v_target FROM savings.till_session s
          JOIN savings.till l ON l.tenant_id = s.tenant_id AND l.till_id = s.till_id
         WHERE s.tenant_id = NEW.tenant_id AND s.session_id = NEW.session_id;
    ELSE
        SELECT gl_clearing INTO v_target FROM payments.mpesa_b2c_account WHERE tenant_id = NEW.tenant_id AND short_code = NEW.short_code;
    END IF;
    SELECT COALESCE(sum(amount) FILTER (WHERE side = 'D' AND account_code = v_overpayment), 0),
           COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v_target
                                        AND subledger_account_id IS NOT DISTINCT FROM v_target_account), 0)
      INTO v_out, v_in
      FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    IF v_out <> NEW.amount OR v_in <> NEW.amount
       OR (SELECT sum(amount) FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id) <> 2 * NEW.amount THEN
        RAISE EXCEPTION 'REFUND_POSTING_MISMATCH: refund % but entry moves % out of % and % into %',
            NEW.amount, v_out, v_overpayment, v_in, v_target USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION savings.guard_till_closures() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.status = 'OPEN' AND NEW.status IN ('CLOSING', 'CLOSED')
       AND EXISTS (SELECT 1 FROM savings.account_closure WHERE tenant_id = NEW.tenant_id AND session_id = NEW.session_id
                      AND status = 'REQUESTED') THEN
        RAISE EXCEPTION 'TILL_SESSION_PENDING: decide the account closure paid from this till before closing'
            USING ERRCODE = 'P0001';
    END IF;
    -- V64 CR2: and any loan credit refund paid from it
    IF OLD.status = 'OPEN' AND NEW.status IN ('CLOSING', 'CLOSED')
       AND EXISTS (SELECT 1 FROM lending.credit_refund WHERE tenant_id = NEW.tenant_id AND session_id = NEW.session_id
                      AND status = 'REQUESTED') THEN
        RAISE EXCEPTION 'TILL_SESSION_PENDING: decide the loan credit refund paid from this till before closing'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

-- CR3: a member does not leave while an approved M-Pesa refund waits to be paid (in place, keeping V41's changes).
DO $$
DECLARE
    v_def text := pg_get_functiondef('membership.blockers(uuid, uuid)'::regprocedure);
    v_anchor text := $a$IF v_amount > 0 THEN v := v || format('%s credit on closed loans to refund first', round(v_amount, 2)); END IF;$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V64: membership.blockers no longer has the loan credit line';
    END IF;
    EXECUTE replace(v_def, v_anchor, v_anchor || $b$
    SELECT count(*) INTO n FROM lending.credit_refund r JOIN lending.loan l ON l.tenant_id = r.tenant_id AND l.loan_id = r.loan_id
     WHERE r.tenant_id = p_tenant AND l.customer_id = p_customer AND r.method = 'MPESA' AND r.status = 'APPROVED';
    IF n > 0 THEN v := v || format('%s M-Pesa refund(s) of loan credit waiting to be paid', n); END IF;$b$);
END $$;

