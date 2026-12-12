-- =============================================================================
-- V67 (increment 74, ADR-0074): cash order differences and cash left in transit too long.
--
--   CD1 the person confirming receipt records the amount actually counted; it may differ from the amount sent only
--       with a reason; the receipt entry moves the amount counted into the bank or vault, takes the whole amount out
--       of cash in transit, and posts the difference to the branch's shortage (less arrived) or overage (more arrived)
--       account; nothing else
--   CD2 finance sets how many days cash may stay in transit (default 2, 1 to 30, counted on the business date);
--       orders dispatched longer ago and not received are overdue: listed, and published to monitoring as
--       cash_orders_in_transit_overdue
-- =============================================================================

ALTER TABLE savings.cash_order_settings
    ADD COLUMN max_transit_days int NOT NULL DEFAULT 2 CHECK (max_transit_days BETWEEN 1 AND 30);

ALTER TABLE savings.cash_order
    ADD COLUMN received_amount   numeric(19,2) CHECK (received_amount IS NULL OR received_amount > 0),
    ADD COLUMN difference_reason varchar(300),
    ADD CONSTRAINT cash_order_received_amount CHECK ((status = 'RECEIVED') = (received_amount IS NOT NULL)),
    ADD CONSTRAINT cash_order_difference_reason CHECK (received_amount IS NULL OR received_amount = amount
        OR (difference_reason IS NOT NULL AND length(btrim(difference_reason)) >= 10));

-- CD2: orders in transit longer than allowed.
CREATE FUNCTION savings.cash_orders_overdue(p_tenant uuid)
    RETURNS TABLE (order_id uuid, branch_code varchar, direction varchar, amount numeric, dispatch_date date, days_in_transit int)
    LANGUAGE sql STABLE
AS $$
    SELECT o.order_id, o.branch_code, o.direction, o.amount, o.dispatch_date, (b.current_date_ - o.dispatch_date)::int
      FROM savings.cash_order o
      JOIN tenancy.business_date b ON b.tenant_id = o.tenant_id
      JOIN savings.cash_order_settings s ON s.tenant_id = o.tenant_id
     WHERE o.tenant_id = p_tenant AND o.status = 'DISPATCHED' AND b.current_date_ - o.dispatch_date > s.max_transit_days
$$;
GRANT EXECUTE ON FUNCTION savings.cash_orders_overdue(uuid) TO mfi_app;

-- CD2: the monitoring snapshot gains the figure (in place, keeping every earlier figure).
DO $$
DECLARE
    v_def text := pg_get_functiondef('ops.health_snapshot()'::regprocedure);
    v_anchor text := $a$FROM savings.vault_counts_overdue(t.tenant_id);$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V67: ops.health_snapshot changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, $b$FROM savings.vault_counts_overdue(t.tenant_id)
        UNION ALL
        -- cash orders dispatched and not received within the allowed days (ADR-0074)
        SELECT t.code, 'cash_orders_in_transit_overdue', count(*)::numeric
          FROM savings.cash_orders_overdue(t.tenant_id);$b$);
END $$;
REVOKE ALL ON FUNCTION ops.health_snapshot() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ops.health_snapshot() TO mfi_app;

-- CD1: the posting check, with the difference line.
CREATE OR REPLACE FUNCTION savings.check_cash_order_posting() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_vault text;
    v_shortage text;
    v_overage text;
    v_in numeric;
    v_from text;
    v_to text;
    v_entry uuid;
    v_bad boolean;
BEGIN
    IF NEW.status NOT IN ('DISPATCHED', 'RECEIVED') THEN
        RETURN NULL;
    END IF;
    SELECT gl_cash, gl_shortage, gl_overage INTO v_vault, v_shortage, v_overage FROM savings.branch_cash_account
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
    v_in := CASE WHEN NEW.status = 'RECEIVED' THEN NEW.received_amount ELSE NEW.amount END;
    SELECT COALESCE(sum(amount) FILTER (WHERE side = 'D' AND account_code = v_to AND branch_code = NEW.branch_code
                                              AND currency = NEW.currency AND subledger_account_id IS NULL), 0) <> v_in
        OR COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v_from AND branch_code = NEW.branch_code
                                              AND currency = NEW.currency AND subledger_account_id IS NULL), 0) <> NEW.amount
        -- V67 CD1: a difference on receipt goes to the branch's shortage (debit) or overage (credit) account
        OR COALESCE(sum(amount) FILTER (WHERE side = 'D' AND account_code = v_shortage AND branch_code = NEW.branch_code
                                              AND v_in < NEW.amount), 0) <> GREATEST(NEW.amount - v_in, 0)
        OR COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v_overage AND branch_code = NEW.branch_code
                                              AND v_in > NEW.amount), 0) <> GREATEST(v_in - NEW.amount, 0)
        OR count(*) <> CASE WHEN v_in = NEW.amount THEN 2 ELSE 3 END
      INTO v_bad
      FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = v_entry;
    IF v_bad OR (SELECT source FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = v_entry) <> 'CASH_ORDER' THEN
        RAISE EXCEPTION 'CASH_ORDER_POSTING: the entry must move % from % and % to % at % (any difference to the branch''s shortage or overage account) and nothing else',
            NEW.amount, v_from, v_in, v_to, NEW.branch_code USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'DISPATCHED' AND NEW.direction = 'TO_BANK'
       AND savings.vault_cash(NEW.tenant_id, NEW.branch_code, NEW.currency) < 0 THEN
        RAISE EXCEPTION 'CASH_ORDER_VAULT: the % vault holds less than %', NEW.branch_code, NEW.amount USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;

-- Settings: changing only the transit days (or the bank) keeps the cash-in-transit account in use.
CREATE OR REPLACE FUNCTION savings.guard_cash_order_settings() RETURNS trigger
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
    -- V67: an INSERT ... ON CONFLICT that keeps the same account is not a new account (BEFORE INSERT runs first)
    IF ((TG_OP = 'INSERT' AND NOT EXISTS (SELECT 1 FROM savings.cash_order_settings
                                           WHERE tenant_id = NEW.tenant_id AND gl_cash_in_transit = NEW.gl_cash_in_transit))
        OR (TG_OP = 'UPDATE' AND NEW.gl_cash_in_transit <> OLD.gl_cash_in_transit))
       AND (EXISTS (SELECT 1 FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_cash_in_transit)
            OR ledger.is_control_account(NEW.tenant_id, NEW.gl_cash_in_transit)) THEN
        RAISE EXCEPTION 'CASH_ORDER_ACCOUNT: the cash-in-transit account % must be new: unused and no other control account',
            NEW.gl_cash_in_transit USING ERRCODE = 'P0001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;
