-- Increment 57 (ADR-0057): closing one savings account while the member stays.
--
-- AC1  a closure is asked for with a reason and a payout: into another active account of the same member (same branch
--      and currency), or in cash from the asking teller's open till at the account's branch; one open request per account
-- AC2  only a second person approves or rejects (anyone may cancel, with a reason); figures are fixed at approval:
--      the ledger balance, interest accrued since the last monthly credit and withholding tax on it, on the business date
-- AC3  approval needs no active holds, no waiting teller transactions and no overdraft
-- AC4  at commit an approved closure has closed the account, left it at zero, and posted exactly: the balance out of the
--      account, gross interest out of interest payable, tax into the tax account, and the payout into the other account
--      or out of the till; a CLOSURE entry exists only for an approved closure
-- AC5  a savings account is closed only by an approved closure or a member exit
-- AC6  a till with a cash closure waiting is not closed

CREATE TABLE savings.account_closure (
    tenant_id         uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    closure_id        uuid          NOT NULL,
    idempotency_key   varchar(100)  NOT NULL,
    account_id        uuid          NOT NULL,
    reason            varchar(300)  NOT NULL CHECK (length(btrim(reason)) >= 3),
    payout_method     varchar(16)   NOT NULL CHECK (payout_method IN ('TRANSFER', 'CASH')),
    payout_account_id uuid,
    session_id        uuid,
    status            varchar(16)   NOT NULL DEFAULT 'REQUESTED'
        CHECK (status IN ('REQUESTED', 'APPROVED', 'REJECTED', 'CANCELLED')),
    requested_by      varchar(100)  NOT NULL,
    requested_at      timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by        varchar(100),
    decided_at        timestamptz,
    decision_reason   varchar(300),
    business_date     date,
    balance           numeric(19,4),
    interest_gross    numeric(19,4),
    interest_tax      numeric(19,4),
    payout            numeric(19,4),
    entry_id          uuid,
    PRIMARY KEY (tenant_id, closure_id),
    UNIQUE (tenant_id, idempotency_key),
    FOREIGN KEY (tenant_id, account_id) REFERENCES savings.deposit_account (tenant_id, account_id),
    FOREIGN KEY (tenant_id, payout_account_id) REFERENCES savings.deposit_account (tenant_id, account_id),
    FOREIGN KEY (tenant_id, session_id) REFERENCES savings.till_session (tenant_id, session_id),
    FOREIGN KEY (tenant_id, entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id) DEFERRABLE INITIALLY DEFERRED,
    CHECK ((payout_method = 'TRANSFER') = (payout_account_id IS NOT NULL)),
    CHECK ((payout_method = 'CASH') = (session_id IS NOT NULL)),
    CHECK (payout_account_id IS NULL OR payout_account_id <> account_id),
    CHECK ((status = 'REQUESTED') = (decided_by IS NULL)),
    CHECK (status NOT IN ('APPROVED', 'REJECTED') OR decided_by <> requested_by),
    CHECK (status IN ('REQUESTED', 'APPROVED') OR length(btrim(COALESCE(decision_reason, ''))) >= 3),
    CHECK ((status = 'APPROVED') = (business_date IS NOT NULL AND balance IS NOT NULL AND interest_gross IS NOT NULL
                                    AND interest_tax IS NOT NULL AND payout IS NOT NULL)),
    CHECK (balance IS NULL OR (balance >= 0 AND interest_gross >= 0 AND interest_tax >= 0 AND interest_tax <= interest_gross
                               AND payout = balance + interest_gross - interest_tax)),
    CHECK (status <> 'APPROVED' OR (entry_id IS NULL) = (balance = 0 AND interest_gross = 0))
);
CREATE UNIQUE INDEX account_closure_one_open ON savings.account_closure (tenant_id, account_id) WHERE status = 'REQUESTED';
CREATE INDEX account_closure_status_idx ON savings.account_closure (tenant_id, status, requested_at);
CREATE INDEX account_closure_session_idx ON savings.account_closure (tenant_id, session_id) WHERE session_id IS NOT NULL;

-- AC1 AC2 AC3
CREATE FUNCTION savings.guard_account_closure() RETURNS trigger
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
        SELECT withholding_tax_rate INTO v_rate FROM savings.deposit_product WHERE tenant_id = NEW.tenant_id AND product_code = a.product_code;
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
CREATE TRIGGER account_closure_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.account_closure
    FOR EACH ROW EXECUTE FUNCTION savings.guard_account_closure();

-- AC4 (at commit)
CREATE FUNCTION savings.check_account_closure() RETURNS trigger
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
    IF NEW.entry_id IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT * INTO e FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    IF e.source <> 'CLOSURE' OR e.business_date <> NEW.business_date THEN
        RAISE EXCEPTION 'CLOSURE_POSTING: the closure entry is a CLOSURE entry on %', NEW.business_date USING ERRCODE = 'P0001';
    END IF;
    IF NEW.payout_method = 'TRANSFER' THEN
        SELECT gl_control_account, account_id INTO v_target, v_target_account FROM savings.deposit_account
         WHERE tenant_id = NEW.tenant_id AND account_id = NEW.payout_account_id;
    ELSE
        SELECT l.gl_cash, NULL::uuid INTO v_target, v_target_account FROM savings.till_session s
          JOIN savings.till l ON l.tenant_id = s.tenant_id AND l.till_id = s.till_id
         WHERE s.tenant_id = NEW.tenant_id AND s.session_id = NEW.session_id;
    END IF;
    -- expected movement (debit positive) per account code and subledger account, against what was posted
    SELECT count(*) INTO v_bad FROM (
        SELECT code, sub, sum(amount) AS expected FROM (
            VALUES (a.gl_control_account, a.account_id, NEW.balance),
                   (pr.gl_interest_payable, NULL::uuid, NEW.interest_gross),
                   (pr.gl_withholding_tax, NULL::uuid, -NEW.interest_tax),
                   (v_target, v_target_account, -NEW.payout)) x(code, sub, amount)
         GROUP BY code, sub) want
      FULL JOIN (SELECT account_code AS code, subledger_account_id AS sub,
                        sum(CASE side WHEN 'D' THEN amount ELSE -amount END) AS posted
                   FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id
                  GROUP BY account_code, subledger_account_id) got
        ON got.code = want.code AND got.sub IS NOT DISTINCT FROM want.sub
     WHERE COALESCE(want.expected, 0) <> COALESCE(got.posted, 0);
    IF v_bad > 0 THEN
        RAISE EXCEPTION 'CLOSURE_POSTING: the entry must move % out of %, % out of interest payable, % to tax and % to %',
            NEW.balance, a.account_number, NEW.interest_gross, NEW.interest_tax, NEW.payout, v_target USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER account_closure_posting AFTER INSERT OR UPDATE ON savings.account_closure
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_account_closure();

-- a CLOSURE entry belongs to an approved closure
CREATE FUNCTION savings.check_closure_entry() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source = 'CLOSURE' AND NOT EXISTS (SELECT 1 FROM savings.account_closure
                                               WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id AND status = 'APPROVED') THEN
        RAISE EXCEPTION 'CLOSURE_POSTING: a CLOSURE entry needs an approved account closure' USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER journal_entry_closure AFTER INSERT ON ledger.journal_entry
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_closure_entry();

-- AC5 (at commit, so the closure or exit row may be written in either order)
CREATE FUNCTION savings.check_account_closed() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.status = 'CLOSED' AND OLD.status <> 'CLOSED'
       AND NOT EXISTS (SELECT 1 FROM savings.account_closure WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id
                          AND status = 'APPROVED')
       AND NOT EXISTS (SELECT 1 FROM membership.exit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id) THEN
        RAISE EXCEPTION 'SAVINGS_CLOSE_UNAPPROVED: account % is closed only by an approved closure or member exit',
            NEW.account_number USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status = 'CLOSED' AND NEW.status <> 'CLOSED' THEN
        RAISE EXCEPTION 'SAVINGS_CLOSE_FINAL: a closed account stays closed' USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER deposit_account_closed AFTER UPDATE OF status ON savings.deposit_account
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_account_closed();

-- AC6
CREATE FUNCTION savings.guard_till_closures() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF OLD.status = 'OPEN' AND NEW.status IN ('CLOSING', 'CLOSED')
       AND EXISTS (SELECT 1 FROM savings.account_closure WHERE tenant_id = NEW.tenant_id AND session_id = NEW.session_id
                      AND status = 'REQUESTED') THEN
        RAISE EXCEPTION 'TILL_SESSION_PENDING: decide the account closure paid from this till before closing'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER till_session_closures BEFORE UPDATE ON savings.till_session
    FOR EACH ROW EXECUTE FUNCTION savings.guard_till_closures();

ALTER TABLE savings.account_closure ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.account_closure FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.account_closure
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.account_closure TO mfi_app;
