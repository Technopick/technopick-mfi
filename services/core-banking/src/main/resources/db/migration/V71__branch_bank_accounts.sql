-- =============================================================================
-- V71 (increment 78, ADR-0078): a bank account per branch for cash orders and closure bank payouts.
--
--   BB1 finance may give a branch its own bank account (an active postable asset account that is not a till, a vault,
--       a cash-in-transit account or any other control account); a branch without one uses the institution's account
--       (cash order settings for cash orders, closure settings for closure bank payouts); setting it back to none returns
--       the branch to the institution's account; rows are never deleted
--   BB2 cash orders and closure bank payouts asked for after a change use the branch's account; those already asked
--       for keep the account they were asked with (the database checks the effective account at request)
--   BB3 every change is kept: branch, account before and after, who and when; never changed or deleted
-- =============================================================================

CREATE TABLE savings.branch_bank_account (
    tenant_id    uuid          NOT NULL,
    branch_code  varchar(16)   NOT NULL,
    gl_bank      varchar(40),
    updated_by   varchar(100)  NOT NULL,
    updated_at   timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, branch_code),
    FOREIGN KEY (tenant_id, branch_code) REFERENCES tenancy.branch (tenant_id, branch_code),
    FOREIGN KEY (tenant_id, gl_bank) REFERENCES ledger.gl_account (tenant_id, account_code)
);

CREATE FUNCTION savings.guard_branch_bank_account() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'BRANCH_BANK_FINAL: set the branch back to the institution''s account instead of deleting it' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.branch_code <> OLD.branch_code THEN
        RAISE EXCEPTION 'BRANCH_BANK_FINAL: the branch never changes' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.gl_bank IS NOT NULL AND (
           NOT EXISTS (SELECT 1 FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_bank
                          AND account_class = 'ASSET' AND postable AND status = 'ACTIVE' AND NOT requires_subledger)
           OR EXISTS (SELECT 1 FROM savings.till WHERE tenant_id = NEW.tenant_id AND gl_cash = NEW.gl_bank)
           OR EXISTS (SELECT 1 FROM savings.branch_cash_account WHERE tenant_id = NEW.tenant_id AND gl_cash = NEW.gl_bank)
           OR ledger.is_control_account(NEW.tenant_id, NEW.gl_bank)) THEN
        RAISE EXCEPTION 'BRANCH_BANK_ACCOUNT: % must be an active postable asset account, not a till, vault or control account',
            NEW.gl_bank USING ERRCODE = 'P0001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER branch_bank_account_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.branch_bank_account
    FOR EACH ROW EXECUTE FUNCTION savings.guard_branch_bank_account();

-- BB3
CREATE TABLE savings.branch_bank_account_change (
    tenant_id    uuid          NOT NULL,
    change_no    bigint        GENERATED ALWAYS AS IDENTITY,
    branch_code  varchar(16)   NOT NULL,
    gl_bank_from varchar(40),
    gl_bank_to   varchar(40),
    changed_by   varchar(100)  NOT NULL,
    changed_at   timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, change_no)
);

CREATE FUNCTION savings.record_branch_bank_account_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.gl_bank IS DISTINCT FROM OLD.gl_bank THEN
        INSERT INTO savings.branch_bank_account_change (tenant_id, branch_code, gl_bank_from, gl_bank_to, changed_by)
        VALUES (NEW.tenant_id, NEW.branch_code, CASE WHEN TG_OP = 'UPDATE' THEN OLD.gl_bank END, NEW.gl_bank, NEW.updated_by);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER branch_bank_account_history AFTER INSERT OR UPDATE ON savings.branch_bank_account
    FOR EACH ROW EXECUTE FUNCTION savings.record_branch_bank_account_change();

CREATE FUNCTION savings.guard_branch_bank_account_change() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'BRANCH_BANK_HISTORY_FINAL: the history of branch bank accounts is never changed or deleted' USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER branch_bank_account_change_final BEFORE UPDATE OR DELETE ON savings.branch_bank_account_change
    FOR EACH ROW EXECUTE FUNCTION savings.guard_branch_bank_account_change();

-- BB1: the effective bank account of a branch for a purpose.
CREATE FUNCTION savings.bank_account_for(p_tenant uuid, p_branch varchar, p_purpose text) RETURNS varchar
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE(
        (SELECT gl_bank FROM savings.branch_bank_account WHERE tenant_id = p_tenant AND branch_code = p_branch),
        CASE p_purpose
            WHEN 'CASH_ORDER' THEN (SELECT gl_bank FROM savings.cash_order_settings WHERE tenant_id = p_tenant)
            WHEN 'CLOSURE' THEN (SELECT gl_bank FROM savings.closure_settings WHERE tenant_id = p_tenant)
        END)
$$;

-- BB2: the cash order and closure checks use the effective account (changed in place).
DO $$
DECLARE
    v_def text;
    v_old text;
    v_new text;
BEGIN
    v_def := pg_get_functiondef('savings.guard_cash_order()'::regprocedure);
    v_old := 'OR NEW.gl_bank <> s.gl_bank THEN';
    v_new := 'OR NEW.gl_bank IS DISTINCT FROM savings.bank_account_for(NEW.tenant_id, NEW.branch_code, ''CASH_ORDER'') THEN';
    IF position(v_old IN v_def) = 0 THEN
        RAISE EXCEPTION 'V71: savings.guard_cash_order changed shape';
    END IF;
    EXECUTE replace(v_def, v_old, v_new);

    v_def := pg_get_functiondef('savings.guard_account_closure()'::regprocedure);
    v_old := 'IF NEW.payout_method = ''BANK'' AND (st.gl_bank IS NULL OR NEW.gl_bank IS DISTINCT FROM st.gl_bank) THEN';
    v_new := 'IF NEW.payout_method = ''BANK'' AND (savings.bank_account_for(NEW.tenant_id, a.branch_code, ''CLOSURE'') IS NULL'
          || ' OR NEW.gl_bank IS DISTINCT FROM savings.bank_account_for(NEW.tenant_id, a.branch_code, ''CLOSURE'')) THEN';
    IF position(v_old IN v_def) = 0 THEN
        RAISE EXCEPTION 'V71: savings.guard_account_closure changed shape';
    END IF;
    EXECUTE replace(v_def, v_old, v_new);
END $$;

ALTER TABLE savings.branch_bank_account ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.branch_bank_account FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.branch_bank_account
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE savings.branch_bank_account_change ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.branch_bank_account_change FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.branch_bank_account_change
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.branch_bank_account TO mfi_app;
GRANT SELECT ON savings.branch_bank_account_change TO mfi_app;
