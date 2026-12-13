-- =============================================================================
-- V69 (increment 76, ADR-0076): the insider register and the off-balance-sheet register behind SASRA Form 8 parts 2
-- and 3, and insiders kept out of guaranteeing loans.
--
--   IR1 finance or a supervisor records a member as an insider (DIRECTOR - a member of the board or supervisory
--       committee - or EMPLOYEE) from a date no later than the business date, with the position and a reason; a
--       different finance user or supervisor confirms or rejects it; a confirmed insider is ended with the last day
--       and a reason, never deleted; one open entry per member and category
--   IR2 Form 8 part 2 at a closed date: outstanding principal of the loans (end-of-day snapshot of that date) of members
--       who were confirmed insiders on that date; a member who is both counts once, as a director
--   IR3 insiders (pending or confirmed, current on the business date) cannot pledge a guarantee, unless finance has
--       allowed it (Sacco Societies Act; off by default = refused)
--   OB1 finance records an off-balance-sheet item (guarantees and commitments, or other contingent liabilities) with
--       a description, counterparty, reference, amount and start date; another person confirms or rejects it; a
--       confirmed item is ended with its last day and a reason; never deleted or changed (a new amount is a new item)
--   OB2 Form 8 part 3 at a closed date: the confirmed items open on that date, by category
-- =============================================================================

CREATE TABLE membership.insider (
    tenant_id        uuid          NOT NULL,
    insider_id       uuid          NOT NULL,
    customer_id      uuid          NOT NULL,
    category         varchar(10)   NOT NULL CHECK (category IN ('DIRECTOR', 'EMPLOYEE')),
    position         varchar(80)   NOT NULL CHECK (length(btrim(position)) >= 2),
    reason           varchar(300)  NOT NULL CHECK (length(btrim(reason)) >= 5),
    from_date        date          NOT NULL,
    status           varchar(10)   NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'ACTIVE', 'REJECTED', 'ENDED')),
    recorded_by      varchar(100)  NOT NULL,
    recorded_at      timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by       varchar(100),
    decided_at       timestamptz,
    decision_reason  varchar(300),
    ended_by         varchar(100),
    ended_at         timestamptz,
    last_day         date,
    end_reason       varchar(300),
    PRIMARY KEY (tenant_id, insider_id),
    FOREIGN KEY (tenant_id, customer_id) REFERENCES customer.customer (tenant_id, customer_id),
    CONSTRAINT insider_decision CHECK ((status = 'PENDING') = (decided_by IS NULL) AND (decided_by IS NULL OR decided_by <> recorded_by)
        AND (status <> 'REJECTED' OR length(btrim(COALESCE(decision_reason, ''))) >= 3)),
    CONSTRAINT insider_end CHECK ((status = 'ENDED') = (ended_by IS NOT NULL AND last_day IS NOT NULL)
        AND (last_day IS NULL OR last_day >= from_date) AND (status <> 'ENDED' OR length(btrim(COALESCE(end_reason, ''))) >= 3))
);
CREATE UNIQUE INDEX insider_one_open ON membership.insider (tenant_id, customer_id, category) WHERE status IN ('PENDING', 'ACTIVE');

CREATE TABLE ledger.off_balance_item (
    tenant_id        uuid          NOT NULL,
    item_id          uuid          NOT NULL,
    category         varchar(20)   NOT NULL CHECK (category IN ('GUARANTEE_COMMITMENT', 'OTHER_CONTINGENT')),
    description      varchar(200)  NOT NULL CHECK (length(btrim(description)) >= 5),
    counterparty     varchar(120)  NOT NULL CHECK (length(btrim(counterparty)) >= 2),
    reference        varchar(60)   NOT NULL CHECK (length(btrim(reference)) >= 2),
    amount           numeric(19,2) NOT NULL CHECK (amount > 0),
    currency         char(3)       NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    from_date        date          NOT NULL,
    status           varchar(10)   NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'ACTIVE', 'REJECTED', 'ENDED')),
    recorded_by      varchar(100)  NOT NULL,
    recorded_at      timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by       varchar(100),
    decided_at       timestamptz,
    decision_reason  varchar(300),
    ended_by         varchar(100),
    ended_at         timestamptz,
    last_day         date,
    end_reason       varchar(300),
    PRIMARY KEY (tenant_id, item_id),
    CONSTRAINT off_balance_decision CHECK ((status = 'PENDING') = (decided_by IS NULL) AND (decided_by IS NULL OR decided_by <> recorded_by)
        AND (status <> 'REJECTED' OR length(btrim(COALESCE(decision_reason, ''))) >= 3)),
    CONSTRAINT off_balance_end CHECK ((status = 'ENDED') = (ended_by IS NOT NULL AND last_day IS NOT NULL)
        AND (last_day IS NULL OR last_day >= from_date) AND (status <> 'ENDED' OR length(btrim(COALESCE(end_reason, ''))) >= 3))
);
CREATE UNIQUE INDEX off_balance_reference ON ledger.off_balance_item (tenant_id, reference) WHERE status IN ('PENDING', 'ACTIVE');

-- IR1 OB1: the same life for both registers - recorded, decided by someone else, ended; nothing else changes.
CREATE FUNCTION ledger.guard_disclosure_register() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
    v_code text := CASE TG_TABLE_NAME WHEN 'insider' THEN 'INSIDER' ELSE 'OFF_BALANCE' END;
    v_old jsonb;
    v_new jsonb;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION '%_FINAL: register entries are never deleted', v_code USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' OR NEW.decided_by IS NOT NULL OR NEW.ended_by IS NOT NULL THEN
            RAISE EXCEPTION '%_STATUS: entries start PENDING', v_code USING ERRCODE = 'P0001';
        END IF;
        IF NEW.from_date > v_today THEN
            RAISE EXCEPTION '%_DATE: the start date % is after the business date %', v_code, NEW.from_date, v_today USING ERRCODE = 'P0001';
        END IF;
        NEW.recorded_at := clock_timestamp();
        RETURN NEW;
    END IF;
    -- what was recorded never changes
    v_old := to_jsonb(OLD) - ARRAY['status', 'decided_by', 'decided_at', 'decision_reason', 'ended_by', 'ended_at', 'last_day', 'end_reason'];
    v_new := to_jsonb(NEW) - ARRAY['status', 'decided_by', 'decided_at', 'decision_reason', 'ended_by', 'ended_at', 'last_day', 'end_reason'];
    IF v_old IS DISTINCT FROM v_new THEN
        RAISE EXCEPTION '%_FINAL: what was recorded never changes; end it and record a new entry', v_code USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status = 'PENDING' AND NEW.status IN ('ACTIVE', 'REJECTED') AND NEW.ended_by IS NULL AND NEW.last_day IS NULL THEN
        NEW.decided_at := clock_timestamp();
        RETURN NEW;
    END IF;
    IF OLD.status = 'ACTIVE' AND NEW.status = 'ENDED'
       AND (NEW.decided_by, NEW.decided_at, NEW.decision_reason) IS NOT DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_reason) THEN
        IF NEW.last_day > v_today THEN
            RAISE EXCEPTION '%_DATE: the last day % is after the business date %', v_code, NEW.last_day, v_today USING ERRCODE = 'P0001';
        END IF;
        NEW.ended_at := clock_timestamp();
        RETURN NEW;
    END IF;
    RAISE EXCEPTION '%_FINAL: a % entry cannot become %', v_code, OLD.status, NEW.status USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER insider_guard BEFORE INSERT OR UPDATE OR DELETE ON membership.insider
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_disclosure_register();
CREATE TRIGGER off_balance_item_guard BEFORE INSERT OR UPDATE OR DELETE ON ledger.off_balance_item
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_disclosure_register();

-- IR2: insiders on a date, one row per member (a director who is also an employee counts as a director).
CREATE FUNCTION membership.insiders_on(p_tenant uuid, p_date date)
    RETURNS TABLE (customer_id uuid, category varchar)
    LANGUAGE sql STABLE
AS $$
    SELECT DISTINCT ON (i.customer_id) i.customer_id, i.category
      FROM membership.insider i
     WHERE i.tenant_id = p_tenant AND i.status IN ('ACTIVE', 'ENDED') AND i.from_date <= p_date
       AND (i.last_day IS NULL OR p_date <= i.last_day)
     ORDER BY i.customer_id, CASE i.category WHEN 'DIRECTOR' THEN 0 ELSE 1 END
$$;

-- IR2: insider loans at a closed date by category (the end-of-day snapshot of that date).
CREATE FUNCTION membership.insider_loans(p_tenant uuid, p_date date)
    RETURNS TABLE (category varchar, members int, loans int, outstanding_principal numeric)
    LANGUAGE sql STABLE
AS $$
    SELECT c.category, count(DISTINCT n.customer_id)::int, count(s.loan_id)::int, COALESCE(sum(s.outstanding_principal), 0)
      FROM (VALUES ('DIRECTOR'), ('EMPLOYEE')) c(category)
      LEFT JOIN membership.insiders_on(p_tenant, p_date) n ON n.category = c.category
      LEFT JOIN lending.loan l ON l.tenant_id = p_tenant AND l.customer_id = n.customer_id
      LEFT JOIN lending.arrears_snapshot s ON s.tenant_id = p_tenant AND s.loan_id = l.loan_id AND s.as_of = p_date
                                          AND s.outstanding_principal > 0
     GROUP BY c.category
$$;

-- OB2: confirmed off-balance-sheet items open on a date, by category.
CREATE FUNCTION ledger.off_balance_totals(p_tenant uuid, p_date date, p_currency char)
    RETURNS TABLE (category varchar, items int, amount numeric)
    LANGUAGE sql STABLE
AS $$
    SELECT c.category, count(o.item_id)::int, COALESCE(sum(o.amount), 0)
      FROM (VALUES ('GUARANTEE_COMMITMENT'), ('OTHER_CONTINGENT')) c(category)
      LEFT JOIN ledger.off_balance_item o ON o.tenant_id = p_tenant AND o.category = c.category AND o.currency = p_currency
                                         AND o.status IN ('ACTIVE', 'ENDED') AND o.from_date <= p_date
                                         AND (o.last_day IS NULL OR p_date <= o.last_day)
     GROUP BY c.category
$$;

-- IR3: insiders do not guarantee loans unless finance allows it.
CREATE TABLE membership.insider_settings (
    tenant_id               uuid          NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    insiders_may_guarantee  boolean       NOT NULL DEFAULT false,
    updated_by              varchar(100)  NOT NULL,
    updated_at              timestamptz   NOT NULL DEFAULT clock_timestamp()
);

CREATE FUNCTION lending.guard_insider_guarantor() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
    v_category varchar;
BEGIN
    IF COALESCE((SELECT insiders_may_guarantee FROM membership.insider_settings WHERE tenant_id = NEW.tenant_id), false) THEN
        RETURN NEW;
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    SELECT i.category INTO v_category FROM membership.insider i
     WHERE i.tenant_id = NEW.tenant_id AND i.customer_id = NEW.guarantor_customer_id
       AND (i.status IN ('PENDING', 'ACTIVE') OR (i.status = 'ENDED' AND v_today <= i.last_day))
     ORDER BY CASE i.category WHEN 'DIRECTOR' THEN 0 ELSE 1 END LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'INSIDER_GUARANTOR: the guarantor is registered as an insider (%) and insiders may not guarantee loans',
            lower(v_category) USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER loan_guarantee_insider BEFORE INSERT ON lending.loan_guarantee
    FOR EACH ROW EXECUTE FUNCTION lending.guard_insider_guarantor();

ALTER TABLE membership.insider ENABLE ROW LEVEL SECURITY;
ALTER TABLE membership.insider FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON membership.insider
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE ledger.off_balance_item ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.off_balance_item FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.off_balance_item
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE membership.insider_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE membership.insider_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON membership.insider_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON membership.insider, ledger.off_balance_item, membership.insider_settings TO mfi_app;
GRANT EXECUTE ON FUNCTION membership.insiders_on(uuid, date), membership.insider_loans(uuid, date),
    ledger.off_balance_totals(uuid, date, char) TO mfi_app;
