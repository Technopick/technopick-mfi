-- =============================================================================
-- V68 (increment 75, ADR-0075): paying a closed savings account out by M-Pesa or bank transfer, and a closure fee.
--
--   CP1 finance sets the closure settings: a closure payouts payable account (a liability only closures post to), the
--       bank account bank payouts are paid from, and a flat closure fee with its income account (0 by default)
--   CP2 besides another account of the member or cash (V50), a closure may be paid by M-Pesa to the member's registered
--       phone or by bank transfer to a named bank account; the request keeps the accounts and the fee in force
--   CP3 at approval the fee charged is the fee asked with, never more than the account pays out; the payout is the
--       balance plus interest less tax less the fee; the CLOSURE entry credits the fee to the fee income account and,
--       for M-Pesa and bank payouts, the payout to the payouts payable account
--   CP4 an approved M-Pesa or bank payout waits until finance or operations (not the person who asked) records its
--       payment on the business date: the M-Pesa receipt and the B2C account, or the bank reference; one
--       CLOSURE_PAYOUT entry moves the payout from payable to the B2C clearing or bank account; nothing else changes
--   CP5 the payouts payable account is a control account and reconciles to the payouts approved and not yet paid
-- =============================================================================

CREATE TABLE savings.closure_settings (
    tenant_id           uuid          NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    gl_payouts_payable  varchar(40),
    gl_bank             varchar(40),
    fee                 numeric(19,2) NOT NULL DEFAULT 0 CHECK (fee >= 0 AND fee <= 100000),
    gl_fee_income       varchar(40),
    updated_by          varchar(100)  NOT NULL,
    updated_at          timestamptz   NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (tenant_id, gl_payouts_payable) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, gl_bank) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, gl_fee_income) REFERENCES ledger.gl_account (tenant_id, account_code),
    CONSTRAINT closure_settings_bank_needs_payable CHECK (gl_bank IS NULL OR gl_payouts_payable IS NOT NULL),
    CONSTRAINT closure_settings_fee_account CHECK (fee = 0 OR gl_fee_income IS NOT NULL)
);

CREATE FUNCTION savings.guard_closure_settings() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'CLOSURE_SETTINGS: settings are changed, never removed' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.gl_payouts_payable IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_payouts_payable
                          AND account_class = 'LIABILITY' AND postable AND status = 'ACTIVE' AND NOT requires_subledger) THEN
            RAISE EXCEPTION 'CLOSURE_ACCOUNT: payouts payable % must be an active postable liability account', NEW.gl_payouts_payable
                USING ERRCODE = 'P0001';
        END IF;
        -- an account already used for closure payouts may be chosen again; any other must be new
        IF NOT EXISTS (SELECT 1 FROM savings.account_closure WHERE tenant_id = NEW.tenant_id AND gl_payouts_payable = NEW.gl_payouts_payable)
           AND NOT EXISTS (SELECT 1 FROM savings.closure_settings WHERE tenant_id = NEW.tenant_id
                              AND gl_payouts_payable = NEW.gl_payouts_payable)
           AND (EXISTS (SELECT 1 FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_payouts_payable)
                OR ledger.is_control_account(NEW.tenant_id, NEW.gl_payouts_payable)) THEN
            RAISE EXCEPTION 'CLOSURE_ACCOUNT: the payouts payable account % must be new: unused and no other control account',
                NEW.gl_payouts_payable USING ERRCODE = 'P0001';
        END IF;
    END IF;
    IF NEW.gl_bank IS NOT NULL AND (
           NOT EXISTS (SELECT 1 FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_bank
                          AND account_class = 'ASSET' AND postable AND status = 'ACTIVE' AND NOT requires_subledger)
           OR EXISTS (SELECT 1 FROM savings.till WHERE tenant_id = NEW.tenant_id AND gl_cash = NEW.gl_bank)
           OR EXISTS (SELECT 1 FROM savings.branch_cash_account WHERE tenant_id = NEW.tenant_id AND gl_cash = NEW.gl_bank)
           OR ledger.is_control_account(NEW.tenant_id, NEW.gl_bank)) THEN
        RAISE EXCEPTION 'CLOSURE_ACCOUNT: bank % must be an active postable asset account, not a till, vault or control account',
            NEW.gl_bank USING ERRCODE = 'P0001';
    END IF;
    IF NEW.gl_fee_income IS NOT NULL AND (
           NOT EXISTS (SELECT 1 FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_fee_income
                          AND account_class = 'INCOME' AND postable AND status = 'ACTIVE' AND NOT requires_subledger)
           OR ledger.is_control_account(NEW.tenant_id, NEW.gl_fee_income)) THEN
        RAISE EXCEPTION 'CLOSURE_ACCOUNT: fee income % must be an active postable income account', NEW.gl_fee_income
            USING ERRCODE = 'P0001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER closure_settings_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.closure_settings
    FOR EACH ROW EXECUTE FUNCTION savings.guard_closure_settings();

-- CP2 CP3 CP4: the closure carries its payout destination, the fee and the payment.
ALTER TABLE savings.account_closure DROP CONSTRAINT account_closure_payout_method_check;
ALTER TABLE savings.account_closure ADD CONSTRAINT account_closure_payout_method_check
    CHECK (payout_method IN ('TRANSFER', 'CASH', 'MPESA', 'BANK'));
ALTER TABLE savings.account_closure
    ADD COLUMN msisdn_masked       varchar(16),
    ADD COLUMN bank_name           varchar(60),
    ADD COLUMN bank_account        varchar(34),
    ADD COLUMN bank_account_name   varchar(100),
    ADD COLUMN gl_payouts_payable  varchar(40),
    ADD COLUMN gl_bank             varchar(40),
    ADD COLUMN fee_set             numeric(19,2) NOT NULL DEFAULT 0 CHECK (fee_set >= 0),
    ADD COLUMN gl_fee_income       varchar(40),
    ADD COLUMN fee                 numeric(19,4) NOT NULL DEFAULT 0,
    ADD COLUMN paid_reference      varchar(40),
    ADD COLUMN short_code          varchar(12),
    ADD COLUMN paid_by             varchar(100),
    ADD COLUMN paid_at             timestamptz,
    ADD COLUMN paid_on             date,
    ADD COLUMN payment_entry_id    uuid,
    ADD FOREIGN KEY (tenant_id, gl_payouts_payable) REFERENCES ledger.gl_account (tenant_id, account_code),
    ADD FOREIGN KEY (tenant_id, gl_bank) REFERENCES ledger.gl_account (tenant_id, account_code),
    ADD FOREIGN KEY (tenant_id, gl_fee_income) REFERENCES ledger.gl_account (tenant_id, account_code),
    ADD FOREIGN KEY (tenant_id, short_code) REFERENCES payments.mpesa_b2c_account (tenant_id, short_code),
    ADD FOREIGN KEY (tenant_id, payment_entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id) DEFERRABLE INITIALLY DEFERRED;
-- V50's payout arithmetic now takes the fee off
DO $$
DECLARE c text;
BEGIN
    FOR c IN SELECT conname FROM pg_constraint WHERE conrelid = 'savings.account_closure'::regclass AND contype = 'c'
               AND pg_get_constraintdef(oid) LIKE '%payout = ((balance + interest_gross) - interest_tax)%'
    LOOP
        EXECUTE format('ALTER TABLE savings.account_closure DROP CONSTRAINT %I', c);
    END LOOP;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'V68: the V50 payout check was not found';
    END IF;
END $$;
ALTER TABLE savings.account_closure
    ADD CONSTRAINT account_closure_figures CHECK (balance IS NULL OR (balance >= 0 AND interest_gross >= 0 AND interest_tax >= 0
        AND interest_tax <= interest_gross AND payout = balance + interest_gross - interest_tax - fee AND payout >= 0)),
    ADD CONSTRAINT account_closure_fee CHECK (fee >= 0 AND fee <= fee_set AND (status = 'APPROVED' OR fee = 0)
                                              AND (fee_set = 0 OR gl_fee_income IS NOT NULL)),
    ADD CONSTRAINT account_closure_destination CHECK (
        (payout_method = 'MPESA') = (msisdn_masked IS NOT NULL)
        AND (payout_method = 'BANK') = (bank_account IS NOT NULL AND gl_bank IS NOT NULL)
        AND (payout_method = 'BANK') = (bank_name IS NOT NULL AND bank_account_name IS NOT NULL)
        AND (payout_method IN ('MPESA', 'BANK')) = (gl_payouts_payable IS NOT NULL)),
    ADD CONSTRAINT account_closure_bank_details CHECK (bank_account IS NULL OR (bank_account ~ '^[A-Za-z0-9-]{4,34}$'
        AND length(btrim(bank_name)) >= 2 AND length(btrim(bank_account_name)) >= 3)),
    ADD CONSTRAINT account_closure_paid CHECK (
        (payment_entry_id IS NOT NULL) = (paid_by IS NOT NULL AND paid_on IS NOT NULL AND paid_reference IS NOT NULL)
        AND (payment_entry_id IS NULL OR (status = 'APPROVED' AND payout_method IN ('MPESA', 'BANK') AND payout > 0
                                          AND paid_by <> requested_by))
        AND (payout_method = 'MPESA' OR short_code IS NULL)
        AND (payout_method <> 'MPESA' OR (paid_reference IS NULL) = (short_code IS NULL))
        AND (payout_method <> 'MPESA' OR paid_reference IS NULL OR paid_reference ~ '^[A-Z0-9]{10}$')
        AND (payout_method <> 'BANK' OR paid_reference IS NULL OR length(btrim(paid_reference)) >= 4));
CREATE UNIQUE INDEX account_closure_mpesa_receipt ON savings.account_closure (tenant_id, paid_reference)
    WHERE payout_method = 'MPESA' AND paid_reference IS NOT NULL;
CREATE UNIQUE INDEX account_closure_payment_entry ON savings.account_closure (tenant_id, payment_entry_id)
    WHERE payment_entry_id IS NOT NULL;
CREATE INDEX account_closure_awaiting ON savings.account_closure (tenant_id, gl_payouts_payable)
    WHERE status = 'APPROVED' AND payment_entry_id IS NULL AND gl_payouts_payable IS NOT NULL;

-- CP1 CP2 CP3 CP4 (V62's guard with the new payout methods, the fee and the payment)
CREATE OR REPLACE FUNCTION savings.guard_account_closure() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    a savings.deposit_account%ROWTYPE;
    p savings.deposit_account%ROWTYPE;
    st savings.closure_settings%ROWTYPE;
    b payments.mpesa_b2c_account%ROWTYPE;
    t record;
    v_balance numeric;
    v_interest numeric;
    v_rate numeric;
    v_tax numeric;
    v_today date;
    n int;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'CLOSURE_IMMUTABLE: closures are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO a FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'REQUESTED' OR NEW.payment_entry_id IS NOT NULL OR NEW.paid_by IS NOT NULL OR NEW.fee <> 0 THEN
            RAISE EXCEPTION 'CLOSURE_STATUS: a closure starts as REQUESTED' USING ERRCODE = 'P0001';
        END IF;
        IF a.status = 'CLOSED' THEN
            RAISE EXCEPTION 'CLOSURE_ACCOUNT: account % is already closed', a.account_number USING ERRCODE = 'P0001';
        END IF;
        SELECT * INTO st FROM savings.closure_settings WHERE tenant_id = NEW.tenant_id;
        IF NEW.fee_set <> COALESCE(st.fee, 0) OR NEW.gl_fee_income IS DISTINCT FROM (CASE WHEN COALESCE(st.fee, 0) > 0 THEN st.gl_fee_income END) THEN
            RAISE EXCEPTION 'CLOSURE_FEE: the closure fee in force is % to %', COALESCE(st.fee, 0), st.gl_fee_income USING ERRCODE = 'P0001';
        END IF;
        IF NEW.payout_method = 'TRANSFER' THEN
            SELECT * INTO p FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.payout_account_id;
            IF p.customer_id IS DISTINCT FROM a.customer_id OR p.status <> 'ACTIVE' OR p.currency <> a.currency
               OR p.branch_code <> a.branch_code THEN
                RAISE EXCEPTION 'CLOSURE_PAYOUT_ACCOUNT: the money goes to another active account of the same member at % in %',
                    a.branch_code, a.currency USING ERRCODE = 'P0001';
            END IF;
        ELSIF NEW.payout_method = 'CASH' THEN
            SELECT s.status, s.teller, l.branch_code, l.currency INTO t FROM savings.till_session s
              JOIN savings.till l ON l.tenant_id = s.tenant_id AND l.till_id = s.till_id
             WHERE s.tenant_id = NEW.tenant_id AND s.session_id = NEW.session_id;
            IF t.status <> 'OPEN' OR t.teller <> NEW.requested_by OR t.branch_code <> a.branch_code OR t.currency <> a.currency THEN
                RAISE EXCEPTION 'CLOSURE_TILL: cash is paid from the asking teller''s open till at %', a.branch_code
                    USING ERRCODE = 'P0001';
            END IF;
        ELSE
            IF st.gl_payouts_payable IS NULL OR NEW.gl_payouts_payable IS DISTINCT FROM st.gl_payouts_payable THEN
                RAISE EXCEPTION 'CLOSURE_SETTINGS: finance must set the closure payouts payable account first; the closure uses it'
                    USING ERRCODE = 'P0001';
            END IF;
            IF NEW.payout_method = 'BANK' AND (st.gl_bank IS NULL OR NEW.gl_bank IS DISTINCT FROM st.gl_bank) THEN
                RAISE EXCEPTION 'CLOSURE_SETTINGS: finance must set the bank account bank payouts are paid from; the closure uses it'
                    USING ERRCODE = 'P0001';
            END IF;
            IF NEW.payout_method = 'MPESA' AND (a.customer_id IS NULL OR NOT EXISTS (SELECT 1 FROM customer.customer c
                    WHERE c.tenant_id = NEW.tenant_id AND c.customer_id = a.customer_id AND c.msisdn IS NOT NULL)) THEN
                RAISE EXCEPTION 'CLOSURE_PHONE: the member has no registered phone for M-Pesa' USING ERRCODE = 'P0001';
            END IF;
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'APPROVED' THEN
        -- CP4: the only later change is recording an M-Pesa or bank payout's payment, once
        IF OLD.payment_entry_id IS NOT NULL OR NEW.payment_entry_id IS NULL OR OLD.payout_method NOT IN ('MPESA', 'BANK')
           OR (NEW.closure_id, NEW.idempotency_key, NEW.account_id, NEW.reason, NEW.payout_method, NEW.payout_account_id,
               NEW.session_id, NEW.status, NEW.requested_by, NEW.requested_at, NEW.decided_by, NEW.decided_at, NEW.decision_reason,
               NEW.business_date, NEW.balance, NEW.interest_gross, NEW.interest_tax, NEW.payout, NEW.entry_id, NEW.msisdn_masked,
               NEW.bank_name, NEW.bank_account, NEW.bank_account_name, NEW.gl_payouts_payable, NEW.gl_bank, NEW.fee_set,
               NEW.gl_fee_income, NEW.fee)
              IS DISTINCT FROM
              (OLD.closure_id, OLD.idempotency_key, OLD.account_id, OLD.reason, OLD.payout_method, OLD.payout_account_id,
               OLD.session_id, OLD.status, OLD.requested_by, OLD.requested_at, OLD.decided_by, OLD.decided_at, OLD.decision_reason,
               OLD.business_date, OLD.balance, OLD.interest_gross, OLD.interest_tax, OLD.payout, OLD.entry_id, OLD.msisdn_masked,
               OLD.bank_name, OLD.bank_account, OLD.bank_account_name, OLD.gl_payouts_payable, OLD.gl_bank, OLD.fee_set,
               OLD.gl_fee_income, OLD.fee) THEN
            RAISE EXCEPTION 'CLOSURE_IMMUTABLE: closure is APPROVED; only an M-Pesa or bank payout''s payment is recorded, once'
                USING ERRCODE = 'P0001';
        END IF;
        IF NEW.paid_on IS DISTINCT FROM v_today THEN
            RAISE EXCEPTION 'CLOSURE_PAYMENT: the payment is recorded on the business date' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.payout_method = 'MPESA' THEN
            SELECT * INTO b FROM payments.mpesa_b2c_account WHERE tenant_id = NEW.tenant_id AND short_code = NEW.short_code;
            IF NOT COALESCE(b.active, false) OR b.currency <> a.currency THEN
                RAISE EXCEPTION 'CLOSURE_PAYMENT: pay from an active % B2C account', a.currency USING ERRCODE = 'P0001';
            END IF;
        END IF;
        NEW.paid_at := clock_timestamp();
        RETURN NEW;
    END IF;
    IF OLD.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'CLOSURE_IMMUTABLE: closure is %', OLD.status USING ERRCODE = 'P0001';
    END IF;
    IF (NEW.closure_id, NEW.idempotency_key, NEW.account_id, NEW.reason, NEW.payout_method, NEW.payout_account_id, NEW.session_id,
        NEW.requested_by, NEW.requested_at, NEW.msisdn_masked, NEW.bank_name, NEW.bank_account, NEW.bank_account_name,
        NEW.gl_payouts_payable, NEW.gl_bank, NEW.fee_set, NEW.gl_fee_income)
       IS DISTINCT FROM
       (OLD.closure_id, OLD.idempotency_key, OLD.account_id, OLD.reason, OLD.payout_method, OLD.payout_account_id, OLD.session_id,
        OLD.requested_by, OLD.requested_at, OLD.msisdn_masked, OLD.bank_name, OLD.bank_account, OLD.bank_account_name,
        OLD.gl_payouts_payable, OLD.gl_bank, OLD.fee_set, OLD.gl_fee_income)
       OR NEW.payment_entry_id IS NOT NULL OR NEW.paid_by IS NOT NULL OR NEW.short_code IS NOT NULL THEN
        RAISE EXCEPTION 'CLOSURE_IMMUTABLE: only the decision is recorded' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'APPROVED' THEN
        IF a.status = 'CLOSED' THEN
            RAISE EXCEPTION 'CLOSURE_ACCOUNT: account % is already closed', a.account_number USING ERRCODE = 'P0001';
        END IF;
        IF NEW.business_date <> v_today THEN
            RAISE EXCEPTION 'CLOSURE_DATE: a closure is approved on the business date' USING ERRCODE = 'P0001';
        END IF;
        SELECT count(*) INTO n FROM savings.account_hold
         WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id AND status = 'ACTIVE';
        IF n > 0 THEN
            RAISE EXCEPTION 'CLOSURE_HOLDS: account % has % active hold(s) (guarantees, pending payments)', a.account_number, n
                USING ERRCODE = 'P0001';
        END IF;
        SELECT count(*) INTO n FROM savings.teller_transaction
         WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id AND status = 'PENDING_APPROVAL';
        IF n > 0 THEN
            RAISE EXCEPTION 'CLOSURE_PENDING: account % has % teller transaction(s) waiting', a.account_number, n
                USING ERRCODE = 'P0001';
        END IF;
        -- the balance before the closure's own entry (posted before or after this row)
        SELECT b2.ledger_balance + COALESCE((SELECT sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END) FROM ledger.journal_line l
                                              WHERE l.tenant_id = NEW.tenant_id AND l.entry_id = NEW.entry_id
                                                AND l.subledger_account_id = NEW.account_id), 0)
          INTO v_balance FROM savings.account_balance b2 WHERE b2.tenant_id = NEW.tenant_id AND b2.account_id = NEW.account_id;
        IF v_balance < 0 THEN
            RAISE EXCEPTION 'CLOSURE_OVERDRAWN: account % is overdrawn by %', a.account_number, -v_balance USING ERRCODE = 'P0001';
        END IF;
        v_interest := membership.unposted_interest(NEW.tenant_id, NEW.account_id);
        v_rate := savings.tax_rate_for(NEW.tenant_id, NEW.account_id, v_today);
        v_tax := round(v_interest * v_rate / 100, 2);
        IF NEW.balance <> v_balance OR NEW.interest_gross <> v_interest OR NEW.interest_tax <> v_tax THEN
            RAISE EXCEPTION 'CLOSURE_FIGURES: account % holds % with % interest accrued (tax rate %)', a.account_number, v_balance,
                v_interest, v_rate USING ERRCODE = 'P0001';
        END IF;
        IF NEW.fee <> LEAST(NEW.fee_set, v_balance + v_interest - v_tax) THEN
            RAISE EXCEPTION 'CLOSURE_FEE: the fee is % (never more than the % the account pays out)', NEW.fee_set,
                v_balance + v_interest - v_tax USING ERRCODE = 'P0001';
        END IF;
        IF NEW.payout_method = 'TRANSFER' AND (SELECT status FROM savings.deposit_account
                                                WHERE tenant_id = NEW.tenant_id AND account_id = NEW.payout_account_id) <> 'ACTIVE' THEN
            RAISE EXCEPTION 'CLOSURE_PAYOUT_ACCOUNT: the receiving account is no longer active' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.payout_method = 'CASH' AND (SELECT status FROM savings.till_session
                                            WHERE tenant_id = NEW.tenant_id AND session_id = NEW.session_id) <> 'OPEN' THEN
            RAISE EXCEPTION 'CLOSURE_TILL: the teller''s till is no longer open' USING ERRCODE = 'P0001';
        END IF;
    ELSIF NEW.business_date IS NOT NULL OR NEW.entry_id IS NOT NULL THEN
        RAISE EXCEPTION 'CLOSURE_STATUS: only an approved closure has figures' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

-- CP3 CP4 (at commit): V50's posting check with the fee, the payable account and the payment entry.
CREATE OR REPLACE FUNCTION savings.check_account_closure() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    a savings.deposit_account%ROWTYPE;
    pr savings.deposit_product%ROWTYPE;
    e ledger.journal_entry%ROWTYPE;
    v_target varchar;
    v_target_account uuid;
    v_left numeric;
    v_bad int;
    v_paid_to varchar;
    v_wrong boolean;
BEGIN
    IF NEW.status <> 'APPROVED' THEN
        RETURN NULL;
    END IF;
    SELECT * INTO a FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    SELECT * INTO pr FROM savings.deposit_product WHERE tenant_id = NEW.tenant_id AND product_code = a.product_code;
    SELECT ledger_balance INTO v_left FROM savings.account_balance WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    IF a.status <> 'CLOSED' OR v_left <> 0 THEN
        RAISE EXCEPTION 'CLOSURE_INCOMPLETE: account % must be closed at zero (status %, balance %)', a.account_number, a.status,
            v_left USING ERRCODE = 'P0001';
    END IF;
    IF NEW.entry_id IS NOT NULL THEN
        SELECT * INTO e FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
        IF e.source <> 'CLOSURE' OR e.business_date <> NEW.business_date THEN
            RAISE EXCEPTION 'CLOSURE_POSTING: the closure entry is a CLOSURE entry on %', NEW.business_date USING ERRCODE = 'P0001';
        END IF;
        IF NEW.payout_method = 'TRANSFER' THEN
            SELECT gl_control_account, account_id INTO v_target, v_target_account FROM savings.deposit_account
             WHERE tenant_id = NEW.tenant_id AND account_id = NEW.payout_account_id;
        ELSIF NEW.payout_method = 'CASH' THEN
            SELECT l.gl_cash, NULL::uuid INTO v_target, v_target_account FROM savings.till_session s
              JOIN savings.till l ON l.tenant_id = s.tenant_id AND l.till_id = s.till_id
             WHERE s.tenant_id = NEW.tenant_id AND s.session_id = NEW.session_id;
        ELSE
            v_target := NEW.gl_payouts_payable;
            v_target_account := NULL;
        END IF;
        -- expected movement (debit positive) per account code and subledger account, against what was posted
        SELECT count(*) INTO v_bad FROM (
            SELECT code, sub, sum(amount) AS expected FROM (
                VALUES (a.gl_control_account, a.account_id, NEW.balance),
                       (pr.gl_interest_payable, NULL::uuid, NEW.interest_gross),
                       (pr.gl_withholding_tax, NULL::uuid, -NEW.interest_tax),
                       (NEW.gl_fee_income, NULL::uuid, -NEW.fee),
                       (v_target, v_target_account, -NEW.payout)) x(code, sub, amount)
             WHERE code IS NOT NULL
             GROUP BY code, sub) want
          FULL JOIN (SELECT account_code AS code, subledger_account_id AS sub,
                            sum(CASE side WHEN 'D' THEN amount ELSE -amount END) AS posted
                       FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id
                      GROUP BY account_code, subledger_account_id) got
            ON got.code = want.code AND got.sub IS NOT DISTINCT FROM want.sub
         WHERE COALESCE(want.expected, 0) <> COALESCE(got.posted, 0);
        IF v_bad > 0 THEN
            RAISE EXCEPTION 'CLOSURE_POSTING: the entry must move % out of %, % out of interest payable, % to tax, % fee and % to %',
                NEW.balance, a.account_number, NEW.interest_gross, NEW.interest_tax, NEW.fee, NEW.payout, v_target USING ERRCODE = 'P0001';
        END IF;
    END IF;
    IF NEW.payment_entry_id IS NOT NULL THEN
        IF NEW.payout_method = 'MPESA' THEN
            SELECT gl_clearing INTO v_paid_to FROM payments.mpesa_b2c_account WHERE tenant_id = NEW.tenant_id AND short_code = NEW.short_code;
        ELSE
            v_paid_to := NEW.gl_bank;
        END IF;
        SELECT * INTO e FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.payment_entry_id;
        SELECT COALESCE(sum(amount) FILTER (WHERE side = 'D' AND account_code = NEW.gl_payouts_payable AND branch_code = a.branch_code
                                            AND currency = a.currency AND subledger_account_id IS NULL), 0) <> NEW.payout
            OR COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v_paid_to AND currency = a.currency
                                            AND subledger_account_id IS NULL), 0) <> NEW.payout
            OR count(*) <> 2
          INTO v_wrong
          FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.payment_entry_id;
        IF v_wrong OR e.source IS DISTINCT FROM 'CLOSURE_PAYOUT' OR e.business_date <> NEW.paid_on THEN
            RAISE EXCEPTION 'CLOSURE_PAYOUT_POSTING: the payment must move % from % to % on % and nothing else', NEW.payout,
                NEW.gl_payouts_payable, v_paid_to, NEW.paid_on USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NULL;
END $$;

-- CP4: a CLOSURE_PAYOUT entry belongs to a closure's payment.
CREATE FUNCTION savings.check_closure_payout_entry() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source = 'CLOSURE_PAYOUT' AND NOT EXISTS (SELECT 1 FROM savings.account_closure
                                                      WHERE tenant_id = NEW.tenant_id AND payment_entry_id = NEW.entry_id) THEN
        RAISE EXCEPTION 'CLOSURE_PAYOUT_POSTING: entry % is not a closure payout''s payment', NEW.entry_id USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER journal_entry_closure_payout AFTER INSERT ON ledger.journal_entry
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_closure_payout_entry();

-- CP5: payouts payable is a control account (manual journals cannot reach it) and is reconciled.
DO $$
DECLARE
    v_def text := pg_get_functiondef('ledger.is_control_account(uuid, varchar)'::regprocedure);
    v_anchor text := $a$OR EXISTS (SELECT 1 FROM savings.cash_order WHERE tenant_id = p_tenant AND gl_cash_in_transit = p_code)$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V68: ledger.is_control_account changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, v_anchor || $b$
        OR EXISTS (SELECT 1 FROM savings.closure_settings WHERE tenant_id = p_tenant AND gl_payouts_payable = p_code)
        OR EXISTS (SELECT 1 FROM savings.account_closure WHERE tenant_id = p_tenant AND gl_payouts_payable = p_code)$b$);
END $$;

ALTER TABLE ledger.reconciliation_result DROP CONSTRAINT reconciliation_result_check_code_check;
ALTER TABLE ledger.reconciliation_result ADD CONSTRAINT reconciliation_result_check_code_check
    CHECK (check_code IN ('SAVINGS_CONTROL', 'SAVINGS_INTEREST_PAYABLE', 'LOAN_PRINCIPAL', 'LOAN_INTEREST_RECEIVABLE',
                          'LOAN_PENALTY_RECEIVABLE', 'LOAN_OVERPAYMENT', 'LOAN_INTEREST_SUSPENSE', 'LOAN_LOSS_ALLOWANCE',
                          'SHARE_CAPITAL', 'TERM_DEPOSIT_PRINCIPAL', 'TERM_DEPOSIT_INTEREST', 'MEMBER_REFUNDS_PAYABLE',
                          'CASH_IN_TRANSIT', 'CLOSURE_PAYOUTS_PAYABLE'));

ALTER TABLE savings.closure_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.closure_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.closure_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.closure_settings TO mfi_app;
