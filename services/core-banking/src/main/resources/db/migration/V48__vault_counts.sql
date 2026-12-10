-- =============================================================================
-- V48 (increment 55, ADR-0055): branch vault counts.
--
-- One person counts a branch vault note by note; a second person (a branch manager or supervisor who did
-- not count) confirms the count. A difference from the ledger is posted only on that confirmation, with a
-- reason, to the branch's cash shortage or overage account; a count can also be rejected (count again).
--
--   VC1 a count is note by note: at least one line, the currency's notes and coins only, never changed,
--       adding up exactly to the counted cash
--   VC2 what the ledger expected is the vault's balance when the count was recorded (checked here)
--   VC3 one count waiting per vault; the confirmer is not the counter; a difference or a rejection needs a
--       reason; decisions are final and counts are never deleted
--   VC4 a count is confirmed only on its business day and while the vault still holds what it held when
--       counted (otherwise cash moved since and it must be counted again); a difference is posted by exactly one VAULT_COUNT entry
--       moving that amount between the vault and the branch's shortage or overage account, dated the
--       business date; a balanced count posts nothing
-- =============================================================================

CREATE TABLE savings.vault_count (
    tenant_id        uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    count_id         uuid          NOT NULL,
    idempotency_key  varchar(80)   NOT NULL,
    branch_code      varchar(16)   NOT NULL,
    currency         char(3)       NOT NULL,
    business_date    date          NOT NULL,
    counted_amount   numeric(19,2) NOT NULL CHECK (counted_amount >= 0),
    expected_amount  numeric(19,2) NOT NULL,
    variance         numeric(19,2) GENERATED ALWAYS AS (counted_amount - expected_amount) STORED,
    status           varchar(10)   NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'CONFIRMED', 'REJECTED')),
    counted_by       varchar(100)  NOT NULL,
    counted_at       timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by       varchar(100),
    decided_at       timestamptz,
    decision_reason  varchar(300),
    entry_id         uuid,
    PRIMARY KEY (tenant_id, count_id),
    UNIQUE (tenant_id, idempotency_key),
    UNIQUE (tenant_id, entry_id),
    FOREIGN KEY (tenant_id, branch_code, currency) REFERENCES savings.branch_cash_account (tenant_id, branch_code, currency),
    -- the count names its entry before the entry is posted (VC4), so the reference is checked at commit
    FOREIGN KEY (tenant_id, entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id) DEFERRABLE INITIALLY DEFERRED,
    CHECK (decided_by IS NULL OR decided_by <> counted_by),
    CHECK ((status = 'PENDING') = (decided_by IS NULL)),
    CHECK (status = 'PENDING' OR length(btrim(COALESCE(decision_reason, ''))) >= 3 OR (status = 'CONFIRMED' AND variance = 0)),
    CHECK ((status = 'CONFIRMED' AND variance <> 0) = (entry_id IS NOT NULL))
);
CREATE UNIQUE INDEX vault_count_one_pending ON savings.vault_count (tenant_id, branch_code, currency) WHERE status = 'PENDING';
CREATE INDEX vault_count_recent ON savings.vault_count (tenant_id, branch_code, counted_at DESC);

CREATE TABLE savings.vault_count_line (
    tenant_id     uuid          NOT NULL,
    count_id      uuid          NOT NULL,
    denomination  numeric(19,4) NOT NULL,
    quantity      int           NOT NULL CHECK (quantity BETWEEN 0 AND 10000000),
    PRIMARY KEY (tenant_id, count_id, denomination),
    FOREIGN KEY (tenant_id, count_id) REFERENCES savings.vault_count (tenant_id, count_id)
);

-- The vault's cash now (its GL balance).
CREATE FUNCTION savings.vault_cash(p_tenant uuid, p_branch varchar, p_currency char) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE(sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END), 0)
      FROM savings.branch_cash_account b
      JOIN ledger.journal_line l ON l.tenant_id = b.tenant_id AND l.account_code = b.gl_cash
     WHERE b.tenant_id = p_tenant AND b.branch_code = p_branch AND b.currency = p_currency
$$;

CREATE FUNCTION savings.guard_vault_count() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_cash numeric;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'VAULT_COUNT_IMMUTABLE: vault counts are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' OR NEW.entry_id IS NOT NULL THEN
            RAISE EXCEPTION 'VAULT_COUNT_INVALID: a count starts waiting for confirmation' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.business_date <> (SELECT current_date_ FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id) THEN
            RAISE EXCEPTION 'VAULT_COUNT_DATE: a count is made on the business date' USING ERRCODE = 'P0001';
        END IF;
        v_cash := savings.vault_cash(NEW.tenant_id, NEW.branch_code, NEW.currency);
        IF NEW.expected_amount <> v_cash THEN
            RAISE EXCEPTION 'VAULT_COUNT_EXPECTED: the ledger holds % in the vault, not %', v_cash, NEW.expected_amount
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'PENDING' THEN
        RAISE EXCEPTION 'VAULT_COUNT_IMMUTABLE: count already %', OLD.status USING ERRCODE = 'P0001';
    END IF;
    IF (NEW.count_id, NEW.idempotency_key, NEW.branch_code, NEW.currency, NEW.business_date, NEW.counted_amount,
        NEW.expected_amount, NEW.counted_by, NEW.counted_at)
       IS DISTINCT FROM (OLD.count_id, OLD.idempotency_key, OLD.branch_code, OLD.currency, OLD.business_date, OLD.counted_amount,
        OLD.expected_amount, OLD.counted_by, OLD.counted_at) THEN
        RAISE EXCEPTION 'VAULT_COUNT_IMMUTABLE: only the decision is recorded later' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'CONFIRMED' THEN
        IF OLD.business_date <> (SELECT current_date_ FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id) THEN
            RAISE EXCEPTION 'VAULT_COUNT_DATE: the count was made on %, an earlier business day; count again', OLD.business_date
                USING ERRCODE = 'P0001';
        END IF;
        -- the vault as it was when counted, before any posting of the difference (made after this update)
        v_cash := savings.vault_cash(NEW.tenant_id, NEW.branch_code, NEW.currency);
        IF v_cash <> OLD.expected_amount THEN
            RAISE EXCEPTION 'VAULT_COUNT_MOVED: cash moved in or out of the vault since the count (ledger % then, % now); count again',
                OLD.expected_amount, v_cash USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER vault_count_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.vault_count
    FOR EACH ROW EXECUTE FUNCTION savings.guard_vault_count();

CREATE FUNCTION savings.guard_vault_count_line() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    c savings.vault_count%ROWTYPE;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'VAULT_COUNT_IMMUTABLE: count lines are never changed or deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO c FROM savings.vault_count WHERE tenant_id = NEW.tenant_id AND count_id = NEW.count_id;
    -- (a line added later still has to keep the total: the check at commit runs for every line written)
    IF c.status IS DISTINCT FROM 'PENDING' THEN
        RAISE EXCEPTION 'VAULT_COUNT_IMMUTABLE: lines are written with their count' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM savings.denomination WHERE currency = c.currency AND value = NEW.denomination AND active) THEN
        RAISE EXCEPTION 'VAULT_COUNT_DENOMINATION: % is not a % note or coin in circulation', NEW.denomination, c.currency
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER vault_count_line_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.vault_count_line
    FOR EACH ROW EXECUTE FUNCTION savings.guard_vault_count_line();

-- At commit (VC1, VC4).
CREATE FUNCTION savings.check_vault_count() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    c savings.vault_count%ROWTYPE;
    b savings.branch_cash_account%ROWTYPE;
    v_lines int;
    v_total numeric;
    e ledger.journal_entry%ROWTYPE;
    v_bad int;
BEGIN
    SELECT * INTO c FROM savings.vault_count WHERE tenant_id = NEW.tenant_id AND count_id = NEW.count_id;
    SELECT count(*), COALESCE(sum(denomination * quantity), 0) INTO v_lines, v_total
      FROM savings.vault_count_line WHERE tenant_id = c.tenant_id AND count_id = c.count_id;
    IF v_lines = 0 THEN
        RAISE EXCEPTION 'VAULT_COUNT_LINES: a vault is counted note by note' USING ERRCODE = 'P0001';
    END IF;
    IF v_total <> c.counted_amount THEN
        RAISE EXCEPTION 'VAULT_COUNT_TOTAL: the notes and coins add up to %, the count says %', v_total, c.counted_amount
            USING ERRCODE = 'P0001';
    END IF;
    IF c.status = 'CONFIRMED' AND c.variance <> 0 THEN
        SELECT * INTO b FROM savings.branch_cash_account WHERE tenant_id = c.tenant_id AND branch_code = c.branch_code AND currency = c.currency;
        SELECT * INTO e FROM ledger.journal_entry WHERE tenant_id = c.tenant_id AND entry_id = c.entry_id;
        IF e.source <> 'VAULT_COUNT' OR e.business_date <> c.business_date THEN
            RAISE EXCEPTION 'VAULT_COUNT_POSTING: the difference is posted by a VAULT_COUNT entry dated %', c.business_date
                USING ERRCODE = 'P0001';
        END IF;
        -- exactly two lines: the vault and the shortage (debit) or overage (credit) account, for the difference
        SELECT count(*) INTO v_bad FROM (
            SELECT account_code, side, amount, branch_code, currency FROM ledger.journal_line WHERE tenant_id = c.tenant_id AND entry_id = c.entry_id
            EXCEPT
            SELECT * FROM (VALUES
                (b.gl_cash, CASE WHEN c.variance > 0 THEN 'D' ELSE 'C' END, abs(c.variance), c.branch_code, c.currency),
                (CASE WHEN c.variance > 0 THEN b.gl_overage ELSE b.gl_shortage END, CASE WHEN c.variance > 0 THEN 'C' ELSE 'D' END,
                 abs(c.variance), c.branch_code, c.currency)) x(account_code, side, amount, branch_code, currency)) d;
        IF v_bad > 0 OR (SELECT count(*) FROM ledger.journal_line WHERE tenant_id = c.tenant_id AND entry_id = c.entry_id) <> 2 THEN
            RAISE EXCEPTION 'VAULT_COUNT_POSTING: the entry must move exactly % between the vault and the % account',
                abs(c.variance), CASE WHEN c.variance > 0 THEN 'overage' ELSE 'shortage' END USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER vault_count_total AFTER INSERT OR UPDATE ON savings.vault_count
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_vault_count();
CREATE CONSTRAINT TRIGGER vault_count_line_total AFTER INSERT ON savings.vault_count_line
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_vault_count();

-- A VAULT_COUNT entry belongs to a confirmed count.
CREATE FUNCTION savings.check_vault_count_entry() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source = 'VAULT_COUNT' AND NOT EXISTS (SELECT 1 FROM savings.vault_count
                                                   WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id AND status = 'CONFIRMED') THEN
        RAISE EXCEPTION 'VAULT_COUNT_POSTING: a VAULT_COUNT entry is posted only by a confirmed vault count' USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER journal_entry_vault_count AFTER INSERT ON ledger.journal_entry
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION savings.check_vault_count_entry();

ALTER TABLE savings.vault_count ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.vault_count FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.vault_count
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE savings.vault_count_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.vault_count_line FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.vault_count_line
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.vault_count TO mfi_app;
GRANT SELECT, INSERT ON savings.vault_count_line TO mfi_app;
GRANT EXECUTE ON FUNCTION savings.vault_cash(uuid, varchar, char) TO mfi_app;
