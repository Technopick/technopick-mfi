-- =============================================================================
-- Tests for V80__default_member_language.sql, run as mfi_app on TEST-ONLY tenants A and B. Rolled back.
-- USSD and SMS in the default language are tested in UssdIntegrationTest and SmsIntegrationTest.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
DO $$
DECLARE
  t uuid := '00000000-0000-0000-0000-0000000000a1'; b uuid := '00000000-0000-0000-0000-0000000000b2';
  chooser uuid; other uuid;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  -- DL1: English until set; only en or sw
  IF NOT EXISTS (SELECT 1 FROM notify.language_settings) AND notify.default_language(t) <> 'en' THEN
    RAISE EXCEPTION 'TEST FAILED DL1a: English by default';
  END IF;
  BEGIN
    INSERT INTO notify.language_settings (tenant_id, default_language, updated_by) VALUES (t, 'fr', 'user:dl-sup');
    RAISE EXCEPTION 'TEST FAILED DL1b: an unsupported language';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  INSERT INTO notify.language_settings (tenant_id, default_language, updated_by) VALUES (t, 'sw', 'user:dl-sup')
  ON CONFLICT (tenant_id) DO UPDATE SET default_language = 'sw';
  IF notify.default_language(t) <> 'sw' THEN RAISE EXCEPTION 'TEST FAILED DL1c: default set'; END IF;

  -- DL2: a member's own choice wins; without one, the default
  SELECT customer_id INTO chooser FROM customer.customer ORDER BY customer_id LIMIT 1;
  SELECT customer_id INTO other FROM customer.customer c
   WHERE NOT EXISTS (SELECT 1 FROM notify.member_preference p WHERE p.customer_id = c.customer_id) AND c.customer_id <> chooser
   ORDER BY customer_id LIMIT 1;
  IF chooser IS NULL OR other IS NULL THEN RAISE EXCEPTION 'TEST FAILED DL0: fixtures'; END IF;
  INSERT INTO notify.member_preference (tenant_id, customer_id, language, payment_alerts, reminders, updated_by)
  VALUES (t, chooser, 'en', true, true, 'user:dl-teller')
  ON CONFLICT (tenant_id, customer_id) DO UPDATE SET language = 'en';
  IF notify.member_language(t, chooser) <> 'en' THEN RAISE EXCEPTION 'TEST FAILED DL2a: own choice'; END IF;
  IF notify.member_language(t, other) <> 'sw' THEN RAISE EXCEPTION 'TEST FAILED DL2b: institution default'; END IF;

  -- another institution keeps its own default and cannot see this one
  PERFORM set_config('app.tenant_id', b::text, true);
  IF (SELECT count(*) FROM notify.language_settings) <> 0 THEN RAISE EXCEPTION 'TEST FAILED DL3a: tenant B sees A'; END IF;
  IF notify.default_language(b) <> 'en' OR notify.default_language(t) <> 'en' THEN
    RAISE EXCEPTION 'TEST FAILED DL3b: tenant B keeps English and cannot read A''s setting';
  END IF;
END $$;
\echo PASS DL1 DL2 DL3 default language: English until set, en or sw only, the member choice wins, per institution
ROLLBACK;
