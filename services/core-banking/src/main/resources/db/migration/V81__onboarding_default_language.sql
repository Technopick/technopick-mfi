-- =============================================================================
-- V81 (increment 88, ADR-0088): the institution's default member language in the onboarding file.
--
--   OB-L default_language, when given, is "en" (English) or "sw" (Swahili) and is written by apply as the
--        institution's default language (V80) in the same transaction, so a dry run proves it; a file without
--        one is warned about (members without a choice of their own would get English)
-- =============================================================================

CREATE FUNCTION onboarding.validate_language(d jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE sql STABLE
    SET search_path = pg_catalog
AS $$
    SELECT 'ERROR', 'default_language', 'must be "en" (English) or "sw" (Swahili)'
     WHERE d ? 'default_language' AND (jsonb_typeof(d->'default_language') IS DISTINCT FROM 'string'
                                       OR d->>'default_language' NOT IN ('en', 'sw'))
    UNION ALL
    SELECT 'WARNING', 'default_language',
           'not given: members without a language of their own will get English (a supervisor can change it later)'
     WHERE NOT d ? 'default_language'
$$;

CREATE OR REPLACE FUNCTION onboarding.validate(d jsonb)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE sql VOLATILE
    SET search_path = pg_catalog
AS $$
    SELECT * FROM (SELECT * FROM onboarding.validate_base(d)
                   UNION ALL SELECT * FROM onboarding.validate_limits_and_calendar(d)
                   UNION ALL SELECT * FROM onboarding.validate_vault_limits(d)
                   UNION ALL SELECT * FROM onboarding.validate_language(d)) p
     ORDER BY 1, 2, 3
$$;

-- apply (V60) also writes the default language, right after the calendar, and reports it.
DO $$
DECLARE
    src text;
    a_cal text := '        -- V52: the calendar of closed days
';
    a_sum text := '''holidays'', (SELECT count(*) FROM tenancy.holiday WHERE tenant_id = v_tid),';
BEGIN
    src := pg_get_functiondef('onboarding.apply(jsonb, text, text, boolean)'::regprocedure);
    IF position(a_cal IN src) = 0 OR position(a_sum IN src) = 0 THEN
        RAISE EXCEPTION 'V81: onboarding.apply is not the V60 version';
    END IF;
    src := replace(src, a_cal,
        '        -- V81: the default member language
        IF d ? ''default_language'' THEN
            INSERT INTO notify.language_settings (tenant_id, default_language, updated_by)
            VALUES (v_tid, d->>''default_language'', ''onboarding:'' || btrim(d->>''reviewed_by''));
        END IF;

' || a_cal);
    src := replace(src, a_sum, a_sum || '
                ''default_language'', (SELECT default_language FROM notify.language_settings WHERE tenant_id = v_tid),');
    EXECUTE src;
END $$;
