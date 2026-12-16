-- =============================================================================
-- Tests for V77__banded_savings_tiers.sql, run as mfi_app on TEST-ONLY tenant A, product SAVT. Rolled back.
-- Banded accruals at end of day are tested in SavingsRateIntegrationTest.
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on

BEGIN;
DO $$
DECLARE
  t uuid := '00000000-0000-0000-0000-0000000000a1'; today date; d date; w uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  v numeric;
BEGIN
  PERFORM set_config('app.tenant_id', t::text, true);
  SELECT current_date_ INTO today FROM tenancy.business_date;
  d := today + 400;
  UPDATE savings.product_rate SET status = 'REJECTED', decided_by = 'user:bt-sup', decision_reason = 'TEST-ONLY clear'
   WHERE product_code = 'SAVT' AND status = 'PENDING';
  -- BT1: whole balance by default, banded when asked; fixed once proposed
  INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by)
  VALUES (t, w, 'SAVT', d, 'Whole-balance tiers (TEST-ONLY)', 'user:bt-fin');
  INSERT INTO savings.product_rate_tier (tenant_id, rate_id, min_balance, rate) VALUES (t, w, 0, 2), (t, w, 10000, 5), (t, w, 50000, 8);
  IF (SELECT tier_method FROM savings.product_rate WHERE rate_id = w) <> 'WHOLE_BALANCE' THEN
    RAISE EXCEPTION 'TEST FAILED BT1a: default method';
  END IF;
  BEGIN
    UPDATE savings.product_rate SET tier_method = 'BANDED' WHERE rate_id = w;
    RAISE EXCEPTION 'TEST FAILED BT1b: method changed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'SAVINGS_RATE_FINAL%' THEN RAISE; END IF;
  END;
  UPDATE savings.product_rate SET status = 'APPROVED', decided_by = 'user:bt-sup' WHERE rate_id = w;

  -- BT2 BT3: whole balance: no banded amount, the reached tier's rate
  IF savings.banded_daily(t, 'SAVT', d, 60000) IS NOT NULL OR savings.rate_for(t, 'SAVT', d, 60000) <> 8 THEN
    RAISE EXCEPTION 'TEST FAILED BT2a: whole-balance schedule';
  END IF;

  -- a banded schedule a day later: each slice its own rate
  INSERT INTO savings.product_rate (tenant_id, rate_id, product_code, effective_from, reason, requested_by, tier_method)
  VALUES (t, b, 'SAVT', d + 1, 'Banded tiers (TEST-ONLY)', 'user:bt-fin', 'BANDED');
  INSERT INTO savings.product_rate_tier (tenant_id, rate_id, min_balance, rate) VALUES (t, b, 1000, 2), (t, b, 10000, 5), (t, b, 50000, 8);
  UPDATE savings.product_rate SET status = 'APPROVED', decided_by = 'user:bt-sup' WHERE rate_id = b;
  -- 60,000: 9,000 at 2% + 40,000 at 5% + 10,000 at 8% = 298,000 / 36,500
  v := savings.banded_daily(t, 'SAVT', d + 1, 60000);
  IF v <> round(298000::numeric / 36500, 10) OR savings.rate_for(t, 'SAVT', d + 1, 60000) <> 8 THEN
    RAISE EXCEPTION 'TEST FAILED BT2b: banded 60,000 gives % at rate %', v, savings.rate_for(t, 'SAVT', d + 1, 60000);
  END IF;
  -- exactly 10,000: only the first slice earns, at 2%
  v := savings.banded_daily(t, 'SAVT', d + 1, 10000);
  IF v <> round(9000 * 2::numeric / 36500, 10) OR savings.rate_for(t, 'SAVT', d + 1, 10000) <> 2 THEN
    RAISE EXCEPTION 'TEST FAILED BT2c: banded 10,000 gives %', v;
  END IF;
  -- below the lowest tier: nothing
  IF savings.banded_daily(t, 'SAVT', d + 1, 800) <> 0 OR savings.rate_for(t, 'SAVT', d + 1, 800) <> 0 THEN
    RAISE EXCEPTION 'TEST FAILED BT2d: below the lowest tier earns';
  END IF;
  -- the whole-balance schedule still applies the day before
  IF savings.banded_daily(t, 'SAVT', d, 60000) IS NOT NULL THEN
    RAISE EXCEPTION 'TEST FAILED BT2e: banded before its date';
  END IF;
  RAISE NOTICE 'banded_tiers_test: BT1-BT3 passed';
END $$;
ROLLBACK;
