-- =============================================================================
-- V58 (increment 65, ADR-0065): auto-reversing and recurring manual journals.
--
--   R1  a manual journal may carry reverse_on, a date after its own date and within 366 days of it; the
--       request, including reverse_on, never changes once made
--   R2  the reversal of a posted journal is one MANUAL_REVERSAL entry, dated on or after reverse_on, whose
--       lines are the journal's lines with debit and credit swapped; one per journal; never changed or deleted
--   S1  a recurring journal is a template (2-50 balanced lines on non-control accounts) with a schedule:
--       every 1, 3, 6 or 12 months from the start month, on a day of the month (clamped to the month's last
--       day), from a start date to an optional end date; optionally reversed the next day
--   S2  a template starts PENDING; a different person activates or rejects it (a rejection needs a reason);
--       an active template can be ended with a reason; the request never changes; nothing is deleted
--   S3  end of day posts an active template's journal on each occurrence date: one manual journal per
--       template and date, dated that date, requested by the template's requester and decided by its
--       approver, with exactly the template's lines and its reversal date
--   F1  an occurrence or reversal that cannot be posted is recorded as a failure (end of day carries on);
--       failures are kept
-- =============================================================================

-- S1, S2 ---------------------------------------------------------------------
CREATE TABLE ledger.recurring_journal (
    tenant_id         uuid          NOT NULL,
    recurring_id      uuid          NOT NULL,
    idempotency_key   varchar(80)   NOT NULL,
    narrative         varchar(300)  NOT NULL CHECK (narrative IS NOT NULL AND length(btrim(narrative)) >= 10),
    interval_months   int           NOT NULL CHECK (interval_months IN (1, 3, 6, 12)),
    day_of_month      int           NOT NULL CHECK (day_of_month BETWEEN 1 AND 31),
    start_date        date          NOT NULL,
    end_date          date,
    reverse_next_day  boolean       NOT NULL DEFAULT false,
    status            varchar(16)   NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'ACTIVE', 'REJECTED', 'ENDED')),
    requested_by      varchar(100)  NOT NULL,
    requested_at      timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by        varchar(100),
    decided_at        timestamptz,
    decision_reason   varchar(300),
    ended_by          varchar(100),
    ended_at          timestamptz,
    end_reason        varchar(300),
    PRIMARY KEY (tenant_id, recurring_id),
    CONSTRAINT recurring_journal_key UNIQUE (tenant_id, idempotency_key),
    CHECK (end_date IS NULL OR end_date >= start_date),
    CHECK (decided_by IS NULL OR decided_by <> requested_by),
    CHECK ((status = 'PENDING') = (decided_by IS NULL)),
    CHECK (status <> 'REJECTED' OR (decision_reason IS NOT NULL AND length(btrim(decision_reason)) >= 3)),
    CHECK ((status = 'ENDED') = (ended_by IS NOT NULL)),
    CHECK (status <> 'ENDED' OR (end_reason IS NOT NULL AND length(btrim(end_reason)) >= 3))
);

CREATE TABLE ledger.recurring_journal_line (
    tenant_id     uuid          NOT NULL,
    recurring_id  uuid          NOT NULL,
    line_no       int           NOT NULL CHECK (line_no BETWEEN 1 AND 50),
    account_code  varchar(40)   NOT NULL,
    side          char(1)       NOT NULL CHECK (side IN ('D', 'C')),
    amount        numeric(19,4) NOT NULL CHECK (amount > 0),
    currency      char(3)       NOT NULL,
    branch_code   varchar(16)   NOT NULL,
    narrative     varchar(200),
    PRIMARY KEY (tenant_id, recurring_id, line_no),
    FOREIGN KEY (tenant_id, recurring_id) REFERENCES ledger.recurring_journal (tenant_id, recurring_id),
    FOREIGN KEY (tenant_id, account_code) REFERENCES ledger.gl_account (tenant_id, account_code),
    FOREIGN KEY (tenant_id, branch_code) REFERENCES tenancy.branch (tenant_id, branch_code)
);

-- Is p_d an occurrence date of the schedule? (Mirrored by RecurringSchedule in Java.)
CREATE FUNCTION ledger.recurring_due(p_start date, p_interval int, p_day int, p_end date, p_d date) RETURNS boolean
    LANGUAGE sql IMMUTABLE
AS $$
    SELECT p_d >= p_start
       AND (p_end IS NULL OR p_d <= p_end)
       AND mod((extract(year FROM p_d)::int * 12 + extract(month FROM p_d)::int)
             - (extract(year FROM p_start)::int * 12 + extract(month FROM p_start)::int), p_interval) = 0
       AND extract(day FROM p_d)::int
           = least(p_day, extract(day FROM (date_trunc('month', p_d) + interval '1 month - 1 day'))::int)
$$;

CREATE FUNCTION ledger.check_recurring_journal_line() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    a ledger.gl_account%ROWTYPE;
BEGIN
    IF (SELECT status FROM ledger.recurring_journal WHERE tenant_id = NEW.tenant_id AND recurring_id = NEW.recurring_id)
       <> 'PENDING' THEN
        RAISE EXCEPTION 'RECURRING_JOURNAL_FINAL: lines are added only while the template is pending' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO a FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.account_code;
    IF NOT a.postable OR a.status <> 'ACTIVE' OR a.currency <> NEW.currency THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_ACCOUNT: % is not an active postable % account', NEW.account_code, NEW.currency
            USING ERRCODE = 'P0001';
    END IF;
    IF ledger.is_control_account(NEW.tenant_id, NEW.account_code) THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_CONTROL_ACCOUNT: % is a control account; it changes only through its business flows',
            NEW.account_code USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER recurring_journal_line_check BEFORE INSERT ON ledger.recurring_journal_line
    FOR EACH ROW EXECUTE FUNCTION ledger.check_recurring_journal_line();
CREATE TRIGGER recurring_journal_line_immutable BEFORE UPDATE OR DELETE ON ledger.recurring_journal_line
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_mutation();

CREATE FUNCTION ledger.check_recurring_journal_shape() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_lines int;
    v_unbalanced int;
BEGIN
    SELECT count(*) INTO v_lines FROM ledger.recurring_journal_line WHERE tenant_id = NEW.tenant_id AND recurring_id = NEW.recurring_id;
    SELECT count(*) INTO v_unbalanced FROM (
        SELECT currency FROM ledger.recurring_journal_line WHERE tenant_id = NEW.tenant_id AND recurring_id = NEW.recurring_id
         GROUP BY currency HAVING sum(CASE side WHEN 'D' THEN amount ELSE -amount END) <> 0) u;
    IF v_lines < 2 OR v_unbalanced > 0 THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_UNBALANCED: % line(s), % currency(ies) out of balance', v_lines, v_unbalanced
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER recurring_journal_shape AFTER INSERT ON ledger.recurring_journal
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_recurring_journal_shape();

CREATE FUNCTION ledger.guard_recurring_journal() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'RECURRING_JOURNAL_FINAL: recurring journals are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
        IF NEW.status <> 'PENDING' THEN
            RAISE EXCEPTION 'RECURRING_JOURNAL_STATUS: recurring journals start PENDING' USING ERRCODE = 'P0001';
        END IF;
        IF v_today IS NULL OR NEW.start_date < v_today THEN
            RAISE EXCEPTION 'RECURRING_JOURNAL_SCHEDULE: the start date % is before the business date %', NEW.start_date, v_today
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.recurring_id, NEW.idempotency_key, NEW.narrative, NEW.interval_months, NEW.day_of_month, NEW.start_date,
        NEW.end_date, NEW.reverse_next_day, NEW.requested_by, NEW.requested_at)
       IS DISTINCT FROM (OLD.recurring_id, OLD.idempotency_key, OLD.narrative, OLD.interval_months, OLD.day_of_month,
        OLD.start_date, OLD.end_date, OLD.reverse_next_day, OLD.requested_by, OLD.requested_at) THEN
        RAISE EXCEPTION 'RECURRING_JOURNAL_FINAL: the request cannot change' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status = 'PENDING' AND NEW.status IN ('ACTIVE', 'REJECTED') THEN
        NEW.decided_at := clock_timestamp();
        RETURN NEW;
    END IF;
    IF OLD.status = 'ACTIVE' AND NEW.status = 'ENDED'
       AND (NEW.decided_by, NEW.decided_at, NEW.decision_reason) IS NOT DISTINCT FROM (OLD.decided_by, OLD.decided_at, OLD.decision_reason) THEN
        NEW.ended_at := clock_timestamp();
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'RECURRING_JOURNAL_FINAL: a % template cannot become %', OLD.status, NEW.status USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER recurring_journal_guard BEFORE INSERT OR UPDATE OR DELETE ON ledger.recurring_journal
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_recurring_journal();

-- R1, S3: the reversal date and the template a journal came from ----------------
ALTER TABLE ledger.manual_journal
    ADD COLUMN reverse_on       date,
    ADD COLUMN recurring_id     uuid,
    ADD COLUMN occurrence_date  date,
    ADD CONSTRAINT manual_journal_recurring FOREIGN KEY (tenant_id, recurring_id)
        REFERENCES ledger.recurring_journal (tenant_id, recurring_id),
    ADD CONSTRAINT manual_journal_occurrence UNIQUE (tenant_id, recurring_id, occurrence_date),
    ADD CONSTRAINT manual_journal_occurrence_pair CHECK ((recurring_id IS NULL) = (occurrence_date IS NULL)),
    ADD CONSTRAINT manual_journal_reverse_on
        CHECK (reverse_on IS NULL OR (reverse_on > business_date AND reverse_on <= business_date + 366));

CREATE OR REPLACE FUNCTION ledger.guard_manual_journal() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_mismatch int;
    r ledger.recurring_journal%ROWTYPE;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_FINAL: manual journals are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' THEN
            RAISE EXCEPTION 'MANUAL_JOURNAL_STATUS: manual journals start PENDING' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.recurring_id IS NOT NULL THEN
            SELECT * INTO r FROM ledger.recurring_journal WHERE tenant_id = NEW.tenant_id AND recurring_id = NEW.recurring_id;
            IF r.status <> 'ACTIVE'
               OR NEW.occurrence_date <> NEW.business_date
               OR NOT ledger.recurring_due(r.start_date, r.interval_months, r.day_of_month, r.end_date, NEW.occurrence_date)
               OR NEW.requested_by <> r.requested_by
               OR NEW.reverse_on IS DISTINCT FROM (CASE WHEN r.reverse_next_day THEN NEW.occurrence_date + 1 END) THEN
                RAISE EXCEPTION 'RECURRING_JOURNAL_OCCURRENCE: % is not an occurrence of an active template, or the journal differs from it',
                    NEW.occurrence_date USING ERRCODE = 'P0001';
            END IF;
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'PENDING' THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_FINAL: a decided journal cannot change' USING ERRCODE = 'P0001';
    END IF;
    IF (NEW.journal_id, NEW.idempotency_key, NEW.business_date, NEW.narrative, NEW.requested_by, NEW.reverse_on,
        NEW.recurring_id, NEW.occurrence_date)
       IS DISTINCT FROM (OLD.journal_id, OLD.idempotency_key, OLD.business_date, OLD.narrative, OLD.requested_by, OLD.reverse_on,
        OLD.recurring_id, OLD.occurrence_date) THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_FINAL: the request cannot change' USING ERRCODE = 'P0001';
    END IF;
    NEW.decided_at := clock_timestamp();
    IF NEW.status = 'POSTED' THEN
        IF (SELECT business_date FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id)
           <> NEW.business_date THEN
            RAISE EXCEPTION 'MANUAL_JOURNAL_ENTRY: entry is not dated %', NEW.business_date USING ERRCODE = 'P0001';
        END IF;
        SELECT count(*) INTO v_mismatch FROM (
            (SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.manual_journal_line
              WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id
             EXCEPT
             SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.journal_line
              WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id)
            UNION ALL
            (SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.journal_line
              WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id
             EXCEPT
             SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.manual_journal_line
              WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id)) d;
        IF v_mismatch > 0 THEN
            RAISE EXCEPTION 'MANUAL_JOURNAL_ENTRY: the posted entry differs from the approved lines' USING ERRCODE = 'P0001';
        END IF;
    END IF;
    IF NEW.recurring_id IS NOT NULL THEN
        SELECT * INTO r FROM ledger.recurring_journal WHERE tenant_id = NEW.tenant_id AND recurring_id = NEW.recurring_id;
        SELECT count(*) INTO v_mismatch FROM (
            (SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.manual_journal_line
              WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id
             EXCEPT
             SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.recurring_journal_line
              WHERE tenant_id = NEW.tenant_id AND recurring_id = NEW.recurring_id)
            UNION ALL
            (SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.recurring_journal_line
              WHERE tenant_id = NEW.tenant_id AND recurring_id = NEW.recurring_id
             EXCEPT
             SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.manual_journal_line
              WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id)) d;
        IF NEW.status <> 'POSTED' OR NEW.decided_by <> r.decided_by OR r.status <> 'ACTIVE' OR v_mismatch > 0 THEN
            RAISE EXCEPTION 'RECURRING_JOURNAL_OCCURRENCE: a recurring journal is posted as its approved template' USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END $$;

-- R2 -------------------------------------------------------------------------
CREATE TABLE ledger.manual_journal_reversal (
    tenant_id      uuid          NOT NULL,
    journal_id     uuid          NOT NULL,
    entry_id       uuid          NOT NULL,
    business_date  date          NOT NULL,
    reversed_by    varchar(100)  NOT NULL,
    reversed_at    timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, journal_id),
    CONSTRAINT manual_journal_reversal_entry UNIQUE (tenant_id, entry_id),
    FOREIGN KEY (tenant_id, journal_id) REFERENCES ledger.manual_journal (tenant_id, journal_id),
    FOREIGN KEY (tenant_id, entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id)
);

CREATE FUNCTION ledger.check_manual_journal_reversal() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    j ledger.manual_journal%ROWTYPE;
    e ledger.journal_entry%ROWTYPE;
    v_mismatch int;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_REVERSAL_FINAL: reversals are never changed or deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO j FROM ledger.manual_journal WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id;
    SELECT * INTO e FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    IF j.status <> 'POSTED' OR j.reverse_on IS NULL OR NEW.business_date < j.reverse_on THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_REVERSAL: only a posted journal with a reversal date is reversed, on or after that date'
            USING ERRCODE = 'P0001';
    END IF;
    IF e.source <> 'MANUAL_REVERSAL' OR e.business_date <> NEW.business_date THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_REVERSAL: the reversal is a MANUAL_REVERSAL entry dated %', NEW.business_date
            USING ERRCODE = 'P0001';
    END IF;
    SELECT count(*) INTO v_mismatch FROM (
        (SELECT line_no, account_code, CASE side WHEN 'D' THEN 'C' ELSE 'D' END AS side, amount, currency, branch_code
           FROM ledger.manual_journal_line WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id
         EXCEPT
         SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.journal_line
          WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id)
        UNION ALL
        (SELECT line_no, account_code, side, amount, currency, branch_code FROM ledger.journal_line
          WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id
         EXCEPT
         SELECT line_no, account_code, CASE side WHEN 'D' THEN 'C' ELSE 'D' END, amount, currency, branch_code
           FROM ledger.manual_journal_line WHERE tenant_id = NEW.tenant_id AND journal_id = NEW.journal_id)) d;
    IF v_mismatch > 0 THEN
        RAISE EXCEPTION 'MANUAL_JOURNAL_REVERSAL: the reversal must mirror the journal line for line' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER manual_journal_reversal_check BEFORE INSERT OR UPDATE OR DELETE ON ledger.manual_journal_reversal
    FOR EACH ROW EXECUTE FUNCTION ledger.check_manual_journal_reversal();

-- F1 -------------------------------------------------------------------------
CREATE TABLE ledger.scheduled_journal_failure (
    tenant_id      uuid          NOT NULL,
    kind           varchar(16)   NOT NULL CHECK (kind IN ('RECURRING', 'REVERSAL')),
    ref_id         uuid          NOT NULL,
    business_date  date          NOT NULL,
    reason         varchar(500)  NOT NULL CHECK (reason IS NOT NULL AND length(btrim(reason)) >= 3),
    recorded_at    timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, kind, ref_id, business_date)
);
CREATE TRIGGER scheduled_journal_failure_immutable BEFORE UPDATE OR DELETE ON ledger.scheduled_journal_failure
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_mutation();

-- Row-level security and grants ------------------------------------------------
ALTER TABLE ledger.recurring_journal ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.recurring_journal FORCE ROW LEVEL SECURITY;
ALTER TABLE ledger.recurring_journal_line ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.recurring_journal_line FORCE ROW LEVEL SECURITY;
ALTER TABLE ledger.manual_journal_reversal ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.manual_journal_reversal FORCE ROW LEVEL SECURITY;
ALTER TABLE ledger.scheduled_journal_failure ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.scheduled_journal_failure FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.recurring_journal
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON ledger.recurring_journal_line
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON ledger.manual_journal_reversal
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON ledger.scheduled_journal_failure
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON ledger.recurring_journal TO mfi_app;
GRANT SELECT, INSERT ON ledger.recurring_journal_line TO mfi_app;
GRANT SELECT, INSERT ON ledger.manual_journal_reversal TO mfi_app;
GRANT SELECT, INSERT ON ledger.scheduled_journal_failure TO mfi_app;
GRANT EXECUTE ON FUNCTION ledger.recurring_due(date, int, int, date, date) TO mfi_app;
