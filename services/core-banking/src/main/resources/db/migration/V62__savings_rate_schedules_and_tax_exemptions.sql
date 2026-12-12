-- =============================================================================
-- V62 (increment 69, ADR-0069): savings interest rates that change from a date, tiered by balance, and
-- withholding tax exemptions.
--
--   SR1 finance proposes a rate schedule for a savings product, effective from a date after the business
--       date: 1 to 10 tiers, each a minimum balance (the first may be 0) and a rate; the tier the balance reaches
--       sets the rate for the whole balance; a balance below the lowest tier earns nothing
--   SR2 a different person approves (still before its date) or rejects it (with a reason); an approved schedule
--       is cancelled with a reason only before its date; the proposal and its tiers never change; nothing is deleted
--   SR3 from its date the latest approved schedule replaces the product's flat rate and minimum balance; before
--       any schedule the product's flat rate applies (V18); accruals use the rate in force for the day's balance
--   TX1 a member may be exempt from withholding tax on savings interest: a certificate reference, a reason and
--       validity dates; asked for by one person, approved or rejected by another; revoked with a reason, from the
--       business date of revocation; never changed otherwise or deleted
--   TX2 interest postings, member exits and account closures take the tax rate in force for the account's member
--       on the day (0 while exempt, otherwise the product's rate)
-- =============================================================================

-- SR1, SR2 -------------------------------------------------------------------
CREATE TABLE savings.product_rate (
    tenant_id        uuid          NOT NULL,
    rate_id          uuid          NOT NULL,
    product_code     varchar(32)   NOT NULL,
    effective_from   date          NOT NULL,
    reason           varchar(300)  NOT NULL CHECK (reason IS NOT NULL AND length(btrim(reason)) >= 10),
    status           varchar(10)   NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED', 'CANCELLED')),
    requested_by     varchar(100)  NOT NULL,
    requested_at     timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by       varchar(100),
    decided_at       timestamptz,
    decision_reason  varchar(300),
    cancelled_by     varchar(100),
    cancelled_at     timestamptz,
    cancel_reason    varchar(300),
    PRIMARY KEY (tenant_id, rate_id),
    FOREIGN KEY (tenant_id, product_code) REFERENCES savings.deposit_product (tenant_id, product_code),
    CHECK (decided_by IS NULL OR decided_by <> requested_by),
    CHECK ((status = 'PENDING') = (decided_by IS NULL)),
    CHECK (status <> 'REJECTED' OR (decision_reason IS NOT NULL AND length(btrim(decision_reason)) >= 3)),
    CHECK ((status = 'CANCELLED') = (cancelled_by IS NOT NULL)),
    CHECK (status <> 'CANCELLED' OR (cancel_reason IS NOT NULL AND length(btrim(cancel_reason)) >= 3))
);
CREATE UNIQUE INDEX product_rate_one_pending ON savings.product_rate (tenant_id, product_code) WHERE status = 'PENDING';
CREATE UNIQUE INDEX product_rate_one_per_date ON savings.product_rate (tenant_id, product_code, effective_from)
    WHERE status = 'APPROVED';

CREATE TABLE savings.product_rate_tier (
    tenant_id     uuid          NOT NULL,
    rate_id       uuid          NOT NULL,
    min_balance   numeric(19,2) NOT NULL CHECK (min_balance >= 0),
    rate          numeric(9,6)  NOT NULL CHECK (rate >= 0 AND rate <= 100),
    PRIMARY KEY (tenant_id, rate_id, min_balance),
    FOREIGN KEY (tenant_id, rate_id) REFERENCES savings.product_rate (tenant_id, rate_id)
);

CREATE FUNCTION savings.guard_product_rate() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'SAVINGS_RATE_FINAL: rate schedules are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' THEN
            RAISE EXCEPTION 'SAVINGS_RATE_STATUS: rate schedules start PENDING' USING ERRCODE = 'P0001';
        END IF;
        IF v_today IS NULL OR NEW.effective_from <= v_today THEN
            RAISE EXCEPTION 'SAVINGS_RATE_DATE: a new rate takes effect after the business date %', v_today USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.rate_id, NEW.product_code, NEW.effective_from, NEW.reason, NEW.requested_by, NEW.requested_at)
       IS DISTINCT FROM (OLD.rate_id, OLD.product_code, OLD.effective_from, OLD.reason, OLD.requested_by, OLD.requested_at) THEN
        RAISE EXCEPTION 'SAVINGS_RATE_FINAL: the proposal never changes' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status = 'PENDING' AND NEW.status IN ('APPROVED', 'REJECTED') THEN
        IF NEW.status = 'APPROVED' AND NEW.effective_from <= v_today THEN
            RAISE EXCEPTION 'SAVINGS_RATE_DATE: % has passed; reject it and propose a later date', NEW.effective_from
                USING ERRCODE = 'P0001';
        END IF;
        NEW.decided_at := clock_timestamp();
        RETURN NEW;
    END IF;
    IF OLD.status = 'APPROVED' AND NEW.status = 'CANCELLED'
       AND (NEW.decided_by, NEW.decided_at, NEW.decision_reason) IS NOT DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_reason) THEN
        IF NEW.effective_from <= v_today THEN
            RAISE EXCEPTION 'SAVINGS_RATE_IN_FORCE: the rate took effect on %; propose a new one instead', NEW.effective_from
                USING ERRCODE = 'P0001';
        END IF;
        NEW.cancelled_at := clock_timestamp();
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'SAVINGS_RATE_FINAL: a % schedule cannot become %', OLD.status, NEW.status USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER product_rate_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.product_rate
    FOR EACH ROW EXECUTE FUNCTION savings.guard_product_rate();

CREATE FUNCTION savings.guard_product_rate_tier() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    r savings.product_rate%ROWTYPE;
    p savings.deposit_product%ROWTYPE;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'SAVINGS_RATE_FINAL: tiers are never changed or deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO r FROM savings.product_rate WHERE tenant_id = NEW.tenant_id AND rate_id = NEW.rate_id;
    IF r.status <> 'PENDING' THEN
        RAISE EXCEPTION 'SAVINGS_RATE_FINAL: tiers are added only while the schedule is pending' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO p FROM savings.deposit_product WHERE tenant_id = NEW.tenant_id AND product_code = r.product_code;
    IF NEW.rate > 0 AND (p.gl_interest_expense IS NULL OR p.gl_interest_payable IS NULL) THEN
        RAISE EXCEPTION 'SAVINGS_RATE_ACCOUNTS: product % has no interest expense and payable accounts', r.product_code
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER product_rate_tier_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.product_rate_tier
    FOR EACH ROW EXECUTE FUNCTION savings.guard_product_rate_tier();

CREATE FUNCTION savings.check_product_rate_tiers() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    n int;
BEGIN
    SELECT count(*) INTO n FROM savings.product_rate_tier WHERE tenant_id = NEW.tenant_id AND rate_id = NEW.rate_id;
    IF n < 1 OR n > 10 THEN
        RAISE EXCEPTION 'SAVINGS_RATE_TIERS: a schedule has 1 to 10 tiers, not %', n USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER product_rate_tiers AFTER INSERT ON savings.product_rate
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_product_rate_tiers();

-- SR3: the annual rate for a balance on a day.
CREATE FUNCTION savings.rate_for(p_tenant uuid, p_product varchar, p_date date, p_balance numeric) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    WITH s AS (
        SELECT r.rate_id FROM savings.product_rate r
         WHERE r.tenant_id = p_tenant AND r.product_code = p_product AND r.status = 'APPROVED' AND r.effective_from <= p_date
         ORDER BY r.effective_from DESC LIMIT 1
    )
    SELECT CASE
        WHEN p_balance IS NULL OR p_balance <= 0 THEN 0
        WHEN EXISTS (SELECT 1 FROM s) THEN
            COALESCE((SELECT t.rate FROM savings.product_rate_tier t, s
                       WHERE t.tenant_id = p_tenant AND t.rate_id = s.rate_id AND t.min_balance <= p_balance
                       ORDER BY t.min_balance DESC LIMIT 1), 0)
        ELSE (SELECT CASE WHEN p_balance >= p.interest_min_balance THEN p.interest_rate ELSE 0 END
                FROM savings.deposit_product p WHERE p.tenant_id = p_tenant AND p.product_code = p_product)
    END
$$;

-- Whether any balance can earn interest in a product on a day (which products end of day looks at).
CREATE FUNCTION savings.product_earns(p_tenant uuid, p_product varchar, p_date date) RETURNS boolean
    LANGUAGE sql STABLE
AS $$
    WITH s AS (
        SELECT r.rate_id FROM savings.product_rate r
         WHERE r.tenant_id = p_tenant AND r.product_code = p_product AND r.status = 'APPROVED' AND r.effective_from <= p_date
         ORDER BY r.effective_from DESC LIMIT 1
    )
    SELECT CASE WHEN EXISTS (SELECT 1 FROM s)
                THEN EXISTS (SELECT 1 FROM savings.product_rate_tier t, s WHERE t.tenant_id = p_tenant AND t.rate_id = s.rate_id AND t.rate > 0)
                ELSE (SELECT p.interest_rate > 0 FROM savings.deposit_product p WHERE p.tenant_id = p_tenant AND p.product_code = p_product)
           END
$$;

-- TX1 ------------------------------------------------------------------------
CREATE TABLE savings.tax_exemption (
    tenant_id        uuid          NOT NULL,
    exemption_id     uuid          NOT NULL,
    customer_id      uuid          NOT NULL,
    certificate_ref  varchar(60)   NOT NULL CHECK (certificate_ref IS NOT NULL AND length(btrim(certificate_ref)) >= 3),
    reason           varchar(300)  NOT NULL CHECK (reason IS NOT NULL AND length(btrim(reason)) >= 10),
    valid_from       date          NOT NULL,
    valid_to         date,
    status           varchar(10)   NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'ACTIVE', 'REJECTED', 'REVOKED')),
    requested_by     varchar(100)  NOT NULL,
    requested_at     timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by       varchar(100),
    decided_at       timestamptz,
    decision_reason  varchar(300),
    revoked_by       varchar(100),
    revoked_on       date,
    revoke_reason    varchar(300),
    PRIMARY KEY (tenant_id, exemption_id),
    FOREIGN KEY (tenant_id, customer_id) REFERENCES customer.customer (tenant_id, customer_id),
    CHECK (valid_to IS NULL OR valid_to >= valid_from),
    CHECK (decided_by IS NULL OR decided_by <> requested_by),
    CHECK ((status = 'PENDING') = (decided_by IS NULL)),
    CHECK (status <> 'REJECTED' OR (decision_reason IS NOT NULL AND length(btrim(decision_reason)) >= 3)),
    CHECK ((status = 'REVOKED') = (revoked_by IS NOT NULL AND revoked_on IS NOT NULL)),
    CHECK (status <> 'REVOKED' OR (revoke_reason IS NOT NULL AND length(btrim(revoke_reason)) >= 3))
);
CREATE UNIQUE INDEX tax_exemption_one_open ON savings.tax_exemption (tenant_id, customer_id) WHERE status IN ('PENDING', 'ACTIVE');

CREATE FUNCTION savings.guard_tax_exemption() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'TAX_EXEMPTION_FINAL: exemptions are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' THEN
            RAISE EXCEPTION 'TAX_EXEMPTION_STATUS: exemptions start PENDING' USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.exemption_id, NEW.customer_id, NEW.certificate_ref, NEW.reason, NEW.valid_from, NEW.valid_to, NEW.requested_by, NEW.requested_at)
       IS DISTINCT FROM (OLD.exemption_id, OLD.customer_id, OLD.certificate_ref, OLD.reason, OLD.valid_from, OLD.valid_to,
                         OLD.requested_by, OLD.requested_at) THEN
        RAISE EXCEPTION 'TAX_EXEMPTION_FINAL: the request never changes' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status = 'PENDING' AND NEW.status IN ('ACTIVE', 'REJECTED') THEN
        NEW.decided_at := clock_timestamp();
        RETURN NEW;
    END IF;
    IF OLD.status = 'ACTIVE' AND NEW.status = 'REVOKED'
       AND (NEW.decided_by, NEW.decided_at, NEW.decision_reason) IS NOT DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_reason) THEN
        IF NEW.revoked_on IS DISTINCT FROM v_today THEN
            RAISE EXCEPTION 'TAX_EXEMPTION_REVOKE: an exemption is revoked from the business date %', v_today USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'TAX_EXEMPTION_FINAL: a % exemption cannot become %', OLD.status, NEW.status USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER tax_exemption_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.tax_exemption
    FOR EACH ROW EXECUTE FUNCTION savings.guard_tax_exemption();

-- TX2: the withholding tax rate on an account's interest on a day.
CREATE FUNCTION savings.tax_rate_for(p_tenant uuid, p_account uuid, p_date date) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT CASE WHEN EXISTS (
                SELECT 1 FROM savings.tax_exemption x
                 WHERE x.tenant_id = a.tenant_id AND x.customer_id = a.customer_id
                   AND (x.status = 'ACTIVE' OR (x.status = 'REVOKED' AND p_date < x.revoked_on))
                   AND p_date >= x.valid_from AND (x.valid_to IS NULL OR p_date <= x.valid_to))
           THEN 0 ELSE p.withholding_tax_rate END
      FROM savings.deposit_account a
      JOIN savings.deposit_product p ON p.tenant_id = a.tenant_id AND p.product_code = a.product_code
     WHERE a.tenant_id = p_tenant AND a.account_id = p_account
$$;

-- SR3, TX2: the V18, V39 and V50 checks, using the rate and tax in force.
CREATE OR REPLACE FUNCTION savings.check_interest_accrual() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    a savings.deposit_account%ROWTYPE;
    p savings.deposit_product%ROWTYPE;
    v_balance numeric;
    v_last_end date;
    v_prev_exact numeric;
    v_prev_posted numeric;
    v_expected numeric;
    v_key text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM tenancy.business_date b
                     JOIN ledger.eod_run r ON r.tenant_id = b.tenant_id AND r.business_date = b.current_date_
                    WHERE b.tenant_id = NEW.tenant_id AND b.current_date_ = NEW.business_date AND r.status = 'RUNNING') THEN
        RAISE EXCEPTION 'EOD_WRONG_DATE: % is not the current business date with a RUNNING EOD', NEW.business_date
            USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO a FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    SELECT * INTO p FROM savings.deposit_product WHERE tenant_id = a.tenant_id AND product_code = a.product_code;
    IF a.status = 'CLOSED' OR NEW.product_code <> a.product_code OR NEW.branch_code <> a.branch_code THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_MISMATCH: account %, product or rate do not match', a.account_number
            USING ERRCODE = 'P0001';
    END IF;
    SELECT COALESCE(sum(CASE l.side WHEN 'C' THEN l.amount ELSE -l.amount END), 0) INTO v_balance
      FROM ledger.journal_line l
      JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
     WHERE l.tenant_id = NEW.tenant_id AND l.subledger_account_id = NEW.account_id AND e.business_date <= NEW.business_date;
    IF v_balance <> NEW.balance THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_BALANCE: balance % is not the ledger balance %', NEW.balance, v_balance
            USING ERRCODE = 'P0001';
    END IF;
    -- V62: the rate in force on the day for this balance (a schedule's tier, or the product's flat rate and minimum)
    IF NEW.rate <> savings.rate_for(NEW.tenant_id, a.product_code, NEW.business_date, v_balance) THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_MISMATCH: rate % is not the rate % in force for a balance of % on %', NEW.rate,
            savings.rate_for(NEW.tenant_id, a.product_code, NEW.business_date, v_balance), v_balance, NEW.business_date
            USING ERRCODE = 'P0001';
    END IF;
    SELECT max(period_end) INTO v_last_end FROM savings.interest_posting
     WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    SELECT COALESCE(sum(daily_exact), 0), COALESCE(sum(posted), 0) INTO v_prev_exact, v_prev_posted
      FROM savings.interest_accrual
     WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id
       AND business_date > COALESCE(v_last_end, '-infinity'::date);
    v_expected := round(v_prev_exact + round(NEW.balance * NEW.rate / 36500, 10), 2) - v_prev_posted;
    IF NEW.posted <> v_expected THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_ROUNDING: posted % but the period needs %', NEW.posted, v_expected
            USING ERRCODE = 'P0001';
    END IF;
    IF NEW.entry_id IS NOT NULL THEN
        SELECT idempotency_key INTO v_key FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
        IF v_key IS DISTINCT FROM 'savings-accrual:' || NEW.product_code || ':' || NEW.branch_code || ':' || NEW.business_date THEN
            RAISE EXCEPTION 'EOD_ENTRY_MISMATCH: entry % is not the accrual entry', NEW.entry_id USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION savings.check_interest_posting() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_last_end date;
    v_first date;
    v_gross numeric;
    v_rate numeric;
    v_key text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM tenancy.business_date b
                     JOIN ledger.eod_run r ON r.tenant_id = b.tenant_id AND r.business_date = b.current_date_
                    WHERE b.tenant_id = NEW.tenant_id AND b.current_date_ = NEW.period_end AND r.status = 'RUNNING') THEN
        RAISE EXCEPTION 'EOD_WRONG_DATE: interest is posted during end of day of the period end' USING ERRCODE = 'P0001';
    END IF;
    SELECT max(period_end) INTO v_last_end FROM savings.interest_posting
     WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    SELECT min(business_date), sum(posted) INTO v_first, v_gross FROM savings.interest_accrual
     WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id
       AND business_date > COALESCE(v_last_end, '-infinity'::date) AND business_date <= NEW.period_end;
    IF NEW.period_start <> COALESCE(v_last_end + 1, v_first) OR NEW.gross <> v_gross THEN
        RAISE EXCEPTION 'INTEREST_POSTING_PERIOD: posting % to % gross % does not match accruals from % gross %',
            NEW.period_start, NEW.period_end, NEW.gross, COALESCE(v_last_end + 1, v_first), v_gross USING ERRCODE = 'P0001';
    END IF;
    v_rate := savings.tax_rate_for(NEW.tenant_id, NEW.account_id, NEW.period_end);  -- V62: exemptions
    IF NEW.tax_rate <> v_rate OR NEW.tax <> round(NEW.gross * v_rate / 100, 2) THEN
        RAISE EXCEPTION 'INTEREST_POSTING_TAX: tax % at % does not match the rate in force %', NEW.tax, NEW.tax_rate, v_rate
            USING ERRCODE = 'P0001';
    END IF;
    SELECT idempotency_key INTO v_key FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    IF v_key IS DISTINCT FROM 'savings-interest:' || NEW.account_id || ':' || NEW.period_end THEN
        RAISE EXCEPTION 'EOD_ENTRY_MISMATCH: entry % is not this posting''s entry', NEW.entry_id USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION membership.guard_exit_account() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    r membership.exit_request%ROWTYPE;
    a savings.deposit_account%ROWTYPE;
    v_balance numeric;
    v_interest numeric;
    v_tax_rate numeric;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'EXIT_IMMUTABLE: settled accounts never change' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO r FROM membership.exit_request WHERE tenant_id = NEW.tenant_id AND exit_id = NEW.exit_id;
    SELECT * INTO a FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    -- the balance before the exit's own entry (posted before or after these rows)
    SELECT b.ledger_balance + COALESCE((SELECT sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END) FROM ledger.journal_line l
                                         WHERE l.tenant_id = NEW.tenant_id AND l.entry_id = r.entry_id
                                           AND l.subledger_account_id = NEW.account_id), 0)
      INTO v_balance FROM savings.account_balance b WHERE b.tenant_id = NEW.tenant_id AND b.account_id = NEW.account_id;
    v_interest := membership.unposted_interest(NEW.tenant_id, NEW.account_id);
    v_tax_rate := savings.tax_rate_for(NEW.tenant_id, NEW.account_id, (SELECT current_date_ FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id));  -- V62
    IF r.status <> 'APPROVED' OR a.customer_id <> r.customer_id OR a.status = 'CLOSED' OR NEW.balance <> v_balance
       OR NEW.interest_gross <> v_interest OR NEW.interest_tax <> round(v_interest * v_tax_rate / 100, 2) THEN
        RAISE EXCEPTION 'EXIT_ACCOUNT_INVALID: account % holds % with % interest accrued (tax rate %)', a.account_number, v_balance,
            v_interest, v_tax_rate USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION savings.guard_account_closure() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    a savings.deposit_account%ROWTYPE;
    p savings.deposit_account%ROWTYPE;
    t record;
    v_balance numeric;
    v_interest numeric;
    v_rate numeric;
    n int;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'CLOSURE_IMMUTABLE: closures are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO a FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'REQUESTED' THEN
            RAISE EXCEPTION 'CLOSURE_STATUS: a closure starts as REQUESTED' USING ERRCODE = 'P0001';
        END IF;
        IF a.status = 'CLOSED' THEN
            RAISE EXCEPTION 'CLOSURE_ACCOUNT: account % is already closed', a.account_number USING ERRCODE = 'P0001';
        END IF;
        IF NEW.payout_method = 'TRANSFER' THEN
            SELECT * INTO p FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.payout_account_id;
            IF p.customer_id IS DISTINCT FROM a.customer_id OR p.status <> 'ACTIVE' OR p.currency <> a.currency
               OR p.branch_code <> a.branch_code THEN
                RAISE EXCEPTION 'CLOSURE_PAYOUT_ACCOUNT: the money goes to another active account of the same member at % in %',
                    a.branch_code, a.currency USING ERRCODE = 'P0001';
            END IF;
        ELSE
            SELECT s.status, s.teller, l.branch_code, l.currency INTO t FROM savings.till_session s
              JOIN savings.till l ON l.tenant_id = s.tenant_id AND l.till_id = s.till_id
             WHERE s.tenant_id = NEW.tenant_id AND s.session_id = NEW.session_id;
            IF t.status <> 'OPEN' OR t.teller <> NEW.requested_by OR t.branch_code <> a.branch_code OR t.currency <> a.currency THEN
                RAISE EXCEPTION 'CLOSURE_TILL: cash is paid from the asking teller''s open till at %', a.branch_code
                    USING ERRCODE = 'P0001';
            END IF;
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'CLOSURE_IMMUTABLE: closure is %', OLD.status USING ERRCODE = 'P0001';
    END IF;
    IF NEW.closure_id <> OLD.closure_id OR NEW.idempotency_key <> OLD.idempotency_key OR NEW.account_id <> OLD.account_id
       OR NEW.reason <> OLD.reason OR NEW.payout_method <> OLD.payout_method
       OR NEW.payout_account_id IS DISTINCT FROM OLD.payout_account_id OR NEW.session_id IS DISTINCT FROM OLD.session_id
       OR NEW.requested_by <> OLD.requested_by OR NEW.requested_at <> OLD.requested_at THEN
        RAISE EXCEPTION 'CLOSURE_IMMUTABLE: only the decision is recorded' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'APPROVED' THEN
        IF a.status = 'CLOSED' THEN
            RAISE EXCEPTION 'CLOSURE_ACCOUNT: account % is already closed', a.account_number USING ERRCODE = 'P0001';
        END IF;
        IF NEW.business_date <> (SELECT current_date_ FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id) THEN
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
        SELECT b.ledger_balance + COALESCE((SELECT sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END) FROM ledger.journal_line l
                                             WHERE l.tenant_id = NEW.tenant_id AND l.entry_id = NEW.entry_id
                                               AND l.subledger_account_id = NEW.account_id), 0)
          INTO v_balance FROM savings.account_balance b WHERE b.tenant_id = NEW.tenant_id AND b.account_id = NEW.account_id;
        IF v_balance < 0 THEN
            RAISE EXCEPTION 'CLOSURE_OVERDRAWN: account % is overdrawn by %', a.account_number, -v_balance USING ERRCODE = 'P0001';
        END IF;
        v_interest := membership.unposted_interest(NEW.tenant_id, NEW.account_id);
        v_rate := savings.tax_rate_for(NEW.tenant_id, NEW.account_id, (SELECT current_date_ FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id));  -- V62
        IF NEW.balance <> v_balance OR NEW.interest_gross <> v_interest OR NEW.interest_tax <> round(v_interest * v_rate / 100, 2) THEN
            RAISE EXCEPTION 'CLOSURE_FIGURES: account % holds % with % interest accrued (tax rate %)', a.account_number, v_balance,
                v_interest, v_rate USING ERRCODE = 'P0001';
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

ALTER TABLE savings.product_rate ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.product_rate FORCE ROW LEVEL SECURITY;
ALTER TABLE savings.product_rate_tier ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.product_rate_tier FORCE ROW LEVEL SECURITY;
ALTER TABLE savings.tax_exemption ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.tax_exemption FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.product_rate
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON savings.product_rate_tier
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON savings.tax_exemption
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.product_rate TO mfi_app;
GRANT SELECT, INSERT ON savings.product_rate_tier TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON savings.tax_exemption TO mfi_app;
GRANT EXECUTE ON FUNCTION savings.rate_for(uuid, varchar, date, numeric), savings.product_earns(uuid, varchar, date),
    savings.tax_rate_for(uuid, uuid, date) TO mfi_app;
