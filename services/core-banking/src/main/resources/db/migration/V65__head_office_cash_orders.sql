-- =============================================================================
-- V65 (increment 72, ADR-0072): head-office cash orders - banking a vault's excess and ordering cash for a branch.
--
--   CO1 finance sets the cash-in-transit account (an asset that only cash orders post to) and the bank account
--   CO2 a branch manager or operations asks for an order: TO_BANK (bank the vault's cash) or FROM_BANK (cash
--       for the branch vault), with an amount and a reason; one open order per branch, currency and direction;
--       the order keeps the accounts in force when asked
--   CO3 operations or a supervisor who did not ask approves or rejects (with a reason); an order not yet
--       dispatched may be cancelled with a reason
--   CO4 dispatch on the business date with a reference (cash-in-transit seal or bank withdrawal): TO_BANK moves the
--       amount from the vault to cash in transit and never leaves the vault below zero; FROM_BANK moves it from the
--       bank to cash in transit
--   CO5 receipt on the business date, by someone other than the dispatcher, with a reference (bank deposit slip or
--       vault receipt): TO_BANK moves the amount from cash in transit to the bank; FROM_BANK into the vault
--   CO6 each posting is exactly two lines of the amount; nothing changes after receipt, rejection or cancellation;
--       nothing is deleted; cash in transit reconciles to the orders dispatched and not yet received
-- =============================================================================

CREATE TABLE savings.cash_order_settings (
    tenant_id           uuid          NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    gl_cash_in_transit  varchar(40)   NOT NULL,
    gl_bank             varchar(40)   NOT NULL,
    updated_by          varchar(100)  NOT NULL,
    updated_at          timestamptz   NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (tenant_id, gl_cash_in_transit) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, gl_bank) REFERENCES ledger.gl_account (tenant_id, account_code),
    CHECK (gl_cash_in_transit <> gl_bank)
);

CREATE FUNCTION savings.guard_cash_order_settings() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_code text;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'CASH_ORDER_SETTINGS: settings are changed, never removed' USING ERRCODE = 'P0001';
    END IF;
    FOREACH v_code IN ARRAY ARRAY[NEW.gl_cash_in_transit, NEW.gl_bank] LOOP
        IF NOT EXISTS (SELECT 1 FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = v_code
                          AND account_class = 'ASSET' AND postable AND status = 'ACTIVE' AND NOT requires_subledger)
           OR EXISTS (SELECT 1 FROM savings.till WHERE tenant_id = NEW.tenant_id AND gl_cash = v_code)
           OR EXISTS (SELECT 1 FROM savings.branch_cash_account WHERE tenant_id = NEW.tenant_id AND gl_cash = v_code) THEN
            RAISE EXCEPTION 'CASH_ORDER_ACCOUNT: % must be an active postable asset account that is not a till or vault', v_code
                USING ERRCODE = 'P0001';
        END IF;
    END LOOP;
    IF EXISTS (SELECT 1 FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_bank)
       AND ledger.is_control_account(NEW.tenant_id, NEW.gl_bank)
       AND NOT EXISTS (SELECT 1 FROM savings.cash_order_settings WHERE tenant_id = NEW.tenant_id AND gl_bank = NEW.gl_bank) THEN
        RAISE EXCEPTION 'CASH_ORDER_ACCOUNT: % is a control account and cannot be the bank account', NEW.gl_bank USING ERRCODE = 'P0001';
    END IF;
    IF (TG_OP = 'INSERT' OR NEW.gl_cash_in_transit <> OLD.gl_cash_in_transit)
       AND (EXISTS (SELECT 1 FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_cash_in_transit)
            OR ledger.is_control_account(NEW.tenant_id, NEW.gl_cash_in_transit)) THEN
        RAISE EXCEPTION 'CASH_ORDER_ACCOUNT: the cash-in-transit account % must be new: unused and no other control account',
            NEW.gl_cash_in_transit USING ERRCODE = 'P0001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER cash_order_settings_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.cash_order_settings
    FOR EACH ROW EXECUTE FUNCTION savings.guard_cash_order_settings();

CREATE TABLE savings.cash_order (
    tenant_id           uuid          NOT NULL,
    order_id            uuid          NOT NULL,
    idempotency_key     varchar(80)   NOT NULL,
    branch_code         varchar(16)   NOT NULL,
    currency            char(3)       NOT NULL,
    direction           varchar(10)   NOT NULL CHECK (direction IN ('TO_BANK', 'FROM_BANK')),
    amount              numeric(19,2) NOT NULL CHECK (amount > 0),
    reason              varchar(300)  NOT NULL CHECK (length(btrim(reason)) >= 10),
    gl_cash_in_transit  varchar(40)   NOT NULL,
    gl_bank             varchar(40)   NOT NULL,
    status              varchar(10)   NOT NULL DEFAULT 'REQUESTED'
                        CHECK (status IN ('REQUESTED', 'APPROVED', 'REJECTED', 'CANCELLED', 'DISPATCHED', 'RECEIVED')),
    requested_by        varchar(100)  NOT NULL,
    requested_at        timestamptz   NOT NULL DEFAULT clock_timestamp(),
    business_date       date          NOT NULL,
    decided_by          varchar(100),
    decided_at          timestamptz,
    decision_reason     varchar(300),
    dispatched_by       varchar(100),
    dispatched_at       timestamptz,
    dispatch_date       date,
    dispatch_reference  varchar(60),
    dispatch_entry_id   uuid,
    received_by         varchar(100),
    received_at         timestamptz,
    receive_date        date,
    receive_reference   varchar(60),
    receive_entry_id    uuid,
    cancelled_by        varchar(100),
    cancelled_at        timestamptz,
    cancel_reason       varchar(300),
    PRIMARY KEY (tenant_id, order_id),
    UNIQUE (tenant_id, idempotency_key),
    UNIQUE (tenant_id, dispatch_entry_id),
    UNIQUE (tenant_id, receive_entry_id),
    FOREIGN KEY (tenant_id, branch_code, currency) REFERENCES savings.branch_cash_account (tenant_id, branch_code, currency),
    FOREIGN KEY (tenant_id, gl_cash_in_transit) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, gl_bank) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, dispatch_entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id),
    FOREIGN KEY (tenant_id, receive_entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id),
    CHECK (decided_by IS NULL OR decided_by <> requested_by),
    CHECK ((decided_by IS NULL) = (status IN ('REQUESTED') OR (status = 'CANCELLED' AND decided_at IS NULL))),
    CHECK (status <> 'REJECTED' OR (decision_reason IS NOT NULL AND length(btrim(decision_reason)) >= 3)),
    CHECK ((status IN ('DISPATCHED', 'RECEIVED')) = (dispatch_entry_id IS NOT NULL)),
    CHECK (dispatch_entry_id IS NULL OR (dispatched_by IS NOT NULL AND dispatch_date IS NOT NULL
                                         AND dispatch_reference IS NOT NULL AND length(btrim(dispatch_reference)) >= 3)),
    CHECK ((status = 'RECEIVED') = (receive_entry_id IS NOT NULL)),
    CHECK (receive_entry_id IS NULL OR (received_by IS NOT NULL AND receive_date IS NOT NULL
                                        AND receive_reference IS NOT NULL AND length(btrim(receive_reference)) >= 3)),
    CHECK (received_by IS NULL OR received_by <> dispatched_by),
    CHECK ((status = 'CANCELLED') = (cancelled_by IS NOT NULL)),
    CHECK (status <> 'CANCELLED' OR (cancel_reason IS NOT NULL AND length(btrim(cancel_reason)) >= 3))
);
CREATE UNIQUE INDEX cash_order_one_open ON savings.cash_order (tenant_id, branch_code, currency, direction)
    WHERE status IN ('REQUESTED', 'APPROVED', 'DISPATCHED');

CREATE FUNCTION savings.guard_cash_order() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
    s savings.cash_order_settings%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'CASH_ORDER_FINAL: cash orders are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        SELECT * INTO s FROM savings.cash_order_settings WHERE tenant_id = NEW.tenant_id;
        IF NEW.status <> 'REQUESTED' OR NEW.business_date IS DISTINCT FROM v_today THEN
            RAISE EXCEPTION 'CASH_ORDER_INVALID: an order is asked for on the business date' USING ERRCODE = 'P0001';
        END IF;
        IF s.tenant_id IS NULL OR NEW.gl_cash_in_transit <> s.gl_cash_in_transit OR NEW.gl_bank <> s.gl_bank THEN
            RAISE EXCEPTION 'CASH_ORDER_SETTINGS: finance must set the cash-in-transit and bank accounts first; the order uses them'
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.order_id, NEW.idempotency_key, NEW.branch_code, NEW.currency, NEW.direction, NEW.amount, NEW.reason,
        NEW.gl_cash_in_transit, NEW.gl_bank, NEW.requested_by, NEW.requested_at, NEW.business_date)
       IS DISTINCT FROM (OLD.order_id, OLD.idempotency_key, OLD.branch_code, OLD.currency, OLD.direction, OLD.amount, OLD.reason,
        OLD.gl_cash_in_transit, OLD.gl_bank, OLD.requested_by, OLD.requested_at, OLD.business_date) THEN
        RAISE EXCEPTION 'CASH_ORDER_FINAL: the order never changes' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status = 'REQUESTED' AND NEW.status IN ('APPROVED', 'REJECTED') THEN
        NEW.decided_at := clock_timestamp();
    ELSIF OLD.status IN ('REQUESTED', 'APPROVED') AND NEW.status = 'CANCELLED'
          AND (NEW.decided_by, NEW.decided_at) IS NOT DISTINCT FROM (OLD.decided_by, OLD.decided_at) THEN
        NEW.cancelled_at := clock_timestamp();
    ELSIF OLD.status = 'APPROVED' AND NEW.status = 'DISPATCHED'
          AND (NEW.decided_by, NEW.decided_at, NEW.decision_reason) IS NOT DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_reason) THEN
        IF NEW.dispatch_date IS DISTINCT FROM v_today THEN
            RAISE EXCEPTION 'CASH_ORDER_DATE: dispatch is recorded on the business date %', v_today USING ERRCODE = 'P0001';
        END IF;
        NEW.dispatched_at := clock_timestamp();
    ELSIF OLD.status = 'DISPATCHED' AND NEW.status = 'RECEIVED'
          AND (NEW.dispatched_by, NEW.dispatched_at, NEW.dispatch_date, NEW.dispatch_reference, NEW.dispatch_entry_id)
              IS NOT DISTINCT FROM (OLD.dispatched_by, OLD.dispatched_at, OLD.dispatch_date, OLD.dispatch_reference, OLD.dispatch_entry_id) THEN
        IF NEW.receive_date IS DISTINCT FROM v_today THEN
            RAISE EXCEPTION 'CASH_ORDER_DATE: receipt is recorded on the business date %', v_today USING ERRCODE = 'P0001';
        END IF;
        NEW.received_at := clock_timestamp();
    ELSE
        RAISE EXCEPTION 'CASH_ORDER_FINAL: a % order cannot become %', OLD.status, NEW.status USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER cash_order_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.cash_order
    FOR EACH ROW EXECUTE FUNCTION savings.guard_cash_order();

-- CO4 CO5 CO6: at commit, the entries are exactly the order's movement.
CREATE FUNCTION savings.check_cash_order_posting() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_vault text;
    v_from text;
    v_to text;
    v_entry uuid;
    v_bad boolean;
BEGIN
    IF NEW.status NOT IN ('DISPATCHED', 'RECEIVED') THEN
        RETURN NULL;
    END IF;
    SELECT gl_cash INTO v_vault FROM savings.branch_cash_account
     WHERE tenant_id = NEW.tenant_id AND branch_code = NEW.branch_code AND currency = NEW.currency;
    IF NEW.status = 'DISPATCHED' THEN
        v_entry := NEW.dispatch_entry_id;
        v_to := NEW.gl_cash_in_transit;
        v_from := CASE NEW.direction WHEN 'TO_BANK' THEN v_vault ELSE NEW.gl_bank END;
    ELSE
        v_entry := NEW.receive_entry_id;
        v_from := NEW.gl_cash_in_transit;
        v_to := CASE NEW.direction WHEN 'TO_BANK' THEN NEW.gl_bank ELSE v_vault END;
    END IF;
    SELECT COALESCE(sum(amount) FILTER (WHERE side = 'D' AND account_code = v_to AND branch_code = NEW.branch_code
                                              AND currency = NEW.currency AND subledger_account_id IS NULL), 0) <> NEW.amount
        OR COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v_from AND branch_code = NEW.branch_code
                                              AND currency = NEW.currency AND subledger_account_id IS NULL), 0) <> NEW.amount
        OR count(*) <> 2
      INTO v_bad
      FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = v_entry;
    IF v_bad OR (SELECT source FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = v_entry) <> 'CASH_ORDER' THEN
        RAISE EXCEPTION 'CASH_ORDER_POSTING: the entry must move % from % to % at % and nothing else', NEW.amount, v_from, v_to,
            NEW.branch_code USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'DISPATCHED' AND NEW.direction = 'TO_BANK'
       AND savings.vault_cash(NEW.tenant_id, NEW.branch_code, NEW.currency) < 0 THEN
        RAISE EXCEPTION 'CASH_ORDER_VAULT: the % vault holds less than %', NEW.branch_code, NEW.amount USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER cash_order_posted AFTER UPDATE ON savings.cash_order
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_cash_order_posting();

-- CO6: an entry with source CASH_ORDER belongs to an order.
CREATE FUNCTION savings.check_cash_order_entry() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source = 'CASH_ORDER' AND NOT EXISTS (SELECT 1 FROM savings.cash_order
                                                  WHERE tenant_id = NEW.tenant_id
                                                    AND NEW.entry_id IN (dispatch_entry_id, receive_entry_id)) THEN
        RAISE EXCEPTION 'CASH_ORDER_POSTING: entry % is not a cash order''s dispatch or receipt', NEW.entry_id USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER journal_entry_cash_order AFTER INSERT ON ledger.journal_entry
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_cash_order_entry();

-- CO1 CO6: cash in transit is a control account (manual journals cannot reach it); reconciled to orders in transit.
DO $$
DECLARE
    v_def text := pg_get_functiondef('ledger.is_control_account(uuid, varchar)'::regprocedure);
    v_anchor text := $a$OR EXISTS (SELECT 1 FROM lending.guarantee_settings WHERE tenant_id = p_tenant AND recovery_clearing = p_code)$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V65: ledger.is_control_account changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, v_anchor || $b$
        OR EXISTS (SELECT 1 FROM savings.cash_order_settings WHERE tenant_id = p_tenant AND gl_cash_in_transit = p_code)
        OR EXISTS (SELECT 1 FROM savings.cash_order WHERE tenant_id = p_tenant AND gl_cash_in_transit = p_code)$b$);
END $$;

ALTER TABLE ledger.reconciliation_result DROP CONSTRAINT reconciliation_result_check_code_check;
ALTER TABLE ledger.reconciliation_result ADD CONSTRAINT reconciliation_result_check_code_check
    CHECK (check_code IN ('SAVINGS_CONTROL', 'SAVINGS_INTEREST_PAYABLE', 'LOAN_PRINCIPAL', 'LOAN_INTEREST_RECEIVABLE',
                          'LOAN_PENALTY_RECEIVABLE', 'LOAN_OVERPAYMENT', 'LOAN_INTEREST_SUSPENSE', 'LOAN_LOSS_ALLOWANCE',
                          'SHARE_CAPITAL', 'TERM_DEPOSIT_PRINCIPAL', 'TERM_DEPOSIT_INTEREST', 'MEMBER_REFUNDS_PAYABLE',
                          'CASH_IN_TRANSIT'));

ALTER TABLE savings.cash_order_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.cash_order_settings FORCE ROW LEVEL SECURITY;
ALTER TABLE savings.cash_order ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.cash_order FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.cash_order_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON savings.cash_order
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.cash_order_settings TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON savings.cash_order TO mfi_app;
