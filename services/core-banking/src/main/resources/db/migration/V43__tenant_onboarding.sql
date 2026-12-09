-- =============================================================================
-- V43: onboarding a new institution from a reviewed definition file (ADR-0047).
--
-- A definition (JSON, format technopick-onboarding/v1) describes the tenant, its branches, chart of
-- accounts, savings and loan products, branch cash and tills, teller approval limits, M-Pesa short
-- codes and the first staff (for the identity provider). It is prepared by one person and reviewed
-- by another, and applied by an administrator as the schema owner with infrastructure/scripts/bash/
-- mfi-tenant-onboard.sh:
--
--   onboarding.validate(definition)  every problem at once: ERROR rows stop it, WARNING rows do not
--   onboarding.apply(definition, file_sha256, applied_by, dry_run)
--       dry run: validates, then makes every insert and runs every database check (deferred ones
--       too) inside a savepoint that is always rolled back - nothing remains
--       apply:   the same, kept, in one transaction, and recorded in onboarding.run
--
-- Only a new tenant is created; an existing tenant code is refused, so nothing is ever overwritten.
-- Loan product versions are created by the preparer and approved by the reviewer (the database's
-- maker-checker rule on versions holds). Staff are not created here: the identity provider issues
-- their logins with the tenant id; the run records the list to hand over.
-- =============================================================================
CREATE SCHEMA onboarding;

CREATE TABLE onboarding.run (
    run_id        uuid         PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id     uuid         NOT NULL REFERENCES tenancy.tenant (tenant_id),
    tenant_code   varchar(32)  NOT NULL,
    file_sha256   char(64)     NOT NULL CHECK (file_sha256 ~ '^[0-9a-f]{64}$'),
    prepared_by   varchar(120) NOT NULL,
    reviewed_by   varchar(120) NOT NULL,
    applied_by    varchar(120) NOT NULL,
    applied_at    timestamptz  NOT NULL DEFAULT clock_timestamp(),
    summary       jsonb        NOT NULL,
    CHECK (prepared_by <> reviewed_by)
);
CREATE UNIQUE INDEX run_one_per_tenant ON onboarding.run (tenant_id);

CREATE FUNCTION onboarding.guard_run() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'ONBOARDING_RUN_IMMUTABLE: onboarding records are kept as evidence' USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER run_immutable BEFORE UPDATE OR DELETE ON onboarding.run FOR EACH ROW EXECUTE FUNCTION onboarding.guard_run();

-- A JSON number as numeric, or NULL for anything else (so validation never fails on a bad value).
CREATE FUNCTION onboarding.num(v jsonb) RETURNS numeric LANGUAGE sql IMMUTABLE
AS $$ SELECT CASE WHEN jsonb_typeof(v) = 'number' THEN (v #>> '{}')::numeric END $$;

-- Roles staff may be given (the application's roles; MEMBER, INTEGRATION and MONITORING are not staff).
CREATE FUNCTION onboarding.staff_roles() RETURNS text[] LANGUAGE sql IMMUTABLE
AS $$ SELECT ARRAY['TELLER', 'LOAN_OFFICER', 'BRANCH_MANAGER', 'SUPERVISOR', 'OPERATIONS', 'FINANCE'] $$;

-- -----------------------------------------------------------------------------
-- validate: (severity, item, message) for every problem; no rows = clean
-- -----------------------------------------------------------------------------
CREATE FUNCTION onboarding.validate(d jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE plpgsql VOLATILE
    SET search_path = pg_catalog
AS $$
DECLARE
    v_ccy text;
    v_structure_bad boolean;
BEGIN
    -- ---- structure: present, right types, right formats (later checks rely on these) ----
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.onb_problems (severity text, item text, message text) ON COMMIT DROP;
    TRUNCATE pg_temp.onb_problems;

    INSERT INTO pg_temp.onb_problems
    SELECT 'ERROR', x.item, x.message FROM (
        SELECT 'format' AS item, 'format must be "technopick-onboarding/v1"' AS message
         WHERE d->>'format' IS DISTINCT FROM 'technopick-onboarding/v1'
        UNION ALL SELECT 'prepared_by', 'prepared_by (who prepared the file) is required'
         WHERE coalesce(btrim(d->>'prepared_by'), '') = ''
        UNION ALL SELECT 'reviewed_by', 'reviewed_by (a second person who checked the file) is required'
         WHERE coalesce(btrim(d->>'reviewed_by'), '') = ''
        UNION ALL SELECT 'tenant.code', 'tenant code: 3-32 capital letters, digits or hyphens'
         WHERE coalesce(d#>>'{tenant,code}', '') !~ '^[A-Z0-9][A-Z0-9-]{2,31}$'
        UNION ALL SELECT 'tenant.legal_name', 'tenant legal_name is required'
         WHERE coalesce(btrim(d#>>'{tenant,legal_name}'), '') = ''
        UNION ALL SELECT 'tenant.licence_type', 'licence_type must be one of MICROFINANCE_BANK, NON_DEPOSIT_TAKING_CREDIT_PROVIDER, '
              || 'DEPOSIT_TAKING_SACCO, NON_WITHDRAWABLE_DEPOSIT_SACCO, OTHER'
         WHERE coalesce(d#>>'{tenant,licence_type}', '') NOT IN ('MICROFINANCE_BANK', 'NON_DEPOSIT_TAKING_CREDIT_PROVIDER',
               'DEPOSIT_TAKING_SACCO', 'NON_WITHDRAWABLE_DEPOSIT_SACCO', 'OTHER')
        UNION ALL SELECT 'tenant.deposits_allowed', 'deposits_allowed must be true or false'
         WHERE jsonb_typeof(d#>'{tenant,deposits_allowed}') IS DISTINCT FROM 'boolean'
        UNION ALL SELECT 'tenant.base_currency', 'base_currency must be a three-letter code such as KES'
         WHERE coalesce(d#>>'{tenant,base_currency}', '') !~ '^[A-Z]{3}$'
        UNION ALL SELECT 'tenant.time_zone', 'time_zone ' || (d#>>'{tenant,time_zone}') || ' is not a known time zone'
         WHERE d#>>'{tenant,time_zone}' IS NOT NULL AND NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = d#>>'{tenant,time_zone}')
        UNION ALL SELECT 'tenant.tenant_id', 'tenant_id, when given, must be a UUID'
         WHERE d#>>'{tenant,tenant_id}' IS NOT NULL
           AND d#>>'{tenant,tenant_id}' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        UNION ALL SELECT 'go_live_date', 'go_live_date must be a date (YYYY-MM-DD)'
         WHERE coalesce(d->>'go_live_date', '') !~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$'
        UNION ALL SELECT 'open_months', 'open_months (accounting months to open from the go-live month) must be 1 to 24'
         WHERE jsonb_typeof(d->'open_months') IS DISTINCT FROM 'number'
            OR onboarding.num(d->'open_months') NOT BETWEEN 1 AND 24 OR onboarding.num(d->'open_months') <> trunc(onboarding.num(d->'open_months'))
        UNION ALL
        SELECT k, k || ' must be a list' FROM unnest(ARRAY['branches', 'chart_of_accounts', 'savings_products', 'branch_cash', 'tills',
                                                            'loan_products', 'staff']) k
         WHERE jsonb_typeof(d->k) IS DISTINCT FROM 'array'
        UNION ALL SELECT 'branches', 'at least one branch is required'
         WHERE jsonb_typeof(d->'branches') = 'array' AND jsonb_array_length(d->'branches') = 0
        UNION ALL SELECT 'chart_of_accounts', 'the chart of accounts is empty'
         WHERE jsonb_typeof(d->'chart_of_accounts') = 'array' AND jsonb_array_length(d->'chart_of_accounts') = 0
        UNION ALL SELECT 'teller_policy', 'teller_policy needs withdrawal_approval_above and deposit_approval_above (amounts, 0 or more)'
         WHERE jsonb_typeof(d#>'{teller_policy,withdrawal_approval_above}') IS DISTINCT FROM 'number'
            OR jsonb_typeof(d#>'{teller_policy,deposit_approval_above}') IS DISTINCT FROM 'number'
            OR onboarding.num(d#>'{teller_policy,withdrawal_approval_above}') < 0
            OR onboarding.num(d#>'{teller_policy,deposit_approval_above}') < 0
    ) x;
    IF EXISTS (SELECT 1 FROM pg_temp.onb_problems) THEN
        RETURN QUERY SELECT p.severity, p.item, p.message FROM pg_temp.onb_problems p ORDER BY 2;
        RETURN;
    END IF;

    v_ccy := d#>>'{tenant,base_currency}';

    -- ---- the chart of accounts ----
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.onb_gl (code text, name text, class text, subledger boolean, pos int) ON COMMIT DROP;
    TRUNCATE pg_temp.onb_gl;
    INSERT INTO pg_temp.onb_gl
    SELECT a->>'code', a->>'name', a->>'class', coalesce(a->'subledger' = 'true'::jsonb, false), p::int
      FROM jsonb_array_elements(d->'chart_of_accounts') WITH ORDINALITY AS t(a, p);

    -- every place an account is used: (account, purpose, required class(es), item)
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.onb_use (code text, purpose text, classes text[], item text, exclusive boolean) ON COMMIT DROP;
    TRUNCATE pg_temp.onb_use;
    INSERT INTO pg_temp.onb_use
    SELECT s->>'control_account', 'savings control', ARRAY['LIABILITY'], 'savings product ' || (s->>'code'), true
      FROM jsonb_array_elements(d->'savings_products') s
    UNION ALL SELECT s->>'interest_expense_account', 'savings interest expense', ARRAY['EXPENSE'], 'savings product ' || (s->>'code'), false
      FROM jsonb_array_elements(d->'savings_products') s WHERE s->>'interest_expense_account' IS NOT NULL
    UNION ALL SELECT s->>'interest_payable_account', 'savings interest payable', ARRAY['LIABILITY'], 'savings product ' || (s->>'code'), false
      FROM jsonb_array_elements(d->'savings_products') s WHERE s->>'interest_payable_account' IS NOT NULL
    UNION ALL SELECT s->>'withholding_tax_account', 'withholding tax payable', ARRAY['LIABILITY'], 'savings product ' || (s->>'code'), false
      FROM jsonb_array_elements(d->'savings_products') s WHERE s->>'withholding_tax_account' IS NOT NULL
    UNION ALL SELECT b->>'cash_account', 'branch cash', ARRAY['ASSET'], 'branch cash ' || (b->>'branch'), true
      FROM jsonb_array_elements(d->'branch_cash') b
    UNION ALL SELECT b->>'shortage_account', 'teller shortages', ARRAY['EXPENSE'], 'branch cash ' || (b->>'branch'), false
      FROM jsonb_array_elements(d->'branch_cash') b WHERE b->>'shortage_account' IS NOT NULL
    UNION ALL SELECT b->>'overage_account', 'teller overages', ARRAY['LIABILITY', 'INCOME'], 'branch cash ' || (b->>'branch'), false
      FROM jsonb_array_elements(d->'branch_cash') b WHERE b->>'overage_account' IS NOT NULL
    UNION ALL SELECT t->>'cash_account', 'till cash', ARRAY['ASSET'], 'till ' || (t->>'code'), true
      FROM jsonb_array_elements(d->'tills') t
    UNION ALL
    SELECT l#>>ARRAY['accounts', k.key], k.purpose, k.classes, 'loan product ' || (l->>'code'), k.exclusive
      FROM jsonb_array_elements(d->'loan_products') l
     CROSS JOIN (VALUES ('principal', 'loan principal', ARRAY['ASSET'], true),
                        ('interest_receivable', 'interest receivable', ARRAY['ASSET'], true),
                        ('interest_income', 'interest income', ARRAY['INCOME'], false),
                        ('fee_receivable', 'fee receivable', ARRAY['ASSET'], true),
                        ('fee_income', 'fee income', ARRAY['INCOME'], false),
                        ('penalty_receivable', 'penalty receivable', ARRAY['ASSET'], true),
                        ('penalty_income', 'penalty income', ARRAY['INCOME'], false),
                        ('overpayment', 'loan overpayments', ARRAY['LIABILITY'], true),
                        ('write_off', 'write-off expense', ARRAY['EXPENSE'], false),
                        ('write_off_recovery', 'write-off recoveries', ARRAY['INCOME'], false)) k(key, purpose, classes, exclusive)
     WHERE k.key <> 'write_off_recovery' OR l#>>'{accounts,write_off_recovery}' IS NOT NULL
    UNION ALL SELECT p->>'clearing_account', 'M-Pesa paybill clearing', ARRAY['ASSET'], 'paybill ' || (p->>'short_code'), true
      FROM jsonb_array_elements(coalesce(d#>'{mpesa,paybills}', '[]')) p
    UNION ALL SELECT p->>'suspense_account', 'unmatched receipts suspense', ARRAY['LIABILITY'], 'paybill ' || (p->>'short_code'), false
      FROM jsonb_array_elements(coalesce(d#>'{mpesa,paybills}', '[]')) p
    UNION ALL SELECT p->>'clearing_account', 'M-Pesa B2C clearing', ARRAY['ASSET'], 'B2C account ' || (p->>'short_code'), true
      FROM jsonb_array_elements(coalesce(d#>'{mpesa,b2c_accounts}', '[]')) p;

    RETURN QUERY
    -- accounts
    SELECT 'ERROR', 'chart_of_accounts[' || g.pos || ']', 'account code ' || coalesce(g.code, '(missing)')
           || ': 1-40 capital letters, digits or hyphens'
      FROM pg_temp.onb_gl g WHERE coalesce(g.code, '') !~ '^[A-Z0-9][A-Z0-9-]{0,39}$'
    UNION ALL SELECT 'ERROR', 'chart_of_accounts[' || g.pos || ']', 'account ' || g.code || ' needs a name'
      FROM pg_temp.onb_gl g WHERE coalesce(btrim(g.name), '') = ''
    UNION ALL SELECT 'ERROR', 'chart_of_accounts[' || g.pos || ']', 'account ' || g.code || ': class must be ASSET, LIABILITY, EQUITY, INCOME or EXPENSE'
      FROM pg_temp.onb_gl g WHERE coalesce(g.class, '') NOT IN ('ASSET', 'LIABILITY', 'EQUITY', 'INCOME', 'EXPENSE')
    UNION ALL SELECT 'ERROR', 'chart_of_accounts', 'account ' || g.code || ' appears ' || count(*) || ' times'
      FROM pg_temp.onb_gl g GROUP BY g.code HAVING count(*) > 1
    -- every account used exists, has the right class, and does one job
    UNION ALL SELECT 'ERROR', u.item, u.purpose || ' account ' || coalesce(u.code, '(missing)') || ' is not in the chart of accounts'
      FROM pg_temp.onb_use u WHERE NOT EXISTS (SELECT 1 FROM pg_temp.onb_gl g WHERE g.code = u.code)
    UNION ALL SELECT 'ERROR', u.item, u.purpose || ' account ' || u.code || ' is ' || g.class || '; it must be ' || array_to_string(u.classes, ' or ')
      FROM pg_temp.onb_use u JOIN pg_temp.onb_gl g ON g.code = u.code WHERE NOT g.class = ANY (u.classes)
    UNION ALL SELECT 'ERROR', 'chart_of_accounts', 'account ' || u.code || ' is used for ' || string_agg(DISTINCT u.purpose, ' and ')
           || '; each of these needs its own account'
      FROM pg_temp.onb_use u WHERE u.code IS NOT NULL
     GROUP BY u.code HAVING count(DISTINCT u.purpose) > 1 AND bool_or(u.exclusive)
    UNION ALL SELECT 'ERROR', 'chart_of_accounts', 'account ' || u.code || ' is the ' || min(u.purpose) || ' account of more than one '
           || CASE WHEN min(u.purpose) LIKE 'till%' THEN 'till' ELSE 'branch or short code' END
      FROM pg_temp.onb_use u WHERE u.purpose IN ('till cash', 'branch cash', 'M-Pesa paybill clearing', 'M-Pesa B2C clearing')
     GROUP BY u.code HAVING count(*) > 1
    UNION ALL SELECT 'ERROR', 'chart_of_accounts', 'savings control account ' || g.code || ' must be marked subledger: true'
      FROM pg_temp.onb_gl g WHERE g.code IN (SELECT u.code FROM pg_temp.onb_use u WHERE u.purpose = 'savings control') AND NOT g.subledger
    UNION ALL SELECT 'ERROR', 'chart_of_accounts', 'account ' || g.code || ' is marked subledger but is not a savings control account'
      FROM pg_temp.onb_gl g WHERE g.subledger AND g.code NOT IN (SELECT u.code FROM pg_temp.onb_use u WHERE u.purpose = 'savings control')
    UNION ALL SELECT 'WARNING', 'chart_of_accounts', 'account ' || g.code || ' (' || g.name || ') is not used by any product, branch, till '
           || 'or short code; check it is meant for later use (shares, deposits, manual journals)'
      FROM pg_temp.onb_gl g WHERE g.code NOT IN (SELECT u.code FROM pg_temp.onb_use u WHERE u.code IS NOT NULL)
    -- branches
    UNION ALL SELECT 'ERROR', 'branches', 'branch code ' || coalesce(b->>'code', '(missing)') || ': 2-16 capital letters or digits'
      FROM jsonb_array_elements(d->'branches') b WHERE coalesce(b->>'code', '') !~ '^[A-Z0-9]{2,16}$'
    UNION ALL SELECT 'ERROR', 'branches', 'branch ' || (b->>'code') || ' needs a name'
      FROM jsonb_array_elements(d->'branches') b WHERE coalesce(btrim(b->>'name'), '') = ''
    UNION ALL SELECT 'ERROR', 'branches', 'branch ' || (b->>'code') || ' appears ' || count(*) || ' times'
      FROM jsonb_array_elements(d->'branches') b GROUP BY b->>'code' HAVING count(*) > 1
    UNION ALL
    SELECT 'ERROR', x.item, x.what || ' names branch ' || coalesce(x.branch, '(missing)') || ', which is not in the branches list'
      FROM (SELECT 'branch_cash' item, 'branch cash' what, b->>'branch' branch FROM jsonb_array_elements(d->'branch_cash') b
            UNION ALL SELECT 'tills', 'till ' || (t->>'code'), t->>'branch' FROM jsonb_array_elements(d->'tills') t
            UNION ALL SELECT 'mpesa.paybills', 'paybill ' || (p->>'short_code'), p->>'branch'
              FROM jsonb_array_elements(coalesce(d#>'{mpesa,paybills}', '[]')) p
            UNION ALL SELECT 'mpesa.b2c_accounts', 'B2C account ' || (p->>'short_code'), p->>'branch'
              FROM jsonb_array_elements(coalesce(d#>'{mpesa,b2c_accounts}', '[]')) p
            UNION ALL SELECT 'staff', 'staff member ' || (s->>'username'), s->>'branch'
              FROM jsonb_array_elements(d->'staff') s WHERE s->>'branch' IS NOT NULL) x
     WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d->'branches') b WHERE b->>'code' = x.branch)
    UNION ALL SELECT 'ERROR', 'branch_cash', 'branch ' || (b->>'code') || ' has tills but no branch cash account (vault transfers and counts need it)'
      FROM jsonb_array_elements(d->'branches') b
     WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(d->'tills') t WHERE t->>'branch' = b->>'code')
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d->'branch_cash') c WHERE c->>'branch' = b->>'code')
    UNION ALL SELECT 'ERROR', 'branch_cash', 'branch ' || (c->>'branch') || ' has more than one branch cash entry'
      FROM jsonb_array_elements(d->'branch_cash') c GROUP BY c->>'branch' HAVING count(*) > 1
    UNION ALL SELECT 'WARNING', 'tills', 'branch ' || (b->>'code') || ' has no till; tellers there cannot take cash'
      FROM jsonb_array_elements(d->'branches') b
     WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d->'tills') t WHERE t->>'branch' = b->>'code')
    UNION ALL SELECT 'ERROR', 'tills', 'till code ' || coalesce(t->>'code', '(missing)') || ': 2-32 capital letters, digits or hyphens'
      FROM jsonb_array_elements(d->'tills') t WHERE coalesce(t->>'code', '') !~ '^[A-Z0-9][A-Z0-9-]{1,31}$'
    UNION ALL SELECT 'ERROR', 'tills', 'till ' || (t->>'code') || ' appears ' || count(*) || ' times'
      FROM jsonb_array_elements(d->'tills') t GROUP BY t->>'code' HAVING count(*) > 1
    -- savings products
    UNION ALL SELECT 'ERROR', 'savings_products', 'savings products need deposits_allowed: true'
     WHERE jsonb_array_length(d->'savings_products') > 0 AND NOT (d#>>'{tenant,deposits_allowed}')::boolean
    UNION ALL SELECT 'ERROR', 'savings product ' || coalesce(s->>'code', '?'), msg
      FROM jsonb_array_elements(d->'savings_products') s
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN coalesce(s->>'code', '') !~ '^[A-Z0-9][A-Z0-9-]{1,31}$' THEN 'code: 2-32 capital letters, digits or hyphens' END),
        (CASE WHEN coalesce(btrim(s->>'name'), '') = '' THEN 'a name is required' END),
        (CASE WHEN jsonb_typeof(s->'interest_rate') IS DISTINCT FROM 'number' OR onboarding.num(s->'interest_rate') NOT BETWEEN 0 AND 100
              THEN 'interest_rate: percent a year, 0 to 100' END),
        (CASE WHEN jsonb_typeof(s->'withholding_tax_rate') IS DISTINCT FROM 'number' OR onboarding.num(s->'withholding_tax_rate') NOT BETWEEN 0 AND 100
              THEN 'withholding_tax_rate: percent, 0 to 100' END),
        (CASE WHEN jsonb_typeof(s->'interest_min_balance') IS DISTINCT FROM 'number' OR onboarding.num(s->'interest_min_balance') < 0
              THEN 'interest_min_balance: amount, 0 or more' END),
        (CASE WHEN onboarding.num(s->'interest_rate') > 0 AND (s->>'interest_expense_account' IS NULL OR s->>'interest_payable_account' IS NULL)
              THEN 'a product paying interest needs interest_expense_account and interest_payable_account' END),
        (CASE WHEN onboarding.num(s->'withholding_tax_rate') > 0 AND s->>'withholding_tax_account' IS NULL
              THEN 'withholding tax needs withholding_tax_account' END)) m(msg)
     WHERE msg IS NOT NULL AND jsonb_typeof(s) = 'object'
    UNION ALL SELECT 'ERROR', 'savings_products', 'savings product ' || (s->>'code') || ' appears ' || count(*) || ' times'
      FROM jsonb_array_elements(d->'savings_products') s GROUP BY s->>'code' HAVING count(*) > 1
    -- loan products
    UNION ALL SELECT 'ERROR', 'loan product ' || coalesce(l->>'code', '?'), msg
      FROM jsonb_array_elements(d->'loan_products') l
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN coalesce(l->>'code', '') !~ '^[A-Z0-9][A-Z0-9-]{1,31}$' THEN 'code: 2-32 capital letters, digits or hyphens' END),
        (CASE WHEN coalesce(btrim(l->>'name'), '') = '' THEN 'a name is required' END),
        (CASE WHEN coalesce(l->>'interest_method', '') NOT IN ('REDUCING_BALANCE', 'FLAT') THEN 'interest_method: REDUCING_BALANCE or FLAT' END),
        (CASE WHEN jsonb_typeof(l->'annual_rate') IS DISTINCT FROM 'number' OR onboarding.num(l->'annual_rate') NOT BETWEEN 0 AND 1
              THEN 'annual_rate: a fraction a year, 0 to 1 (0.24 = 24%)' END),
        (CASE WHEN jsonb_typeof(l->'min_principal') IS DISTINCT FROM 'number' OR jsonb_typeof(l->'max_principal') IS DISTINCT FROM 'number'
                   OR onboarding.num(l->'min_principal') <= 0 OR onboarding.num(l->'min_principal') > onboarding.num(l->'max_principal')
              THEN 'min_principal and max_principal: amounts, 0 < min <= max' END),
        (CASE WHEN jsonb_typeof(l->'min_term_months') IS DISTINCT FROM 'number' OR jsonb_typeof(l->'max_term_months') IS DISTINCT FROM 'number'
                   OR onboarding.num(l->'min_term_months') < 1 OR onboarding.num(l->'max_term_months') > 600
                   OR onboarding.num(l->'min_term_months') > onboarding.num(l->'max_term_months')
              THEN 'min_term_months and max_term_months: 1 <= min <= max <= 600' END),
        (CASE WHEN l ? 'upfront_fee_rate' AND (jsonb_typeof(l->'upfront_fee_rate') IS DISTINCT FROM 'number'
                   OR onboarding.num(l->'upfront_fee_rate') NOT BETWEEN 0 AND 0.20)
              THEN 'upfront_fee_rate: a fraction, 0 to 0.20' END),
        (CASE WHEN coalesce(l->>'allocation_strategy', '') NOT IN ('COMPONENT_FIRST', 'INSTALLMENT_FIRST')
              THEN 'allocation_strategy: COMPONENT_FIRST or INSTALLMENT_FIRST' END),
        (CASE WHEN jsonb_typeof(l->'allocation_order') IS DISTINCT FROM 'array' OR jsonb_array_length(l->'allocation_order') <> 4
                   OR NOT (l->'allocation_order') @> '["PENALTY", "FEE", "INTEREST", "PRINCIPAL"]'
              THEN 'allocation_order: PENALTY, FEE, INTEREST and PRINCIPAL, each once, in the order payments settle them' END),
        (CASE WHEN coalesce(l#>>'{penalty,method}', 'NONE') NOT IN ('NONE', 'FLAT_ONCE', 'DAILY_RATE')
              THEN 'penalty.method: NONE, FLAT_ONCE or DAILY_RATE' END),
        (CASE WHEN l#>>'{penalty,method}' = 'FLAT_ONCE' AND jsonb_typeof(l#>'{penalty,flat}') IS DISTINCT FROM 'number'
              THEN 'penalty.flat (an amount) is required for FLAT_ONCE' END),
        (CASE WHEN l#>>'{penalty,method}' = 'DAILY_RATE' AND jsonb_typeof(l#>'{penalty,daily_rate}') IS DISTINCT FROM 'number'
              THEN 'penalty.daily_rate (a fraction a day, at most 0.01) is required for DAILY_RATE' END),
        (CASE WHEN jsonb_typeof(l->'accounts') IS DISTINCT FROM 'object' THEN 'accounts (the product''s posting accounts) is required' END)) m(msg)
     WHERE msg IS NOT NULL AND jsonb_typeof(l) = 'object'
    UNION ALL SELECT 'ERROR', 'loan_products', 'loan product ' || (l->>'code') || ' appears ' || count(*) || ' times'
      FROM jsonb_array_elements(d->'loan_products') l GROUP BY l->>'code' HAVING count(*) > 1
    UNION ALL SELECT 'WARNING', 'loan product ' || (l->>'code'), 'no penalty is charged on late payments (penalty.method NONE)'
      FROM jsonb_array_elements(d->'loan_products') l WHERE coalesce(l#>>'{penalty,method}', 'NONE') = 'NONE'
    -- M-Pesa
    UNION ALL SELECT 'ERROR', 'mpesa', 'short code ' || coalesce(p->>'short_code', '(missing)') || ': 5-10 digits'
      FROM (SELECT p FROM jsonb_array_elements(coalesce(d#>'{mpesa,paybills}', '[]')) p
            UNION ALL SELECT p FROM jsonb_array_elements(coalesce(d#>'{mpesa,b2c_accounts}', '[]')) p) x
     WHERE coalesce(p->>'short_code', '') !~ '^[0-9]{5,10}$'
    UNION ALL SELECT 'ERROR', 'mpesa', 'max_amount of short code ' || (p->>'short_code') || ' must be an amount above 0'
      FROM (SELECT p FROM jsonb_array_elements(coalesce(d#>'{mpesa,paybills}', '[]')) p
            UNION ALL SELECT p FROM jsonb_array_elements(coalesce(d#>'{mpesa,b2c_accounts}', '[]')) p) x
     WHERE p ? 'max_amount' AND (jsonb_typeof(p->'max_amount') IS DISTINCT FROM 'number' OR onboarding.num(p->'max_amount') <= 0)
    UNION ALL SELECT 'WARNING', 'mpesa', 'no M-Pesa paybill: members cannot pay by M-Pesa'
     WHERE jsonb_array_length(coalesce(d#>'{mpesa,paybills}', '[]')) = 0
    UNION ALL SELECT 'WARNING', 'mpesa', 'no M-Pesa B2C account: loans can only be paid out by other means'
     WHERE jsonb_array_length(coalesce(d#>'{mpesa,b2c_accounts}', '[]')) = 0
    -- staff (for the identity provider)
    UNION ALL SELECT 'ERROR', 'staff', 'username ' || coalesce(s->>'username', '(missing)') || ': 3-64 lower-case letters, digits, . _ - or @'
      FROM jsonb_array_elements(d->'staff') s WHERE coalesce(s->>'username', '') !~ '^[a-z0-9][a-z0-9._@-]{2,63}$'
    UNION ALL SELECT 'ERROR', 'staff', 'username ' || (s->>'username') || ' appears ' || count(*) || ' times'
      FROM jsonb_array_elements(d->'staff') s GROUP BY s->>'username' HAVING count(*) > 1
    UNION ALL SELECT 'ERROR', 'staff', 'staff member ' || (s->>'username') || ' has role ' || r || ', which is not a staff role ('
           || array_to_string(onboarding.staff_roles(), ', ') || ')'
      FROM jsonb_array_elements(d->'staff') s CROSS JOIN LATERAL jsonb_array_elements_text(coalesce(s->'roles', '[]')) r
     WHERE NOT r = ANY (onboarding.staff_roles())
    UNION ALL SELECT 'ERROR', 'staff', 'staff member ' || (s->>'username') || ' has no roles'
      FROM jsonb_array_elements(d->'staff') s WHERE jsonb_array_length(coalesce(s->'roles', '[]')) = 0
    UNION ALL
    SELECT 'ERROR', 'staff', msg FROM (VALUES
        ((SELECT count(*) FROM jsonb_array_elements(d->'staff') s
           WHERE s->'roles' ?| ARRAY['BRANCH_MANAGER', 'SUPERVISOR']) < 2,
         'at least two staff need BRANCH_MANAGER or SUPERVISOR: approvals need someone other than the person who asked'),
        ((SELECT count(*) FROM jsonb_array_elements(d->'staff') s WHERE s->'roles' ? 'OPERATIONS') < 1,
         'at least one staff member needs OPERATIONS to close the business day'),
        ((SELECT count(*) FROM jsonb_array_elements(d->'staff') s WHERE s->'roles' ? 'FINANCE') < 1,
         'at least one staff member needs FINANCE to set up and close the books')) c(bad, msg)
     WHERE bad
    UNION ALL SELECT 'WARNING', 'staff', 'only one FINANCE user: manual journals and other finance approvals need a second person'
     WHERE (SELECT count(*) FROM jsonb_array_elements(d->'staff') s WHERE s->'roles' ? 'FINANCE') = 1
    UNION ALL SELECT 'WARNING', 'staff', 'branch ' || (b->>'code') || ' has tills but no TELLER'
      FROM jsonb_array_elements(d->'branches') b
     WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(d->'tills') t WHERE t->>'branch' = b->>'code')
       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d->'staff') s WHERE s->>'branch' = b->>'code' AND s->'roles' ? 'TELLER')
    -- two people
    UNION ALL SELECT 'ERROR', 'reviewed_by', 'the reviewer must be a different person from the preparer'
     WHERE lower(btrim(d->>'prepared_by')) = lower(btrim(d->>'reviewed_by'))
    -- the tenant must be new
    UNION ALL SELECT 'ERROR', 'tenant.code', 'tenant ' || (d#>>'{tenant,code}') || ' already exists; onboarding only creates new tenants'
     WHERE EXISTS (SELECT 1 FROM tenancy.tenant t WHERE t.code = d#>>'{tenant,code}')
    UNION ALL SELECT 'ERROR', 'tenant.tenant_id', 'tenant id ' || (d#>>'{tenant,tenant_id}') || ' is already in use'
     WHERE d#>>'{tenant,tenant_id}' IS NOT NULL
       AND EXISTS (SELECT 1 FROM tenancy.tenant t WHERE t.tenant_id = (d#>>'{tenant,tenant_id}')::uuid)
    UNION ALL SELECT 'WARNING', 'tenant.code', 'tenant code ' || (d#>>'{tenant,code}') || ' starts with TEST: production services refuse to '
           || 'start while it is active'
     WHERE d#>>'{tenant,code}' LIKE 'TEST%'
    -- currency
    UNION ALL SELECT 'ERROR', 'tenant.base_currency', 'only KES is supported for now (product and M-Pesa tables are in KES)'
     WHERE v_ccy <> 'KES'
    ORDER BY 1, 2, 3;
END $$;

-- -----------------------------------------------------------------------------
-- apply
-- -----------------------------------------------------------------------------
CREATE FUNCTION onboarding.apply(d jsonb, p_sha256 text, p_applied_by text, p_dry_run boolean)
    RETURNS jsonb
    LANGUAGE plpgsql VOLATILE
    SET search_path = pg_catalog
AS $$
DECLARE
    v_errors text;
    v_warnings jsonb;
    v_tid uuid;
    v_prev text := current_setting('app.tenant_id', true);
    v_live date;
    v_months int;
    v_ccy char(3);
    v_summary jsonb;
    l jsonb;
    v_ver uuid;
BEGIN
    IF coalesce(btrim(p_applied_by), '') = '' THEN
        RAISE EXCEPTION 'ONBOARDING_INVALID: applied_by (who runs it) is required' USING ERRCODE = 'P0001';
    END IF;
    IF NOT p_dry_run AND coalesce(p_sha256, '') !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'ONBOARDING_INVALID: the SHA-256 of the reviewed file is required' USING ERRCODE = 'P0001';
    END IF;

    SELECT string_agg(v.item || ': ' || v.message, E'\n' ORDER BY v.item, v.message) FILTER (WHERE v.severity = 'ERROR'),
           coalesce(jsonb_agg(jsonb_build_object('item', v.item, 'message', v.message) ORDER BY v.item, v.message)
                    FILTER (WHERE v.severity = 'WARNING'), '[]')
      INTO v_errors, v_warnings
      FROM onboarding.validate(d) v;
    IF v_errors IS NOT NULL THEN
        RAISE EXCEPTION 'ONBOARDING_INVALID: the definition has errors:%', E'\n' || v_errors USING ERRCODE = 'P0001';
    END IF;

    v_tid := coalesce((d#>>'{tenant,tenant_id}')::uuid, gen_random_uuid());
    v_live := (d->>'go_live_date')::date;
    v_months := (d->>'open_months')::int;
    v_ccy := d#>>'{tenant,base_currency}';

    BEGIN  -- savepoint: a dry run always rolls back to here
        INSERT INTO tenancy.tenant (tenant_id, code, legal_name, licence_type, deposits_allowed, base_currency, time_zone)
        VALUES (v_tid, d#>>'{tenant,code}', btrim(d#>>'{tenant,legal_name}'), d#>>'{tenant,licence_type}',
                (d#>>'{tenant,deposits_allowed}')::boolean, v_ccy, coalesce(d#>>'{tenant,time_zone}', 'Africa/Nairobi'));
        PERFORM set_config('app.tenant_id', v_tid::text, true);

        INSERT INTO tenancy.branch (tenant_id, branch_code, name)
        SELECT v_tid, b->>'code', btrim(b->>'name') FROM jsonb_array_elements(d->'branches') b;

        INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency, requires_subledger)
        SELECT v_tid, a->>'code', btrim(a->>'name'), a->>'class', v_ccy, coalesce(a->'subledger' = 'true'::jsonb, false)
          FROM jsonb_array_elements(d->'chart_of_accounts') a;

        INSERT INTO ledger.accounting_period (tenant_id, period_id, start_date, end_date)
        SELECT v_tid, to_char(m, 'YYYY-MM'), m::date, (m + interval '1 month - 1 day')::date
          FROM generate_series(date_trunc('month', v_live), date_trunc('month', v_live) + (v_months - 1) * interval '1 month',
                               interval '1 month') m;
        INSERT INTO tenancy.business_date (tenant_id, current_date_) VALUES (v_tid, v_live);

        INSERT INTO savings.deposit_product (tenant_id, product_code, name, currency, gl_control_account, overdraft_allowed,
               interest_rate, interest_min_balance, withholding_tax_rate, gl_interest_expense, gl_interest_payable, gl_withholding_tax)
        SELECT v_tid, s->>'code', btrim(s->>'name'), v_ccy, s->>'control_account', coalesce((s->>'overdraft_allowed')::boolean, false),
               (s->>'interest_rate')::numeric, (s->>'interest_min_balance')::numeric, (s->>'withholding_tax_rate')::numeric,
               s->>'interest_expense_account', s->>'interest_payable_account', s->>'withholding_tax_account'
          FROM jsonb_array_elements(d->'savings_products') s;

        INSERT INTO savings.branch_cash_account (tenant_id, branch_code, currency, gl_cash, gl_shortage, gl_overage)
        SELECT v_tid, c->>'branch', v_ccy, c->>'cash_account', c->>'shortage_account', c->>'overage_account'
          FROM jsonb_array_elements(d->'branch_cash') c;
        INSERT INTO savings.till (tenant_id, till_id, till_code, branch_code, currency, gl_cash)
        SELECT v_tid, gen_random_uuid(), t->>'code', t->>'branch', v_ccy, t->>'cash_account'
          FROM jsonb_array_elements(d->'tills') t;
        INSERT INTO savings.teller_policy (tenant_id, currency, withdrawal_approval_above, deposit_approval_above)
        VALUES (v_tid, v_ccy, (d#>>'{teller_policy,withdrawal_approval_above}')::numeric,
                (d#>>'{teller_policy,deposit_approval_above}')::numeric);

        FOR l IN SELECT * FROM jsonb_array_elements(d->'loan_products') LOOP
            INSERT INTO lending.loan_product (tenant_id, product_code, name, currency)
            VALUES (v_tid, l->>'code', btrim(l->>'name'), v_ccy);
            v_ver := gen_random_uuid();
            INSERT INTO lending.loan_product_version (tenant_id, version_id, product_code, version, interest_method, annual_rate,
                   min_principal, max_principal, min_term_months, max_term_months, upfront_fee_rate, allocation_strategy,
                   allocation_order, gl_principal, gl_interest_receivable, gl_interest_income, gl_fee_receivable, gl_fee_income,
                   gl_penalty_receivable, gl_penalty_income, gl_overpayment, gl_write_off, gl_write_off_recovery,
                   penalty_method, penalty_grace_days, penalty_flat, penalty_daily_rate, penalty_cap, arrears_tolerance, created_by)
            VALUES (v_tid, v_ver, l->>'code', 1, l->>'interest_method', (l->>'annual_rate')::numeric,
                   (l->>'min_principal')::numeric, (l->>'max_principal')::numeric, (l->>'min_term_months')::int,
                   (l->>'max_term_months')::int, coalesce((l->>'upfront_fee_rate')::numeric, 0), l->>'allocation_strategy',
                   ARRAY(SELECT jsonb_array_elements_text(l->'allocation_order'))::varchar[],
                   l#>>'{accounts,principal}', l#>>'{accounts,interest_receivable}', l#>>'{accounts,interest_income}',
                   l#>>'{accounts,fee_receivable}', l#>>'{accounts,fee_income}', l#>>'{accounts,penalty_receivable}',
                   l#>>'{accounts,penalty_income}', l#>>'{accounts,overpayment}', l#>>'{accounts,write_off}',
                   l#>>'{accounts,write_off_recovery}',
                   coalesce(l#>>'{penalty,method}', 'NONE'), coalesce((l#>>'{penalty,grace_days}')::int, 0),
                   (l#>>'{penalty,flat}')::numeric, (l#>>'{penalty,daily_rate}')::numeric, (l#>>'{penalty,cap}')::numeric,
                   coalesce((l->>'arrears_tolerance')::numeric, 0), 'onboarding:' || btrim(d->>'prepared_by'));
            -- maker: the preparer; checker: the reviewer (the version guard refuses the same person)
            UPDATE lending.loan_product_version SET status = 'ACTIVE', approved_by = 'onboarding:' || btrim(d->>'reviewed_by'),
                   activated_at = clock_timestamp()
             WHERE tenant_id = v_tid AND version_id = v_ver;
        END LOOP;

        INSERT INTO payments.mpesa_paybill (tenant_id, short_code, currency, branch_code, gl_clearing, gl_suspense, max_amount)
        SELECT v_tid, p->>'short_code', v_ccy, p->>'branch', p->>'clearing_account', p->>'suspense_account',
               coalesce((p->>'max_amount')::numeric, 150000)
          FROM jsonb_array_elements(coalesce(d#>'{mpesa,paybills}', '[]')) p;
        INSERT INTO payments.mpesa_b2c_account (tenant_id, short_code, currency, branch_code, gl_clearing, max_amount)
        SELECT v_tid, p->>'short_code', v_ccy, p->>'branch', p->>'clearing_account', coalesce((p->>'max_amount')::numeric, 250000)
          FROM jsonb_array_elements(coalesce(d#>'{mpesa,b2c_accounts}', '[]')) p;

        v_summary := jsonb_build_object(
            'tenant_id', v_tid, 'tenant_code', d#>>'{tenant,code}', 'dry_run', p_dry_run,
            'business_date', v_live,
            'periods', (SELECT jsonb_agg(period_id ORDER BY period_id) FROM ledger.accounting_period WHERE tenant_id = v_tid),
            'created', jsonb_build_object(
                'branches', (SELECT count(*) FROM tenancy.branch WHERE tenant_id = v_tid),
                'accounts', (SELECT count(*) FROM ledger.gl_account WHERE tenant_id = v_tid),
                'savings_products', (SELECT count(*) FROM savings.deposit_product WHERE tenant_id = v_tid),
                'tills', (SELECT count(*) FROM savings.till WHERE tenant_id = v_tid),
                'loan_products', (SELECT count(*) FROM lending.loan_product_version WHERE tenant_id = v_tid AND status = 'ACTIVE'),
                'paybills', (SELECT count(*) FROM payments.mpesa_paybill WHERE tenant_id = v_tid),
                'b2c_accounts', (SELECT count(*) FROM payments.mpesa_b2c_account WHERE tenant_id = v_tid)),
            'staff_for_identity_provider', (SELECT coalesce(jsonb_agg(jsonb_build_object('username', s->>'username', 'roles', s->'roles',
                                                     'branch', s->>'branch', 'tenant_id', v_tid) ORDER BY s->>'username'), '[]')
                                              FROM jsonb_array_elements(d->'staff') s),
            'warnings', v_warnings);

        -- run every deferred database check now, so a dry run proves as much as a real one
        SET CONSTRAINTS ALL IMMEDIATE;

        IF p_dry_run THEN
            RAISE EXCEPTION USING ERRCODE = 'OB001', MESSAGE = 'dry run';
        END IF;

        INSERT INTO onboarding.run (tenant_id, tenant_code, file_sha256, prepared_by, reviewed_by, applied_by, summary)
        VALUES (v_tid, d#>>'{tenant,code}', p_sha256, btrim(d->>'prepared_by'), btrim(d->>'reviewed_by'), btrim(p_applied_by), v_summary);
    EXCEPTION WHEN SQLSTATE 'OB001' THEN
        NULL;  -- the dry run's inserts are rolled back with the savepoint
    END;
    PERFORM set_config('app.tenant_id', coalesce(v_prev, ''), true);
    RETURN v_summary;
END $$;

REVOKE ALL ON SCHEMA onboarding FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA onboarding FROM PUBLIC;
