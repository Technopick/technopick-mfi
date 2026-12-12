-- =============================================================================
-- V59 (increment 66, ADR-0066): posting M-Pesa charges and bank transfers from the statement, and
-- statement days not signed off.
--
--   P1  finance sets, per M-Pesa account, the expense account for M-Pesa charges and the bank account that
--       transfers go to (paybill) or come from (B2C funding): active, postable, in the tenant's currency,
--       not control accounts, not the clearing account; auto_post is off by default
--   P2  a statement posting is one MPESA_STATEMENT entry per statement and category (CHARGE, TRANSFER,
--       FUNDING), dated the statement date, with exactly two lines: the clearing account moved by the net of
--       the category's lines, and the configured account moved the other way; the lines it accounts for are
--       linked to it and add up to it (V35 R4); one per statement and category
--   P3  a statement with postings is withdrawn only after each posting is reversed by its mirror entry;
--       postings are never changed otherwise or deleted
--   O1  a day is overdue for an M-Pesa account when it is at least grace_days before the last closed business
--       day and no statement for it is signed off; days are counted from track_from (or the account's first
--       statement); at most 400 days are looked at
-- =============================================================================

-- P1 -------------------------------------------------------------------------
CREATE TABLE payments.statement_posting_settings (
    tenant_id     uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    account_kind  varchar(8)    NOT NULL CHECK (account_kind IN ('PAYBILL', 'B2C')),
    short_code    varchar(12)   NOT NULL,
    gl_charges    varchar(40)   NOT NULL,
    gl_bank       varchar(40)   NOT NULL,
    auto_post     boolean       NOT NULL DEFAULT false,
    set_by        varchar(100)  NOT NULL,
    set_at        timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, account_kind, short_code),
    FOREIGN KEY (tenant_id, gl_charges) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, gl_bank) REFERENCES ledger.gl_account (tenant_id, account_code)
);

CREATE FUNCTION payments.check_statement_posting_settings() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_clearing varchar;
    v_ccy      char(3);
    c ledger.gl_account%ROWTYPE;
    b ledger.gl_account%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_SETTINGS: settings are changed, never deleted' USING ERRCODE = 'P0001';
    END IF;
    v_clearing := payments.statement_clearing_account(NEW.tenant_id, NEW.account_kind, NEW.short_code);
    IF v_clearing IS NULL THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_SETTINGS: no % short code %', NEW.account_kind, NEW.short_code USING ERRCODE = 'P0001';
    END IF;
    SELECT base_currency INTO v_ccy FROM tenancy.tenant WHERE tenant_id = NEW.tenant_id;
    SELECT * INTO c FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_charges;
    SELECT * INTO b FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.gl_bank;
    IF c.account_class <> 'EXPENSE' OR NOT c.postable OR c.status <> 'ACTIVE' OR c.currency <> v_ccy
       OR ledger.is_control_account(NEW.tenant_id, NEW.gl_charges) THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_SETTINGS: % must be an active, postable % expense account that is not a control account',
            NEW.gl_charges, v_ccy USING ERRCODE = 'P0001';
    END IF;
    IF b.account_class <> 'ASSET' OR NOT b.postable OR b.status <> 'ACTIVE' OR b.currency <> v_ccy OR NEW.gl_bank = v_clearing
       OR ledger.is_control_account(NEW.tenant_id, NEW.gl_bank) THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_SETTINGS: % must be an active, postable % asset account other than the clearing account and not a control account',
            NEW.gl_bank, v_ccy USING ERRCODE = 'P0001';
    END IF;
    NEW.set_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER statement_posting_settings_check BEFORE INSERT OR UPDATE OR DELETE ON payments.statement_posting_settings
    FOR EACH ROW EXECUTE FUNCTION payments.check_statement_posting_settings();

-- P2, P3 -----------------------------------------------------------------------
CREATE TABLE payments.statement_posting (
    tenant_id          uuid          NOT NULL,
    upload_id          uuid          NOT NULL,
    category           varchar(12)   NOT NULL CHECK (category IN ('CHARGE', 'TRANSFER', 'FUNDING')),
    entry_id           uuid          NOT NULL,
    gl_counter         varchar(40)   NOT NULL,
    amount             numeric(19,4) NOT NULL CHECK (amount <> 0),
    line_count         int           NOT NULL CHECK (line_count > 0),
    posted_by          varchar(100)  NOT NULL,
    posted_at          timestamptz   NOT NULL DEFAULT clock_timestamp(),
    reversal_entry_id  uuid,
    reversed_by        varchar(100),
    reversed_at        timestamptz,
    PRIMARY KEY (tenant_id, upload_id, category),
    CONSTRAINT statement_posting_entry UNIQUE (tenant_id, entry_id),
    FOREIGN KEY (tenant_id, upload_id) REFERENCES payments.statement_upload (tenant_id, upload_id),
    FOREIGN KEY (tenant_id, entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id),
    FOREIGN KEY (tenant_id, reversal_entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id),
    CHECK ((reversal_entry_id IS NULL) = (reversed_by IS NULL) AND (reversed_by IS NULL) = (reversed_at IS NULL))
);

CREATE FUNCTION payments.guard_statement_posting() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    u payments.statement_upload%ROWTYPE;
    s payments.statement_posting_settings%ROWTYPE;
    e ledger.journal_entry%ROWTYPE;
    r ledger.journal_entry%ROWTYPE;
    v_lines int;
    v_clearing numeric;
    v_counter numeric;
    v_expected varchar;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_FINAL: statement postings are reversed, never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO u FROM payments.statement_upload WHERE tenant_id = NEW.tenant_id AND upload_id = NEW.upload_id;
    IF u.status <> 'OPEN' THEN
        RAISE EXCEPTION 'STATEMENT_IMMUTABLE: statement is %', u.status USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF OLD.reversal_entry_id IS NOT NULL
           OR (to_jsonb(NEW) - 'reversal_entry_id' - 'reversed_by' - 'reversed_at')
              IS DISTINCT FROM (to_jsonb(OLD) - 'reversal_entry_id' - 'reversed_by' - 'reversed_at') THEN
            RAISE EXCEPTION 'STATEMENT_POSTING_FINAL: a posting is only reversed, once' USING ERRCODE = 'P0001';
        END IF;
        SELECT * INTO r FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.reversal_entry_id;
        IF r.reverses_entry_id IS DISTINCT FROM NEW.entry_id OR r.source <> 'MPESA_STATEMENT' THEN
            RAISE EXCEPTION 'STATEMENT_POSTING_REVERSAL: the reversal must be the MPESA_STATEMENT entry that reverses %', NEW.entry_id
                USING ERRCODE = 'P0001';
        END IF;
        NEW.reversed_at := clock_timestamp();
        RETURN NEW;
    END IF;
    SELECT * INTO s FROM payments.statement_posting_settings
     WHERE tenant_id = NEW.tenant_id AND account_kind = u.account_kind AND short_code = u.short_code;
    v_expected := CASE WHEN NEW.category = 'CHARGE' THEN s.gl_charges ELSE s.gl_bank END;
    IF s.tenant_id IS NULL OR NEW.gl_counter IS DISTINCT FROM v_expected
       OR (NEW.category = 'FUNDING' AND u.account_kind <> 'B2C') THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_ACCOUNT: % lines of % % post against the configured account', NEW.category,
            u.account_kind, u.short_code USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO e FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    SELECT count(*),
           COALESCE(sum(CASE WHEN account_code = u.gl_clearing THEN CASE side WHEN 'D' THEN amount ELSE -amount END END), 0),
           COALESCE(sum(CASE WHEN account_code = NEW.gl_counter THEN CASE side WHEN 'D' THEN amount ELSE -amount END END), 0)
      INTO v_lines, v_clearing, v_counter
      FROM ledger.journal_line WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    IF e.source <> 'MPESA_STATEMENT' OR e.business_date <> u.statement_date OR e.reverses_entry_id IS NOT NULL
       OR v_lines <> 2 OR v_clearing <> NEW.amount OR v_counter <> -NEW.amount THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_ENTRY: the entry must be an MPESA_STATEMENT entry dated % moving % by % against %',
            u.statement_date, u.gl_clearing, NEW.amount, NEW.gl_counter USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER statement_posting_guard BEFORE INSERT OR UPDATE OR DELETE ON payments.statement_posting
    FOR EACH ROW EXECUTE FUNCTION payments.guard_statement_posting();

-- At commit: the posting accounts for exactly line_count live lines of its category on its statement,
-- and they add up to its amount.
CREATE FUNCTION payments.check_statement_posting_lines() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_count int;
    v_sum numeric;
    v_other int;
BEGIN
    IF NEW.reversal_entry_id IS NOT NULL THEN
        RETURN NULL;
    END IF;
    SELECT count(*), COALESCE(sum(paid_in - withdrawn), 0), count(*) FILTER (WHERE category <> NEW.category OR upload_id <> NEW.upload_id)
      INTO v_count, v_sum, v_other
      FROM payments.statement_line
     WHERE tenant_id = NEW.tenant_id AND journal_entry_id = NEW.entry_id AND active;
    IF v_count <> NEW.line_count OR v_sum <> NEW.amount OR v_other > 0 THEN
        RAISE EXCEPTION 'STATEMENT_POSTING_LINES: the posting accounts for % line(s) totalling %, its lines are % totalling %',
            NEW.line_count, NEW.amount, v_count, v_sum USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER statement_posting_lines AFTER INSERT OR UPDATE ON payments.statement_posting
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION payments.check_statement_posting_lines();

-- P3: no withdrawal while a posting stands.
CREATE FUNCTION payments.check_statement_withdrawal_postings() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.status = 'WITHDRAWN' AND OLD.status <> 'WITHDRAWN'
       AND EXISTS (SELECT 1 FROM payments.statement_posting WHERE tenant_id = NEW.tenant_id AND upload_id = NEW.upload_id
                                                             AND reversal_entry_id IS NULL) THEN
        RAISE EXCEPTION 'STATEMENT_POSTINGS_STANDING: reverse the charges and transfers posted from this statement before withdrawing it'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER statement_withdrawal_postings BEFORE UPDATE ON payments.statement_upload
    FOR EACH ROW EXECUTE FUNCTION payments.check_statement_withdrawal_postings();

-- O1 -------------------------------------------------------------------------
CREATE TABLE payments.statement_alert_settings (
    tenant_id   uuid          NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    grace_days  int           NOT NULL DEFAULT 2 CHECK (grace_days BETWEEN 1 AND 30),
    track_from  date,
    set_by      varchar(100)  NOT NULL,
    set_at      timestamptz   NOT NULL DEFAULT clock_timestamp()
);

CREATE FUNCTION payments.statement_days_overdue(p_tenant uuid)
    RETURNS TABLE (account_kind varchar, short_code varchar, statement_date date, upload_status varchar)
    LANGUAGE sql STABLE
AS $$
    WITH last_closed AS (
        SELECT max(business_date) AS d FROM ledger.eod_run WHERE tenant_id = p_tenant AND status = 'COMPLETED'
    ), cfg AS (
        SELECT COALESCE((SELECT grace_days FROM payments.statement_alert_settings WHERE tenant_id = p_tenant), 2) AS grace,
               (SELECT track_from FROM payments.statement_alert_settings WHERE tenant_id = p_tenant) AS track_from
    ), accounts AS (
        SELECT 'PAYBILL'::varchar AS kind, p.short_code FROM payments.mpesa_paybill p WHERE p.tenant_id = p_tenant AND p.active
        UNION ALL
        SELECT 'B2C', b.short_code FROM payments.mpesa_b2c_account b WHERE b.tenant_id = p_tenant AND b.active
    ), ranges AS (
        SELECT a.kind, a.short_code,
               COALESCE(cfg.track_from, (SELECT min(u.statement_date) FROM payments.statement_upload u
                                          WHERE u.tenant_id = p_tenant AND u.account_kind = a.kind AND u.short_code = a.short_code
                                            AND u.status <> 'WITHDRAWN')) AS first_day,
               last_closed.d - cfg.grace AS last_day
          FROM accounts a, cfg, last_closed
    )
    SELECT r.kind, r.short_code, d::date,
           (SELECT u.status FROM payments.statement_upload u
             WHERE u.tenant_id = p_tenant AND u.account_kind = r.kind AND u.short_code = r.short_code
               AND u.statement_date = d::date AND u.status <> 'WITHDRAWN')::varchar
      FROM ranges r
      CROSS JOIN LATERAL generate_series(GREATEST(r.first_day, r.last_day - 399), r.last_day, interval '1 day') d
     WHERE r.first_day IS NOT NULL AND r.last_day IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM payments.statement_upload u
                        WHERE u.tenant_id = p_tenant AND u.account_kind = r.kind AND u.short_code = r.short_code
                          AND u.statement_date = d::date AND u.status = 'SIGNED_OFF')
$$;

-- The monitoring snapshot (V42) gains the count of overdue statement days.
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
          FROM payments.statement_days_overdue(t.tenant_id);
    END LOOP;
    PERFORM set_config('app.tenant_id', coalesce(v_prev, ''), true);
END $$;
REVOKE ALL ON FUNCTION ops.health_snapshot() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ops.health_snapshot() TO mfi_app;

-- Row-level security and grants -------------------------------------------------
ALTER TABLE payments.statement_posting_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE payments.statement_posting_settings FORCE ROW LEVEL SECURITY;
ALTER TABLE payments.statement_posting ENABLE ROW LEVEL SECURITY;
ALTER TABLE payments.statement_posting FORCE ROW LEVEL SECURITY;
ALTER TABLE payments.statement_alert_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE payments.statement_alert_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON payments.statement_posting_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON payments.statement_posting
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON payments.statement_alert_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON payments.statement_posting_settings TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON payments.statement_posting TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON payments.statement_alert_settings TO mfi_app;
GRANT EXECUTE ON FUNCTION payments.statement_days_overdue(uuid) TO mfi_app;
