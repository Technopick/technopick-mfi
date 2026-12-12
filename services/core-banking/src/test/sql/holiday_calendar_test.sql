-- =============================================================================
-- Tests for V51__holiday_calendar.sql, run as mfi_app (TEST-ONLY tenant D, business date 2026-12-10, a Thursday).
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

DO $$
DECLARE
  t uuid := '00000000-0000-0000-0000-0000000000d4';
  h uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', t::text, false);
  -- HC1: future dates only, within two years, one per date, never deleted or renamed
  BEGIN
    INSERT INTO tenancy.holiday (tenant_id, holiday_id, holiday_date, name, added_by)
    VALUES (t, gen_random_uuid(), '2026-12-10', 'Today', 'user:ops');
    RAISE EXCEPTION 'TEST FAILED HC1a: holiday on the business date';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'HOLIDAY_DATE%' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO tenancy.holiday (tenant_id, holiday_id, holiday_date, name, added_by)
    VALUES (t, gen_random_uuid(), '2029-01-01', 'Far away', 'user:ops');
    RAISE EXCEPTION 'TEST FAILED HC1b: holiday beyond two years';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'HOLIDAY_DATE%' THEN RAISE; END IF;
  END;
  INSERT INTO tenancy.holiday (tenant_id, holiday_id, holiday_date, name, added_by) VALUES
    (t, gen_random_uuid(), '2026-12-12', 'Jamhuri Day (TEST)', 'user:ops'),
    (t, h, '2026-12-25', 'Christmas Day (TEST)', 'user:ops'),
    (t, gen_random_uuid(), '2026-12-26', 'Boxing Day (TEST)', 'user:ops');
  BEGIN
    INSERT INTO tenancy.holiday (tenant_id, holiday_id, holiday_date, name, added_by)
    VALUES (t, gen_random_uuid(), '2026-12-25', 'Again', 'user:ops');
    RAISE EXCEPTION 'TEST FAILED HC1c: two holidays on one date';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    UPDATE tenancy.holiday SET name = 'Renamed' WHERE holiday_id = h;
    RAISE EXCEPTION 'TEST FAILED HC1d: renamed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'HOLIDAY_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM tenancy.holiday WHERE holiday_id = h;
    RAISE EXCEPTION 'TEST FAILED HC1e: deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE tenancy.holiday SET removed_by = 'user:ops', removed_at = now() WHERE holiday_id = h;
    RAISE EXCEPTION 'TEST FAILED HC1f: removed without a reason';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- HC3: Saturday 12 Dec is a holiday, so the next business day is Sunday 13 Dec while Sundays are open
  IF tenancy.next_business_day(t, '2026-12-12') <> '2026-12-13' OR tenancy.next_business_day(t, '2026-12-11') <> '2026-12-11'
     OR tenancy.next_business_day(t, '2026-12-25') <> '2026-12-27' THEN
    RAISE EXCEPTION 'TEST FAILED HC3a: % %', tenancy.next_business_day(t, '2026-12-12'), tenancy.next_business_day(t, '2026-12-25');
  END IF;
  -- HC2: Sundays closed
  INSERT INTO tenancy.calendar_settings (tenant_id, sunday_closed, updated_by) VALUES (t, true, 'user:sup');
  IF tenancy.next_business_day(t, '2026-12-12') <> '2026-12-14' OR tenancy.next_business_day(t, '2026-12-25') <> '2026-12-28' THEN
    RAISE EXCEPTION 'TEST FAILED HC2: %', tenancy.next_business_day(t, '2026-12-12');
  END IF;
  -- HC1: removed with a reason, then the date may be added again
  UPDATE tenancy.holiday SET removed_by = 'user:ops', removed_at = now(), removal_reason = 'Entered in error'
   WHERE holiday_id = h;
  IF tenancy.next_business_day(t, '2026-12-25') <> '2026-12-25' THEN
    RAISE EXCEPTION 'TEST FAILED HC1g: a removed holiday still closes the day';
  END IF;
  BEGIN
    UPDATE tenancy.holiday SET removed_by = 'user:x', removal_reason = 'again' WHERE holiday_id = h;
    RAISE EXCEPTION 'TEST FAILED HC1h: removed twice';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'HOLIDAY_IMMUTABLE%' THEN RAISE; END IF;
  END;
  INSERT INTO tenancy.holiday (tenant_id, holiday_id, holiday_date, name, added_by)
  VALUES (t, gen_random_uuid(), '2026-12-25', 'Christmas Day (TEST)', 'user:ops');
  UPDATE tenancy.calendar_settings SET sunday_closed = false WHERE tenant_id = t;
END $$;

-- Another tenant sees none of tenant D's holidays.
DO $$
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000c9', false);
  IF EXISTS (SELECT 1 FROM tenancy.holiday) THEN
    RAISE EXCEPTION 'TEST FAILED HC5: holidays visible to another tenant';
  END IF;
END $$;
\echo PASS HC1 HC2 HC3 HC5 holidays and closed weekdays move a due date to the next open day; past days never change
