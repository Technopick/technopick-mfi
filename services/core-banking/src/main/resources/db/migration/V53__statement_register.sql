-- Increment 60 (ADR-0060): every PDF statement issued is registered, so a lender's copy can be checked.
--
-- SR1  a statement issue records the account, period, figures, page count, the SHA-256 of the exact PDF, who issued it,
--      when and through which channel; its reference is printed on every page
-- SR2  issues are never changed or deleted
-- SR3  the figures are checked against the ledger when the issue is recorded

CREATE TABLE savings.statement_issue (
    tenant_id       uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    reference       varchar(20)   NOT NULL CHECK (reference ~ '^ST-[A-Z2-9]{10}$'),
    account_id      uuid          NOT NULL,
    period_from     date          NOT NULL,
    period_to       date          NOT NULL CHECK (period_to >= period_from),
    opening_balance numeric(19,4) NOT NULL,
    total_debits    numeric(19,4) NOT NULL CHECK (total_debits >= 0),
    total_credits   numeric(19,4) NOT NULL CHECK (total_credits >= 0),
    closing_balance numeric(19,4) NOT NULL CHECK (closing_balance = opening_balance - total_debits + total_credits),
    line_count      int           NOT NULL CHECK (line_count >= 0),
    pages           int           NOT NULL CHECK (pages >= 1),
    sha256          char(64)      NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    channel         varchar(10)   NOT NULL CHECK (channel IN ('STAFF', 'MEMBER')),
    issued_by       varchar(100)  NOT NULL,
    issued_at       timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, reference),
    UNIQUE (tenant_id, sha256),
    FOREIGN KEY (tenant_id, account_id) REFERENCES savings.deposit_account (tenant_id, account_id)
);
CREATE INDEX statement_issue_account_idx ON savings.statement_issue (tenant_id, account_id, issued_at DESC);

CREATE FUNCTION savings.guard_statement_issue() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_opening numeric;
    v_debits numeric;
    v_credits numeric;
    v_lines int;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'STATEMENT_IMMUTABLE: an issued statement is never changed or deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT COALESCE(sum(CASE l.side WHEN 'C' THEN l.amount ELSE -l.amount END), 0) INTO v_opening
      FROM ledger.journal_line l JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
     WHERE l.tenant_id = NEW.tenant_id AND l.subledger_account_id = NEW.account_id AND e.business_date < NEW.period_from;
    SELECT COALESCE(sum(l.amount) FILTER (WHERE l.side = 'D'), 0), COALESCE(sum(l.amount) FILTER (WHERE l.side = 'C'), 0),
           count(*)
      INTO v_debits, v_credits, v_lines
      FROM ledger.journal_line l JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
     WHERE l.tenant_id = NEW.tenant_id AND l.subledger_account_id = NEW.account_id
       AND e.business_date BETWEEN NEW.period_from AND NEW.period_to;
    IF NEW.opening_balance <> v_opening OR NEW.total_debits <> v_debits OR NEW.total_credits <> v_credits
       OR NEW.line_count <> v_lines THEN
        RAISE EXCEPTION 'STATEMENT_FIGURES: the ledger shows opening %, debits %, credits %, % lines for % to %',
            v_opening, v_debits, v_credits, v_lines, NEW.period_from, NEW.period_to USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER statement_issue_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.statement_issue
    FOR EACH ROW EXECUTE FUNCTION savings.guard_statement_issue();

ALTER TABLE savings.statement_issue ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.statement_issue FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.statement_issue
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT ON savings.statement_issue TO mfi_app;
