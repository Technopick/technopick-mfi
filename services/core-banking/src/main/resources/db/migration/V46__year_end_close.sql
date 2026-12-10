-- =============================================================================
-- V46 (increment 53, ADR-0053): financial year-end close.
--
-- The financial year is the calendar year (Sacco Societies: 1 January to 31 December). Once every month
-- of a year is closed, a finance user asks to close the year; a second person approves it, which posts
-- one entry dated 31 December that brings every income and expense account to zero, branch by branch,
-- against the retained earnings account (credit for a surplus, debit for a deficit).
--
-- The database enforces:
--   YE1 a close is requested only when every month of the year exists and is closed, every earlier year
--       that has months is already closed, and the year is not;
--   YE2 the retained earnings account is an active, postable equity account in the institution's
--       currency that is not a control account;
--   YE3 the request lists exactly the income and expense balances at 31 December, per branch and
--       account, with matching totals, and they cannot change afterwards (the months are closed);
--   YE4 maker-checker; one open request; one posted close per year; nothing is changed or deleted;
--   YE5 the closing entry is the only posting ever accepted into a closed month: it must be the
--       approved close's own entry, dated 31 December (source YEAR_END); after it every income and
--       expense account is zero at 31 December, and it touches no other account than those and the
--       retained earnings account; it can never be reversed.
-- =============================================================================

CREATE TABLE ledger.year_end_close (
    tenant_id                  uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    close_id                   uuid          NOT NULL,
    idempotency_key            varchar(80)   NOT NULL,
    fiscal_year                int           NOT NULL CHECK (fiscal_year BETWEEN 2000 AND 2200),
    year_end                   date          NOT NULL,
    status                     varchar(10)   NOT NULL DEFAULT 'REQUESTED' CHECK (status IN ('REQUESTED', 'POSTED', 'REJECTED')),
    retained_earnings_account  varchar(40)   NOT NULL,
    currency                   char(3)       NOT NULL,
    lines                      int           NOT NULL CHECK (lines >= 0),
    total_income               numeric(19,4) NOT NULL,
    total_expenses             numeric(19,4) NOT NULL,
    net_result                 numeric(19,4) NOT NULL,
    entry_id                   uuid,
    requested_by               varchar(100)  NOT NULL,
    requested_at               timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by                 varchar(100),
    decided_at                 timestamptz,
    decision_reason            varchar(300),
    PRIMARY KEY (tenant_id, close_id),
    UNIQUE (tenant_id, idempotency_key),
    UNIQUE (tenant_id, entry_id),
    FOREIGN KEY (tenant_id, retained_earnings_account) REFERENCES ledger.gl_account (tenant_id, account_code),
    CHECK (year_end = make_date(fiscal_year, 12, 31)),
    CHECK (net_result = total_income - total_expenses),
    CHECK (decided_by IS NULL OR decided_by <> requested_by),
    CHECK ((status = 'REQUESTED') = (decided_by IS NULL)),
    CHECK (status <> 'REJECTED' OR length(trim(decision_reason)) >= 3),
    -- a year with nothing to close is closed without an entry
    CHECK ((status = 'POSTED' AND lines > 0) = (entry_id IS NOT NULL))
);
CREATE UNIQUE INDEX year_end_close_one_open ON ledger.year_end_close (tenant_id) WHERE status = 'REQUESTED';
CREATE UNIQUE INDEX year_end_close_one_posted ON ledger.year_end_close (tenant_id, fiscal_year) WHERE status = 'POSTED';

CREATE TABLE ledger.year_end_close_line (
    tenant_id      uuid          NOT NULL,
    close_id       uuid          NOT NULL,
    branch_code    varchar(16)   NOT NULL,
    account_code   varchar(40)   NOT NULL,
    account_class  varchar(16)   NOT NULL CHECK (account_class IN ('INCOME', 'EXPENSE')),
    currency       char(3)       NOT NULL,
    balance        numeric(19,4) NOT NULL CHECK (balance <> 0),  -- natural: income credit, expense debit
    PRIMARY KEY (tenant_id, close_id, branch_code, account_code),
    FOREIGN KEY (tenant_id, close_id) REFERENCES ledger.year_end_close (tenant_id, close_id),
    FOREIGN KEY (tenant_id, account_code) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, branch_code) REFERENCES tenancy.branch (tenant_id, branch_code)
);

-- Income and expense balances at the end of :year_end, per branch and account, in their natural sign;
-- p_exclude_entry leaves one entry out (a close's own entry, to compare its lines with the books before it).
CREATE FUNCTION ledger.year_end_balances(p_tenant uuid, p_year_end date, p_exclude_entry uuid)
    RETURNS TABLE (branch_code varchar, account_code varchar, account_class varchar, currency char(3), balance numeric)
    LANGUAGE sql STABLE
AS $$
    SELECT l.branch_code, l.account_code, a.account_class, l.currency,
           sum(CASE WHEN (a.account_class = 'EXPENSE') = (l.side = 'D') THEN l.amount ELSE -l.amount END)
      FROM ledger.journal_line l
      JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
      JOIN ledger.gl_account a ON a.tenant_id = l.tenant_id AND a.account_code = l.account_code
     WHERE l.tenant_id = p_tenant AND a.account_class IN ('INCOME', 'EXPENSE')
       AND e.business_date <= p_year_end AND e.entry_id IS DISTINCT FROM p_exclude_entry
     GROUP BY l.branch_code, l.account_code, a.account_class, l.currency
    HAVING sum(CASE WHEN (a.account_class = 'EXPENSE') = (l.side = 'D') THEN l.amount ELSE -l.amount END) <> 0
$$;

-- Why a year cannot be closed yet, or NULL when it can (YE1). Also used by the application for its answer.
CREATE FUNCTION ledger.year_end_blocker(p_tenant uuid, p_year int) RETURNS text
    LANGUAGE plpgsql STABLE
AS $$
DECLARE
    v_open text;
    v_earlier int;
BEGIN
    IF EXISTS (SELECT 1 FROM ledger.year_end_close WHERE tenant_id = p_tenant AND fiscal_year = p_year AND status = 'POSTED') THEN
        RETURN format('YEAR_END_ALREADY_CLOSED: %s is already closed', p_year);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM ledger.accounting_period WHERE tenant_id = p_tenant AND start_date = make_date(p_year, 12, 1)) THEN
        RETURN format('YEAR_END_PERIODS_OPEN: December %s has not been opened and closed yet', p_year);
    END IF;
    SELECT string_agg(period_id, ', ' ORDER BY period_id) INTO v_open FROM ledger.accounting_period
     WHERE tenant_id = p_tenant AND extract(year FROM start_date) = p_year AND status <> 'CLOSED';
    IF v_open IS NOT NULL THEN
        RETURN format('YEAR_END_PERIODS_OPEN: months still open in %s: %s', p_year, v_open);
    END IF;
    SELECT min(extract(year FROM p.start_date))::int INTO v_earlier FROM ledger.accounting_period p
     WHERE p.tenant_id = p_tenant AND p.start_date < make_date(p_year, 1, 1)
       AND NOT EXISTS (SELECT 1 FROM ledger.year_end_close c WHERE c.tenant_id = p_tenant AND c.status = 'POSTED'
                                                              AND c.fiscal_year = extract(year FROM p.start_date));
    IF v_earlier IS NOT NULL THEN
        RETURN format('YEAR_END_OUT_OF_ORDER: close %s first; years are closed in order', v_earlier);
    END IF;
    RETURN NULL;
END $$;

CREATE FUNCTION ledger.check_year_end_close() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_blocker text;
    acc ledger.gl_account%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'YEAR_END_IMMUTABLE: year-end closes are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'REQUESTED' THEN
            RAISE EXCEPTION 'YEAR_END_INVALID: a close starts as a request' USING ERRCODE = 'P0001';
        END IF;
        v_blocker := ledger.year_end_blocker(NEW.tenant_id, NEW.fiscal_year);
        IF v_blocker IS NOT NULL THEN
            RAISE EXCEPTION '%', v_blocker USING ERRCODE = 'P0001';
        END IF;
        SELECT * INTO acc FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.retained_earnings_account;
        IF acc.account_class <> 'EQUITY' OR acc.status <> 'ACTIVE' OR NOT acc.postable THEN
            RAISE EXCEPTION 'YEAR_END_ACCOUNT_INVALID: retained earnings % must be an active, postable equity account',
                NEW.retained_earnings_account USING ERRCODE = 'P0001';
        END IF;
        IF ledger.is_control_account(NEW.tenant_id, NEW.retained_earnings_account) THEN
            RAISE EXCEPTION 'YEAR_END_ACCOUNT_INVALID: % is a control account; retained earnings needs an account of its own',
                NEW.retained_earnings_account USING ERRCODE = 'P0001';
        END IF;
        IF acc.currency <> NEW.currency
           OR NEW.currency <> (SELECT base_currency FROM tenancy.tenant WHERE tenant_id = NEW.tenant_id) THEN
            RAISE EXCEPTION 'YEAR_END_CURRENCY: retained earnings must be in the institution''s currency' USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'YEAR_END_IMMUTABLE: close already %', OLD.status USING ERRCODE = 'P0001';
    END IF;
    IF (NEW.close_id, NEW.idempotency_key, NEW.fiscal_year, NEW.year_end, NEW.retained_earnings_account, NEW.currency, NEW.lines,
        NEW.total_income, NEW.total_expenses, NEW.net_result, NEW.requested_by, NEW.requested_at)
       IS DISTINCT FROM (OLD.close_id, OLD.idempotency_key, OLD.fiscal_year, OLD.year_end, OLD.retained_earnings_account, OLD.currency,
        OLD.lines, OLD.total_income, OLD.total_expenses, OLD.net_result, OLD.requested_by, OLD.requested_at) THEN
        RAISE EXCEPTION 'YEAR_END_IMMUTABLE: only the decision is recorded later' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER year_end_close_rules BEFORE INSERT OR UPDATE OR DELETE ON ledger.year_end_close
    FOR EACH ROW EXECUTE FUNCTION ledger.check_year_end_close();

CREATE FUNCTION ledger.check_year_end_close_line() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'YEAR_END_IMMUTABLE: close lines are never changed or deleted' USING ERRCODE = 'P0001';
    END IF;
    IF (SELECT status FROM ledger.year_end_close WHERE tenant_id = NEW.tenant_id AND close_id = NEW.close_id)
       IS DISTINCT FROM 'REQUESTED' THEN
        RAISE EXCEPTION 'YEAR_END_IMMUTABLE: lines are added only to an open request' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER year_end_close_line_rules BEFORE INSERT OR UPDATE OR DELETE ON ledger.year_end_close_line
    FOR EACH ROW EXECUTE FUNCTION ledger.check_year_end_close_line();

-- At commit (YE3, YE5).
CREATE FUNCTION ledger.check_year_end_close_totals() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_lines int;
    v_income numeric;
    v_expenses numeric;
    v_bad record;
    v_entry ledger.journal_entry%ROWTYPE;
BEGIN
    SELECT count(*), COALESCE(sum(balance) FILTER (WHERE account_class = 'INCOME'), 0),
           COALESCE(sum(balance) FILTER (WHERE account_class = 'EXPENSE'), 0)
      INTO v_lines, v_income, v_expenses
      FROM ledger.year_end_close_line WHERE tenant_id = NEW.tenant_id AND close_id = NEW.close_id;
    IF v_lines <> NEW.lines OR v_income <> NEW.total_income OR v_expenses <> NEW.total_expenses THEN
        RAISE EXCEPTION 'YEAR_END_TOTAL_MISMATCH: the close says % lines, income %, expenses %; its lines % lines, %, %',
            NEW.lines, NEW.total_income, NEW.total_expenses, v_lines, v_income, v_expenses USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM ledger.year_end_close_line WHERE tenant_id = NEW.tenant_id AND close_id = NEW.close_id
                                                         AND currency <> NEW.currency) THEN
        RAISE EXCEPTION 'YEAR_END_CURRENCY: income or expense balances in another currency than %; they cannot be closed to %',
            NEW.currency, NEW.retained_earnings_account USING ERRCODE = 'P0001';
    END IF;
    -- the lines are exactly the books at 31 December, leaving out the close's own entry
    SELECT COALESCE(x.branch_code, b.branch_code) AS branch_code, COALESCE(x.account_code, b.account_code) AS account_code,
           x.balance AS listed, b.balance AS books
      INTO v_bad
      FROM (SELECT branch_code, account_code, account_class, currency, balance FROM ledger.year_end_close_line
             WHERE tenant_id = NEW.tenant_id AND close_id = NEW.close_id) x
      FULL JOIN ledger.year_end_balances(NEW.tenant_id, NEW.year_end, NEW.entry_id) b
        ON b.branch_code = x.branch_code AND b.account_code = x.account_code
     WHERE x.balance IS DISTINCT FROM b.balance OR x.account_class IS DISTINCT FROM b.account_class
        OR x.currency IS DISTINCT FROM b.currency
     LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'YEAR_END_LINES_MISMATCH: % in branch % is % on the books at %, the close lists %',
            v_bad.account_code, v_bad.branch_code, COALESCE(v_bad.books, 0), NEW.year_end, COALESCE(v_bad.listed, 0)
            USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'POSTED' AND NEW.entry_id IS NOT NULL THEN
        SELECT * INTO v_entry FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
        IF NOT FOUND OR v_entry.source <> 'YEAR_END' OR v_entry.business_date <> NEW.year_end THEN
            RAISE EXCEPTION 'YEAR_END_POSTING_MISMATCH: the close''s entry must be a YEAR_END entry dated %', NEW.year_end
                USING ERRCODE = 'P0001';
        END IF;
        IF EXISTS (SELECT 1 FROM ledger.journal_line l WHERE l.tenant_id = NEW.tenant_id AND l.entry_id = NEW.entry_id
                      AND l.account_code <> NEW.retained_earnings_account
                      AND NOT EXISTS (SELECT 1 FROM ledger.year_end_close_line x
                                       WHERE x.tenant_id = NEW.tenant_id AND x.close_id = NEW.close_id
                                         AND x.account_code = l.account_code AND x.branch_code = l.branch_code)) THEN
            RAISE EXCEPTION 'YEAR_END_POSTING_MISMATCH: the closing entry posts to an account it does not close'
                USING ERRCODE = 'P0001';
        END IF;
    END IF;
    IF NEW.status = 'POSTED' THEN
        -- with the entry, nothing is left in income or expenses at 31 December; as every branch balances, what went
        -- to retained earnings in each branch is that branch's result
        IF EXISTS (SELECT 1 FROM ledger.year_end_balances(NEW.tenant_id, NEW.year_end, NULL)) THEN
            RAISE EXCEPTION 'YEAR_END_NOT_ZEROED: income or expense accounts still hold balances at % after the close', NEW.year_end
                USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER year_end_close_totals AFTER INSERT OR UPDATE ON ledger.year_end_close
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_year_end_close_totals();

-- YE5: the one posting a closed month accepts is the approved close's own entry.
CREATE OR REPLACE FUNCTION ledger.check_period_open() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.source = 'YEAR_END' THEN
        IF NOT EXISTS (SELECT 1 FROM ledger.year_end_close c
                        WHERE c.tenant_id = NEW.tenant_id AND c.entry_id = NEW.entry_id AND c.status = 'POSTED'
                          AND c.year_end = NEW.business_date) THEN
            RAISE EXCEPTION 'YEAR_END_DIRECT_POSTING: a YEAR_END entry is posted only by an approved year-end close'
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT EXISTS (SELECT 1
                     FROM ledger.accounting_period p
                    WHERE p.tenant_id = NEW.tenant_id
                      AND NEW.business_date BETWEEN p.start_date AND p.end_date
                      AND p.status = 'OPEN') THEN
        RAISE EXCEPTION 'LEDGER_PERIOD_CLOSED: no open accounting period for % on %',
            NEW.tenant_id, NEW.business_date
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE FUNCTION ledger.check_year_end_reversal() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.reverses_entry_id IS NOT NULL AND EXISTS (SELECT 1 FROM ledger.journal_entry
                                                      WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.reverses_entry_id
                                                        AND source = 'YEAR_END') THEN
        RAISE EXCEPTION 'YEAR_END_FINAL: a year-end closing entry is never reversed' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER journal_entry_year_end_final BEFORE INSERT ON ledger.journal_entry
    FOR EACH ROW EXECUTE FUNCTION ledger.check_year_end_reversal();

ALTER TABLE ledger.year_end_close ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.year_end_close FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.year_end_close
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE ledger.year_end_close_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.year_end_close_line FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.year_end_close_line
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());

GRANT SELECT, INSERT, UPDATE ON ledger.year_end_close TO mfi_app;
GRANT SELECT, INSERT ON ledger.year_end_close_line TO mfi_app;
GRANT EXECUTE ON FUNCTION ledger.year_end_balances(uuid, date, uuid) TO mfi_app;
GRANT EXECUTE ON FUNCTION ledger.year_end_blocker(uuid, int) TO mfi_app;
