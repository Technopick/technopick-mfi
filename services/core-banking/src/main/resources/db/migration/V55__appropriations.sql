-- =============================================================================
-- V55 (increment 62, ADR-0062): statutory reserve and other appropriations after the year-end close.
--
-- Co-operative Societies Rules 2004, rule 37(1): every society pays one-fifth of any net surplus into the
-- reserve fund; rule 37(3): nothing is withdrawn from it without the Commissioner's written consent. The
-- percentage is a setting (default 20) so that a by-law asking for more, or another kind of institution,
-- can be served.
--
-- After a year is closed (V46), finance asks to appropriate that year's result from retained earnings: the
-- statutory reserve and, as resolved by the board or general meeting, other reserves (equity) or amounts
-- payable (liabilities, for example honoraria). A second person approves; one entry on the business date
-- (source APPROPRIATION) debits retained earnings and credits each line, in one branch.
--
-- The database enforces:
--   AP1 the year has a posted close; the appropriation copies its retained earnings account and net result;
--       the branch is active; one open appropriation, one posted per year;
--   AP2 with a surplus, exactly one statutory reserve line to the configured account of at least the
--       percentage of the year's net result (rounded up to the cent); other lines go to active, postable
--       equity (reserves) or liability (payables) accounts in the institution's currency that are not control
--       accounts, retained earnings or the statutory reserve; no account twice; amounts above zero; the
--       lines add up to the total, and no line is added later;
--   AP3 maker-checker with a reason to reject; the request never changes, nothing is deleted;
--   AP4 the posted entry is exactly the approved appropriation (retained earnings debited by the total,
--       each line credited, in its branch, on the business date) and after it retained earnings is not
--       below zero; an APPROPRIATION entry exists only for a posted appropriation and is never reversed;
--   AP5 the statutory reserve account is never debited (rule 37(3)); its account cannot be changed once an
--       appropriation has been posted.
-- =============================================================================

CREATE TABLE ledger.appropriation_settings (
    tenant_id                  uuid          PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    statutory_reserve_account  varchar(40)   NOT NULL,
    statutory_pct              numeric(5,2)  NOT NULL DEFAULT 20 CHECK (statutory_pct BETWEEN 0 AND 100),
    updated_by                 varchar(100)  NOT NULL,
    updated_at                 timestamptz   NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (tenant_id, statutory_reserve_account) REFERENCES ledger.gl_account (tenant_id, account_code)
);

CREATE TABLE ledger.appropriation (
    tenant_id                  uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    appropriation_id           uuid          NOT NULL,
    idempotency_key            varchar(80)   NOT NULL,
    fiscal_year                int           NOT NULL,
    close_id                   uuid          NOT NULL,
    retained_earnings_account  varchar(40)   NOT NULL,
    branch_code                varchar(16)   NOT NULL,
    currency                   char(3)       NOT NULL,
    net_result                 numeric(19,4) NOT NULL,
    statutory_account          varchar(40)   NOT NULL,
    statutory_pct              numeric(5,2)  NOT NULL,
    statutory_minimum          numeric(19,4) NOT NULL CHECK (statutory_minimum >= 0),
    lines                      int           NOT NULL CHECK (lines BETWEEN 1 AND 20),
    total                      numeric(19,4) NOT NULL CHECK (total > 0),
    resolution                 varchar(300)  NOT NULL CHECK (length(btrim(resolution)) >= 5),
    status                     varchar(10)   NOT NULL DEFAULT 'REQUESTED' CHECK (status IN ('REQUESTED', 'POSTED', 'REJECTED')),
    entry_id                   uuid,
    requested_by               varchar(100)  NOT NULL,
    requested_at               timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by                 varchar(100),
    decided_at                 timestamptz,
    decision_reason            varchar(300),
    PRIMARY KEY (tenant_id, appropriation_id),
    UNIQUE (tenant_id, idempotency_key),
    UNIQUE (tenant_id, entry_id),
    FOREIGN KEY (tenant_id, close_id) REFERENCES ledger.year_end_close (tenant_id, close_id),
    FOREIGN KEY (tenant_id, branch_code) REFERENCES tenancy.branch (tenant_id, branch_code),
    CHECK (statutory_minimum = CASE WHEN net_result > 0 THEN ceil(net_result * statutory_pct) / 100 ELSE 0 END),
    CHECK (decided_by IS NULL OR decided_by <> requested_by),
    CHECK ((status = 'REQUESTED') = (decided_by IS NULL)),
    CHECK (status <> 'REJECTED' OR length(btrim(decision_reason)) >= 3),
    CHECK ((status = 'POSTED') = (entry_id IS NOT NULL))
);
CREATE UNIQUE INDEX appropriation_one_open ON ledger.appropriation (tenant_id) WHERE status = 'REQUESTED';
CREATE UNIQUE INDEX appropriation_one_posted ON ledger.appropriation (tenant_id, fiscal_year) WHERE status = 'POSTED';

CREATE TABLE ledger.appropriation_line (
    tenant_id         uuid          NOT NULL,
    appropriation_id  uuid          NOT NULL,
    line_no           int           NOT NULL CHECK (line_no BETWEEN 1 AND 20),
    purpose           varchar(20)   NOT NULL CHECK (purpose IN ('STATUTORY_RESERVE', 'OTHER_RESERVE', 'PAYABLE')),
    account_code      varchar(40)   NOT NULL,
    amount            numeric(19,4) NOT NULL CHECK (amount > 0 AND amount = round(amount, 2)),
    narrative         varchar(140)  NOT NULL CHECK (length(btrim(narrative)) >= 3),
    PRIMARY KEY (tenant_id, appropriation_id, line_no),
    UNIQUE (tenant_id, appropriation_id, account_code),
    FOREIGN KEY (tenant_id, appropriation_id) REFERENCES ledger.appropriation (tenant_id, appropriation_id),
    FOREIGN KEY (tenant_id, account_code) REFERENCES ledger.gl_account (tenant_id, account_code)
);

-- Balance of an account (credit positive) over all branches and dates.
CREATE FUNCTION ledger.credit_balance(p_tenant uuid, p_code varchar) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE(sum(CASE WHEN side = 'C' THEN amount ELSE -amount END), 0)
      FROM ledger.journal_line WHERE tenant_id = p_tenant AND account_code = p_code
$$;

CREATE FUNCTION ledger.guard_appropriation_settings() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    acc ledger.gl_account%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'APPROPRIATION_SETTINGS: the statutory reserve settings are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.statutory_reserve_account <> OLD.statutory_reserve_account
       AND EXISTS (SELECT 1 FROM ledger.appropriation WHERE tenant_id = NEW.tenant_id AND status = 'POSTED') THEN
        RAISE EXCEPTION 'APPROPRIATION_SETTINGS: the statutory reserve account cannot change once an appropriation is posted'
            USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO acc FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.statutory_reserve_account;
    IF acc.account_class <> 'EQUITY' OR acc.status <> 'ACTIVE' OR NOT acc.postable
       OR acc.currency <> (SELECT base_currency FROM tenancy.tenant WHERE tenant_id = NEW.tenant_id) THEN
        RAISE EXCEPTION 'APPROPRIATION_SETTINGS: the statutory reserve % must be an active, postable equity account in the institution''s currency',
            NEW.statutory_reserve_account USING ERRCODE = 'P0001';
    END IF;
    IF ledger.is_control_account(NEW.tenant_id, NEW.statutory_reserve_account)
       OR EXISTS (SELECT 1 FROM ledger.year_end_close WHERE tenant_id = NEW.tenant_id
                     AND retained_earnings_account = NEW.statutory_reserve_account) THEN
        RAISE EXCEPTION 'APPROPRIATION_SETTINGS: % is a control or retained earnings account; the reserve needs an account of its own',
            NEW.statutory_reserve_account USING ERRCODE = 'P0001';
    END IF;
    IF ledger.credit_balance(NEW.tenant_id, NEW.statutory_reserve_account) < 0 THEN
        RAISE EXCEPTION 'APPROPRIATION_SETTINGS: % has a debit balance; a reserve cannot be below zero', NEW.statutory_reserve_account
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER appropriation_settings_rules BEFORE INSERT OR UPDATE OR DELETE ON ledger.appropriation_settings
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_appropriation_settings();

CREATE FUNCTION ledger.guard_appropriation() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    c ledger.year_end_close%ROWTYPE;
    s ledger.appropriation_settings%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'APPROPRIATION_IMMUTABLE: appropriations are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'REQUESTED' THEN
            RAISE EXCEPTION 'APPROPRIATION_INVALID: an appropriation starts as a request' USING ERRCODE = 'P0001';
        END IF;
        SELECT * INTO c FROM ledger.year_end_close
         WHERE tenant_id = NEW.tenant_id AND close_id = NEW.close_id AND status = 'POSTED' AND fiscal_year = NEW.fiscal_year;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'APPROPRIATION_YEAR_OPEN: % is not closed; close the year before appropriating its result', NEW.fiscal_year
                USING ERRCODE = 'P0001';
        END IF;
        IF (NEW.retained_earnings_account, NEW.net_result, NEW.currency) IS DISTINCT FROM (c.retained_earnings_account, c.net_result, c.currency) THEN
            RAISE EXCEPTION 'APPROPRIATION_INVALID: the appropriation must use the close''s retained earnings account and net result'
                USING ERRCODE = 'P0001';
        END IF;
        SELECT * INTO s FROM ledger.appropriation_settings WHERE tenant_id = NEW.tenant_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'APPROPRIATION_SETTINGS: set the statutory reserve account and percentage first' USING ERRCODE = 'P0001';
        END IF;
        IF (NEW.statutory_account, NEW.statutory_pct) IS DISTINCT FROM (s.statutory_reserve_account, s.statutory_pct) THEN
            RAISE EXCEPTION 'APPROPRIATION_INVALID: the appropriation must use the current statutory reserve settings' USING ERRCODE = 'P0001';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM tenancy.branch WHERE tenant_id = NEW.tenant_id AND branch_code = NEW.branch_code AND status = 'ACTIVE') THEN
            RAISE EXCEPTION 'APPROPRIATION_INVALID: branch % is not active', NEW.branch_code USING ERRCODE = 'P0001';
        END IF;
        IF EXISTS (SELECT 1 FROM ledger.appropriation WHERE tenant_id = NEW.tenant_id AND fiscal_year = NEW.fiscal_year
                                                         AND status = 'POSTED') THEN
            RAISE EXCEPTION 'APPROPRIATION_DONE: % has already been appropriated', NEW.fiscal_year USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'APPROPRIATION_IMMUTABLE: appropriation already %', OLD.status USING ERRCODE = 'P0001';
    END IF;
    IF (NEW.appropriation_id, NEW.idempotency_key, NEW.fiscal_year, NEW.close_id, NEW.retained_earnings_account, NEW.branch_code,
        NEW.currency, NEW.net_result, NEW.statutory_account, NEW.statutory_pct, NEW.statutory_minimum, NEW.lines, NEW.total,
        NEW.resolution, NEW.requested_by, NEW.requested_at)
       IS DISTINCT FROM (OLD.appropriation_id, OLD.idempotency_key, OLD.fiscal_year, OLD.close_id, OLD.retained_earnings_account,
        OLD.branch_code, OLD.currency, OLD.net_result, OLD.statutory_account, OLD.statutory_pct, OLD.statutory_minimum, OLD.lines,
        OLD.total, OLD.resolution, OLD.requested_by, OLD.requested_at) THEN
        RAISE EXCEPTION 'APPROPRIATION_IMMUTABLE: only the decision is recorded later' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER appropriation_rules BEFORE INSERT OR UPDATE OR DELETE ON ledger.appropriation
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_appropriation();

CREATE FUNCTION ledger.guard_appropriation_line() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    a ledger.appropriation%ROWTYPE;
    acc ledger.gl_account%ROWTYPE;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'APPROPRIATION_IMMUTABLE: appropriation lines never change' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO a FROM ledger.appropriation WHERE tenant_id = NEW.tenant_id AND appropriation_id = NEW.appropriation_id;
    IF a.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'APPROPRIATION_IMMUTABLE: appropriation already %', a.status USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO acc FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.account_code;
    IF acc.status <> 'ACTIVE' OR NOT acc.postable OR acc.currency <> a.currency THEN
        RAISE EXCEPTION 'APPROPRIATION_ACCOUNT: % must be an active, postable account in %', NEW.account_code, a.currency
            USING ERRCODE = 'P0001';
    END IF;
    IF NEW.purpose = 'STATUTORY_RESERVE' THEN
        IF NEW.account_code <> a.statutory_account THEN
            RAISE EXCEPTION 'APPROPRIATION_ACCOUNT: the statutory reserve line goes to %', a.statutory_account USING ERRCODE = 'P0001';
        END IF;
    ELSE
        IF NEW.account_code IN (a.statutory_account, a.retained_earnings_account) THEN
            RAISE EXCEPTION 'APPROPRIATION_ACCOUNT: % is the statutory reserve or retained earnings', NEW.account_code USING ERRCODE = 'P0001';
        END IF;
        IF (NEW.purpose = 'OTHER_RESERVE' AND acc.account_class <> 'EQUITY') OR (NEW.purpose = 'PAYABLE' AND acc.account_class <> 'LIABILITY') THEN
            RAISE EXCEPTION 'APPROPRIATION_ACCOUNT: a reserve goes to an equity account and a payable to a liability account; % is %',
                NEW.account_code, acc.account_class USING ERRCODE = 'P0001';
        END IF;
        IF ledger.is_control_account(NEW.tenant_id, NEW.account_code) THEN
            RAISE EXCEPTION 'APPROPRIATION_ACCOUNT: % is a control account', NEW.account_code USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER appropriation_line_rules BEFORE INSERT OR UPDATE OR DELETE ON ledger.appropriation_line
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_appropriation_line();

-- AP2 and AP4, at commit: the lines as a whole, and the posted entry.
CREATE FUNCTION ledger.check_appropriation_totals(p_tenant uuid, p_id uuid) RETURNS void
    LANGUAGE plpgsql
AS $$
DECLARE
    a ledger.appropriation%ROWTYPE;
    v_lines int;
    v_total numeric;
    v_statutory_lines int;
    v_statutory numeric;
    e ledger.journal_entry%ROWTYPE;
    v_bad int;
BEGIN
    SELECT * INTO a FROM ledger.appropriation WHERE tenant_id = p_tenant AND appropriation_id = p_id;
    SELECT count(*), COALESCE(sum(amount), 0), count(*) FILTER (WHERE purpose = 'STATUTORY_RESERVE'),
           COALESCE(sum(amount) FILTER (WHERE purpose = 'STATUTORY_RESERVE'), 0)
      INTO v_lines, v_total, v_statutory_lines, v_statutory
      FROM ledger.appropriation_line WHERE tenant_id = p_tenant AND appropriation_id = p_id;
    IF v_lines <> a.lines OR v_total <> a.total THEN
        RAISE EXCEPTION 'APPROPRIATION_TOTAL_MISMATCH: the appropriation says % lines totalling %; its lines are % totalling %',
            a.lines, a.total, v_lines, v_total USING ERRCODE = 'P0001';
    END IF;
    IF v_statutory_lines > 1 OR (a.net_result > 0 AND (v_statutory_lines = 0 OR v_statutory < a.statutory_minimum)) THEN
        RAISE EXCEPTION 'APPROPRIATION_STATUTORY_SHORT: % of the % surplus (at least %) goes to the statutory reserve; % is appropriated to it',
            a.statutory_pct || '%', a.net_result, a.statutory_minimum, v_statutory USING ERRCODE = 'P0001';
    END IF;
    IF a.status <> 'POSTED' THEN
        RETURN;
    END IF;
    SELECT * INTO e FROM ledger.journal_entry WHERE tenant_id = p_tenant AND entry_id = a.entry_id;
    IF NOT FOUND OR e.source <> 'APPROPRIATION'
       OR e.business_date <> (SELECT current_date_ FROM tenancy.business_date WHERE tenant_id = p_tenant) THEN
        RAISE EXCEPTION 'APPROPRIATION_POSTING_MISMATCH: the entry must be an APPROPRIATION entry on the business date'
            USING ERRCODE = 'P0001';
    END IF;
    -- the entry's lines are exactly: retained earnings debited by the total, each line credited, all in the branch
    SELECT count(*) INTO v_bad FROM (
        (SELECT account_code, side, amount, branch_code FROM ledger.journal_line WHERE tenant_id = p_tenant AND entry_id = a.entry_id
         EXCEPT ALL
         (SELECT a.retained_earnings_account, 'D'::char(1), a.total, a.branch_code
          UNION ALL
          SELECT account_code, 'C'::char(1), amount, a.branch_code FROM ledger.appropriation_line
           WHERE tenant_id = p_tenant AND appropriation_id = p_id))
        UNION ALL
        ((SELECT a.retained_earnings_account, 'D'::char(1), a.total, a.branch_code
          UNION ALL
          SELECT account_code, 'C'::char(1), amount, a.branch_code FROM ledger.appropriation_line
           WHERE tenant_id = p_tenant AND appropriation_id = p_id)
         EXCEPT ALL
         SELECT account_code, side, amount, branch_code FROM ledger.journal_line WHERE tenant_id = p_tenant AND entry_id = a.entry_id)
    ) d;
    IF v_bad > 0 THEN
        RAISE EXCEPTION 'APPROPRIATION_POSTING_MISMATCH: the entry is not exactly the approved appropriation' USING ERRCODE = 'P0001';
    END IF;
    IF ledger.credit_balance(p_tenant, a.retained_earnings_account) < 0 THEN
        RAISE EXCEPTION 'APPROPRIATION_EXCEEDS_EARNINGS: appropriating % would take retained earnings % below zero',
            a.total, a.retained_earnings_account USING ERRCODE = 'P0001';
    END IF;
END $$;

CREATE FUNCTION ledger.check_appropriation_commit() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM ledger.check_appropriation_totals(NEW.tenant_id, NEW.appropriation_id);
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER appropriation_totals AFTER INSERT OR UPDATE ON ledger.appropriation
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_appropriation_commit();
-- a line added in a later transaction is caught by re-checking its appropriation
CREATE CONSTRAINT TRIGGER appropriation_line_totals AFTER INSERT ON ledger.appropriation_line
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_appropriation_commit();

-- AP4: an APPROPRIATION entry belongs to a posted appropriation and is never reversed.
CREATE FUNCTION ledger.check_appropriation_entry() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source = 'APPROPRIATION' AND NOT EXISTS (SELECT 1 FROM ledger.appropriation
                                                     WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id AND status = 'POSTED') THEN
        RAISE EXCEPTION 'APPROPRIATION_DIRECT_POSTING: an APPROPRIATION entry is posted only by an approved appropriation'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER journal_entry_appropriation AFTER INSERT ON ledger.journal_entry
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.source = 'APPROPRIATION') EXECUTE FUNCTION ledger.check_appropriation_entry();

CREATE FUNCTION ledger.check_appropriation_reversal() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.reverses_entry_id IS NOT NULL AND EXISTS (SELECT 1 FROM ledger.journal_entry
                                                      WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.reverses_entry_id
                                                        AND source = 'APPROPRIATION') THEN
        RAISE EXCEPTION 'APPROPRIATION_FINAL: an appropriation entry is never reversed' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER journal_entry_appropriation_final BEFORE INSERT ON ledger.journal_entry
    FOR EACH ROW WHEN (NEW.reverses_entry_id IS NOT NULL) EXECUTE FUNCTION ledger.check_appropriation_reversal();

-- AP5: no withdrawal from the statutory reserve (rule 37(3): only with the Commissioner's written consent,
-- which is outside the system and would be done by an administrator with that consent on file).
CREATE FUNCTION ledger.check_statutory_reserve_debit() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.side = 'D' AND EXISTS (SELECT 1 FROM ledger.appropriation_settings
                                   WHERE tenant_id = NEW.tenant_id AND statutory_reserve_account = NEW.account_code) THEN
        RAISE EXCEPTION 'STATUTORY_RESERVE_WITHDRAWAL: % is the statutory reserve; nothing is taken out of it without the Commissioner''s written consent',
            NEW.account_code USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER journal_line_statutory_reserve BEFORE INSERT ON ledger.journal_line
    FOR EACH ROW WHEN (NEW.side = 'D') EXECUTE FUNCTION ledger.check_statutory_reserve_debit();

ALTER TABLE ledger.appropriation_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.appropriation_settings FORCE ROW LEVEL SECURITY;
ALTER TABLE ledger.appropriation ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.appropriation FORCE ROW LEVEL SECURITY;
ALTER TABLE ledger.appropriation_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.appropriation_line FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.appropriation_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON ledger.appropriation
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON ledger.appropriation_line
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON ledger.appropriation_settings TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON ledger.appropriation TO mfi_app;
GRANT SELECT, INSERT ON ledger.appropriation_line TO mfi_app;
GRANT EXECUTE ON FUNCTION ledger.credit_balance(uuid, varchar) TO mfi_app;
