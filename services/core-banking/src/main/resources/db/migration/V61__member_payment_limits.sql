-- =============================================================================
-- V61 (increment 68, ADR-0068): daily limits on payments members start themselves (USSD and the member app).
--
--   ML1 a member's payment prompt is asked for on one channel, USSD (requested_by 'ussd:...') or the app
--       ('member:...'); staff prompts have no member and no limit here
--   ML2 per tenant, set by a supervisor: the most one prompt may ask for, and per member, channel and calendar day
--       (in the tenant's time zone) the most prompts and the most money asked for; failed prompts do not use up the
--       money allowance but do count as prompts; defaults apply until a supervisor sets them
--   ML3 the database refuses a prompt over any limit, one member at a time (concurrent prompts cannot both
--       slip under the limit)
-- =============================================================================

CREATE TABLE member.payment_limits (
    tenant_id               uuid          NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    max_per_prompt          numeric(19,2) NOT NULL CHECK (max_per_prompt >= 1),
    ussd_max_per_day        numeric(19,2) NOT NULL CHECK (ussd_max_per_day >= 0),
    ussd_max_prompts_per_day int          NOT NULL CHECK (ussd_max_prompts_per_day BETWEEN 0 AND 100),
    app_max_per_day         numeric(19,2) NOT NULL CHECK (app_max_per_day >= 0),
    app_max_prompts_per_day int           NOT NULL CHECK (app_max_prompts_per_day BETWEEN 0 AND 100),
    set_by                  varchar(100)  NOT NULL,
    set_at                  timestamptz   NOT NULL DEFAULT clock_timestamp()
);

-- The limits in force: the tenant's, or the defaults.
CREATE FUNCTION member.effective_payment_limits(p_tenant uuid)
    RETURNS TABLE (max_per_prompt numeric, ussd_max_per_day numeric, ussd_max_prompts_per_day int, app_max_per_day numeric,
                   app_max_prompts_per_day int, is_default boolean)
    LANGUAGE sql STABLE
AS $$
    SELECT l.max_per_prompt, l.ussd_max_per_day, l.ussd_max_prompts_per_day, l.app_max_per_day, l.app_max_prompts_per_day, false
      FROM member.payment_limits l WHERE l.tenant_id = p_tenant
    UNION ALL
    SELECT 150000, 150000, 5, 300000, 10, true
     WHERE NOT EXISTS (SELECT 1 FROM member.payment_limits l WHERE l.tenant_id = p_tenant)
$$;

-- ML1
CREATE FUNCTION member.payment_channel(p_requested_by varchar) RETURNS varchar
    LANGUAGE sql IMMUTABLE
AS $$
    SELECT CASE WHEN p_requested_by LIKE 'ussd:%' THEN 'USSD' WHEN p_requested_by LIKE 'member:%' THEN 'APP' END
$$;

-- What a member has asked for today on a channel (prompts, and money in prompts that have not failed).
CREATE FUNCTION member.payments_today(p_tenant uuid, p_customer uuid, p_channel varchar)
    RETURNS TABLE (prompts int, amount numeric)
    LANGUAGE sql STABLE
AS $$
    SELECT count(*)::int, COALESCE(sum(r.amount) FILTER (WHERE r.status <> 'FAILED'), 0)
      FROM payments.stk_request r
      JOIN tenancy.tenant t ON t.tenant_id = r.tenant_id
     WHERE r.tenant_id = p_tenant AND r.member_customer_id = p_customer
       AND member.payment_channel(r.requested_by) = p_channel
       AND (r.requested_at AT TIME ZONE t.time_zone)::date = (clock_timestamp() AT TIME ZONE t.time_zone)::date
$$;

-- ML2, ML3
CREATE FUNCTION payments.check_member_stk_limits() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_channel varchar;
    l record;
    t record;
    v_max_amount numeric;
    v_max_prompts int;
BEGIN
    IF NEW.member_customer_id IS NULL THEN
        RETURN NEW;
    END IF;
    v_channel := member.payment_channel(NEW.requested_by);
    IF v_channel IS NULL THEN
        RAISE EXCEPTION 'MEMBER_PAYMENT_CHANNEL: a member''s prompt is asked for on USSD or the member app' USING ERRCODE = 'P0001';
    END IF;
    -- one member at a time, so two prompts cannot both pass the same remaining allowance
    PERFORM pg_advisory_xact_lock(hashtextextended('mfi:member-pay:' || NEW.member_customer_id::text, 0));
    SELECT * INTO l FROM member.effective_payment_limits(NEW.tenant_id);
    IF NEW.amount > l.max_per_prompt THEN
        RAISE EXCEPTION 'MEMBER_PAYMENT_LIMIT: one prompt can ask for at most %', l.max_per_prompt USING ERRCODE = 'P0001';
    END IF;
    v_max_amount := CASE v_channel WHEN 'USSD' THEN l.ussd_max_per_day ELSE l.app_max_per_day END;
    v_max_prompts := CASE v_channel WHEN 'USSD' THEN l.ussd_max_prompts_per_day ELSE l.app_max_prompts_per_day END;
    SELECT * INTO t FROM member.payments_today(NEW.tenant_id, NEW.member_customer_id, v_channel);
    IF t.prompts + 1 > v_max_prompts THEN
        RAISE EXCEPTION 'MEMBER_PAYMENT_LIMIT: at most % % payment prompts a day', v_max_prompts, v_channel USING ERRCODE = 'P0001';
    END IF;
    IF t.amount + NEW.amount > v_max_amount THEN
        RAISE EXCEPTION 'MEMBER_PAYMENT_LIMIT: at most % a day by %; % already asked for today', v_max_amount, v_channel, t.amount
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER stk_request_member_limits BEFORE INSERT ON payments.stk_request
    FOR EACH ROW EXECUTE FUNCTION payments.check_member_stk_limits();

CREATE FUNCTION member.guard_payment_limits() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'MEMBER_PAYMENT_LIMITS: limits are changed, never removed' USING ERRCODE = 'P0001';
    END IF;
    NEW.set_at := clock_timestamp();
    RETURN NEW;
END $$;
CREATE TRIGGER payment_limits_guard BEFORE INSERT OR UPDATE OR DELETE ON member.payment_limits
    FOR EACH ROW EXECUTE FUNCTION member.guard_payment_limits();

ALTER TABLE member.payment_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE member.payment_limits FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON member.payment_limits
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON member.payment_limits TO mfi_app;
GRANT EXECUTE ON FUNCTION member.effective_payment_limits(uuid), member.payment_channel(varchar),
    member.payments_today(uuid, uuid, varchar) TO mfi_app;
