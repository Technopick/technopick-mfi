-- Increment 58 (ADR-0058): the institution's calendar of closed days.
--
-- HC1  public holidays are kept per tenant, never deleted: a holiday is added or removed (with a reason) only for a
--      date after the current business date and at most two years ahead; one standing holiday per date
-- HC2  Saturdays and Sundays may be marked closed per tenant (both open by default)
-- HC3  tenancy.next_business_day(tenant, date) is the first date on or after it that is not closed
-- HC4  a penalty is charged only after the grace days counted from the next business day on or after the due date
--      (an instalment due on a closed day may be paid on the next open day)

CREATE TABLE tenancy.holiday (
    tenant_id      uuid         NOT NULL REFERENCES tenancy.tenant (tenant_id),
    holiday_id     uuid         NOT NULL,
    holiday_date   date         NOT NULL,
    name           varchar(80)  NOT NULL CHECK (length(btrim(name)) >= 3),
    added_by       varchar(100) NOT NULL,
    added_at       timestamptz  NOT NULL DEFAULT clock_timestamp(),
    removed_by     varchar(100),
    removed_at     timestamptz,
    removal_reason varchar(300),
    PRIMARY KEY (tenant_id, holiday_id),
    CHECK ((removed_by IS NULL) = (removed_at IS NULL)),
    CHECK (removed_by IS NULL OR length(btrim(COALESCE(removal_reason, ''))) >= 3)
);
CREATE UNIQUE INDEX holiday_one_per_date ON tenancy.holiday (tenant_id, holiday_date) WHERE removed_at IS NULL;

CREATE TABLE tenancy.calendar_settings (
    tenant_id       uuid         PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    saturday_closed boolean      NOT NULL DEFAULT false,
    sunday_closed   boolean      NOT NULL DEFAULT false,
    updated_by      varchar(100) NOT NULL,
    updated_at      timestamptz  NOT NULL DEFAULT clock_timestamp()
);

-- HC1
CREATE FUNCTION tenancy.guard_holiday() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'HOLIDAY_IMMUTABLE: holidays are removed with a reason, never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.removed_at IS NOT NULL THEN
            RAISE EXCEPTION 'HOLIDAY_IMMUTABLE: a new holiday is standing' USING ERRCODE = 'P0001';
        END IF;
        IF v_today IS NULL OR NEW.holiday_date <= v_today OR NEW.holiday_date > v_today + 731 THEN
            RAISE EXCEPTION 'HOLIDAY_DATE: holidays are added for dates after the business date % and within two years', v_today
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.removed_at IS NOT NULL OR NEW.holiday_id <> OLD.holiday_id OR NEW.holiday_date <> OLD.holiday_date
       OR NEW.name <> OLD.name OR NEW.added_by <> OLD.added_by OR NEW.added_at <> OLD.added_at OR NEW.removed_at IS NULL THEN
        RAISE EXCEPTION 'HOLIDAY_IMMUTABLE: a holiday is only removed, once' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.holiday_date <= v_today THEN
        RAISE EXCEPTION 'HOLIDAY_DATE: % has already been reached; past holidays stay as they were', OLD.holiday_date
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER holiday_guard BEFORE INSERT OR UPDATE OR DELETE ON tenancy.holiday
    FOR EACH ROW EXECUTE FUNCTION tenancy.guard_holiday();

-- HC3
CREATE FUNCTION tenancy.next_business_day(p_tenant uuid, p_date date) RETURNS date
    LANGUAGE plpgsql STABLE
AS $$
DECLARE
    d date := p_date;
    s tenancy.calendar_settings%ROWTYPE;
BEGIN
    IF p_date IS NULL THEN
        RETURN NULL;
    END IF;
    SELECT * INTO s FROM tenancy.calendar_settings WHERE tenant_id = p_tenant;
    FOR i IN 1..60 LOOP
        IF NOT (COALESCE(s.saturday_closed, false) AND extract(isodow FROM d) = 6)
           AND NOT (COALESCE(s.sunday_closed, false) AND extract(isodow FROM d) = 7)
           AND NOT EXISTS (SELECT 1 FROM tenancy.holiday h WHERE h.tenant_id = p_tenant AND h.holiday_date = d
                              AND h.removed_at IS NULL) THEN
            RETURN d;
        END IF;
        d := d + 1;
    END LOOP;
    RAISE EXCEPTION 'CALENDAR_CLOSED: no open day within 60 days of %', p_date USING ERRCODE = 'P0001';
END $$;

-- HC4: the V19 rule, with the grace days counted from the next business day.
CREATE OR REPLACE FUNCTION lending.check_penalty_rule() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v lending.loan_product_version%ROWTYPE;
    v_due date;
    v_sched numeric;
    v_paid numeric;
    v_prior numeric;
    v_prior_count int;
    v_room numeric;
BEGIN
    SELECT pv.* INTO v FROM lending.loan l
      JOIN lending.loan_product_version pv ON pv.tenant_id = l.tenant_id AND pv.version_id = l.product_version_id
     WHERE l.tenant_id = NEW.tenant_id AND l.loan_id = NEW.loan_id;
    SELECT due_date, principal + interest INTO v_due, v_sched FROM lending.schedule_installment
     WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id AND installment_no = NEW.installment_no
       AND schedule_version = (SELECT max(schedule_version) FROM lending.schedule_installment
                                WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id);
    SELECT COALESCE(sum(amount), 0), count(*) INTO v_prior, v_prior_count FROM lending.penalty_charge
     WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id AND installment_no = NEW.installment_no;
    SELECT COALESCE(sum(al.amount), 0) INTO v_paid
      FROM lending.repayment_allocation al
      JOIN lending.repayment r ON r.tenant_id = al.tenant_id AND r.repayment_id = al.repayment_id
     WHERE al.tenant_id = NEW.tenant_id AND r.loan_id = NEW.loan_id AND al.installment_no = NEW.installment_no
       AND al.component IN ('PRINCIPAL', 'INTEREST');
    v_room := CASE WHEN v.penalty_cap IS NULL THEN NULL ELSE v.penalty_cap - v_prior END;
    IF v.penalty_method = 'NONE' OR v_due IS NULL OR NEW.business_date - tenancy.next_business_day(NEW.tenant_id, v_due) <= v.penalty_grace_days
       OR v_sched - v_paid <= 0 OR (v_room IS NOT NULL AND NEW.amount > v_room)
       OR (v.penalty_method = 'FLAT_ONCE' AND (v_prior_count > 0 OR NEW.amount <> LEAST(v.penalty_flat, COALESCE(v_room, v.penalty_flat))))
       OR (v.penalty_method = 'DAILY_RATE' AND NEW.amount > round((v_sched - v_paid) * v.penalty_daily_rate, 2)) THEN
        RAISE EXCEPTION 'EOD_PENALTY_RULE: penalty % on installment % is outside the product rule (%)',
            NEW.amount, NEW.installment_no, v.penalty_method USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

ALTER TABLE tenancy.holiday ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenancy.holiday FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON tenancy.holiday
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE tenancy.calendar_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenancy.calendar_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON tenancy.calendar_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON tenancy.holiday TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON tenancy.calendar_settings TO mfi_app;
