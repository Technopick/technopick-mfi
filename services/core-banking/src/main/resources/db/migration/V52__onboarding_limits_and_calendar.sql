-- Increment 59 (ADR-0059): till cash limits and the calendar of closed days in the onboarding file.
--
-- OB-L1  tills[].max_cash, when given, is an amount above zero; a till without one is warned about
-- OB-L2  calendar (optional): saturday_closed and sunday_closed are true or false; holidays are {date, name} after the
--        go-live date and within two years of it, one per date, named; no holidays is warned about
-- OB-L3  apply writes the limits (set by the reviewer) and the calendar in the same transaction, so a dry run proves them

ALTER FUNCTION onboarding.validate(jsonb) RENAME TO validate_base;

CREATE FUNCTION onboarding.validate_limits_and_calendar(d jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE sql STABLE
    SET search_path = pg_catalog
AS $$
    SELECT 'ERROR', 'tills', 'till ' || coalesce(t->>'code', '(missing)') || ': max_cash must be an amount above zero'
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(d->'tills') = 'array' THEN d->'tills' ELSE '[]' END) t
     WHERE t ? 'max_cash' AND (jsonb_typeof(t->'max_cash') IS DISTINCT FROM 'number' OR onboarding.num(t->'max_cash') <= 0
                               OR onboarding.num(t->'max_cash') <> round(onboarding.num(t->'max_cash'), 2))
    UNION ALL
    SELECT 'WARNING', 'tills', 'till ' || coalesce(t->>'code', '(missing)')
           || ' has no max_cash: the vault may fill it without limit (set it to the insurer''s cash-in-till cover)'
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(d->'tills') = 'array' THEN d->'tills' ELSE '[]' END) t
     WHERE NOT t ? 'max_cash'
    UNION ALL
    SELECT 'ERROR', 'calendar', 'calendar must be an object with saturday_closed, sunday_closed and holidays'
     WHERE d ? 'calendar' AND jsonb_typeof(d->'calendar') IS DISTINCT FROM 'object'
    UNION ALL
    SELECT 'ERROR', 'calendar', 'calendar.' || k || ' must be true or false'
      FROM unnest(ARRAY['saturday_closed', 'sunday_closed']) k
     WHERE jsonb_typeof(d->'calendar') = 'object' AND d->'calendar' ? k AND jsonb_typeof(d->'calendar'->k) IS DISTINCT FROM 'boolean'
    UNION ALL
    SELECT 'ERROR', 'calendar', 'calendar.holidays must be a list'
     WHERE jsonb_typeof(d->'calendar') = 'object' AND d->'calendar' ? 'holidays'
       AND jsonb_typeof(d#>'{calendar,holidays}') IS DISTINCT FROM 'array'
    UNION ALL
    SELECT 'ERROR', 'calendar', 'holiday ' || coalesce(h->>'date', '(no date)') || ': ' || problem
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(d#>'{calendar,holidays}') = 'array' THEN d#>'{calendar,holidays}' ELSE '[]' END) h
     CROSS JOIN LATERAL (
        SELECT 'the date must be YYYY-MM-DD' AS problem
         WHERE coalesce(h->>'date', '') !~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$'
        UNION ALL
        SELECT 'needs a name of at least 3 characters' WHERE length(btrim(coalesce(h->>'name', ''))) < 3
        UNION ALL
        SELECT 'must be after the go-live date and within two years of it'
         WHERE coalesce(h->>'date', '') ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$'
           AND coalesce(d->>'go_live_date', '') ~ '^\d{4}-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])$'
           AND ((h->>'date')::date <= (d->>'go_live_date')::date OR (h->>'date')::date > (d->>'go_live_date')::date + 731)) x
    UNION ALL
    SELECT 'ERROR', 'calendar', 'holiday ' || (h->>'date') || ' appears ' || count(*) || ' times'
      FROM jsonb_array_elements(CASE WHEN jsonb_typeof(d#>'{calendar,holidays}') = 'array' THEN d#>'{calendar,holidays}' ELSE '[]' END) h
     GROUP BY h->>'date' HAVING count(*) > 1
    UNION ALL
    SELECT 'WARNING', 'calendar', 'no public holidays entered: instalments due on holidays will count as late until they are added'
     WHERE jsonb_array_length(CASE WHEN jsonb_typeof(d#>'{calendar,holidays}') = 'array' THEN d#>'{calendar,holidays}' ELSE '[]' END) = 0
$$;

CREATE FUNCTION onboarding.validate(d jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE sql VOLATILE
    SET search_path = pg_catalog
AS $$
    SELECT * FROM (SELECT * FROM onboarding.validate_base(d)
                   UNION ALL SELECT * FROM onboarding.validate_limits_and_calendar(d)) p
     ORDER BY 1, 2, 3
$$;

-- OB-L3: the V43 apply, writing the limits and the calendar too.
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
