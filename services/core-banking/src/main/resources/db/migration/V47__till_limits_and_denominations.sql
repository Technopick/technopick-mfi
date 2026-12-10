-- =============================================================================
-- V47 (increment 54, ADR-0054): till cash limits and denomination counts.
--
--   TL1 a till may have a cash limit (the most cash it should hold, e.g. the insurance cover); only a
--       supervisor sets it (application), and a positive amount in the till's currency
--   TL2 cash from the vault is never posted into a till if the till would then hold more than its limit;
--       deposits from members are still taken (the teller is told to return the excess to the vault)
--   TL3 denominations are reference data per currency (notes and coins in circulation)
--   TL4 a closing count may be given note by note: the lines are written with the count, belong to that
--       count (a recount writes new lines), use only that currency's denominations, never change, and add up
--       exactly to the counted cash
-- =============================================================================

-- TL3 ------------------------------------------------------------------------
CREATE TABLE savings.denomination (
    currency  char(3)       NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    value     numeric(19,4) NOT NULL CHECK (value > 0),
    kind      varchar(4)    NOT NULL CHECK (kind IN ('NOTE', 'COIN')),
    active    boolean       NOT NULL DEFAULT true,
    PRIMARY KEY (currency, value)
);
-- Kenya shilling, Central Bank of Kenya notes (2019 series) and coins (2018 series) in circulation.
INSERT INTO savings.denomination (currency, value, kind) VALUES
  ('KES', 1000, 'NOTE'), ('KES', 500, 'NOTE'), ('KES', 200, 'NOTE'), ('KES', 100, 'NOTE'), ('KES', 50, 'NOTE'),
  ('KES', 20, 'COIN'), ('KES', 10, 'COIN'), ('KES', 5, 'COIN'), ('KES', 1, 'COIN');
GRANT SELECT ON savings.denomination TO mfi_app;

-- TL1 ------------------------------------------------------------------------
CREATE TABLE savings.till_limit (
    tenant_id   uuid          NOT NULL,
    till_id     uuid          NOT NULL,
    max_cash    numeric(19,2) NOT NULL CHECK (max_cash > 0),
    updated_by  varchar(100)  NOT NULL,
    updated_at  timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, till_id),
    FOREIGN KEY (tenant_id, till_id) REFERENCES savings.till (tenant_id, till_id)
);

CREATE FUNCTION savings.guard_till_limit() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'TILL_LIMIT_DELETE: a till limit is changed, never removed' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.till_id <> OLD.till_id THEN
        RAISE EXCEPTION 'TILL_LIMIT_IMMUTABLE: the till of a limit never changes' USING ERRCODE = 'P0001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER till_limit_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.till_limit
    FOR EACH ROW EXECUTE FUNCTION savings.guard_till_limit();

-- Cash a till holds now (its GL balance).
CREATE FUNCTION savings.till_cash(p_tenant uuid, p_till uuid) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE(sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END), 0)
      FROM savings.till t
      JOIN ledger.journal_line l ON l.tenant_id = t.tenant_id AND l.account_code = t.gl_cash
     WHERE t.tenant_id = p_tenant AND t.till_id = p_till
$$;

-- TL2: checked when a vault-to-till transfer is posted (its entry is already in the ledger).
CREATE FUNCTION savings.check_transfer_within_limit() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_till uuid;
    v_limit numeric;
    v_cash numeric;
BEGIN
    IF NEW.status = 'POSTED' AND OLD.status = 'PENDING' AND NEW.direction = 'VAULT_TO_TILL' THEN
        SELECT s.till_id INTO v_till FROM savings.till_session s WHERE s.tenant_id = NEW.tenant_id AND s.session_id = NEW.session_id;
        SELECT max_cash INTO v_limit FROM savings.till_limit WHERE tenant_id = NEW.tenant_id AND till_id = v_till;
        IF v_limit IS NOT NULL THEN
            v_cash := savings.till_cash(NEW.tenant_id, v_till);
            IF v_cash > v_limit THEN
                RAISE EXCEPTION 'TILL_LIMIT_EXCEEDED: the till would hold % against its limit of %', v_cash, v_limit
                    USING ERRCODE = 'P0001';
            END IF;
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER cash_transfer_within_limit BEFORE UPDATE ON savings.cash_transfer
    FOR EACH ROW EXECUTE FUNCTION savings.check_transfer_within_limit();

-- TL4 ------------------------------------------------------------------------
ALTER TABLE savings.till_session ADD COLUMN count_no int NOT NULL DEFAULT 0 CHECK (count_no >= 0);

CREATE TABLE savings.till_count_line (
    tenant_id     uuid          NOT NULL,
    session_id    uuid          NOT NULL,
    count_no      int           NOT NULL CHECK (count_no > 0),
    denomination  numeric(19,4) NOT NULL,
    quantity      int           NOT NULL CHECK (quantity BETWEEN 0 AND 1000000),
    PRIMARY KEY (tenant_id, session_id, count_no, denomination),
    FOREIGN KEY (tenant_id, session_id) REFERENCES savings.till_session (tenant_id, session_id)
);

-- Each count of a session (open -> closing or closed) gets the next number.
CREATE FUNCTION savings.number_till_count() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        NEW.count_no := 0;
    ELSIF OLD.status = 'OPEN' AND NEW.status IN ('CLOSING', 'CLOSED') THEN
        NEW.count_no := OLD.count_no + 1;
    ELSIF NEW.count_no <> OLD.count_no THEN
        RAISE EXCEPTION 'TILL_SESSION_IMMUTABLE: counts are numbered by the database' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER till_session_count_no BEFORE INSERT OR UPDATE ON savings.till_session
    FOR EACH ROW EXECUTE FUNCTION savings.number_till_count();

-- Lines are written for the count about to be made (the session is still OPEN), in its currency's denominations.
CREATE FUNCTION savings.guard_till_count_line() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    s savings.till_session%ROWTYPE;
    v_currency char(3);
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'TILL_COUNT_IMMUTABLE: count lines are never changed or deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO s FROM savings.till_session WHERE tenant_id = NEW.tenant_id AND session_id = NEW.session_id;
    IF s.status IS DISTINCT FROM 'OPEN' OR NEW.count_no <> s.count_no + 1 THEN
        RAISE EXCEPTION 'TILL_COUNT_SESSION: count lines are written with the count of an open session' USING ERRCODE = 'P0001';
    END IF;
    SELECT t.currency INTO v_currency FROM savings.till t WHERE t.tenant_id = s.tenant_id AND t.till_id = s.till_id;
    IF NOT EXISTS (SELECT 1 FROM savings.denomination WHERE currency = v_currency AND value = NEW.denomination AND active) THEN
        RAISE EXCEPTION 'TILL_COUNT_DENOMINATION: % is not a % note or coin in circulation', NEW.denomination, v_currency
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER till_count_line_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.till_count_line
    FOR EACH ROW EXECUTE FUNCTION savings.guard_till_count_line();

-- At commit: lines belong to a count that was made, and a count given note by note adds up to the cash counted.
CREATE FUNCTION savings.check_till_count() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    s savings.till_session%ROWTYPE;
    v_lines int;
    v_total numeric;
BEGIN
    SELECT * INTO s FROM savings.till_session WHERE tenant_id = NEW.tenant_id AND session_id = NEW.session_id;
    IF EXISTS (SELECT 1 FROM savings.till_count_line WHERE tenant_id = s.tenant_id AND session_id = s.session_id
                                                       AND count_no > s.count_no) THEN
        RAISE EXCEPTION 'TILL_COUNT_SESSION: count lines without the count they belong to' USING ERRCODE = 'P0001';
    END IF;
    IF s.status IN ('CLOSING', 'CLOSED') AND s.count_no > 0 THEN
        SELECT count(*), COALESCE(sum(denomination * quantity), 0) INTO v_lines, v_total FROM savings.till_count_line
         WHERE tenant_id = s.tenant_id AND session_id = s.session_id AND count_no = s.count_no;
        IF v_lines > 0 AND v_total <> s.counted_amount THEN
            RAISE EXCEPTION 'TILL_COUNT_TOTAL: the notes and coins add up to %, the count says %', v_total, s.counted_amount
                USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER till_count_line_total AFTER INSERT ON savings.till_count_line
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_till_count();
CREATE CONSTRAINT TRIGGER till_session_count_total AFTER UPDATE ON savings.till_session
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_till_count();

ALTER TABLE savings.till_limit ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.till_limit FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.till_limit
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE savings.till_count_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.till_count_line FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.till_count_line
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.till_limit TO mfi_app;
GRANT SELECT, INSERT ON savings.till_count_line TO mfi_app;
GRANT EXECUTE ON FUNCTION savings.till_cash(uuid, uuid) TO mfi_app;
