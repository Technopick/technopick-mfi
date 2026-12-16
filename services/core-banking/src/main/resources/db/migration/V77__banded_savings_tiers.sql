-- =============================================================================
-- V77 (increment 84, ADR-0084): banded savings rate tiers.
--
--   BT1 a rate schedule says how its tiers apply: WHOLE_BALANCE (as before, the default: the tier the balance reaches
--       sets the rate for the whole balance) or BANDED (each slice of the balance earns its own tier's rate); fixed once
--       proposed
--   BT2 savings.banded_daily gives a banded day's exact interest: the sum over tiers of the slice above the tier's
--       minimum and below the next tier's minimum, times the tier's rate, / 36500, rounded to 10 places; null when the
--       schedule in force is not banded
--   BT3 interest_accrual keeps that exact amount (banded_exact) and daily_exact uses it when present; for a banded
--       schedule the accrual's rate is the highest rate among the tiers the balance reaches (rate_for)
--   BT4 the accrual check requires banded_exact to be exactly the banded amount (or null when not banded) and rounds
--       the period from daily_exact, as before
-- =============================================================================

-- BT1
ALTER TABLE savings.product_rate
    ADD COLUMN tier_method varchar(14) NOT NULL DEFAULT 'WHOLE_BALANCE' CHECK (tier_method IN ('WHOLE_BALANCE', 'BANDED'));

CREATE FUNCTION savings.guard_product_rate_method() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.tier_method IS DISTINCT FROM OLD.tier_method THEN
        RAISE EXCEPTION 'SAVINGS_RATE_FINAL: how the tiers apply never changes once proposed' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER product_rate_method_guard BEFORE UPDATE ON savings.product_rate
    FOR EACH ROW EXECUTE FUNCTION savings.guard_product_rate_method();

-- BT2
CREATE FUNCTION savings.banded_daily(p_tenant uuid, p_product varchar, p_date date, p_balance numeric) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    WITH s AS (
        SELECT r.rate_id, r.tier_method FROM savings.product_rate r
         WHERE r.tenant_id = p_tenant AND r.product_code = p_product AND r.status = 'APPROVED' AND r.effective_from <= p_date
         ORDER BY r.effective_from DESC LIMIT 1
    ), t AS (
        SELECT t.min_balance, t.rate, lead(t.min_balance) OVER (ORDER BY t.min_balance) AS next_min
          FROM savings.product_rate_tier t, s
         WHERE t.tenant_id = p_tenant AND t.rate_id = s.rate_id
    )
    SELECT CASE WHEN (SELECT tier_method FROM s) IS DISTINCT FROM 'BANDED' THEN NULL
                WHEN p_balance IS NULL OR p_balance <= 0 THEN 0
                ELSE round(COALESCE((SELECT sum(greatest(least(p_balance, COALESCE(t.next_min, p_balance)) - t.min_balance, 0) * t.rate)
                                       FROM t), 0) / 36500, 10)
           END
$$;

-- BT3: for a banded schedule the rate shown is the highest among the tiers the balance reaches (a slice above the minimum).
CREATE OR REPLACE FUNCTION savings.rate_for(p_tenant uuid, p_product varchar, p_date date, p_balance numeric) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    WITH s AS (
        SELECT r.rate_id, r.tier_method FROM savings.product_rate r
         WHERE r.tenant_id = p_tenant AND r.product_code = p_product AND r.status = 'APPROVED' AND r.effective_from <= p_date
         ORDER BY r.effective_from DESC LIMIT 1
    )
    SELECT CASE
        WHEN p_balance IS NULL OR p_balance <= 0 THEN 0
        WHEN EXISTS (SELECT 1 FROM s WHERE tier_method = 'BANDED') THEN
            COALESCE((SELECT max(t.rate) FROM savings.product_rate_tier t, s
                       WHERE t.tenant_id = p_tenant AND t.rate_id = s.rate_id AND t.min_balance < p_balance), 0)
        WHEN EXISTS (SELECT 1 FROM s) THEN
            COALESCE((SELECT t.rate FROM savings.product_rate_tier t, s
                       WHERE t.tenant_id = p_tenant AND t.rate_id = s.rate_id AND t.min_balance <= p_balance
                       ORDER BY t.min_balance DESC LIMIT 1), 0)
        ELSE (SELECT CASE WHEN p_balance >= p.interest_min_balance THEN p.interest_rate ELSE 0 END
                FROM savings.deposit_product p WHERE p.tenant_id = p_tenant AND p.product_code = p_product)
    END
$$;

-- BT3: the generated daily amount uses the banded amount when there is one (recomputed identically for existing rows).
ALTER TABLE savings.interest_accrual
    DROP COLUMN daily_exact,
    ADD COLUMN banded_exact numeric(29,10) CHECK (banded_exact IS NULL OR banded_exact >= 0);
ALTER TABLE savings.interest_accrual
    ADD COLUMN daily_exact numeric(29,10) GENERATED ALWAYS AS (COALESCE(banded_exact, round(balance * rate / 36500, 10))) STORED;

-- BT4: the accrual check (as V62, with the banded amount).
CREATE OR REPLACE FUNCTION savings.check_interest_accrual() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    a savings.deposit_account%ROWTYPE;
    v_balance numeric;
    v_last_end date;
    v_prev_exact numeric;
    v_prev_posted numeric;
    v_expected numeric;
    v_banded numeric;
    v_key text;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM tenancy.business_date b
                     JOIN ledger.eod_run r ON r.tenant_id = b.tenant_id AND r.business_date = b.current_date_
                    WHERE b.tenant_id = NEW.tenant_id AND b.current_date_ = NEW.business_date AND r.status = 'RUNNING') THEN
        RAISE EXCEPTION 'EOD_WRONG_DATE: % is not the current business date with a RUNNING EOD', NEW.business_date
            USING ERRCODE = 'P0001';
    END IF;
    SELECT * INTO a FROM savings.deposit_account WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    IF a.status = 'CLOSED' OR NEW.product_code <> a.product_code OR NEW.branch_code <> a.branch_code THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_MISMATCH: account %, product or rate do not match', a.account_number
            USING ERRCODE = 'P0001';
    END IF;
    SELECT COALESCE(sum(CASE l.side WHEN 'C' THEN l.amount ELSE -l.amount END), 0) INTO v_balance
      FROM ledger.journal_line l
      JOIN ledger.journal_entry e ON e.tenant_id = l.tenant_id AND e.entry_id = l.entry_id
     WHERE l.tenant_id = NEW.tenant_id AND l.subledger_account_id = NEW.account_id AND e.business_date <= NEW.business_date;
    IF v_balance <> NEW.balance THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_BALANCE: balance % is not the ledger balance %', NEW.balance, v_balance
            USING ERRCODE = 'P0001';
    END IF;
    IF NEW.rate <> savings.rate_for(NEW.tenant_id, a.product_code, NEW.business_date, v_balance) THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_MISMATCH: rate % is not the rate % in force for a balance of % on %', NEW.rate,
            savings.rate_for(NEW.tenant_id, a.product_code, NEW.business_date, v_balance), v_balance, NEW.business_date
            USING ERRCODE = 'P0001';
    END IF;
    v_banded := savings.banded_daily(NEW.tenant_id, a.product_code, NEW.business_date, v_balance);
    IF NEW.banded_exact IS DISTINCT FROM v_banded THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_BANDED: the banded day''s interest is %, not %', v_banded, NEW.banded_exact
            USING ERRCODE = 'P0001';
    END IF;
    SELECT max(period_end) INTO v_last_end FROM savings.interest_posting
     WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id;
    SELECT COALESCE(sum(daily_exact), 0), COALESCE(sum(posted), 0) INTO v_prev_exact, v_prev_posted
      FROM savings.interest_accrual
     WHERE tenant_id = NEW.tenant_id AND account_id = NEW.account_id
       AND business_date > COALESCE(v_last_end, '-infinity'::date);
    v_expected := round(v_prev_exact + COALESCE(v_banded, round(NEW.balance * NEW.rate / 36500, 10)), 2) - v_prev_posted;
    IF NEW.posted <> v_expected THEN
        RAISE EXCEPTION 'INTEREST_ACCRUAL_ROUNDING: posted % but the period needs %', NEW.posted, v_expected
            USING ERRCODE = 'P0001';
    END IF;
    IF NEW.entry_id IS NOT NULL THEN
        SELECT idempotency_key INTO v_key FROM ledger.journal_entry WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
        IF v_key IS DISTINCT FROM 'savings-accrual:' || NEW.product_code || ':' || NEW.branch_code || ':' || NEW.business_date THEN
            RAISE EXCEPTION 'EOD_ENTRY_MISMATCH: entry % is not the accrual entry', NEW.entry_id USING ERRCODE = 'P0001';
        END IF;
    END IF;
    RETURN NEW;
END $$;

GRANT EXECUTE ON FUNCTION savings.banded_daily(uuid, varchar, date, numeric) TO mfi_app;
