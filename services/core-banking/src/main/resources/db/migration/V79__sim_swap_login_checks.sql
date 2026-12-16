-- =============================================================================
-- V79 (increment 86, ADR-0086): SIM-swap checks on USSD logins with an existing PIN.
--
--   SL1 a supervisor also switches login checks on or off (off by default; only with checks on) and sets how long a
--       clear or released login check lets the member log in (default 24 hours, 1 to 168)
--   SL2 with login checks on, a member dialling in starts a login check for their phone (one open at a time); the
--       check is answered and held, released or blocked exactly as in ADR-0080; blocking it locks the member's PIN
--   SL3 the database refuses to mark a USSD session's PIN as verified unless the member has a login check that is
--       CLEAR (answered within the validity) or RELEASED (decided within the validity)
-- =============================================================================

-- SL1
ALTER TABLE member.sim_swap_settings
    ADD COLUMN check_logins boolean NOT NULL DEFAULT false,
    ADD COLUMN login_valid_hours int NOT NULL DEFAULT 24 CHECK (login_valid_hours BETWEEN 1 AND 168);

CREATE FUNCTION member.login_check_settings(p_tenant uuid)
    RETURNS TABLE (checks_on boolean, valid_hours int)
    LANGUAGE sql STABLE
AS $$
    SELECT s.enabled AND s.check_logins, s.login_valid_hours FROM member.sim_swap_settings s WHERE s.tenant_id = p_tenant
    UNION ALL
    SELECT false, 24 WHERE NOT EXISTS (SELECT 1 FROM member.sim_swap_settings s WHERE s.tenant_id = p_tenant)
$$;

-- SL2: what a login check guards (one row per check; never changed or deleted).
CREATE TABLE member.ussd_login_check (
    tenant_id       uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    login_check_id  uuid          NOT NULL PRIMARY KEY,
    customer_id     uuid          NOT NULL,
    session_id      varchar(54)   NOT NULL,
    created_at      timestamptz   NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (tenant_id, customer_id) REFERENCES customer.customer (tenant_id, customer_id)
);
CREATE INDEX ussd_login_check_customer_idx ON member.ussd_login_check (tenant_id, customer_id, created_at DESC);

CREATE FUNCTION member.guard_ussd_login_check() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'SIM_SWAP_IMMUTABLE: login checks are never changed or deleted' USING ERRCODE = 'P0001';
    END IF;
    IF NOT (SELECT checks_on FROM member.login_check_settings(NEW.tenant_id)) THEN
        RAISE EXCEPTION 'SIM_SWAP_OFF: SIM-swap checks on USSD logins are switched off' USING ERRCODE = 'P0001';
    END IF;
    -- one open login check per member at a time
    PERFORM pg_advisory_xact_lock(hashtextextended('ussd_login_check:' || NEW.customer_id::text, 0));
    IF EXISTS (SELECT 1 FROM member.ussd_login_check l
                 JOIN member.sim_swap_check c ON c.tenant_id = l.tenant_id AND c.purpose = 'USSD_LOGIN'
                                             AND c.subject_id = l.login_check_id
                WHERE l.tenant_id = NEW.tenant_id AND l.customer_id = NEW.customer_id AND c.status IN ('PENDING', 'HELD')) THEN
        RAISE EXCEPTION 'SIM_SWAP_OPEN: the member already has a login check waiting or on hold' USING ERRCODE = 'P0001';
    END IF;
    NEW.created_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER ussd_login_check_guard BEFORE INSERT OR UPDATE OR DELETE ON member.ussd_login_check
    FOR EACH ROW EXECUTE FUNCTION member.guard_ussd_login_check();

ALTER TABLE member.sim_swap_check DROP CONSTRAINT sim_swap_check_purpose_check;
ALTER TABLE member.sim_swap_check ADD CONSTRAINT sim_swap_check_purpose_check
    CHECK (purpose IN ('B2C_PAYOUT', 'PIN_SETUP', 'USSD_LOGIN'));

-- The member is the one who asks for a login; no staff approved it.
CREATE OR REPLACE FUNCTION member.sim_swap_subject_people(p_tenant uuid, p_purpose varchar, p_subject uuid)
    RETURNS TABLE (requested_by varchar, approved_by varchar)
    LANGUAGE sql STABLE
AS $$
    SELECT d.requested_by, d.decided_by FROM payments.b2c_disbursement d
     WHERE p_purpose = 'B2C_PAYOUT' AND d.tenant_id = p_tenant AND d.disbursement_id = p_subject
    UNION ALL
    SELECT s.requested_by, s.decided_by FROM member.pin_setup s
     WHERE p_purpose = 'PIN_SETUP' AND s.tenant_id = p_tenant AND s.setup_id = p_subject
    UNION ALL
    SELECT ('ussd:' || c.customer_number)::varchar, NULL::varchar
      FROM member.ussd_login_check l
      JOIN customer.customer c ON c.tenant_id = l.tenant_id AND c.customer_id = l.customer_id
     WHERE p_purpose = 'USSD_LOGIN' AND l.tenant_id = p_tenant AND l.login_check_id = p_subject
$$;

-- SL3: may the member log in on USSD now?
CREATE FUNCTION member.ussd_login_allowed(p_tenant uuid, p_customer uuid) RETURNS boolean
    LANGUAGE sql STABLE
AS $$
    SELECT NOT s.checks_on OR EXISTS (
               SELECT 1 FROM member.ussd_login_check l
                 JOIN member.sim_swap_check c ON c.tenant_id = l.tenant_id AND c.purpose = 'USSD_LOGIN'
                                             AND c.subject_id = l.login_check_id
                WHERE l.tenant_id = p_tenant AND l.customer_id = p_customer
                  AND ((c.status = 'CLEAR' AND c.result_at > clock_timestamp() - s.valid_hours * interval '1 hour')
                    OR (c.status = 'RELEASED' AND c.decided_at > clock_timestamp() - s.valid_hours * interval '1 hour')))
      FROM member.login_check_settings(p_tenant) s
$$;

CREATE FUNCTION member.ussd_login_gate() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.pin_verified AND NOT OLD.pin_verified
       AND NOT member.ussd_login_allowed(NEW.tenant_id, NEW.customer_id) THEN
        RAISE EXCEPTION 'SIM_SWAP_HOLD: the member''s login check does not allow a login now' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER ussd_session_sim_swap_gate BEFORE UPDATE ON member.ussd_session
    FOR EACH ROW EXECUTE FUNCTION member.ussd_login_gate();

ALTER TABLE member.ussd_login_check ENABLE ROW LEVEL SECURITY;
ALTER TABLE member.ussd_login_check FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON member.ussd_login_check
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT ON member.ussd_login_check TO mfi_app;
GRANT EXECUTE ON FUNCTION member.login_check_settings(uuid), member.ussd_login_allowed(uuid, uuid) TO mfi_app;
