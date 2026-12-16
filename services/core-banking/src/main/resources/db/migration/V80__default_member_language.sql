-- =============================================================================
-- V80 (increment 87, ADR-0087): a default language per institution.
--
--   DL1 a supervisor sets the institution's default language for members, English (en) or Swahili (sw); until set it
--       is English, as before
--   DL2 a member's language is their own choice when they have made one, otherwise the institution's default; it
--       chooses USSD menus and SMS (V32, V66); a phone that is not a member's sees the default
-- =============================================================================

CREATE TABLE notify.language_settings (
    tenant_id         uuid          PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    default_language  char(2)       NOT NULL CHECK (default_language IN ('en', 'sw')),
    updated_by        varchar(100)  NOT NULL,
    updated_at        timestamptz   NOT NULL DEFAULT clock_timestamp()
);

-- DL1
CREATE FUNCTION notify.default_language(p_tenant uuid) RETURNS char(2)
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE((SELECT s.default_language FROM notify.language_settings s WHERE s.tenant_id = p_tenant), 'en')::char(2)
$$;

-- DL2
CREATE FUNCTION notify.member_language(p_tenant uuid, p_customer uuid) RETURNS char(2)
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE((SELECT p.language FROM notify.member_preference p WHERE p.tenant_id = p_tenant AND p.customer_id = p_customer),
                    notify.default_language(p_tenant))::char(2)
$$;

ALTER TABLE notify.language_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE notify.language_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON notify.language_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON notify.language_settings TO mfi_app;
GRANT EXECUTE ON FUNCTION notify.default_language(uuid), notify.member_language(uuid, uuid) TO mfi_app;
