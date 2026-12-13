-- =============================================================================
-- V74 (increment 81, ADR-0081): insider lending controls (Sacco Societies Act s.35) and the insider lending report.
--
--   IL1 an insider entry may name the insider's own sign-in to this system (user:<login>); it is fixed once recorded
--   IL2 finance marks a loan product as not open to all members (for example a staff or board product); every change
--       is kept with who, when and why
--   IL3 a member who is an insider (pending or confirmed, current on the business date) may borrow only on a product
--       open to all members - no better terms than other members - checked when the application is submitted and
--       again when it is approved
--   IL4 an insider never submits or approves their own loan application (by their recorded sign-in)
--   IL5 membership.insider_lending lists each insider's loans on a closed date: product and rate, arrears,
--       classification, whether non-performing, and who asked and approved; the monitoring snapshot publishes how
--       many current insiders have a non-performing loan (SASRA circular of 24 November 2026)
-- =============================================================================

-- IL1 (the register's guard keeps every recorded column unchanged, so this one is fixed once recorded)
ALTER TABLE membership.insider
    ADD COLUMN staff_login varchar(100) CHECK (staff_login IS NULL OR staff_login ~ '^user:[^\s]{1,95}$');

-- IL2
ALTER TABLE lending.loan_product ADD COLUMN open_to_all_members boolean NOT NULL DEFAULT true;

CREATE TABLE lending.loan_product_access_change (
    tenant_id           uuid          NOT NULL,
    change_id           bigint        GENERATED ALWAYS AS IDENTITY,
    product_code        varchar(32)   NOT NULL,
    open_to_all_members boolean       NOT NULL,
    reason              varchar(300)  NOT NULL CHECK (length(btrim(reason)) >= 5),
    changed_by          varchar(100)  NOT NULL,
    changed_at          timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, change_id),
    FOREIGN KEY (tenant_id, product_code) REFERENCES lending.loan_product (tenant_id, product_code)
);

-- IL2: the flag changes only together with its history row, written in the same statement by this function.
CREATE FUNCTION lending.set_product_access(p_product varchar, p_open boolean, p_reason varchar, p_actor varchar)
    RETURNS void
    LANGUAGE plpgsql
AS $$
DECLARE
    v_rows int;
BEGIN
    IF p_reason IS NULL OR length(btrim(p_reason)) < 5 THEN
        RAISE EXCEPTION 'PRODUCT_ACCESS_REASON: give a reason of at least 5 characters' USING ERRCODE = 'P0001';
    END IF;
    PERFORM set_config('mfi.product_access_change', 'on', true);
    UPDATE lending.loan_product SET open_to_all_members = p_open
     WHERE tenant_id = tenancy.current_tenant() AND product_code = p_product;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    PERFORM set_config('mfi.product_access_change', '', true);
    IF v_rows = 0 THEN
        RAISE EXCEPTION 'PRODUCT_NOT_FOUND: no loan product %', p_product USING ERRCODE = 'P0001';
    END IF;
    INSERT INTO lending.loan_product_access_change (tenant_id, product_code, open_to_all_members, reason, changed_by)
    VALUES (tenancy.current_tenant(), p_product, p_open, btrim(p_reason), p_actor);
END $$;

CREATE FUNCTION lending.guard_product_access() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.open_to_all_members IS DISTINCT FROM OLD.open_to_all_members
       AND current_setting('mfi.product_access_change', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'PRODUCT_ACCESS_HISTORY: change who may borrow on a product only through lending.set_product_access'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER loan_product_access_guard BEFORE UPDATE ON lending.loan_product
    FOR EACH ROW EXECUTE FUNCTION lending.guard_product_access();

CREATE FUNCTION lending.guard_product_access_change() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'PRODUCT_ACCESS_HISTORY: the history of product access is never changed or deleted' USING ERRCODE = 'P0001';
END $$;
CREATE TRIGGER loan_product_access_change_final BEFORE UPDATE OR DELETE ON lending.loan_product_access_change
    FOR EACH ROW EXECUTE FUNCTION lending.guard_product_access_change();

-- IL3 IL4: the insider entries current for a member on the business date (pending ones count: the duty starts with the role).
CREATE FUNCTION membership.current_insider_entries(p_tenant uuid, p_customer uuid)
    RETURNS TABLE (category varchar, staff_login varchar)
    LANGUAGE sql STABLE
AS $$
    SELECT i.category, i.staff_login
      FROM membership.insider i
      JOIN tenancy.business_date b ON b.tenant_id = i.tenant_id
     WHERE i.tenant_id = p_tenant AND i.customer_id = p_customer AND i.status IN ('PENDING', 'ACTIVE')
       AND i.from_date <= b.current_date_
$$;

CREATE FUNCTION lending.guard_insider_application() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_entry record;
    v_open boolean;
    v_product varchar;
BEGIN
    IF NEW.customer_id IS NULL THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND NOT (OLD.status = 'SUBMITTED' AND NEW.status = 'APPROVED') THEN
        RETURN NEW;
    END IF;
    FOR v_entry IN SELECT * FROM membership.current_insider_entries(NEW.tenant_id, NEW.customer_id) LOOP
        SELECT p.open_to_all_members, p.product_code INTO v_open, v_product
          FROM lending.loan_product_version v
          JOIN lending.loan_product p ON p.tenant_id = v.tenant_id AND p.product_code = v.product_code
         WHERE v.tenant_id = NEW.tenant_id AND v.version_id = NEW.product_version_id;
        IF NOT v_open THEN
            RAISE EXCEPTION 'INSIDER_TERMS: the applicant is registered as an insider (%) and product % is not open to all members; insiders borrow on the same terms as other members',
                v_entry.category, v_product USING ERRCODE = 'P0001';
        END IF;
        IF v_entry.staff_login IS NOT NULL
           AND v_entry.staff_login IN (NEW.submitted_by, CASE WHEN TG_OP = 'UPDATE' THEN NEW.decided_by END) THEN
            RAISE EXCEPTION 'INSIDER_OWN_LOAN: an insider (%) never submits or approves their own loan application',
                v_entry.category USING ERRCODE = 'P0001';
        END IF;
    END LOOP;
    RETURN NEW;
END $$;
CREATE TRIGGER loan_application_insider BEFORE INSERT OR UPDATE ON lending.loan_application
    FOR EACH ROW EXECUTE FUNCTION lending.guard_insider_application();

-- IL5: each insider on a closed date with their loans in that day's end-of-day snapshot (one row per loan; an insider
-- without a loan outstanding appears once with no loan).
CREATE FUNCTION membership.insider_lending(p_tenant uuid, p_date date)
    RETURNS TABLE (customer_id uuid, customer_number varchar, member_name varchar, category varchar, staff_login varchar,
                   loan_number varchar, product_code varchar, product_open boolean, annual_rate numeric, principal numeric,
                   outstanding_principal numeric, arrears_amount numeric, days_past_due int, classification varchar,
                   non_performing boolean, submitted_by varchar, approved_by varchar, currency char)
    LANGUAGE sql STABLE
AS $$
    SELECT n.customer_id, c.customer_number, (c.first_name || ' ' || c.last_name)::varchar, n.category,
           (SELECT i.staff_login FROM membership.insider i
             WHERE i.tenant_id = p_tenant AND i.customer_id = n.customer_id AND i.status IN ('ACTIVE', 'ENDED')
               AND i.from_date <= p_date AND (i.last_day IS NULL OR p_date <= i.last_day) AND i.staff_login IS NOT NULL
             ORDER BY i.from_date DESC LIMIT 1),
           l.loan_number, p.product_code, p.open_to_all_members, v.annual_rate, l.principal, s.outstanding_principal,
           s.arrears_amount, s.days_past_due, s.classification,
           s.classification IN ('SUBSTANDARD', 'DOUBTFUL', 'LOSS'),
           a.submitted_by, a.decided_by, l.currency
      FROM membership.insiders_on(p_tenant, p_date) n
      JOIN customer.customer c ON c.tenant_id = p_tenant AND c.customer_id = n.customer_id
      LEFT JOIN (lending.loan l
                 JOIN lending.arrears_snapshot s ON s.tenant_id = l.tenant_id AND s.loan_id = l.loan_id
                 JOIN lending.loan_product_version v ON v.tenant_id = l.tenant_id AND v.version_id = l.product_version_id
                 JOIN lending.loan_product p ON p.tenant_id = v.tenant_id AND p.product_code = v.product_code)
             ON l.tenant_id = p_tenant AND l.customer_id = n.customer_id AND s.as_of = p_date AND s.outstanding_principal > 0
      LEFT JOIN lending.loan_application a ON a.tenant_id = p_tenant AND a.loan_id = l.loan_id
$$;

-- IL5: current insiders (pending or confirmed) with a non-performing loan at the last closed day.
CREATE FUNCTION membership.insiders_with_npl(p_tenant uuid)
    RETURNS bigint
    LANGUAGE sql STABLE
AS $$
    SELECT count(DISTINCT i.customer_id)
      FROM membership.insider i
      JOIN tenancy.business_date b ON b.tenant_id = i.tenant_id
      JOIN lending.loan l ON l.tenant_id = i.tenant_id AND l.customer_id = i.customer_id
      JOIN lending.arrears_snapshot s ON s.tenant_id = l.tenant_id AND s.loan_id = l.loan_id
                                     AND s.as_of = b.current_date_ - 1 AND s.outstanding_principal > 0
     WHERE i.tenant_id = p_tenant AND i.status IN ('PENDING', 'ACTIVE') AND i.from_date <= b.current_date_
       AND s.classification IN ('SUBSTANDARD', 'DOUBTFUL', 'LOSS')
$$;

ALTER TABLE lending.loan_product_access_change ENABLE ROW LEVEL SECURITY;
ALTER TABLE lending.loan_product_access_change FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON lending.loan_product_access_change
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT ON lending.loan_product_access_change TO mfi_app;
GRANT EXECUTE ON FUNCTION lending.set_product_access(varchar, boolean, varchar, varchar),
    membership.current_insider_entries(uuid, uuid), membership.insider_lending(uuid, date), membership.insiders_with_npl(uuid)
    TO mfi_app;

-- IL5: the monitoring snapshot gains the figure (in place, keeping every earlier figure).
DO $$
DECLARE
    v_def text := pg_get_functiondef('ops.health_snapshot()'::regprocedure);
    v_anchor text := $a$FROM member.sim_swap_check c WHERE c.tenant_id = t.tenant_id AND c.status = 'HELD';$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V74: ops.health_snapshot changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, $b$FROM member.sim_swap_check c WHERE c.tenant_id = t.tenant_id AND c.status = 'HELD'
        UNION ALL
        -- current insiders with a non-performing loan at the last closed day (ADR-0081)
        SELECT t.code, 'insiders_with_npl', membership.insiders_with_npl(t.tenant_id)::numeric;$b$);
END $$;
REVOKE ALL ON FUNCTION ops.health_snapshot() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ops.health_snapshot() TO mfi_app;
