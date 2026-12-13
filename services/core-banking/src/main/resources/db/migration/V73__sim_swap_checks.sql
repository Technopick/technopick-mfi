-- =============================================================================
-- V73 (increment 80, ADR-0080): SIM-swap checks before M-Pesa loan payouts and member PIN setups.
--
--   SS1 per tenant, set by a supervisor: checks on or off (off by default until a provider is chosen) and the hold
--       period (default 7 days, 1 to 90): a SIM changed within that many days before the answer holds the action
--   SS2 with checks on, approving a B2C loan payout or a PIN setup records one check for the phone in the same
--       transaction (the database refuses the approval otherwise)
--   SS3 the integration runtime asks the provider and reports the last SIM change (or none known), or a failure;
--       the outcome follows from the dates: CLEAR, or HELD for RECENT_SWAP; the third failure holds it (CHECK_FAILED);
--       the phone number is erased once there is an outcome
--   SS4 a held check is released or blocked, with a reason, by a person who neither asked for nor approved the action;
--       blocking a payout fails it with result code SIM_SWAP (no money sent); blocking a PIN setup locks the PIN
--   SS5 the database refuses to dispatch a payout or to set a PIN while its check is not CLEAR or RELEASED
--   SS6 the monitoring snapshot publishes checks waiting more than 15 minutes for an answer and checks on hold
-- =============================================================================

CREATE TABLE member.sim_swap_settings (
    tenant_id  uuid         NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    enabled    boolean      NOT NULL,
    hold_days  int          NOT NULL CHECK (hold_days BETWEEN 1 AND 90),
    set_by     varchar(100) NOT NULL,
    set_at     timestamptz  NOT NULL DEFAULT clock_timestamp()
);

-- SS1: the settings in force, or the defaults.
CREATE FUNCTION member.effective_sim_swap_settings(p_tenant uuid)
    RETURNS TABLE (enabled boolean, hold_days int, is_default boolean)
    LANGUAGE sql STABLE
AS $$
    SELECT s.enabled, s.hold_days, false FROM member.sim_swap_settings s WHERE s.tenant_id = p_tenant
    UNION ALL
    SELECT false, 7, true WHERE NOT EXISTS (SELECT 1 FROM member.sim_swap_settings s WHERE s.tenant_id = p_tenant)
$$;

CREATE TABLE member.sim_swap_check (
    tenant_id        uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    check_id         uuid          NOT NULL PRIMARY KEY,
    purpose          varchar(12)   NOT NULL CHECK (purpose IN ('B2C_PAYOUT', 'PIN_SETUP')),
    subject_id       uuid          NOT NULL,
    reference        varchar(40)   NOT NULL,
    msisdn           varchar(12)   CHECK (msisdn ~ '^254[17][0-9]{8}$'),
    msisdn_masked    varchar(20)   NOT NULL,
    hold_days        int           NOT NULL CHECK (hold_days BETWEEN 1 AND 90),
    status           varchar(10)   NOT NULL DEFAULT 'PENDING'
        CHECK (status IN ('PENDING', 'CLEAR', 'HELD', 'RELEASED', 'BLOCKED')),
    hold_reason      varchar(12)   CHECK (hold_reason IN ('RECENT_SWAP', 'CHECK_FAILED')),
    attempts         int           NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 3),
    claimed_at       timestamptz,
    last_failure     varchar(200),
    provider         varchar(40),
    last_swap_at     timestamptz,
    result_at        timestamptz,
    requested_by     varchar(100)  NOT NULL,
    requested_at     timestamptz   NOT NULL DEFAULT clock_timestamp(),
    decided_by       varchar(100),
    decided_at       timestamptz,
    decision_reason  varchar(300),
    UNIQUE (tenant_id, purpose, subject_id),
    CHECK ((status = 'PENDING') = (msisdn IS NOT NULL)),
    CHECK ((status = 'PENDING') = (result_at IS NULL)),
    CHECK ((status IN ('HELD', 'RELEASED', 'BLOCKED')) = (hold_reason IS NOT NULL)),
    CHECK ((status IN ('RELEASED', 'BLOCKED')) = (decided_by IS NOT NULL)),
    CHECK ((decided_by IS NULL) = (decided_at IS NULL) AND (decided_by IS NULL) = (decision_reason IS NULL))
);
CREATE INDEX sim_swap_check_open_idx ON member.sim_swap_check (tenant_id, requested_at) WHERE status IN ('PENDING', 'HELD');

-- The person who asked for and the person who approved the action a check guards.
CREATE FUNCTION member.sim_swap_subject_people(p_tenant uuid, p_purpose varchar, p_subject uuid)
    RETURNS TABLE (requested_by varchar, approved_by varchar)
    LANGUAGE sql STABLE
AS $$
    SELECT d.requested_by, d.decided_by FROM payments.b2c_disbursement d
     WHERE p_purpose = 'B2C_PAYOUT' AND d.tenant_id = p_tenant AND d.disbursement_id = p_subject
    UNION ALL
    SELECT s.requested_by, s.decided_by FROM member.pin_setup s
     WHERE p_purpose = 'PIN_SETUP' AND s.tenant_id = p_tenant AND s.setup_id = p_subject
$$;

-- SS2-SS4
CREATE FUNCTION member.guard_sim_swap_check() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_settings record;
    v_people record;
    v_recent boolean;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'SIM_SWAP_IMMUTABLE: checks are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        SELECT * INTO v_settings FROM member.effective_sim_swap_settings(NEW.tenant_id);
        IF NOT v_settings.enabled THEN
            RAISE EXCEPTION 'SIM_SWAP_OFF: SIM-swap checks are switched off' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.status <> 'PENDING' OR NEW.attempts <> 0 OR NEW.claimed_at IS NOT NULL OR NEW.last_failure IS NOT NULL
           OR NEW.provider IS NOT NULL OR NEW.last_swap_at IS NOT NULL OR NEW.hold_days <> v_settings.hold_days THEN
            RAISE EXCEPTION 'SIM_SWAP_INVALID: a check starts pending, with the hold period in force' USING ERRCODE = 'P0001';
        END IF;
        SELECT * INTO v_people FROM member.sim_swap_subject_people(NEW.tenant_id, NEW.purpose, NEW.subject_id);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'SIM_SWAP_INVALID: no % % to check', NEW.purpose, NEW.subject_id USING ERRCODE = 'P0001';
        END IF;
        NEW.requested_at := clock_timestamp();
        RETURN NEW;
    END IF;

    IF (NEW.tenant_id, NEW.check_id, NEW.purpose, NEW.subject_id, NEW.reference, NEW.msisdn_masked, NEW.hold_days,
        NEW.requested_by, NEW.requested_at)
       IS DISTINCT FROM (OLD.tenant_id, OLD.check_id, OLD.purpose, OLD.subject_id, OLD.reference, OLD.msisdn_masked,
        OLD.hold_days, OLD.requested_by, OLD.requested_at) THEN
        RAISE EXCEPTION 'SIM_SWAP_IMMUTABLE: what a check is for never changes' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status IN ('CLEAR', 'RELEASED', 'BLOCKED') THEN
        RAISE EXCEPTION 'SIM_SWAP_FINAL: the check is already %', OLD.status USING ERRCODE = 'P0001';
    END IF;

    IF OLD.status = 'PENDING' THEN
        IF NEW.decided_by IS NOT NULL THEN
            RAISE EXCEPTION 'SIM_SWAP_STATUS: a pending check is not released or blocked' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.status = 'PENDING' THEN
            -- a claim (claimed_at) or a failed attempt (attempts + 1 with its reason); nothing else
            IF NEW.msisdn IS DISTINCT FROM OLD.msisdn OR NEW.provider IS NOT NULL OR NEW.last_swap_at IS NOT NULL
               OR NEW.attempts NOT IN (OLD.attempts, OLD.attempts + 1)
               OR (NEW.attempts = OLD.attempts + 1 AND NEW.last_failure IS NULL)
               OR NEW.attempts >= 3 THEN
                RAISE EXCEPTION 'SIM_SWAP_INVALID: a pending check records only claims and failed attempts' USING ERRCODE = 'P0001';
            END IF;
            RETURN NEW;
        END IF;
        NEW.result_at := clock_timestamp();
        NEW.msisdn := NULL;
        IF NEW.status = 'HELD' AND NEW.hold_reason = 'CHECK_FAILED' THEN
            IF NEW.attempts <> 3 OR OLD.attempts <> 2 OR NEW.last_failure IS NULL OR NEW.last_swap_at IS NOT NULL THEN
                RAISE EXCEPTION 'SIM_SWAP_INVALID: a check is held for failures only at the third failed attempt'
                    USING ERRCODE = 'P0001';
            END IF;
            RETURN NEW;
        END IF;
        IF NEW.status NOT IN ('CLEAR', 'HELD') OR NEW.provider IS NULL OR NEW.attempts <> OLD.attempts THEN
            RAISE EXCEPTION 'SIM_SWAP_STATUS: an answered check is CLEAR or HELD, naming the provider' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.last_swap_at > NEW.result_at + interval '1 day' THEN
            RAISE EXCEPTION 'SIM_SWAP_INVALID: the SIM change date is in the future' USING ERRCODE = 'P0001';
        END IF;
        v_recent := NEW.last_swap_at IS NOT NULL AND NEW.last_swap_at > NEW.result_at - NEW.hold_days * interval '24 hours';
        IF v_recent AND NOT (NEW.status = 'HELD' AND NEW.hold_reason = 'RECENT_SWAP') THEN
            RAISE EXCEPTION 'SIM_SWAP_OUTCOME: a SIM changed within % days holds the action', NEW.hold_days USING ERRCODE = 'P0001';
        END IF;
        IF NOT v_recent AND NOT (NEW.status = 'CLEAR' AND NEW.hold_reason IS NULL) THEN
            RAISE EXCEPTION 'SIM_SWAP_OUTCOME: no recent SIM change means the check is clear' USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;

    -- OLD.status = 'HELD'
    IF NEW.status NOT IN ('RELEASED', 'BLOCKED')
       OR (NEW.hold_reason, NEW.attempts, NEW.claimed_at, NEW.last_failure, NEW.provider, NEW.last_swap_at, NEW.result_at)
          IS DISTINCT FROM (OLD.hold_reason, OLD.attempts, OLD.claimed_at, OLD.last_failure, OLD.provider, OLD.last_swap_at,
                            OLD.result_at) THEN
        RAISE EXCEPTION 'SIM_SWAP_STATUS: a held check is only released or blocked' USING ERRCODE = 'P0001';
    END IF;
    IF length(btrim(NEW.decision_reason)) < 10 THEN
        RAISE EXCEPTION 'SIM_SWAP_REASON: say how the member and the SIM change were verified (at least 10 characters)'
            USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO v_people FROM member.sim_swap_subject_people(NEW.tenant_id, NEW.purpose, NEW.subject_id);
    IF NEW.decided_by IN (v_people.requested_by, v_people.approved_by) THEN
        RAISE EXCEPTION 'SIM_SWAP_FOUR_EYES: the person who asked for or approved the action cannot decide its hold'
            USING ERRCODE = 'P0001';
    END IF;
    NEW.decided_at := clock_timestamp();
    RETURN NEW;
END $$;

CREATE TRIGGER sim_swap_check_guard BEFORE INSERT OR UPDATE OR DELETE ON member.sim_swap_check
    FOR EACH ROW EXECUTE FUNCTION member.guard_sim_swap_check();

-- SS2: an approval made with checks on records its check before the transaction commits.
CREATE FUNCTION member.require_sim_swap_check() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_subject uuid := (to_jsonb(NEW) ->> TG_ARGV[1])::uuid;
BEGIN
    IF NEW.status = 'APPROVED' AND OLD.status = 'REQUESTED'
       AND (SELECT enabled FROM member.effective_sim_swap_settings(NEW.tenant_id))
       AND NOT EXISTS (SELECT 1 FROM member.sim_swap_check c
                        WHERE c.tenant_id = NEW.tenant_id AND c.purpose = TG_ARGV[0] AND c.subject_id = v_subject) THEN
        RAISE EXCEPTION 'SIM_SWAP_CHECK_REQUIRED: SIM-swap checks are on; the approval must record a check'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER b2c_disbursement_sim_swap_required AFTER UPDATE ON payments.b2c_disbursement
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
    EXECUTE FUNCTION member.require_sim_swap_check('B2C_PAYOUT', 'disbursement_id');
CREATE CONSTRAINT TRIGGER pin_setup_sim_swap_required AFTER UPDATE ON member.pin_setup
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
    EXECUTE FUNCTION member.require_sim_swap_check('PIN_SETUP', 'setup_id');

-- SS5: dispatching a payout or choosing a PIN waits for a clear or released check.
CREATE FUNCTION member.sim_swap_gate() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_subject uuid := (to_jsonb(NEW) ->> TG_ARGV[1])::uuid;
    v_status varchar;
BEGIN
    IF NEW.status IS DISTINCT FROM TG_ARGV[3] OR OLD.status IS DISTINCT FROM TG_ARGV[2] THEN
        RETURN NEW;
    END IF;
    SELECT c.status INTO v_status FROM member.sim_swap_check c
     WHERE c.tenant_id = NEW.tenant_id AND c.purpose = TG_ARGV[0] AND c.subject_id = v_subject;
    IF FOUND AND v_status NOT IN ('CLEAR', 'RELEASED') THEN
        RAISE EXCEPTION 'SIM_SWAP_HOLD: the SIM-swap check is %', v_status USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER b2c_disbursement_sim_swap_gate BEFORE UPDATE ON payments.b2c_disbursement
    FOR EACH ROW EXECUTE FUNCTION member.sim_swap_gate('B2C_PAYOUT', 'disbursement_id', 'APPROVED', 'DISPATCHED');
CREATE TRIGGER pin_sim_swap_gate BEFORE UPDATE ON member.pin
    FOR EACH ROW EXECUTE FUNCTION member.sim_swap_gate('PIN_SETUP', 'setup_id', 'SETUP_OPEN', 'ACTIVE');

-- SS5: USSD records when a member is told to wait for the check or that it is on hold.
ALTER TABLE member.ussd_event DROP CONSTRAINT ussd_event_event_check;
ALTER TABLE member.ussd_event ADD CONSTRAINT ussd_event_event_check
    CHECK (event IN ('NOT_REGISTERED', 'NOT_ACTIVE', 'NO_PIN', 'PIN_LOCKED', 'PIN_OK', 'PIN_WRONG', 'ID_WRONG', 'SETUP_EXPIRED',
                     'PIN_SET', 'PIN_CHANGED', 'BALANCES', 'STATEMENT', 'LOANS', 'PAYMENT_PROMPT', 'PAYMENT_REFUSED',
                     'SESSION_EXPIRED', 'LANGUAGE_CHANGED', 'SIM_SWAP_PENDING', 'SIM_SWAP_HELD'));

-- SS4: a blocked payout fails without being sent (in place, keeping every earlier rule).
DO $$
DECLARE
    v_def text := pg_get_functiondef('payments.guard_b2c_disbursement()'::regprocedure);
    v_anchor text := $a$OR (OLD.status = 'APPROVED'   AND NEW.status = 'DISPATCHED')$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V73: payments.guard_b2c_disbursement changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, $b$OR (OLD.status = 'APPROVED'   AND NEW.status = 'DISPATCHED')
        OR (OLD.status = 'APPROVED'   AND NEW.status = 'FAILED' AND NEW.result_code = 'SIM_SWAP'
            AND EXISTS (SELECT 1 FROM member.sim_swap_check c
                         WHERE c.tenant_id = NEW.tenant_id AND c.purpose = 'B2C_PAYOUT'
                           AND c.subject_id = NEW.disbursement_id AND c.status = 'BLOCKED'))$b$);
END $$;

ALTER TABLE member.sim_swap_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE member.sim_swap_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON member.sim_swap_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
ALTER TABLE member.sim_swap_check ENABLE ROW LEVEL SECURITY;
ALTER TABLE member.sim_swap_check FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON member.sim_swap_check
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON member.sim_swap_settings TO mfi_app;
GRANT SELECT, INSERT, UPDATE ON member.sim_swap_check TO mfi_app;
GRANT EXECUTE ON FUNCTION member.effective_sim_swap_settings(uuid), member.sim_swap_subject_people(uuid, varchar, uuid)
    TO mfi_app;

-- SS6: the monitoring snapshot gains the figures (in place, keeping every earlier figure).
DO $$
DECLARE
    v_def text := pg_get_functiondef('ops.health_snapshot()'::regprocedure);
    v_anchor text := $a$FROM savings.closure_payouts_overdue(t.tenant_id);$a$;
BEGIN
    IF position(v_anchor IN v_def) = 0 THEN
        RAISE EXCEPTION 'V73: ops.health_snapshot changed shape';
    END IF;
    EXECUTE replace(v_def, v_anchor, $b$FROM savings.closure_payouts_overdue(t.tenant_id)
        UNION ALL
        -- SIM-swap checks with no answer after 15 minutes, and checks on hold (ADR-0080)
        SELECT t.code, 'sim_swap_checks_waiting', count(*)::numeric
          FROM member.sim_swap_check c
         WHERE c.tenant_id = t.tenant_id AND c.status = 'PENDING' AND c.requested_at < clock_timestamp() - interval '15 minutes'
        UNION ALL
        SELECT t.code, 'sim_swap_holds', count(*)::numeric
          FROM member.sim_swap_check c WHERE c.tenant_id = t.tenant_id AND c.status = 'HELD';$b$);
END $$;
REVOKE ALL ON FUNCTION ops.health_snapshot() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ops.health_snapshot() TO mfi_app;
