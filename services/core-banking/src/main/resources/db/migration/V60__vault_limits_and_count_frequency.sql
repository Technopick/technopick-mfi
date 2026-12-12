-- =============================================================================
-- V60 (increment 67, ADR-0067): vault cash limits, a required vault count frequency, and alerts for tills
-- and vaults over their limits.
--
--   VL1 a branch vault may have a cash limit (the most cash it should hold overnight, e.g. the safe's insurance
--       cover): a positive amount; never removed, only changed. Cash returned from tills is never refused (it has
--       to go somewhere): a vault over its limit is shown and alerted, and the excess is banked
--   VL2 vaults must be counted (a confirmed count, V48) at least every `every_days` closed business days, 7 by
--       default; a vault never counted is due `every_days` closed days after track_from (or the tenant's first
--       closed day); a vault is overdue when its due date is on or before the last closed day
--   VL3 the monitoring snapshot (V42, V59) gains tills_over_limit, vaults_over_limit and vault_counts_overdue
--   OB-V onboarding: branch_cash[].max_cash, when given, is an amount above zero and is written as the vault
--       limit by apply (set by the reviewer); a branch vault without one is warned about
-- =============================================================================

-- VL1 ------------------------------------------------------------------------
CREATE TABLE savings.vault_limit (
    tenant_id    uuid          NOT NULL,
    branch_code  varchar(16)   NOT NULL,
    currency     char(3)       NOT NULL,
    max_cash     numeric(19,2) NOT NULL CHECK (max_cash > 0),
    updated_by   varchar(100)  NOT NULL,
    updated_at   timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, branch_code, currency),
    FOREIGN KEY (tenant_id, branch_code, currency) REFERENCES savings.branch_cash_account (tenant_id, branch_code, currency)
);

CREATE FUNCTION savings.guard_vault_limit() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'VAULT_LIMIT_DELETE: a vault limit is changed, never removed' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'UPDATE' AND (NEW.branch_code, NEW.currency) IS DISTINCT FROM (OLD.branch_code, OLD.currency) THEN
        RAISE EXCEPTION 'VAULT_LIMIT_IMMUTABLE: the vault of a limit never changes' USING ERRCODE = 'P0001';
    END IF;
    NEW.updated_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER vault_limit_guard BEFORE INSERT OR UPDATE OR DELETE ON savings.vault_limit
    FOR EACH ROW EXECUTE FUNCTION savings.guard_vault_limit();

-- VL2 ------------------------------------------------------------------------
CREATE TABLE savings.vault_count_policy (
    tenant_id   uuid          NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    every_days  int           NOT NULL DEFAULT 7 CHECK (every_days BETWEEN 1 AND 31),
    track_from  date,
    set_by      varchar(100)  NOT NULL,
    set_at      timestamptz   NOT NULL DEFAULT clock_timestamp()
);

-- Every branch vault with its last confirmed count and the closed business day by which the next one is due.
CREATE FUNCTION savings.vault_count_due(p_tenant uuid)
    RETURNS TABLE (branch_code varchar, currency char(3), last_counted date, due_by date, last_closed date, overdue_days int)
    LANGUAGE sql STABLE
AS $$
    WITH cfg AS (
        SELECT COALESCE((SELECT every_days FROM savings.vault_count_policy WHERE tenant_id = p_tenant), 7) AS every_days,
               COALESCE((SELECT track_from FROM savings.vault_count_policy WHERE tenant_id = p_tenant),
                        (SELECT min(business_date) FROM ledger.eod_run WHERE tenant_id = p_tenant AND status = 'COMPLETED')) AS start,
               (SELECT max(business_date) FROM ledger.eod_run WHERE tenant_id = p_tenant AND status = 'COMPLETED') AS last_closed
    ), v AS (
        SELECT b.branch_code, b.currency,
               (SELECT max(c.business_date) FROM savings.vault_count c
                 WHERE c.tenant_id = b.tenant_id AND c.branch_code = b.branch_code AND c.currency = b.currency
                   AND c.status = 'CONFIRMED') AS last_counted
          FROM savings.branch_cash_account b WHERE b.tenant_id = p_tenant
    )
    SELECT v.branch_code, v.currency, v.last_counted,
           COALESCE(v.last_counted, cfg.start - 1) + cfg.every_days AS due_by, cfg.last_closed,
           GREATEST(cfg.last_closed - (COALESCE(v.last_counted, cfg.start - 1) + cfg.every_days) + 1, 0) AS overdue_days
      FROM v, cfg
     WHERE cfg.start IS NOT NULL
$$;

CREATE FUNCTION savings.vault_counts_overdue(p_tenant uuid)
    RETURNS TABLE (branch_code varchar, currency char(3), last_counted date, due_by date, overdue_days int)
    LANGUAGE sql STABLE
AS $$
    SELECT d.branch_code, d.currency, d.last_counted, d.due_by, d.overdue_days
      FROM savings.vault_count_due(p_tenant) d WHERE d.overdue_days > 0
$$;

-- VL3 ------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION ops.health_snapshot()
    RETURNS TABLE (tenant_code varchar, metric text, value numeric)
    LANGUAGE plpgsql VOLATILE SECURITY DEFINER
    SET search_path = pg_catalog
AS $$
DECLARE
    v_prev text := current_setting('app.tenant_id', true);
    t record;
BEGIN
    FOR t IN SELECT x.tenant_id, x.code, x.time_zone FROM tenancy.tenant x WHERE x.status = 'ACTIVE' ORDER BY x.code LOOP
        PERFORM set_config('app.tenant_id', t.tenant_id::text, true);
        RETURN QUERY
        -- the open business date against today in the tenant's time zone (0 or -1 when up to date)
        -- (NULL when the tenant has no business date yet)
        SELECT t.code, 'eod_days_behind'::text,
               (SELECT ((now() AT TIME ZONE t.time_zone)::date - b.current_date_)::numeric
                  FROM tenancy.business_date b WHERE b.tenant_id = t.tenant_id)
        UNION ALL
        SELECT t.code, 'eod_running_seconds',
               coalesce(max(extract(epoch FROM now() - r.started_at)), 0)::numeric
          FROM ledger.eod_run r WHERE r.tenant_id = t.tenant_id AND r.status = 'RUNNING'
        UNION ALL
        SELECT t.code, 'eod_last_attempt_failed',
               coalesce((SELECT CASE WHEN a.outcome IN ('FAILED', 'BLOCKED', 'INTERRUPTED') THEN 1 ELSE 0 END
                           FROM ledger.eod_attempt a WHERE a.tenant_id = t.tenant_id
                          ORDER BY a.attempt_id DESC LIMIT 1), 0)::numeric
        UNION ALL
        -- reconciliation differences recorded at the latest close
        SELECT t.code, 'reconciliation_differences', count(*)::numeric
          FROM ledger.reconciliation_result r
         WHERE r.tenant_id = t.tenant_id AND r.difference <> 0
           AND r.business_date = (SELECT max(x.business_date) FROM ledger.reconciliation_result x WHERE x.tenant_id = t.tenant_id)
        UNION ALL
        SELECT t.code, 'outbox_unpublished', count(*)::numeric
          FROM messaging.outbox_event o WHERE o.tenant_id = t.tenant_id AND o.published_at IS NULL
        UNION ALL
        SELECT t.code, 'outbox_oldest_unpublished_seconds',
               coalesce(extract(epoch FROM now() - min(o.occurred_at)), 0)::numeric
          FROM messaging.outbox_event o WHERE o.tenant_id = t.tenant_id AND o.published_at IS NULL
        UNION ALL
        -- SMS that should have gone more than 15 minutes ago, and SMS that failed in the last day
        SELECT t.code, 'sms_overdue', count(*)::numeric
          FROM notify.sms_message m
         WHERE m.tenant_id = t.tenant_id AND m.status IN ('QUEUED', 'DISPATCHED') AND m.not_before < now() - interval '15 minutes'
        UNION ALL
        SELECT t.code, 'sms_failed_24h', count(*)::numeric
          FROM notify.sms_message m WHERE m.tenant_id = t.tenant_id AND m.status = 'FAILED' AND m.failed_at > now() - interval '24 hours'
        UNION ALL
        -- loan payouts sent to M-Pesa whose outcome is still unknown after 15 minutes
        SELECT t.code, 'b2c_outcome_unknown', count(*)::numeric
          FROM payments.b2c_disbursement d
         WHERE d.tenant_id = t.tenant_id AND d.status IN ('DISPATCHED', 'SUBMITTED') AND d.updated_at < now() - interval '15 minutes'
        UNION ALL
        -- M-Pesa statement days past their grace period with no signed-off statement (ADR-0066)
        SELECT t.code, 'mpesa_statement_days_overdue', count(*)::numeric
          FROM payments.statement_days_overdue(t.tenant_id)
        UNION ALL
        -- tills holding more cash than their limit, vaults likewise, and vaults whose count is overdue (ADR-0067)
        SELECT t.code, 'tills_over_limit', count(*)::numeric
          FROM savings.till_limit l
         WHERE l.tenant_id = t.tenant_id AND savings.till_cash(l.tenant_id, l.till_id) > l.max_cash
        UNION ALL
        SELECT t.code, 'vaults_over_limit', count(*)::numeric
          FROM savings.vault_limit l
         WHERE l.tenant_id = t.tenant_id AND savings.vault_cash(l.tenant_id, l.branch_code, l.currency) > l.max_cash
        UNION ALL
        SELECT t.code, 'vault_counts_overdue', count(*)::numeric
          FROM savings.vault_counts_overdue(t.tenant_id);
    END LOOP;
    PERFORM set_config('app.tenant_id', coalesce(v_prev, ''), true);
END $$;
REVOKE ALL ON FUNCTION ops.health_snapshot() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ops.health_snapshot() TO mfi_app;

-- OB-V -----------------------------------------------------------------------
CREATE FUNCTION onboarding.validate_vault_limits(d jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE sql STABLE
    SET search_path = pg_catalog
AS $$
    SELECT 'ERROR', 'branch_cash', 'vault ' || coalesce(c->>'branch', '(missing)') || ': max_cash must be an amount above zero'
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(d->'branch_cash') = 'array' THEN d->'branch_cash' ELSE '[]' END) c
     WHERE c ? 'max_cash' AND (jsonb_typeof(c->'max_cash') IS DISTINCT FROM 'number' OR onboarding.num(c->'max_cash') <= 0
                               OR onboarding.num(c->'max_cash') <> round(onboarding.num(c->'max_cash'), 2))
    UNION ALL
    SELECT 'WARNING', 'branch_cash', 'vault ' || coalesce(c->>'branch', '(missing)')
           || ' has no max_cash: it will not be flagged when it holds too much (set it to the safe''s insurance cover)'
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(d->'branch_cash') = 'array' THEN d->'branch_cash' ELSE '[]' END) c
     WHERE NOT c ? 'max_cash'
$$;

CREATE OR REPLACE FUNCTION onboarding.validate(d jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE sql VOLATILE
    SET search_path = pg_catalog
AS $$
    SELECT * FROM (SELECT * FROM onboarding.validate_base(d)
                   UNION ALL SELECT * FROM onboarding.validate_limits_and_calendar(d)
                   UNION ALL SELECT * FROM onboarding.validate_vault_limits(d)) p
     ORDER BY 1, 2, 3
$$;

-- The V52 apply, writing the vault limits too.
CREATE OR REPLACE FUNCTION onboarding.apply(d jsonb, p_sha256 text, p_applied_by text, p_dry_run boolean)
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

        -- V52: the calendar of closed days
        IF jsonb_typeof(d->'calendar') = 'object' THEN
            INSERT INTO tenancy.calendar_settings (tenant_id, saturday_closed, sunday_closed, updated_by)
            VALUES (v_tid, coalesce((d#>>'{calendar,saturday_closed}')::boolean, false),
                    coalesce((d#>>'{calendar,sunday_closed}')::boolean, false), 'onboarding:' || btrim(d->>'reviewed_by'));
            INSERT INTO tenancy.holiday (tenant_id, holiday_id, holiday_date, name, added_by)
            SELECT v_tid, gen_random_uuid(), (h->>'date')::date, btrim(h->>'name'), 'onboarding:' || btrim(d->>'prepared_by')
              FROM jsonb_array_elements(coalesce(d#>'{calendar,holidays}', '[]')) h;
        END IF;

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
        -- V52: till cash limits, set by the reviewer of the file
        INSERT INTO savings.till_limit (tenant_id, till_id, max_cash, updated_by)
        SELECT v_tid, s.till_id, (t->>'max_cash')::numeric, 'onboarding:' || btrim(d->>'reviewed_by')
          FROM jsonb_array_elements(d->'tills') t
          JOIN savings.till s ON s.tenant_id = v_tid AND s.till_code = t->>'code'
         WHERE t ? 'max_cash';
        -- V60: branch vault cash limits, set by the reviewer of the file
        INSERT INTO savings.vault_limit (tenant_id, branch_code, currency, max_cash, updated_by)
        SELECT v_tid, c->>'branch', v_ccy, (c->>'max_cash')::numeric, 'onboarding:' || btrim(d->>'reviewed_by')
          FROM jsonb_array_elements(d->'branch_cash') c
         WHERE c ? 'max_cash';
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
                'till_limits', (SELECT count(*) FROM savings.till_limit WHERE tenant_id = v_tid),
                'vault_limits', (SELECT count(*) FROM savings.vault_limit WHERE tenant_id = v_tid),
                'holidays', (SELECT count(*) FROM tenancy.holiday WHERE tenant_id = v_tid),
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

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA onboarding FROM PUBLIC;

-- Row-level security and grants -------------------------------------------------
ALTER TABLE savings.vault_limit ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.vault_limit FORCE ROW LEVEL SECURITY;
ALTER TABLE savings.vault_count_policy ENABLE ROW LEVEL SECURITY;
ALTER TABLE savings.vault_count_policy FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON savings.vault_limit
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON savings.vault_count_policy
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON savings.vault_limit TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON savings.vault_count_policy TO mfi_app;
GRANT EXECUTE ON FUNCTION savings.vault_count_due(uuid), savings.vault_counts_overdue(uuid) TO mfi_app;
