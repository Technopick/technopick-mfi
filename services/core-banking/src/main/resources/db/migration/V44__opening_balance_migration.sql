-- =============================================================================
-- V44: bringing members, savings and share balances across from a previous system (ADR-0048).
--
-- Input (loaded by infrastructure/scripts/bash/mfi-migrate-balances.sh into this session's temporary
-- tables; personal data is never kept outside the real tables): members, savings accounts with their
-- balances, share holdings, and the old system's trial balance at the cut-over date, plus a manifest
-- naming the tenant, cut-over date, opening balance clearing account, preparer and reviewer.
--
--   migration.prepare()                       creates the session's staging tables
--   migration.validate(manifest)              every problem at once (ERROR rows stop it)
--   migration.apply(manifest, sha, operator, dry_run)
--
-- Every opening amount is its own two-line entry against the clearing account, so the clearing account
-- ends at zero only if the files agree with each other; apply then proves that the ledger equals the old
-- trial balance account by account and branch by branch. Only a tenant with no members and no postings
-- can be migrated, once. Running loans, fixed deposits, till cash and other balances kept by their own
-- records are refused here (loans: next increment).
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Shares: an opening holding (OPENING), posted against the migration's clearing account
-- ---------------------------------------------------------------------------
ALTER TABLE shares.share_transaction DROP CONSTRAINT share_transaction_kind_check;
ALTER TABLE shares.share_transaction ADD CONSTRAINT share_transaction_kind_check
    CHECK (kind IN ('PURCHASE', 'TRANSFER_IN', 'TRANSFER_OUT', 'OPENING'));
DO $$
DECLARE c record;
BEGIN
    -- the two checks tying kinds to their references are recreated to allow OPENING (entry, no source, no transfer)
    FOR c IN SELECT conname FROM pg_constraint WHERE conrelid = 'shares.share_transaction'::regclass AND contype = 'c'
               AND (pg_get_constraintdef(oid) LIKE '%source_account_id IS NOT NULL%' OR pg_get_constraintdef(oid) LIKE '%transfer_id IS NULL%')
    LOOP
        EXECUTE format('ALTER TABLE shares.share_transaction DROP CONSTRAINT %I', c.conname);
    END LOOP;
END $$;
ALTER TABLE shares.share_transaction ADD CONSTRAINT share_transaction_references CHECK (
       (kind = 'PURCHASE' AND entry_id IS NOT NULL AND source_account_id IS NOT NULL AND transfer_id IS NULL)
    OR (kind = 'OPENING' AND entry_id IS NOT NULL AND source_account_id IS NULL AND transfer_id IS NULL)
    OR (kind IN ('TRANSFER_IN', 'TRANSFER_OUT') AND entry_id IS NULL AND source_account_id IS NULL AND transfer_id IS NOT NULL));

CREATE OR REPLACE FUNCTION shares.guard_share_transaction() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    s shares.share_settings%ROWTYPE;
    t shares.share_transfer%ROWTYPE;
    v_today date;
    v_owner uuid;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'SHARE_IMMUTABLE: the share register never changes' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO s FROM shares.share_settings WHERE tenant_id = NEW.tenant_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'SHARE_SETTINGS_MISSING: share capital is not set up' USING ERRCODE = 'P0001';
    END IF;
    IF mod(NEW.amount, s.par_value) <> 0 THEN
        RAISE EXCEPTION 'SHARE_NOT_WHOLE: % is not a whole number of shares of %', NEW.amount, s.par_value USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF NEW.business_date <> v_today THEN
        RAISE EXCEPTION 'SHARE_DATE: share transactions are dated the business date %', v_today USING ERRCODE = 'P0001';
    END IF;
    IF NEW.kind = 'PURCHASE' THEN
        IF (SELECT status FROM customer.customer WHERE tenant_id = NEW.tenant_id AND customer_id = NEW.customer_id) <> 'ACTIVE' THEN
            RAISE EXCEPTION 'SHARE_MEMBER_INACTIVE: only active members buy shares' USING ERRCODE = 'P0001';
        END IF;
        SELECT customer_id INTO v_owner FROM savings.deposit_account
         WHERE tenant_id = NEW.tenant_id AND account_id = NEW.source_account_id;
        IF v_owner IS DISTINCT FROM NEW.customer_id THEN
            RAISE EXCEPTION 'SHARE_ACCOUNT_NOT_OWN: shares are paid from the member''s own savings account' USING ERRCODE = 'P0001';
        END IF;
    ELSIF NEW.kind = 'OPENING' THEN
        IF NOT EXISTS (SELECT 1 FROM migration.clearing m WHERE m.tenant_id = NEW.tenant_id) THEN
            RAISE EXCEPTION 'SHARE_OPENING_OUTSIDE_MIGRATION: opening holdings come only from a balance migration' USING ERRCODE = 'P0001';
        END IF;
        IF EXISTS (SELECT 1 FROM shares.share_transaction x WHERE x.tenant_id = NEW.tenant_id AND x.customer_id = NEW.customer_id
                     AND x.kind = 'OPENING') THEN
            RAISE EXCEPTION 'SHARE_OPENING_TWICE: a member has one opening holding' USING ERRCODE = 'P0001';
        END IF;
    ELSE
        SELECT * INTO t FROM shares.share_transfer WHERE tenant_id = NEW.tenant_id AND transfer_id = NEW.transfer_id;
        IF t.status <> 'APPROVED' OR t.amount <> NEW.amount OR t.business_date <> NEW.business_date
           OR (NEW.kind = 'TRANSFER_OUT' AND NEW.customer_id <> t.from_customer_id)
           OR (NEW.kind = 'TRANSFER_IN' AND NEW.customer_id <> t.to_customer_id) THEN
            RAISE EXCEPTION 'SHARE_TRANSFER_MISMATCH: register rows must follow the approved transfer' USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION shares.check_share_transaction() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    s shares.share_settings%ROWTYPE;
    v_holding numeric;
    v_control varchar;
    v_branch varchar;
    v_capital numeric;
    v_debit numeric;
    v_other int;
BEGIN
    SELECT * INTO s FROM shares.share_settings WHERE tenant_id = NEW.tenant_id;
    v_holding := shares.holding(NEW.tenant_id, NEW.customer_id, NULL);
    IF v_holding < 0 THEN
        RAISE EXCEPTION 'SHARE_NEGATIVE: the member would hold % in shares', v_holding USING ERRCODE = 'P0001';
    END IF;
    IF NEW.kind = 'TRANSFER_OUT' AND v_holding < s.minimum_holding THEN
        RAISE EXCEPTION 'SHARE_BELOW_MINIMUM: the seller would keep % in shares, below the minimum %', v_holding, s.minimum_holding
            USING ERRCODE = 'P0001';
    END IF;
    IF NEW.kind = 'PURCHASE' THEN
        SELECT gl_control_account, branch_code INTO v_control, v_branch FROM savings.deposit_account
         WHERE tenant_id = NEW.tenant_id AND account_id = NEW.source_account_id;
        SELECT COALESCE(sum(CASE WHEN account_code = s.gl_share_capital AND branch_code = v_branch
                                 THEN CASE side WHEN 'C' THEN amount ELSE -amount END END), 0),
               COALESCE(sum(CASE WHEN account_code = v_control AND subledger_account_id = NEW.source_account_id
                                 THEN CASE side WHEN 'D' THEN amount ELSE -amount END END), 0),
               count(*) FILTER (WHERE account_code NOT IN (s.gl_share_capital, v_control))
          INTO v_capital, v_debit, v_other
          FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
        IF v_capital <> NEW.amount OR v_debit <> NEW.amount OR v_other > 0 THEN
            RAISE EXCEPTION 'SHARE_POSTING_MISMATCH: purchase of % but entry moves share capital % and the account %',
                NEW.amount, v_capital, v_debit USING ERRCODE = 'P0001';
        END IF;
    ELSIF NEW.kind = 'OPENING' THEN
        -- exactly: share capital credited by the amount, the migration clearing account debited by it, nothing else
        SELECT COALESCE(sum(CASE WHEN account_code = s.gl_share_capital THEN CASE side WHEN 'C' THEN amount ELSE -amount END END), 0),
               COALESCE(sum(CASE WHEN account_code IN (SELECT m.account_code FROM migration.clearing m WHERE m.tenant_id = NEW.tenant_id)
                                 THEN CASE side WHEN 'D' THEN amount ELSE -amount END END), 0),
               count(*) FILTER (WHERE account_code <> s.gl_share_capital
                                  AND account_code NOT IN (SELECT m.account_code FROM migration.clearing m WHERE m.tenant_id = NEW.tenant_id))
          INTO v_capital, v_debit, v_other
          FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
        IF v_capital <> NEW.amount OR v_debit <> NEW.amount OR v_other > 0 THEN
            RAISE EXCEPTION 'SHARE_POSTING_MISMATCH: opening holding of % but entry moves share capital % and clearing %',
                NEW.amount, v_capital, v_debit USING ERRCODE = 'P0001';
        END IF;
    ELSIF (SELECT count(*) FROM shares.share_transaction WHERE tenant_id = NEW.tenant_id AND transfer_id = NEW.transfer_id) <> 2 THEN
        RAISE EXCEPTION 'SHARE_TRANSFER_MISMATCH: a transfer writes one TRANSFER_OUT and one TRANSFER_IN' USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION shares.check_share_capital_line() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM shares.share_settings WHERE tenant_id = NEW.tenant_id AND gl_share_capital = NEW.account_code)
       AND NOT EXISTS (SELECT 1 FROM shares.share_transaction WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id
                                                               AND kind IN ('PURCHASE', 'OPENING')) THEN
        RAISE EXCEPTION 'SHARE_DIRECT_POSTING: % is share capital; only share purchases and opening holdings post to it', NEW.account_code
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;

-- ---------------------------------------------------------------------------
-- The migration's own tables
-- ---------------------------------------------------------------------------
CREATE SCHEMA migration;
GRANT USAGE ON SCHEMA migration TO mfi_app;

-- The opening balance clearing account of a tenant: only migration entries post to it, and it ends at zero.
CREATE TABLE migration.clearing (
    tenant_id    uuid        PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    account_code varchar(40) NOT NULL,
    FOREIGN KEY (tenant_id, account_code) REFERENCES ledger.gl_account (tenant_id, account_code)
);

-- What each member and account was called before, so staff and members can find them.
CREATE TABLE migration.member_map (
    tenant_id       uuid        NOT NULL REFERENCES tenancy.tenant (tenant_id),
    legacy_number   varchar(40) NOT NULL,
    customer_id     uuid        NOT NULL,
    customer_number varchar(16) NOT NULL,
    PRIMARY KEY (tenant_id, legacy_number),
    UNIQUE (tenant_id, customer_id)
);
CREATE TABLE migration.account_map (
    tenant_id      uuid        NOT NULL REFERENCES tenancy.tenant (tenant_id),
    legacy_account varchar(40) NOT NULL,
    account_id     uuid        NOT NULL,
    account_number varchar(16) NOT NULL,
    PRIMARY KEY (tenant_id, legacy_account),
    UNIQUE (tenant_id, account_id)
);

CREATE TABLE migration.run (
    run_id        uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id     uuid         NOT NULL UNIQUE REFERENCES tenancy.tenant (tenant_id),
    files_sha256  char(64)     NOT NULL CHECK (files_sha256 ~ '^[0-9a-f]{64}$'),
    source_system varchar(120) NOT NULL,
    cutover_date  date         NOT NULL,
    prepared_by   varchar(120) NOT NULL,
    reviewed_by   varchar(120) NOT NULL,
    applied_by    varchar(120) NOT NULL,
    applied_at    timestamptz  NOT NULL DEFAULT clock_timestamp(),
    summary       jsonb        NOT NULL,
    CHECK (prepared_by <> reviewed_by)
);

CREATE FUNCTION migration.guard_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'MIGRATION_IMMUTABLE: migration records are kept as evidence' USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER clearing_immutable BEFORE UPDATE OR DELETE ON migration.clearing FOR EACH ROW EXECUTE FUNCTION migration.guard_immutable();
CREATE TRIGGER member_map_immutable BEFORE UPDATE OR DELETE ON migration.member_map FOR EACH ROW EXECUTE FUNCTION migration.guard_immutable();
CREATE TRIGGER account_map_immutable BEFORE UPDATE OR DELETE ON migration.account_map FOR EACH ROW EXECUTE FUNCTION migration.guard_immutable();
CREATE TRIGGER run_immutable BEFORE UPDATE OR DELETE ON migration.run FOR EACH ROW EXECUTE FUNCTION migration.guard_immutable();

ALTER TABLE migration.clearing ENABLE ROW LEVEL SECURITY;
ALTER TABLE migration.clearing FORCE ROW LEVEL SECURITY;
ALTER TABLE migration.member_map ENABLE ROW LEVEL SECURITY;
ALTER TABLE migration.member_map FORCE ROW LEVEL SECURITY;
ALTER TABLE migration.account_map ENABLE ROW LEVEL SECURITY;
ALTER TABLE migration.account_map FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON migration.clearing USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON migration.member_map USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON migration.account_map USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT ON migration.clearing, migration.member_map, migration.account_map TO mfi_app;

-- Only migration entries post to a clearing account (checked when the entry is complete).
CREATE FUNCTION migration.check_clearing_line() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM migration.clearing m WHERE m.tenant_id = NEW.tenant_id AND m.account_code = NEW.account_code)
       AND NOT EXISTS (SELECT 1 FROM ledger.journal_entry e WHERE e.tenant_id = NEW.tenant_id AND e.entry_id = NEW.entry_id
                         AND e.source = 'MIGRATION' AND e.idempotency_key LIKE 'migration:%') THEN
        RAISE EXCEPTION 'MIGRATION_CLEARING_DIRECT_POSTING: % is the opening balance clearing account; only the balance migration posts to it',
            NEW.account_code USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER journal_line_migration_clearing AFTER INSERT ON ledger.journal_line
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION migration.check_clearing_line();

-- The clearing account joins the control accounts (manual journals refuse them).
DO $$
DECLARE v text := pg_get_functiondef('ledger.is_control_account(uuid, character varying)'::regprocedure);
BEGIN
    v := replace(v, 'WHERE tenant_id = p_tenant AND recovery_clearing = p_code)',
                 'WHERE tenant_id = p_tenant AND recovery_clearing = p_code)
        OR EXISTS (SELECT 1 FROM migration.clearing WHERE tenant_id = p_tenant AND account_code = p_code)');
    IF position('migration.clearing' IN v) = 0 THEN
        RAISE EXCEPTION 'V44: could not extend ledger.is_control_account';
    END IF;
    EXECUTE v;
END $$;

-- ---------------------------------------------------------------------------
-- Staging (this session only)
-- ---------------------------------------------------------------------------
CREATE FUNCTION migration.prepare() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    DROP TABLE IF EXISTS pg_temp.mig_member, pg_temp.mig_savings, pg_temp.mig_share, pg_temp.mig_tb;
    CREATE TEMP TABLE mig_member (line_no int GENERATED ALWAYS AS IDENTITY, legacy_number text, first_name text, middle_name text,
        last_name text, date_of_birth text, id_type text, id_number text, kra_pin text, phone text, email text, branch text,
        joined_on text, kyc_verified text);
    CREATE TEMP TABLE mig_savings (line_no int GENERATED ALWAYS AS IDENTITY, legacy_account text, legacy_member text, product text,
        branch text, balance text, opened_on text, status text);
    CREATE TEMP TABLE mig_share (line_no int GENERATED ALWAYS AS IDENTITY, legacy_member text, amount text);
    CREATE TEMP TABLE mig_tb (line_no int GENERATED ALWAYS AS IDENTITY, account_code text, branch text, debit text, credit text);
END $$;

-- An amount with at most two decimals (no thousands separators), or NULL.
CREATE FUNCTION migration.amount(v text) RETURNS numeric LANGUAGE sql IMMUTABLE
AS $$ SELECT CASE WHEN btrim(v) ~ '^-?[0-9]{1,15}(\.[0-9]{1,2})?$' THEN btrim(v)::numeric END $$;
-- A date in YYYY-MM-DD, or NULL.
CREATE FUNCTION migration.day(v text) RETURNS date LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF btrim(v) !~ '^\d{4}-\d{2}-\d{2}$' THEN RETURN NULL; END IF;
    RETURN btrim(v)::date;
EXCEPTION WHEN others THEN RETURN NULL;
END $$;
-- A Kenyan mobile number as 2547XXXXXXXX / 2541XXXXXXXX (from 07..., 01..., +254..., 254...), or NULL.
CREATE FUNCTION migration.phone(v text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p ~ '^254[17][0-9]{8}$' THEN p END
      FROM (SELECT CASE WHEN s ~ '^0[17][0-9]{8}$' THEN '254' || substr(s, 2) WHEN s ~ '^\+254' THEN substr(s, 2) ELSE s END AS p
              FROM (SELECT regexp_replace(coalesce(v, ''), '[\s-]', '', 'g') AS s) a) b
$$;

-- ---------------------------------------------------------------------------
-- validate
-- ---------------------------------------------------------------------------
CREATE FUNCTION migration.validate(m jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE plpgsql VOLATILE
AS $$
DECLARE
    v_tid uuid;
    v_today date;
    v_cut date;
    v_ccy char(3);
    v_shares shares.share_settings%ROWTYPE;
    v_prev text := current_setting('app.tenant_id', true);
BEGIN
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_problems (severity text, item text, message text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_problems;
    -- manifest
    INSERT INTO pg_temp.mig_problems
    SELECT 'ERROR', x.i, x.msg FROM (
        SELECT 'manifest.format' i, 'format must be "technopick-migration/v1"' msg WHERE m->>'format' IS DISTINCT FROM 'technopick-migration/v1'
        UNION ALL SELECT 'manifest.prepared_by', 'prepared_by is required' WHERE coalesce(btrim(m->>'prepared_by'), '') = ''
        UNION ALL SELECT 'manifest.reviewed_by', 'reviewed_by (a second person who checked the files) is required'
         WHERE coalesce(btrim(m->>'reviewed_by'), '') = ''
        UNION ALL SELECT 'manifest.source_system', 'source_system (the system the files come from) is required'
         WHERE coalesce(btrim(m->>'source_system'), '') = ''
        UNION ALL SELECT 'manifest.consent_version', 'consent_version (the consent members gave in the previous system) is required'
         WHERE coalesce(btrim(m->>'consent_version'), '') = ''
        UNION ALL SELECT 'manifest.cutover_date', 'cutover_date must be a date (YYYY-MM-DD): the balances are as at the end of it'
         WHERE migration.day(m->>'cutover_date') IS NULL
        UNION ALL SELECT 'manifest.tenant_code', 'tenant ' || coalesce(m->>'tenant_code', '(missing)') || ' does not exist; onboard it first'
         WHERE NOT EXISTS (SELECT 1 FROM tenancy.tenant t WHERE t.code = m->>'tenant_code')) x;
    IF EXISTS (SELECT 1 FROM pg_temp.mig_problems) THEN
        RETURN QUERY SELECT * FROM pg_temp.mig_problems ORDER BY 2, 3;
        RETURN;
    END IF;
    -- reported with the file checks, not instead of them
    INSERT INTO pg_temp.mig_problems
    SELECT 'ERROR', 'manifest.reviewed_by', 'the reviewer must be a different person from the preparer'
     WHERE lower(btrim(m->>'prepared_by')) = lower(btrim(m->>'reviewed_by'));

    SELECT t.tenant_id, t.base_currency INTO v_tid, v_ccy FROM tenancy.tenant t WHERE t.code = m->>'tenant_code';
    PERFORM set_config('app.tenant_id', v_tid::text, true);
    SELECT b.current_date_ INTO v_today FROM tenancy.business_date b WHERE b.tenant_id = v_tid;
    SELECT * INTO v_shares FROM shares.share_settings s WHERE s.tenant_id = v_tid;
    v_cut := migration.day(m->>'cutover_date');

    -- normalised rows
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_m (line_no int, legacy text, first_name text, middle_name text, last_name text, dob date,
        id_type text, id_number text, kra_pin text, phone text, email text, branch text, joined date, verified boolean, raw_phone text,
        raw_dob text, raw_joined text, raw_verified text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_m;
    INSERT INTO pg_temp.mig_m
    SELECT line_no, btrim(legacy_number), btrim(first_name), nullif(btrim(middle_name), ''), btrim(last_name), migration.day(date_of_birth),
           upper(btrim(id_type)), upper(btrim(id_number)), nullif(upper(btrim(kra_pin)), ''), migration.phone(phone),
           nullif(lower(btrim(email)), ''), upper(btrim(branch)), migration.day(joined_on),
           CASE upper(btrim(kyc_verified)) WHEN 'Y' THEN true WHEN 'N' THEN false END, phone, date_of_birth, joined_on, kyc_verified
      FROM pg_temp.mig_member;
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_s (line_no int, legacy text, member text, product text, branch text, balance numeric,
        opened date, status text, raw_balance text, raw_opened text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_s;
    INSERT INTO pg_temp.mig_s
    SELECT line_no, btrim(legacy_account), btrim(legacy_member), upper(btrim(product)), upper(btrim(branch)), migration.amount(balance),
           migration.day(opened_on), upper(coalesce(nullif(btrim(status), ''), 'ACTIVE')), balance, opened_on
      FROM pg_temp.mig_savings;
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_h (line_no int, member text, amount numeric, raw text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_h;
    INSERT INTO pg_temp.mig_h SELECT line_no, btrim(legacy_member), migration.amount(amount), amount FROM pg_temp.mig_share;
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_t (line_no int, account text, branch text, net numeric, ok boolean) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_t;
    INSERT INTO pg_temp.mig_t
    SELECT line_no, btrim(account_code), upper(btrim(branch)),
           coalesce(migration.amount(nullif(btrim(debit), '')), 0) - coalesce(migration.amount(nullif(btrim(credit), '')), 0),
           (nullif(btrim(debit), '') IS NULL OR migration.amount(debit) >= 0) AND (nullif(btrim(credit), '') IS NULL OR migration.amount(credit) >= 0)
      FROM pg_temp.mig_tb;

    RETURN QUERY
    SELECT * FROM pg_temp.mig_problems
    -- the tenant must be fresh and ready
    UNION ALL SELECT 'ERROR', 'tenant', 'tenant ' || (m->>'tenant_code') || ' already has members; a balance migration is done once, before trading'
     WHERE EXISTS (SELECT 1 FROM customer.customer c WHERE c.tenant_id = v_tid)
    UNION ALL SELECT 'ERROR', 'tenant', 'tenant ' || (m->>'tenant_code') || ' already has postings; a balance migration is done once, before trading'
     WHERE EXISTS (SELECT 1 FROM ledger.journal_entry e WHERE e.tenant_id = v_tid)
    UNION ALL SELECT 'ERROR', 'tenant', 'tenant ' || (m->>'tenant_code') || ' has already been migrated'
     WHERE EXISTS (SELECT 1 FROM migration.run r WHERE r.tenant_id = v_tid)
    UNION ALL SELECT 'ERROR', 'manifest.cutover_date', 'the cut-over date ' || v_cut || ' must be before the business date ' || v_today
     WHERE v_cut >= v_today
    UNION ALL SELECT 'WARNING', 'manifest.cutover_date', 'the cut-over date ' || v_cut || ' is not the day before the business date ' || v_today
           || '; anything between them in the old system is not here'
     WHERE v_cut < v_today - 1
    UNION ALL SELECT 'ERROR', 'manifest.clearing_account', 'clearing_account ' || coalesce(m->>'clearing_account', '(missing)')
           || ' must be an EQUITY account of the tenant'
     WHERE NOT EXISTS (SELECT 1 FROM ledger.gl_account g WHERE g.tenant_id = v_tid AND g.account_code = m->>'clearing_account'
                         AND g.account_class = 'EQUITY')
    UNION ALL SELECT 'ERROR', 'manifest.clearing_account', 'clearing_account ' || (m->>'clearing_account')
           || ' already has another use; it needs an account of its own'
     WHERE ledger.is_control_account(v_tid, m->>'clearing_account')
    UNION ALL SELECT 'ERROR', 'shares', 'share balances need share capital set up first (finance, Member shares page)'
     WHERE EXISTS (SELECT 1 FROM pg_temp.mig_h) AND v_shares.tenant_id IS NULL
    UNION ALL SELECT 'ERROR', 'files', 'no members in members.csv' WHERE NOT EXISTS (SELECT 1 FROM pg_temp.mig_m)

    -- members
    UNION ALL SELECT 'ERROR', 'members.csv line ' || (x.line_no + 1), c.msg
      FROM pg_temp.mig_m x
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN coalesce(x.legacy, '') !~ '^[A-Za-z0-9/._-]{1,40}$' THEN 'legacy_number: 1-40 letters, digits, / . _ -' END),
        (CASE WHEN coalesce(x.first_name, '') = '' OR coalesce(x.last_name, '') = '' THEN 'first_name and last_name are required' END),
        (CASE WHEN x.dob IS NULL THEN 'date_of_birth ' || coalesce(x.raw_dob, '(empty)') || ' is not a date (YYYY-MM-DD)' END),
        (CASE WHEN x.dob > (v_today - interval '18 years')::date THEN 'under 18 on ' || v_today || '; members must be adults' END),
        (CASE WHEN coalesce(x.id_type, '') NOT IN ('NATIONAL_ID', 'PASSPORT', 'ALIEN_ID') THEN 'id_type: NATIONAL_ID, PASSPORT or ALIEN_ID' END),
        (CASE WHEN (x.id_type = 'NATIONAL_ID' AND coalesce(x.id_number, '') !~ '^[0-9]{6,9}$')
                OR (x.id_type = 'PASSPORT' AND coalesce(x.id_number, '') !~ '^[A-Z0-9]{6,12}$')
                OR (x.id_type = 'ALIEN_ID' AND coalesce(x.id_number, '') !~ '^[0-9]{6,10}$') THEN 'id_number does not fit its id_type' END),
        (CASE WHEN x.kra_pin IS NOT NULL AND x.kra_pin !~ '^[AP][0-9]{9}[A-Z]$' THEN 'kra_pin is not a KRA PIN' END),
        (CASE WHEN x.phone IS NULL THEN 'phone ' || coalesce(x.raw_phone, '(empty)') || ' is not a Kenyan mobile number' END),
        (CASE WHEN x.email IS NOT NULL AND x.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN 'email is not an e-mail address' END),
        (CASE WHEN NOT EXISTS (SELECT 1 FROM tenancy.branch b WHERE b.tenant_id = v_tid AND b.branch_code = x.branch)
              THEN 'branch ' || coalesce(x.branch, '(empty)') || ' is not a branch of the tenant' END),
        (CASE WHEN x.joined IS NULL OR x.joined > v_cut THEN 'joined_on must be a date on or before the cut-over date' END),
        (CASE WHEN x.verified IS NULL THEN 'kyc_verified must be Y or N' END)) c(msg)
     WHERE c.msg IS NOT NULL
    UNION ALL SELECT 'ERROR', 'members.csv', 'legacy_number ' || x.legacy || ' appears ' || count(*) || ' times'
      FROM pg_temp.mig_m x GROUP BY x.legacy HAVING count(*) > 1
    UNION ALL SELECT 'ERROR', 'members.csv', x.id_type || ' ' || x.id_number || ' belongs to ' || count(*) || ' members (lines '
           || string_agg((x.line_no + 1)::text, ', ' ORDER BY x.line_no) || ')'
      FROM pg_temp.mig_m x WHERE x.id_number IS NOT NULL GROUP BY x.id_type, x.id_number HAVING count(*) > 1
    UNION ALL SELECT 'WARNING', 'members.csv', 'phone ' || x.phone || ' is shared by ' || count(*) || ' members (lines '
           || string_agg((x.line_no + 1)::text, ', ' ORDER BY x.line_no) || '); USSD and SMS need each member''s own number'
      FROM pg_temp.mig_m x WHERE x.phone IS NOT NULL GROUP BY x.phone HAVING count(*) > 1
    UNION ALL SELECT 'WARNING', 'members.csv', count(*) || ' member(s) not KYC-verified will be created PENDING_VERIFICATION and verified in the app'
      FROM pg_temp.mig_m x WHERE x.verified IS FALSE HAVING count(*) > 0
    UNION ALL SELECT 'WARNING', 'members.csv', count(*) || ' member(s) have no savings account and no shares'
      FROM pg_temp.mig_m x WHERE NOT EXISTS (SELECT 1 FROM pg_temp.mig_s s WHERE s.member = x.legacy)
       AND NOT EXISTS (SELECT 1 FROM pg_temp.mig_h h WHERE h.member = x.legacy) HAVING count(*) > 0

    -- savings
    UNION ALL SELECT 'ERROR', 'savings.csv line ' || (x.line_no + 1), c.msg
      FROM (SELECT s.*, p.product_code AS p_code, p.overdraft_allowed, p.currency AS p_ccy, mm.verified AS m_verified, mm.legacy AS m_legacy
              FROM pg_temp.mig_s s
              LEFT JOIN savings.deposit_product p ON p.tenant_id = v_tid AND p.product_code = s.product
              LEFT JOIN pg_temp.mig_m mm ON mm.legacy = s.member) x
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN coalesce(x.legacy, '') !~ '^[A-Za-z0-9/._-]{1,40}$' THEN 'legacy_account: 1-40 letters, digits, / . _ -' END),
        (CASE WHEN x.m_legacy IS NULL THEN 'member ' || coalesce(x.member, '(empty)') || ' is not in members.csv' END),
        (CASE WHEN x.m_legacy IS NOT NULL AND x.m_verified IS FALSE THEN 'member ' || x.member
              || ' is not KYC-verified; accounts need a verified member (verify in the old system first, or bring the member without accounts)' END),
        (CASE WHEN x.p_code IS NULL THEN 'product ' || coalesce(x.product, '(empty)') || ' is not a savings product of the tenant' END),
        (CASE WHEN NOT EXISTS (SELECT 1 FROM tenancy.branch b WHERE b.tenant_id = v_tid AND b.branch_code = x.branch)
              THEN 'branch ' || coalesce(x.branch, '(empty)') || ' is not a branch of the tenant' END),
        (CASE WHEN x.balance IS NULL THEN 'balance ' || coalesce(x.raw_balance, '(empty)') || ' is not an amount (digits, at most 2 decimals, no commas)' END),
        (CASE WHEN x.balance < 0 AND x.p_code IS NOT NULL AND NOT x.overdraft_allowed THEN 'negative balance on a product without overdraft' END),
        (CASE WHEN x.opened IS NULL OR x.opened > v_cut THEN 'opened_on must be a date on or before the cut-over date' END),
        (CASE WHEN x.status NOT IN ('ACTIVE', 'DORMANT') THEN 'status: ACTIVE or DORMANT (bring closed accounts only if they hold money, as DORMANT)' END)) c(msg)
     WHERE c.msg IS NOT NULL
    UNION ALL SELECT 'ERROR', 'savings.csv', 'legacy_account ' || x.legacy || ' appears ' || count(*) || ' times'
      FROM pg_temp.mig_s x GROUP BY x.legacy HAVING count(*) > 1

    -- shares
    UNION ALL SELECT 'ERROR', 'shares.csv line ' || (x.line_no + 1), c.msg
      FROM (SELECT h.*, mm.legacy AS m_legacy FROM pg_temp.mig_h h LEFT JOIN pg_temp.mig_m mm ON mm.legacy = h.member) x
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN x.m_legacy IS NULL THEN 'member ' || coalesce(x.member, '(empty)') || ' is not in members.csv' END),
        (CASE WHEN x.amount IS NULL OR x.amount <= 0 THEN 'amount ' || coalesce(x.raw, '(empty)') || ' must be an amount above 0' END),
        (CASE WHEN x.amount > 0 AND v_shares.tenant_id IS NOT NULL AND mod(x.amount, v_shares.par_value) <> 0
              THEN 'amount ' || x.amount || ' is not a whole number of shares of ' || v_shares.par_value END)) c(msg)
     WHERE c.msg IS NOT NULL
    UNION ALL SELECT 'ERROR', 'shares.csv', 'member ' || x.member || ' appears ' || count(*) || ' times'
      FROM pg_temp.mig_h x GROUP BY x.member HAVING count(*) > 1
    UNION ALL SELECT 'WARNING', 'shares.csv', count(*) || ' member(s) hold less than the minimum of ' || v_shares.minimum_holding
      FROM pg_temp.mig_h x WHERE v_shares.tenant_id IS NOT NULL AND x.amount < v_shares.minimum_holding HAVING count(*) > 0

    -- trial balance
    UNION ALL SELECT 'ERROR', 'trial_balance.csv line ' || (x.line_no + 1), c.msg
      FROM (SELECT t.*, g.account_code AS g_code, g.currency AS g_ccy FROM pg_temp.mig_t t
              LEFT JOIN ledger.gl_account g ON g.tenant_id = v_tid AND g.account_code = t.account) x
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN x.g_code IS NULL THEN 'account ' || coalesce(x.account, '(empty)') || ' is not in the tenant''s chart of accounts' END),
        (CASE WHEN NOT EXISTS (SELECT 1 FROM tenancy.branch b WHERE b.tenant_id = v_tid AND b.branch_code = x.branch)
              THEN 'branch ' || coalesce(x.branch, '(empty)') || ' is not a branch of the tenant' END),
        (CASE WHEN x.net IS NULL OR NOT x.ok THEN 'debit and credit must be amounts of 0 or more (at most 2 decimals, no commas)' END),
        (CASE WHEN x.account = m->>'clearing_account' THEN 'the clearing account must not appear in the trial balance' END)) c(msg)
     WHERE c.msg IS NOT NULL
    UNION ALL SELECT 'ERROR', 'trial_balance.csv', 'account ' || x.account || ' branch ' || x.branch || ' appears ' || count(*) || ' times'
      FROM pg_temp.mig_t x GROUP BY x.account, x.branch HAVING count(*) > 1
    UNION ALL SELECT 'ERROR', 'trial_balance.csv', 'debits and credits differ by ' || sum(x.net) || '; the old trial balance must balance'
      FROM pg_temp.mig_t x HAVING sum(x.net) <> 0
    UNION ALL SELECT 'ERROR', 'trial_balance.csv', 'branch ' || x.branch || ' is out by ' || sum(x.net) || '; every branch''s books must balance'
           || ' here, so record the balances between branches (an inter-branch account) in the trial balance'
      FROM pg_temp.mig_t x WHERE x.net IS NOT NULL GROUP BY x.branch HAVING sum(x.net) <> 0
    -- balances kept by their own records must come from those records, not the trial balance
    UNION ALL SELECT 'ERROR', 'trial_balance.csv', 'account ' || x.account || ' (' || x.branch || ') holds ' || x.net || ': '
           || CASE
                WHEN EXISTS (SELECT 1 FROM savings.till t WHERE t.tenant_id = v_tid AND t.gl_cash = x.account)
                    THEN 'till cash; count the tills into the vault (branch cash) before cut-over'
                WHEN EXISTS (SELECT 1 FROM lending.loan_product_version v WHERE v.tenant_id = v_tid
                               AND x.account IN (v.gl_principal, v.gl_interest_receivable, v.gl_penalty_receivable, v.gl_overpayment))
                    THEN 'a loan account; running loans are migrated with their schedules (next increment), so this file set cannot hold loans yet'
                WHEN EXISTS (SELECT 1 FROM savings.deposit_product p WHERE p.tenant_id = v_tid AND p.gl_interest_payable = x.account)
                    THEN 'savings interest payable; credit the interest to members in the old system up to the cut-over date'
                WHEN EXISTS (SELECT 1 FROM payments.mpesa_paybill p WHERE p.tenant_id = v_tid AND p.gl_suspense = x.account)
                    THEN 'unmatched M-Pesa receipts; clear the suspense in the old system before cut-over'
                ELSE 'an account kept by its own records (fixed deposits, refunds, provisions and the like); it cannot be opened from the trial balance'
              END
      FROM pg_temp.mig_t x
     WHERE x.net <> 0 AND ledger.is_control_account(v_tid, x.account)
       AND NOT EXISTS (SELECT 1 FROM savings.deposit_product p WHERE p.tenant_id = v_tid AND p.gl_control_account = x.account)
       AND x.account IS DISTINCT FROM v_shares.gl_share_capital
    UNION ALL SELECT 'ERROR', 'trial_balance.csv', 'account ' || x.account || ' (' || x.branch || ') holds ' || x.net
           || ': unmatched M-Pesa receipts; clear the suspense in the old system before cut-over'
      FROM pg_temp.mig_t x
     WHERE x.net <> 0 AND NOT ledger.is_control_account(v_tid, x.account)
       AND EXISTS (SELECT 1 FROM payments.mpesa_paybill p WHERE p.tenant_id = v_tid AND p.gl_suspense = x.account)
    -- the subledgers must equal the trial balance
    UNION ALL
    SELECT 'ERROR', 'savings.csv / trial_balance.csv', 'savings in ' || k.control || ' branch ' || k.branch || ': accounts total '
           || coalesce(k.accounts, 0) || ' but the trial balance shows ' || coalesce(k.tb, 0) || ' (difference ' || (coalesce(k.accounts, 0) - coalesce(k.tb, 0)) || ')'
      FROM (SELECT coalesce(a.control, b.control) AS control, coalesce(a.branch, b.branch) AS branch, a.total AS accounts, b.total AS tb
              FROM (SELECT p.gl_control_account AS control, s.branch, sum(s.balance) AS total
                      FROM pg_temp.mig_s s JOIN savings.deposit_product p ON p.tenant_id = v_tid AND p.product_code = s.product
                     WHERE s.balance IS NOT NULL GROUP BY 1, 2) a
              FULL JOIN (SELECT t.account AS control, t.branch, -sum(t.net) AS total FROM pg_temp.mig_t t
                          WHERE EXISTS (SELECT 1 FROM savings.deposit_product p WHERE p.tenant_id = v_tid AND p.gl_control_account = t.account)
                          GROUP BY 1, 2) b ON a.control = b.control AND a.branch = b.branch) k
     WHERE coalesce(k.accounts, 0) <> coalesce(k.tb, 0)
    UNION ALL
    SELECT 'ERROR', 'shares.csv / trial_balance.csv', 'share capital ' || v_shares.gl_share_capital || ' branch ' || k.branch
           || ': holdings of members of the branch total ' || coalesce(k.holdings, 0) || ' but the trial balance shows ' || coalesce(k.tb, 0)
      FROM (SELECT coalesce(a.branch, b.branch) AS branch, a.total AS holdings, b.total AS tb
              FROM (SELECT x.branch, sum(h.amount) AS total FROM pg_temp.mig_h h JOIN pg_temp.mig_m x ON x.legacy = h.member
                     WHERE h.amount IS NOT NULL GROUP BY 1) a
              FULL JOIN (SELECT t.branch, -sum(t.net) AS total FROM pg_temp.mig_t t WHERE t.account = v_shares.gl_share_capital GROUP BY 1) b
                ON a.branch = b.branch) k
     WHERE v_shares.tenant_id IS NOT NULL AND coalesce(k.holdings, 0) <> coalesce(k.tb, 0)
    UNION ALL
    SELECT 'WARNING', 'trial_balance.csv', 'M-Pesa clearing account ' || x.account || ' opens at ' || x.net
           || '; the first statement reconciliation will show it as a ledger-only amount until explained'
      FROM pg_temp.mig_t x WHERE x.net <> 0
       AND (EXISTS (SELECT 1 FROM payments.mpesa_paybill p WHERE p.tenant_id = v_tid AND p.gl_clearing = x.account)
            OR EXISTS (SELECT 1 FROM payments.mpesa_b2c_account p WHERE p.tenant_id = v_tid AND p.gl_clearing = x.account))
    ORDER BY 1, 2, 3;
    PERFORM set_config('app.tenant_id', coalesce(v_prev, ''), true);
END $$;

-- ---------------------------------------------------------------------------
-- apply
-- ---------------------------------------------------------------------------
CREATE FUNCTION migration.apply(m jsonb, p_sha256 text, p_applied_by text, p_dry_run boolean)
    RETURNS jsonb
    LANGUAGE plpgsql VOLATILE
AS $$
DECLARE
    v_errors text;
    v_warnings jsonb;
    v_tid uuid;
    v_today date;
    v_cut date;
    v_clear varchar;
    v_ccy char(3);
    v_prepared text := 'migration:' || btrim(m->>'prepared_by');
    v_reviewed text := 'migration:' || btrim(m->>'reviewed_by');
    v_shares shares.share_settings%ROWTYPE;
    v_prev text := current_setting('app.tenant_id', true);
    v_summary jsonb;
    v_note text;
    v_diff text;
BEGIN
    IF coalesce(btrim(p_applied_by), '') = '' THEN
        RAISE EXCEPTION 'MIGRATION_INVALID: applied_by (who runs it) is required' USING ERRCODE = 'P0001';
    END IF;
    IF NOT p_dry_run AND coalesce(p_sha256, '') !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'MIGRATION_INVALID: the SHA-256 of the reviewed files is required' USING ERRCODE = 'P0001';
    END IF;
    SELECT string_agg(v.item || ': ' || v.message, E'\n' ORDER BY v.item, v.message) FILTER (WHERE v.severity = 'ERROR'),
           coalesce(jsonb_agg(jsonb_build_object('item', v.item, 'message', v.message) ORDER BY v.item, v.message)
                    FILTER (WHERE v.severity = 'WARNING'), '[]')
      INTO v_errors, v_warnings
      FROM migration.validate(m) v;
    IF v_errors IS NOT NULL THEN
        RAISE EXCEPTION 'MIGRATION_INVALID: the files have errors:%', E'\n' || v_errors USING ERRCODE = 'P0001';
    END IF;

    SELECT t.tenant_id, t.base_currency INTO v_tid, v_ccy FROM tenancy.tenant t WHERE t.code = m->>'tenant_code';
    v_cut := migration.day(m->>'cutover_date');
    v_clear := m->>'clearing_account';
    v_note := 'Verified in ' || btrim(m->>'source_system') || '; migrated with the reviewed files (sha256 '
              || left(coalesce(p_sha256, 'dry-run'), 12) || ')';

    BEGIN  -- savepoint: a dry run always rolls back to here
        PERFORM set_config('app.tenant_id', v_tid::text, true);
        SELECT b.current_date_ INTO v_today FROM tenancy.business_date b WHERE b.tenant_id = v_tid;
        SELECT * INTO v_shares FROM shares.share_settings s WHERE s.tenant_id = v_tid;
        INSERT INTO migration.clearing (tenant_id, account_code) VALUES (v_tid, v_clear);

        -- members: created by the preparer, verified (when verified before) by the reviewer
        CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_new_member (legacy text PRIMARY KEY, customer_id uuid, customer_number text) ON COMMIT DROP;
        TRUNCATE pg_temp.mig_new_member;
        INSERT INTO pg_temp.mig_new_member
        SELECT x.legacy, gen_random_uuid(), customer.next_customer_number(extract(year FROM v_today)::int)
          FROM (SELECT * FROM pg_temp.mig_m ORDER BY line_no) x;
        INSERT INTO customer.customer (tenant_id, customer_id, customer_number, idempotency_key, first_name, middle_name, last_name,
               date_of_birth, id_type, id_number, kra_pin, msisdn, email, branch_code, consent_version, consent_at, created_by)
        SELECT v_tid, n.customer_id, n.customer_number, 'migration:' || x.legacy, x.first_name, x.middle_name, x.last_name, x.dob,
               x.id_type, x.id_number, x.kra_pin, x.phone, x.email, x.branch, btrim(m->>'consent_version'),
               (x.joined::timestamp AT TIME ZONE 'Africa/Nairobi'), v_prepared
          FROM pg_temp.mig_m x JOIN pg_temp.mig_new_member n ON n.legacy = x.legacy;
        UPDATE customer.customer c SET status = 'ACTIVE', verified_by = v_reviewed, verification_note = v_note
          FROM pg_temp.mig_m x JOIN pg_temp.mig_new_member n ON n.legacy = x.legacy
         WHERE c.tenant_id = v_tid AND c.customer_id = n.customer_id AND x.verified;
        INSERT INTO migration.member_map (tenant_id, legacy_number, customer_id, customer_number)
        SELECT v_tid, legacy, customer_id, customer_number FROM pg_temp.mig_new_member;

        -- savings accounts
        CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_new_account (legacy text PRIMARY KEY, account_id uuid, account_number text,
            control text, branch text, balance numeric) ON COMMIT DROP;
        TRUNCATE pg_temp.mig_new_account;
        INSERT INTO pg_temp.mig_new_account
        SELECT s.legacy, gen_random_uuid(), savings.next_account_number(), p.gl_control_account, s.branch, s.balance
          FROM (SELECT * FROM pg_temp.mig_s ORDER BY line_no) s
          JOIN savings.deposit_product p ON p.tenant_id = v_tid AND p.product_code = s.product;
        INSERT INTO savings.deposit_account (tenant_id, account_id, account_number, customer_ref, customer_id, product_code, currency,
               branch_code, gl_control_account, status, opened_on, open_idempotency_key)
        SELECT v_tid, a.account_id, a.account_number, n.customer_number, n.customer_id, s.product, v_ccy, s.branch, a.control,
               s.status, s.opened, 'migration:' || s.legacy
          FROM pg_temp.mig_s s JOIN pg_temp.mig_new_account a ON a.legacy = s.legacy JOIN pg_temp.mig_new_member n ON n.legacy = s.member;
        INSERT INTO migration.account_map (tenant_id, legacy_account, account_id, account_number)
        SELECT v_tid, legacy, account_id, account_number FROM pg_temp.mig_new_account;

        -- opening entries: one two-line entry per amount, against the clearing account
        CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_entry (entry_id uuid, key text, account text, branch text, net_credit numeric,
            subledger uuid, customer_id uuid, kind text, narrative text) ON COMMIT DROP;
        TRUNCATE pg_temp.mig_entry;
        INSERT INTO pg_temp.mig_entry
        SELECT gen_random_uuid(), 'migration:savings:' || a.legacy, a.control, a.branch, a.balance, a.account_id, NULL, 'SAVINGS',
               'Opening balance at ' || v_cut || ' (was ' || a.legacy || ')'
          FROM pg_temp.mig_new_account a WHERE a.balance <> 0
        UNION ALL
        SELECT gen_random_uuid(), 'migration:shares:' || h.member, v_shares.gl_share_capital, x.branch, h.amount, NULL, n.customer_id,
               'SHARES', 'Opening share holding at ' || v_cut || ' (member ' || h.member || ')'
          FROM pg_temp.mig_h h JOIN pg_temp.mig_m x ON x.legacy = h.member JOIN pg_temp.mig_new_member n ON n.legacy = h.member
        UNION ALL
        SELECT gen_random_uuid(), 'migration:gl:' || t.account || ':' || t.branch, t.account, t.branch, -t.net, NULL, NULL, 'GL',
               'Opening balance at ' || v_cut
          FROM pg_temp.mig_t t
         WHERE t.net <> 0
           AND NOT EXISTS (SELECT 1 FROM savings.deposit_product p WHERE p.tenant_id = v_tid AND p.gl_control_account = t.account)
           AND t.account IS DISTINCT FROM v_shares.gl_share_capital;

        INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
        SELECT v_tid, e.entry_id, e.key, v_today, 'MIGRATION', 'migration:' || (m->>'tenant_code'), btrim(p_applied_by)
          FROM pg_temp.mig_entry e;
        INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code, narrative,
               subledger_account_id)
        SELECT v_tid, e.entry_id, 1, e.account, CASE WHEN e.net_credit > 0 THEN 'C' ELSE 'D' END, abs(e.net_credit), v_ccy, e.branch,
               e.narrative, e.subledger
          FROM pg_temp.mig_entry e
        UNION ALL
        SELECT v_tid, e.entry_id, 2, v_clear, CASE WHEN e.net_credit > 0 THEN 'D' ELSE 'C' END, abs(e.net_credit), v_ccy, e.branch,
               e.narrative, NULL
          FROM pg_temp.mig_entry e;
        INSERT INTO shares.share_transaction (tenant_id, txn_id, idempotency_key, customer_id, kind, amount, business_date, entry_id, created_by)
        SELECT v_tid, gen_random_uuid(), e.key, e.customer_id, 'OPENING', e.net_credit, v_today, e.entry_id, v_prepared
          FROM pg_temp.mig_entry e WHERE e.kind = 'SHARES';

        -- every deferred database check now, so a dry run proves as much as the real one
        SET CONSTRAINTS ALL IMMEDIATE;

        -- proof 1: the clearing account is back at zero, in every branch
        SELECT string_agg(branch_code || ' ' || net, ', ') INTO v_diff
          FROM (SELECT branch_code, sum(CASE side WHEN 'D' THEN amount ELSE -amount END) AS net FROM ledger.journal_line
                 WHERE tenant_id = v_tid AND account_code = v_clear GROUP BY 1) x WHERE net <> 0;
        IF v_diff IS NOT NULL THEN
            RAISE EXCEPTION 'MIGRATION_OUT_OF_BALANCE: the clearing account % does not return to zero (%)', v_clear, v_diff USING ERRCODE = 'P0001';
        END IF;
        -- proof 2: the ledger equals the old trial balance, account by account and branch by branch
        SELECT string_agg(coalesce(l.account, t.account) || '/' || coalesce(l.branch, t.branch) || ' ledger ' || coalesce(l.net, 0)
                          || ' old ' || coalesce(t.net, 0), '; ')
          INTO v_diff
          FROM (SELECT account_code AS account, branch_code AS branch, sum(CASE side WHEN 'D' THEN amount ELSE -amount END) AS net
                  FROM ledger.journal_line WHERE tenant_id = v_tid AND account_code <> v_clear GROUP BY 1, 2) l
          FULL JOIN (SELECT account, branch, net FROM pg_temp.mig_t WHERE net <> 0) t ON t.account = l.account AND t.branch = l.branch
         WHERE coalesce(l.net, 0) <> coalesce(t.net, 0);
        IF v_diff IS NOT NULL THEN
            RAISE EXCEPTION 'MIGRATION_TRIAL_BALANCE_DIFFERS: %', v_diff USING ERRCODE = 'P0001';
        END IF;

        v_summary := jsonb_build_object(
            'tenant_code', m->>'tenant_code', 'dry_run', p_dry_run, 'cutover_date', v_cut, 'business_date', v_today,
            'members', (SELECT count(*) FROM pg_temp.mig_new_member),
            'members_pending_verification', (SELECT count(*) FROM pg_temp.mig_m WHERE NOT verified),
            'savings_accounts', (SELECT count(*) FROM pg_temp.mig_new_account),
            'savings_total', (SELECT coalesce(sum(balance), 0) FROM pg_temp.mig_new_account),
            'share_holders', (SELECT count(*) FROM pg_temp.mig_h),
            'shares_total', (SELECT coalesce(sum(amount), 0) FROM pg_temp.mig_h),
            'trial_balance_lines', (SELECT count(*) FROM pg_temp.mig_t WHERE net <> 0),
            'entries', (SELECT count(*) FROM pg_temp.mig_entry),
            'clearing_account', v_clear, 'clearing_balance', 0,
            'trial_balance_agrees', true,
            'warnings', v_warnings);

        IF p_dry_run THEN
            RAISE EXCEPTION USING ERRCODE = 'MG001', MESSAGE = 'dry run';
        END IF;
        INSERT INTO migration.run (tenant_id, files_sha256, source_system, cutover_date, prepared_by, reviewed_by, applied_by, summary)
        VALUES (v_tid, p_sha256, btrim(m->>'source_system'), v_cut, btrim(m->>'prepared_by'), btrim(m->>'reviewed_by'),
                btrim(p_applied_by), v_summary);
    EXCEPTION WHEN SQLSTATE 'MG001' THEN
        NULL;  -- the dry run's rows are rolled back with the savepoint
    END;
    PERFORM set_config('app.tenant_id', coalesce(v_prev, ''), true);
    RETURN v_summary;
END $$;

REVOKE ALL ON FUNCTION migration.prepare(), migration.validate(jsonb), migration.apply(jsonb, text, text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION migration.amount(text), migration.day(text), migration.phone(text) FROM PUBLIC;
