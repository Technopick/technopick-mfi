-- =============================================================================
-- V45: running loans in the balance migration (ADR-0049).
--
-- Three more files in the same file set and the same run as V44's members, savings and shares:
--   loans.csv              one row per running loan (borrower, product, branch, principal disbursed,
--                          disbursement date, credit held ahead)
--   loan_installments.csv  the loan's schedule with, per instalment, what was paid, the interest
--                          accrued and the penalties charged up to the cut-over date
--   guarantors.csv         guarantees still locked on guarantors' savings
--
-- A migrated loan is made of the same records as a loan made here, so end of day, repayments,
-- closure, arrears, PAR, IFRS 9, restructuring, settlement and guarantor calls work on it unchanged:
-- an application submitted by the preparer and approved by the reviewer (with its guarantees), the
-- loan, schedule version 1, a disbursement of the principal, the interest accrued and the penalties
-- charged to the cut-over date, and one repayment allocating what was paid before it. Each of these
-- is posted against the opening balance clearing account, so the loan accounts open at exactly the
-- old trial balance (checked per account and branch before anything is made, and proved again after).
--
-- The rules that apply to new lending (product amount and term limits, loan limits) and to end of day
-- (records only during a running close, penalties within the product's rule) are relaxed only for
-- these opening records, only while the migration is being applied: the clearing account is
-- registered and the run is not yet recorded, which only the administrator's migration.apply can do.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- The repayment that carries what was paid before the cut-over
-- ---------------------------------------------------------------------------
ALTER TABLE lending.repayment DROP CONSTRAINT repayment_channel_check;
ALTER TABLE lending.repayment ADD CONSTRAINT repayment_channel_check
    CHECK (channel IN ('MPESA_C2B', 'MPESA_STK', 'BANK', 'TELLER', 'SWITCH', 'INTERNAL', 'SUSPENSE', 'MIGRATION'));

-- ---------------------------------------------------------------------------
-- What each loan was called before, and when it was really disbursed
-- ---------------------------------------------------------------------------
CREATE TABLE migration.loan_map (
    tenant_id      uuid        NOT NULL REFERENCES tenancy.tenant (tenant_id),
    legacy_loan    varchar(40) NOT NULL,
    loan_id        uuid        NOT NULL,
    loan_number    varchar(34) NOT NULL,
    application_id uuid        NOT NULL,
    disbursed_on   date        NOT NULL,
    PRIMARY KEY (tenant_id, legacy_loan),
    UNIQUE (tenant_id, loan_id),
    FOREIGN KEY (tenant_id, loan_id) REFERENCES lending.loan (tenant_id, loan_id)
);
CREATE TRIGGER loan_map_immutable BEFORE UPDATE OR DELETE ON migration.loan_map FOR EACH ROW EXECUTE FUNCTION migration.guard_immutable();
ALTER TABLE migration.loan_map ENABLE ROW LEVEL SECURITY;
ALTER TABLE migration.loan_map FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON migration.loan_map USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT ON migration.loan_map TO mfi_app;

-- True only inside migration.apply: the clearing account is registered and the run not yet recorded.
CREATE FUNCTION migration.in_progress(p_tenant uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
AS $$
    SELECT EXISTS (SELECT 1 FROM migration.clearing c WHERE c.tenant_id = p_tenant)
       AND NOT EXISTS (SELECT 1 FROM migration.run r WHERE r.tenant_id = p_tenant)
$$;
REVOKE ALL ON FUNCTION migration.in_progress(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION migration.in_progress(uuid) TO mfi_app;

-- An opening record's entry: posted by the migration, with exactly the expected key, dated after the record.
CREATE FUNCTION migration.opening_entry(p_tenant uuid, p_entry uuid, p_key text, p_record_date date) RETURNS boolean
    LANGUAGE sql STABLE
AS $$
    SELECT migration.in_progress(p_tenant) AND EXISTS (
        SELECT 1 FROM ledger.journal_entry e
         WHERE e.tenant_id = p_tenant AND e.entry_id = p_entry AND e.source = 'MIGRATION'
           AND e.idempotency_key = p_key AND p_record_date < e.business_date)
$$;
GRANT EXECUTE ON FUNCTION migration.opening_entry(uuid, uuid, text, date) TO mfi_app;

-- Accounts the loan files open (principal, interest and penalty receivable, credit held).
CREATE FUNCTION migration.is_loan_account(p_tenant uuid, p_code varchar) RETURNS boolean
    LANGUAGE sql STABLE
AS $$
    SELECT EXISTS (SELECT 1 FROM lending.loan_product_version v WHERE v.tenant_id = p_tenant
                     AND p_code IN (v.gl_principal, v.gl_interest_receivable, v.gl_penalty_receivable, v.gl_overpayment))
$$;

-- Interest this system would have accrued on an instalment by the end of p_as_of (accrual/v1, InterestAccrual.java).
CREATE FUNCTION migration.accrued_to_date(p_interest numeric, p_start date, p_due date, p_as_of date, p_rounding varchar)
    RETURNS numeric LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v_days int := p_due - p_start;
    v_elapsed int := GREATEST(0, LEAST(p_due - p_start, p_as_of - p_start));
    v_share numeric;
    v_cents numeric;
BEGIN
    IF v_days <= 0 THEN RETURN NULL; END IF;
    IF v_elapsed = v_days THEN RETURN p_interest; END IF;
    v_share := p_interest * v_elapsed / v_days;
    IF p_rounding = 'HALF_UP' THEN RETURN round(v_share, 2); END IF;
    v_cents := v_share * 100;
    IF v_cents - trunc(v_cents) = 0.5 THEN  -- a tie goes to the even cent
        RETURN (trunc(v_cents) + CASE WHEN mod(trunc(v_cents), 2) = 0 THEN 0 ELSE 1 END) / 100;
    END IF;
    RETURN round(v_share, 2);
END $$;

-- ---------------------------------------------------------------------------
-- The loan rules relaxed for the opening records only
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v text := pg_get_functiondef('lending.guard_loan()'::regprocedure);
    a text := 'IF NEW.principal NOT BETWEEN v.min_principal AND v.max_principal
           OR NEW.term_months NOT BETWEEN v.min_term_months AND v.max_term_months THEN';
    b text := 'AND je.idempotency_key LIKE ''loan:'' || NEW.loan_id || '':DISBURSE:%''';
BEGIN
    IF position(a IN v) = 0 OR position(b IN v) = 0 THEN
        RAISE EXCEPTION 'V45: lending.guard_loan is not as expected';
    END IF;
    -- an old loan keeps the amount and term it was given, even outside the product's current limits
    v := replace(v, a, 'IF NOT migration.in_progress(NEW.tenant_id) AND (NEW.principal NOT BETWEEN v.min_principal AND v.max_principal
           OR NEW.term_months NOT BETWEEN v.min_term_months AND v.max_term_months) THEN');
    -- its disbursement is the migration's opening entry
    v := replace(v, b, 'AND (je.idempotency_key LIKE ''loan:'' || NEW.loan_id || '':DISBURSE:%''
                               OR migration.opening_entry(NEW.tenant_id, je.entry_id, ''migration:loan:'' || NEW.loan_id || '':DISBURSE'', je.business_date - 1))');
    EXECUTE v;

    v := pg_get_functiondef('lending.check_application_limits()'::regprocedure);
    a := 'IF NEW.status <> ''APPROVED'' OR OLD.status = ''APPROVED'' OR NEW.customer_id IS NULL THEN';
    IF position(a IN v) = 0 THEN
        RAISE EXCEPTION 'V45: lending.check_application_limits is not as expected';
    END IF;
    -- today's loan limits were not the rules when an old loan was given
    v := replace(v, a, 'IF NEW.status <> ''APPROVED'' OR OLD.status = ''APPROVED'' OR NEW.customer_id IS NULL
       OR (NEW.idempotency_key LIKE ''migration:%'' AND migration.in_progress(NEW.tenant_id)) THEN');
    EXECUTE v;

    v := pg_get_functiondef('lending.check_penalty_rule()'::regprocedure);
    a := 'BEGIN
    SELECT pv.* INTO v FROM lending.loan l';
    IF position(a IN v) = 0 THEN
        RAISE EXCEPTION 'V45: lending.check_penalty_rule is not as expected';
    END IF;
    -- a penalty the old system charged under its own rule
    v := replace(v, a, 'BEGIN
    IF migration.opening_entry(NEW.tenant_id, NEW.entry_id,
            ''migration:loan:'' || NEW.loan_id || '':PENALTY:'' || NEW.installment_no, NEW.business_date) THEN
        RETURN NEW;
    END IF;
    SELECT pv.* INTO v FROM lending.loan l');
    EXECUTE v;
END $$;

-- V19's record check, with the opening records (dated the cut-over, posted on the first business date) allowed.
CREATE OR REPLACE FUNCTION lending.check_eod_record() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_key text;
    v_expected_key text;
    v_entry_date date;
    v_a0 numeric;
    v_paid numeric;
    v_expected numeric;
    v_opening boolean;
BEGIN
    v_opening := NEW.entry_id IS NOT NULL AND migration.opening_entry(NEW.tenant_id, NEW.entry_id,
        'migration:loan:' || NEW.loan_id || CASE TG_TABLE_NAME WHEN 'loan_accrual' THEN ':ACCRUE'
                                                               ELSE ':PENALTY:' || NEW.installment_no END, NEW.business_date);
    IF NOT v_opening AND NOT EXISTS (SELECT 1 FROM tenancy.business_date b
                     JOIN ledger.eod_run r ON r.tenant_id = b.tenant_id AND r.business_date = b.current_date_
                    WHERE b.tenant_id = NEW.tenant_id AND b.current_date_ = NEW.business_date
                      AND r.status = 'RUNNING') THEN
        RAISE EXCEPTION 'EOD_WRONG_DATE: % is not the current business date with a RUNNING EOD', NEW.business_date
            USING ERRCODE = 'P0001';
    END IF;
    IF (SELECT status FROM lending.loan WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id) <> 'ACTIVE' THEN
        RAISE EXCEPTION 'LENDING_LOAN_NOT_ACTIVE: EOD records need an ACTIVE loan' USING ERRCODE = 'P0001';
    END IF;
    IF TG_TABLE_NAME = 'loan_accrual' THEN
        SELECT COALESCE(sum(amount), 0) INTO v_a0 FROM lending.loan_accrual
         WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id AND installment_no = NEW.installment_no;
        SELECT COALESCE(sum(al.amount), 0) INTO v_paid
          FROM lending.repayment_allocation al
          JOIN lending.repayment r ON r.tenant_id = al.tenant_id AND r.repayment_id = al.repayment_id
         WHERE al.tenant_id = NEW.tenant_id AND r.loan_id = NEW.loan_id AND al.installment_no = NEW.installment_no
           AND al.component = 'INTEREST';
        v_expected := NEW.amount - (GREATEST(v_a0 + NEW.amount, v_paid) - GREATEST(v_a0, v_paid));
        IF NEW.recognized_earlier <> v_expected THEN
            RAISE EXCEPTION 'EOD_RECOGNITION_MISMATCH: installment % recognised earlier % but repayments make it %',
                NEW.installment_no, NEW.recognized_earlier, v_expected USING ERRCODE = 'P0001';
        END IF;
        IF NEW.entry_id IS NULL THEN
            RETURN NEW;
        END IF;
    END IF;
    IF v_opening THEN
        RETURN NEW;
    END IF;
    SELECT idempotency_key, business_date INTO v_key, v_entry_date FROM ledger.journal_entry
     WHERE tenant_id = NEW.tenant_id AND entry_id = NEW.entry_id;
    v_expected_key := 'loan:' || NEW.loan_id || CASE TG_TABLE_NAME
        WHEN 'loan_accrual'   THEN ':ACCRUE:' || NEW.business_date
        WHEN 'penalty_charge' THEN ':PENALTY:' || NEW.installment_no || ':' || NEW.business_date END;
    IF v_key IS DISTINCT FROM v_expected_key OR v_entry_date <> NEW.business_date THEN
        RAISE EXCEPTION 'EOD_ENTRY_MISMATCH: entry % is not %', NEW.entry_id, v_expected_key USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

-- ---------------------------------------------------------------------------
-- Staging: V44's four tables and the three loan files
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION migration.prepare() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    DROP TABLE IF EXISTS pg_temp.mig_member, pg_temp.mig_savings, pg_temp.mig_share, pg_temp.mig_tb,
                         pg_temp.mig_loan, pg_temp.mig_installment, pg_temp.mig_guarantor;
    CREATE TEMP TABLE mig_member (line_no int GENERATED ALWAYS AS IDENTITY, legacy_number text, first_name text, middle_name text,
        last_name text, date_of_birth text, id_type text, id_number text, kra_pin text, phone text, email text, branch text,
        joined_on text, kyc_verified text);
    CREATE TEMP TABLE mig_savings (line_no int GENERATED ALWAYS AS IDENTITY, legacy_account text, legacy_member text, product text,
        branch text, balance text, opened_on text, status text);
    CREATE TEMP TABLE mig_share (line_no int GENERATED ALWAYS AS IDENTITY, legacy_member text, amount text);
    CREATE TEMP TABLE mig_tb (line_no int GENERATED ALWAYS AS IDENTITY, account_code text, branch text, debit text, credit text);
    CREATE TEMP TABLE mig_loan (line_no int GENERATED ALWAYS AS IDENTITY, legacy_loan text, legacy_member text, product text,
        branch text, principal text, disbursed_on text, credit text);
    CREATE TEMP TABLE mig_installment (line_no int GENERATED ALWAYS AS IDENTITY, legacy_loan text, installment_no text, due_date text,
        principal text, interest text, principal_paid text, interest_paid text, interest_accrued text, penalty_charged text,
        penalty_paid text);
    CREATE TEMP TABLE mig_guarantor (line_no int GENERATED ALWAYS AS IDENTITY, legacy_loan text, legacy_guarantor text,
        legacy_account text, amount text, consent_reference text);
END $$;

-- ---------------------------------------------------------------------------
-- Loan checks (called by migration.validate after it has read members, savings and the trial balance)
-- ---------------------------------------------------------------------------
CREATE FUNCTION migration.loan_problems(m jsonb, v_tid uuid, v_cut date, v_today date)
    RETURNS TABLE (severity text, item text, message text)
    LANGUAGE plpgsql VOLATILE
AS $$
BEGIN
    -- normalised rows; an empty paid, accrued or penalty column means 0
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_l (line_no int, legacy text, member text, product text, branch text, principal numeric,
        disbursed date, credit numeric, raw_principal text, raw_disbursed text, raw_credit text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_l;
    INSERT INTO pg_temp.mig_l
    SELECT line_no, btrim(legacy_loan), btrim(legacy_member), upper(btrim(product)), upper(btrim(branch)), migration.amount(principal),
           migration.day(disbursed_on), migration.amount(coalesce(nullif(btrim(credit), ''), '0')), principal, disbursed_on, credit
      FROM pg_temp.mig_loan;
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_i (line_no int, loan text, no int, due date, principal numeric, interest numeric,
        principal_paid numeric, interest_paid numeric, interest_accrued numeric, penalty_charged numeric, penalty_paid numeric,
        raw_no text, raw_due text, amounts_ok boolean) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_i;
    INSERT INTO pg_temp.mig_i
    SELECT x.line_no, btrim(x.legacy_loan),
           CASE WHEN btrim(x.installment_no) ~ '^[0-9]{1,4}$' THEN btrim(x.installment_no)::int END,
           migration.day(x.due_date), a.p, a.i, a.pp, a.ip, a.ia, a.pc, a.pnp, x.installment_no, x.due_date,
           a.p >= 0 AND a.i >= 0 AND a.pp >= 0 AND a.ip >= 0 AND a.ia >= 0 AND a.pc >= 0 AND a.pnp >= 0
      FROM pg_temp.mig_installment x
     CROSS JOIN LATERAL (SELECT migration.amount(x.principal) AS p, migration.amount(x.interest) AS i,
           migration.amount(coalesce(nullif(btrim(x.principal_paid), ''), '0')) AS pp,
           migration.amount(coalesce(nullif(btrim(x.interest_paid), ''), '0')) AS ip,
           migration.amount(coalesce(nullif(btrim(x.interest_accrued), ''), '0')) AS ia,
           migration.amount(coalesce(nullif(btrim(x.penalty_charged), ''), '0')) AS pc,
           migration.amount(coalesce(nullif(btrim(x.penalty_paid), ''), '0')) AS pnp) a;
    UPDATE pg_temp.mig_i SET amounts_ok = false WHERE amounts_ok IS NULL;
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_g (line_no int, loan text, guarantor text, account text, amount numeric, consent text,
        raw_amount text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_g;
    INSERT INTO pg_temp.mig_g
    SELECT line_no, btrim(legacy_loan), btrim(legacy_guarantor), btrim(legacy_account), migration.amount(amount), btrim(consent_reference), amount
      FROM pg_temp.mig_guarantor;

    -- each loan's product: its newest approved version
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_pv ON COMMIT DROP AS
    SELECT DISTINCT ON (v.product_code) v.* FROM lending.loan_product_version v WHERE false;
    TRUNCATE pg_temp.mig_pv;
    INSERT INTO pg_temp.mig_pv
    SELECT DISTINCT ON (v.product_code) v.* FROM lending.loan_product_version v
     WHERE v.tenant_id = v_tid AND v.status = 'ACTIVE' ORDER BY v.product_code, v.version DESC;

    -- each instalment with the start of its interest period (the previous due date, or the disbursement)
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_ip (loan text, no int, due date, period_start date, target numeric) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_ip;
    INSERT INTO pg_temp.mig_ip
    SELECT i.loan, i.no, i.due, coalesce(lag(i.due) OVER w, l.disbursed), NULL
      FROM pg_temp.mig_i i JOIN pg_temp.mig_l l ON l.legacy = i.loan
     WHERE i.no IS NOT NULL AND i.due IS NOT NULL
    WINDOW w AS (PARTITION BY i.loan ORDER BY i.no);
    UPDATE pg_temp.mig_ip p SET target = migration.accrued_to_date(i.interest, p.period_start, p.due, v_cut, pv.rounding_mode)
      FROM pg_temp.mig_i i, pg_temp.mig_l l, pg_temp.mig_pv pv
     WHERE i.loan = p.loan AND i.no = p.no AND l.legacy = p.loan AND pv.product_code = l.product
       AND p.period_start IS NOT NULL AND p.due > p.period_start AND i.interest IS NOT NULL;

    RETURN QUERY
    -- loans
    SELECT 'ERROR', 'loans.csv line ' || (x.line_no + 1), c.msg
      FROM (SELECT l.*, mm.legacy AS m_legacy, mm.verified AS m_verified, pv.version_id AS pv_id
              FROM pg_temp.mig_l l LEFT JOIN pg_temp.mig_m mm ON mm.legacy = l.member
              LEFT JOIN pg_temp.mig_pv pv ON pv.product_code = l.product) x
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN coalesce(x.legacy, '') !~ '^[A-Za-z0-9/._-]{1,40}$' THEN 'legacy_loan: 1-40 letters, digits, / . _ -' END),
        (CASE WHEN x.m_legacy IS NULL THEN 'member ' || coalesce(x.member, '(empty)') || ' is not in members.csv' END),
        (CASE WHEN x.m_legacy IS NOT NULL AND x.m_verified IS FALSE THEN 'member ' || x.member
              || ' is not KYC-verified; a borrower must be verified in the old system first' END),
        (CASE WHEN x.pv_id IS NULL THEN 'product ' || coalesce(x.product, '(empty)') || ' is not an approved loan product of the tenant' END),
        (CASE WHEN NOT EXISTS (SELECT 1 FROM tenancy.branch b WHERE b.tenant_id = v_tid AND b.branch_code = x.branch)
              THEN 'branch ' || coalesce(x.branch, '(empty)') || ' is not a branch of the tenant' END),
        (CASE WHEN x.principal IS NULL OR x.principal <= 0 THEN 'principal ' || coalesce(x.raw_principal, '(empty)')
              || ' must be the amount disbursed, above 0 (digits, at most 2 decimals, no commas)' END),
        (CASE WHEN x.disbursed IS NULL OR x.disbursed > v_cut THEN 'disbursed_on must be a date on or before the cut-over date' END),
        (CASE WHEN x.credit IS NULL OR x.credit < 0 THEN 'credit ' || coalesce(x.raw_credit, '') || ' must be an amount of 0 or more' END),
        (CASE WHEN NOT EXISTS (SELECT 1 FROM pg_temp.mig_i i WHERE i.loan = x.legacy) THEN 'the loan has no instalments in loan_installments.csv' END)) c(msg)
     WHERE c.msg IS NOT NULL
    UNION ALL SELECT 'ERROR', 'loans.csv', 'legacy_loan ' || x.legacy || ' appears ' || count(*) || ' times'
      FROM pg_temp.mig_l x GROUP BY x.legacy HAVING count(*) > 1

    -- instalments, row by row
    UNION ALL SELECT 'ERROR', 'loan_installments.csv line ' || (x.line_no + 1), c.msg
      FROM (SELECT i.*, l.legacy AS l_legacy, p.target FROM pg_temp.mig_i i LEFT JOIN pg_temp.mig_l l ON l.legacy = i.loan
              LEFT JOIN pg_temp.mig_ip p ON p.loan = i.loan AND p.no = i.no) x
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN x.l_legacy IS NULL THEN 'loan ' || coalesce(x.loan, '(empty)') || ' is not in loans.csv' END),
        (CASE WHEN x.no IS NULL OR x.no < 1 THEN 'installment_no ' || coalesce(x.raw_no, '(empty)') || ' must be a number from 1' END),
        (CASE WHEN x.due IS NULL THEN 'due_date ' || coalesce(x.raw_due, '(empty)') || ' is not a date (YYYY-MM-DD)' END),
        (CASE WHEN NOT x.amounts_ok OR x.principal IS NULL OR x.interest IS NULL
              THEN 'every amount must be 0 or more (digits, at most 2 decimals, no commas); principal and interest are required' END),
        (CASE WHEN x.amounts_ok AND x.principal_paid > x.principal THEN 'principal_paid ' || x.principal_paid || ' is more than the principal ' || x.principal END),
        (CASE WHEN x.amounts_ok AND x.interest_accrued > x.interest THEN 'interest_accrued ' || x.interest_accrued || ' is more than the interest ' || x.interest END),
        (CASE WHEN x.amounts_ok AND x.interest_paid > x.interest_accrued THEN 'interest_paid ' || x.interest_paid
              || ' is more than interest_accrued ' || x.interest_accrued || '; interest is paid only once it has accrued (bring money paid ahead as the loan''s credit)' END),
        (CASE WHEN x.amounts_ok AND x.penalty_paid > x.penalty_charged THEN 'penalty_paid ' || x.penalty_paid || ' is more than penalty_charged ' || x.penalty_charged END),
        (CASE WHEN x.amounts_ok AND x.penalty_charged > 0 AND x.due IS NOT NULL AND x.due >= v_cut
              THEN 'a penalty on an instalment not yet overdue at the cut-over date' END),
        (CASE WHEN x.amounts_ok AND x.target IS NOT NULL AND x.interest_accrued > x.target THEN 'interest_accrued ' || x.interest_accrued
              || ' is more than this system accrues on the instalment by the cut-over date (' || x.target
              || ', daily over the days from the previous due date); bring at most that' END)) c(msg)
     WHERE c.msg IS NOT NULL

    -- each loan's schedule as a whole
    UNION ALL SELECT 'ERROR', 'loan_installments.csv', 'loan ' || x.loan || ' instalment ' || x.no || ' appears ' || count(*) || ' times'
      FROM pg_temp.mig_i x WHERE x.no IS NOT NULL GROUP BY x.loan, x.no HAVING count(*) > 1
    UNION ALL SELECT 'ERROR', 'loan_installments.csv', 'loan ' || x.loan || ': instalments must be numbered 1 to ' || count(*) || ' without gaps'
      FROM pg_temp.mig_i x WHERE x.no IS NOT NULL GROUP BY x.loan HAVING max(x.no) <> count(*) OR min(x.no) <> 1
    UNION ALL SELECT 'ERROR', 'loan_installments.csv', 'loan ' || p.loan || ' instalment ' || p.no || ': due ' || p.due
           || ', which is not after ' || p.period_start || ' (the disbursement or the previous due date)'
      FROM pg_temp.mig_ip p WHERE p.period_start IS NOT NULL AND p.due <= p.period_start
    UNION ALL SELECT 'ERROR', 'loans.csv / loan_installments.csv', 'loan ' || l.legacy || ': the instalments'' principal totals '
           || coalesce(s.total, 0) || ' but the loan''s principal is ' || l.principal
      FROM pg_temp.mig_l l LEFT JOIN (SELECT loan, sum(principal) AS total FROM pg_temp.mig_i GROUP BY loan) s ON s.loan = l.legacy
     WHERE l.principal IS NOT NULL AND EXISTS (SELECT 1 FROM pg_temp.mig_i i WHERE i.loan = l.legacy) AND s.total IS DISTINCT FROM l.principal
    UNION ALL SELECT 'ERROR', 'loans.csv / loan_installments.csv', 'loan ' || l.legacy
           || ' is fully repaid; repaid loans stay in the old system'
      FROM pg_temp.mig_l l
     WHERE EXISTS (SELECT 1 FROM pg_temp.mig_i i WHERE i.loan = l.legacy)
       AND NOT EXISTS (SELECT 1 FROM pg_temp.mig_i i WHERE i.loan = l.legacy AND (NOT i.amounts_ok OR i.principal IS NULL OR i.interest IS NULL))
       AND (SELECT sum(i.principal - i.principal_paid + i.interest - i.interest_paid + i.penalty_charged - i.penalty_paid)
              FROM pg_temp.mig_i i WHERE i.loan = l.legacy) = 0

    -- guarantors
    UNION ALL SELECT 'ERROR', 'guarantors.csv line ' || (x.line_no + 1), c.msg
      FROM (SELECT g.*, l.legacy AS l_legacy, l.member AS borrower, mm.legacy AS m_legacy, mm.verified AS m_verified,
                   s.legacy AS s_legacy, s.member AS s_member, s.status AS s_status
              FROM pg_temp.mig_g g LEFT JOIN pg_temp.mig_l l ON l.legacy = g.loan
              LEFT JOIN pg_temp.mig_m mm ON mm.legacy = g.guarantor LEFT JOIN pg_temp.mig_s s ON s.legacy = g.account) x
     CROSS JOIN LATERAL (VALUES
        (CASE WHEN x.l_legacy IS NULL THEN 'loan ' || coalesce(x.loan, '(empty)') || ' is not in loans.csv' END),
        (CASE WHEN x.m_legacy IS NULL THEN 'guarantor ' || coalesce(x.guarantor, '(empty)') || ' is not in members.csv' END),
        (CASE WHEN x.m_legacy IS NOT NULL AND x.m_verified IS FALSE THEN 'guarantor ' || x.guarantor || ' is not KYC-verified' END),
        (CASE WHEN x.guarantor = x.borrower THEN 'a member cannot guarantee their own loan' END),
        (CASE WHEN x.s_legacy IS NULL THEN 'savings account ' || coalesce(x.account, '(empty)') || ' is not in savings.csv' END),
        (CASE WHEN x.s_legacy IS NOT NULL AND x.s_member IS DISTINCT FROM x.guarantor
              THEN 'savings account ' || x.account || ' is not the guarantor''s' END),
        (CASE WHEN x.s_legacy IS NOT NULL AND x.s_status <> 'ACTIVE' THEN 'savings account ' || x.account
              || ' is ' || x.s_status || '; a guarantee is locked on an active account' END),
        (CASE WHEN x.amount IS NULL OR x.amount <= 0 THEN 'amount ' || coalesce(x.raw_amount, '(empty)') || ' must be an amount above 0' END),
        (CASE WHEN length(coalesce(x.consent, '')) < 3 THEN 'consent_reference (the signed guarantee form) is required' END)) c(msg)
     WHERE c.msg IS NOT NULL
    UNION ALL SELECT 'ERROR', 'guarantors.csv', 'member ' || x.guarantor || ' guarantees loan ' || x.loan || ' ' || count(*) || ' times'
      FROM pg_temp.mig_g x GROUP BY x.loan, x.guarantor HAVING count(*) > 1
    UNION ALL SELECT 'ERROR', 'guarantors.csv / savings.csv', 'savings account ' || s.legacy || ' holds ' || s.balance
           || ' but guarantees on it total ' || sum(g.amount) || '; a guarantee is locked on money the guarantor has'
      FROM pg_temp.mig_g g JOIN pg_temp.mig_s s ON s.legacy = g.account
     WHERE g.amount > 0 AND s.balance IS NOT NULL GROUP BY s.legacy, s.balance HAVING sum(g.amount) > s.balance

    -- the loan accounts must equal the trial balance, per account and branch
    UNION ALL
    SELECT 'ERROR', 'loans / trial_balance.csv', k.account || ' branch ' || k.branch || ': the loan files give ' || coalesce(k.loans, 0)
           || ' but the trial balance shows ' || coalesce(k.tb, 0) || ' (difference ' || (coalesce(k.loans, 0) - coalesce(k.tb, 0)) || ')'
      FROM (SELECT coalesce(a.account, b.account) AS account, coalesce(a.branch, b.branch) AS branch, a.net AS loans, b.net AS tb
              FROM (SELECT y.account, y.branch, sum(y.net) AS net
                      FROM (SELECT pv.gl_principal AS account, l.branch, i.principal - i.principal_paid AS net
                              FROM pg_temp.mig_i i JOIN pg_temp.mig_l l ON l.legacy = i.loan JOIN pg_temp.mig_pv pv ON pv.product_code = l.product
                             WHERE i.amounts_ok
                            UNION ALL
                            SELECT pv.gl_interest_receivable, l.branch, i.interest_accrued - i.interest_paid
                              FROM pg_temp.mig_i i JOIN pg_temp.mig_l l ON l.legacy = i.loan JOIN pg_temp.mig_pv pv ON pv.product_code = l.product
                             WHERE i.amounts_ok
                            UNION ALL
                            SELECT pv.gl_penalty_receivable, l.branch, i.penalty_charged - i.penalty_paid
                              FROM pg_temp.mig_i i JOIN pg_temp.mig_l l ON l.legacy = i.loan JOIN pg_temp.mig_pv pv ON pv.product_code = l.product
                             WHERE i.amounts_ok
                            UNION ALL
                            SELECT pv.gl_overpayment, l.branch, -l.credit
                              FROM pg_temp.mig_l l JOIN pg_temp.mig_pv pv ON pv.product_code = l.product WHERE l.credit IS NOT NULL) y
                     GROUP BY 1, 2 HAVING sum(y.net) <> 0) a
              FULL JOIN (SELECT t.account, t.branch, sum(t.net) AS net FROM pg_temp.mig_t t
                          WHERE t.net IS NOT NULL AND migration.is_loan_account(v_tid, t.account) GROUP BY 1, 2 HAVING sum(t.net) <> 0) b
                ON a.account = b.account AND a.branch = b.branch) k
     WHERE coalesce(k.loans, 0) <> coalesce(k.tb, 0)
    UNION ALL
    SELECT 'ERROR', 'trial_balance.csv', 'account ' || t.account || ' (' || t.branch || ') holds ' || t.net
           || ': unpaid loan fees are not migrated; collect or waive them in the old system before cut-over'
      FROM pg_temp.mig_t t
     WHERE t.net <> 0 AND NOT migration.is_loan_account(v_tid, t.account)
       AND EXISTS (SELECT 1 FROM lending.loan_product_version v WHERE v.tenant_id = v_tid AND v.gl_fee_receivable = t.account)

    -- warnings: what the first close will do, and old loans outside today's product terms
    UNION ALL
    SELECT 'WARNING', 'loan_installments.csv', count(DISTINCT i.loan) || ' loan(s) have ' || sum(p.target - i.interest_accrued)
           || ' less interest accrued than this system''s daily method gives at the cut-over date; the first close accrues it to interest income'
      FROM pg_temp.mig_i i JOIN pg_temp.mig_ip p ON p.loan = i.loan AND p.no = i.no
     WHERE i.amounts_ok AND p.target IS NOT NULL AND i.interest_accrued < p.target HAVING count(*) > 0
    UNION ALL
    SELECT 'WARNING', 'loan_installments.csv', count(*) || ' overdue instalment(s) of products with a penalty have no penalty charged;'
           || ' the first close charges the product''s penalty on them'
      FROM pg_temp.mig_i i JOIN pg_temp.mig_l l ON l.legacy = i.loan JOIN pg_temp.mig_pv pv ON pv.product_code = l.product
     WHERE i.amounts_ok AND pv.penalty_method <> 'NONE' AND i.penalty_charged = 0 AND i.due IS NOT NULL
       AND v_today - i.due > pv.penalty_grace_days AND i.principal - i.principal_paid + i.interest - i.interest_paid > 0
    HAVING count(*) > 0
    UNION ALL
    SELECT 'WARNING', 'loans.csv', 'loan ' || l.legacy || ' (' || l.principal || ' over ' || n.terms || ' instalments) is outside product '
           || l.product || '''s current limits; it keeps its own terms'
      FROM pg_temp.mig_l l JOIN pg_temp.mig_pv pv ON pv.product_code = l.product
      JOIN (SELECT loan, count(*) AS terms FROM pg_temp.mig_i GROUP BY loan) n ON n.loan = l.legacy
     WHERE l.principal NOT BETWEEN pv.min_principal AND pv.max_principal OR n.terms NOT BETWEEN pv.min_term_months AND pv.max_term_months;
END $$;

-- ---------------------------------------------------------------------------
-- Making the loans (called by migration.apply inside its savepoint, after members, savings and shares)
-- ---------------------------------------------------------------------------
CREATE FUNCTION migration.apply_loans(m jsonb, v_tid uuid, v_today date, v_cut date, v_clear varchar, v_ccy char(3),
                                      v_prepared text, v_reviewed text, v_operator text)
    RETURNS void
    LANGUAGE plpgsql VOLATILE
AS $$
DECLARE
    v_source text := btrim(m->>'source_system');
    v_received timestamptz := ((v_cut + 1)::timestamp AT TIME ZONE 'Africa/Nairobi') - interval '1 second';
    r record;
BEGIN
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_new_loan (legacy text PRIMARY KEY, loan_id uuid, loan_number text, application_id uuid,
        version_id uuid, customer_id uuid, customer_number text, product text, branch text, principal numeric, disbursed date,
        credit numeric, terms int, first_due date, gl_principal text, gl_interest text, gl_penalty text, gl_over text,
        outstanding numeric) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_new_loan;
    INSERT INTO pg_temp.mig_new_loan
    SELECT l.legacy, gen_random_uuid(), NULL, gen_random_uuid(), pv.version_id,
           n.customer_id, n.customer_number, l.product, l.branch, l.principal, l.disbursed, l.credit, s.terms, s.first_due,
           pv.gl_principal, pv.gl_interest_receivable, pv.gl_penalty_receivable, pv.gl_overpayment, s.outstanding
      FROM (SELECT * FROM pg_temp.mig_l ORDER BY line_no) l
      JOIN pg_temp.mig_pv pv ON pv.product_code = l.product
      JOIN pg_temp.mig_new_member n ON n.legacy = l.member
      JOIN (SELECT loan, count(*) AS terms, min(due) AS first_due, sum(principal - principal_paid) AS outstanding
              FROM pg_temp.mig_i GROUP BY loan) s ON s.loan = l.legacy;
    -- new loan numbers in the order of loans.csv
    FOR r IN SELECT l.legacy FROM pg_temp.mig_l l ORDER BY l.line_no LOOP
        UPDATE pg_temp.mig_new_loan SET loan_number = lending.next_loan_number(extract(year FROM v_today)::int) WHERE legacy = r.legacy;
    END LOOP;

    -- the loan and its application, made by the preparer and approved by the reviewer
    INSERT INTO lending.loan (tenant_id, loan_id, loan_number, customer_ref, customer_id, product_version_id, branch_code, currency,
           principal, term_months, created_by, approved_by)
    SELECT v_tid, x.loan_id, x.loan_number, x.customer_number, x.customer_id, x.version_id, x.branch, v_ccy, x.principal, x.terms,
           v_prepared, v_reviewed
      FROM pg_temp.mig_new_loan x;
    INSERT INTO lending.loan_application (tenant_id, application_id, idempotency_key, customer_ref, customer_id, product_version_id,
           branch_code, currency, principal, term_months, first_due_date, purpose, submitted_by)
    SELECT v_tid, x.application_id, 'migration:loan:' || x.legacy, x.customer_number, x.customer_id, x.version_id, x.branch, v_ccy,
           x.principal, x.terms, x.first_due, left('Migrated from ' || v_source || ' (loan ' || x.legacy || ', disbursed ' || x.disbursed || ')', 200),
           v_prepared
      FROM pg_temp.mig_new_loan x;

    -- guarantees, each locked on the guarantor's savings while the application is open
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_new_guarantee (guarantee_id uuid, hold_id uuid, application_id uuid, customer_id uuid,
        account_id uuid, amount numeric, consent text, key text, loan_number text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_new_guarantee;
    INSERT INTO pg_temp.mig_new_guarantee
    SELECT gen_random_uuid(), gen_random_uuid(), x.application_id, n.customer_id, a.account_id, g.amount, g.consent,
           'migration:guarantee:' || g.loan || ':' || g.guarantor, x.loan_number
      FROM pg_temp.mig_g g JOIN pg_temp.mig_new_loan x ON x.legacy = g.loan
      JOIN pg_temp.mig_new_member n ON n.legacy = g.guarantor JOIN pg_temp.mig_new_account a ON a.legacy = g.account;
    INSERT INTO savings.account_hold (tenant_id, hold_id, account_id, kind, amount, currency, reference, idempotency_key)
    SELECT v_tid, hold_id, account_id, 'EARMARK', amount, v_ccy, 'Guarantee for loan ' || loan_number, key
      FROM pg_temp.mig_new_guarantee;
    INSERT INTO lending.loan_guarantee (tenant_id, guarantee_id, idempotency_key, application_id, guarantor_customer_id,
           savings_account_id, amount, consent_reference, hold_id, pledged_by)
    SELECT v_tid, guarantee_id, key, application_id, customer_id, account_id, amount, consent, hold_id, v_prepared
      FROM pg_temp.mig_new_guarantee;
    UPDATE lending.loan_application a SET status = 'APPROVED', decided_by = v_reviewed, loan_id = x.loan_id,
           decision_reason = 'Running loan at the cut-over date ' || v_cut
      FROM pg_temp.mig_new_loan x WHERE a.tenant_id = v_tid AND a.application_id = x.application_id;

    -- opening entries against the clearing account, all dated the first business date
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_loan_entry (entry_id uuid, key text, loan_id uuid, kind text, installment_no int,
        branch text, narrative text) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_loan_entry;
    CREATE TEMP TABLE IF NOT EXISTS pg_temp.mig_loan_line (entry_id uuid, account text, side char(1), amount numeric) ON COMMIT DROP;
    TRUNCATE pg_temp.mig_loan_line;
    INSERT INTO pg_temp.mig_loan_entry
    SELECT gen_random_uuid(), 'migration:loan:' || x.loan_id || ':DISBURSE', x.loan_id, 'DISBURSE', NULL::int, x.branch,
           'Loan ' || x.legacy || ' disbursed ' || x.disbursed || ' in ' || v_source
      FROM pg_temp.mig_new_loan x
    UNION ALL
    SELECT gen_random_uuid(), 'migration:loan:' || x.loan_id || ':ACCRUE', x.loan_id, 'ACCRUE', NULL, x.branch,
           'Loan ' || x.legacy || ' interest accrued to ' || v_cut
      FROM pg_temp.mig_new_loan x WHERE (SELECT sum(i.interest_accrued) FROM pg_temp.mig_i i WHERE i.loan = x.legacy) > 0
    UNION ALL
    SELECT gen_random_uuid(), 'migration:loan:' || x.loan_id || ':PENALTY:' || i.no, x.loan_id, 'PENALTY', i.no, x.branch,
           'Loan ' || x.legacy || ' instalment ' || i.no || ' penalty charged to ' || v_cut
      FROM pg_temp.mig_new_loan x JOIN pg_temp.mig_i i ON i.loan = x.legacy WHERE i.penalty_charged > 0
    UNION ALL
    SELECT gen_random_uuid(), 'migration:loan:' || x.loan_id || ':REPAID', x.loan_id, 'REPAID', NULL, x.branch,
           'Loan ' || x.legacy || ' paid in ' || v_source || ' to ' || v_cut
      FROM pg_temp.mig_new_loan x
     WHERE x.credit + (SELECT sum(i.principal_paid + i.interest_paid + i.penalty_paid) FROM pg_temp.mig_i i WHERE i.loan = x.legacy) > 0;

    INSERT INTO pg_temp.mig_loan_line
    SELECT e.entry_id, x.gl_principal, 'D', x.principal FROM pg_temp.mig_loan_entry e JOIN pg_temp.mig_new_loan x USING (loan_id) WHERE e.kind = 'DISBURSE'
    UNION ALL
    SELECT e.entry_id, x.gl_interest, 'D', (SELECT sum(i.interest_accrued) FROM pg_temp.mig_i i WHERE i.loan = x.legacy)
      FROM pg_temp.mig_loan_entry e JOIN pg_temp.mig_new_loan x USING (loan_id) WHERE e.kind = 'ACCRUE'
    UNION ALL
    SELECT e.entry_id, x.gl_penalty, 'D', i.penalty_charged
      FROM pg_temp.mig_loan_entry e JOIN pg_temp.mig_new_loan x USING (loan_id) JOIN pg_temp.mig_i i ON i.loan = x.legacy AND i.no = e.installment_no
     WHERE e.kind = 'PENALTY'
    UNION ALL
    SELECT e.entry_id, a.account, 'C', a.amount
      FROM pg_temp.mig_loan_entry e JOIN pg_temp.mig_new_loan x USING (loan_id)
     CROSS JOIN LATERAL (VALUES
        (x.gl_principal, (SELECT sum(i.principal_paid) FROM pg_temp.mig_i i WHERE i.loan = x.legacy)),
        (x.gl_interest, (SELECT sum(i.interest_paid) FROM pg_temp.mig_i i WHERE i.loan = x.legacy)),
        (x.gl_penalty, (SELECT sum(i.penalty_paid) FROM pg_temp.mig_i i WHERE i.loan = x.legacy)),
        (x.gl_over, x.credit)) a(account, amount)
     WHERE e.kind = 'REPAID' AND a.amount > 0;
    -- the other side of every entry is the clearing account
    INSERT INTO pg_temp.mig_loan_line
    SELECT l.entry_id, v_clear, CASE WHEN sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END) > 0 THEN 'C' ELSE 'D' END,
           abs(sum(CASE l.side WHEN 'D' THEN l.amount ELSE -l.amount END))
      FROM pg_temp.mig_loan_line l GROUP BY l.entry_id;

    INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
    SELECT v_tid, e.entry_id, e.key, v_today, 'MIGRATION', 'migration:' || (m->>'tenant_code'), v_operator
      FROM pg_temp.mig_loan_entry e;
    INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code, narrative)
    SELECT v_tid, l.entry_id, row_number() OVER (PARTITION BY l.entry_id ORDER BY l.side DESC, l.account), l.account, l.side, l.amount,
           v_ccy, e.branch, e.narrative
      FROM pg_temp.mig_loan_line l JOIN pg_temp.mig_loan_entry e USING (entry_id);

    -- the loan is disbursed and running, with its schedule
    UPDATE lending.loan l SET status = 'ACTIVE', disbursement_entry_id = e.entry_id
      FROM pg_temp.mig_loan_entry e WHERE l.tenant_id = v_tid AND l.loan_id = e.loan_id AND e.kind = 'DISBURSE';
    INSERT INTO lending.schedule_installment (tenant_id, loan_id, schedule_version, installment_no, due_date, principal, interest)
    SELECT v_tid, x.loan_id, 1, i.no, i.due, i.principal, i.interest
      FROM pg_temp.mig_i i JOIN pg_temp.mig_new_loan x ON x.legacy = i.loan;

    -- interest accrued and penalties charged up to the cut-over date (before the repayment, which settles part of them)
    INSERT INTO lending.loan_accrual (tenant_id, loan_id, installment_no, business_date, amount, recognized_earlier, entry_id)
    SELECT v_tid, x.loan_id, i.no, v_cut, i.interest_accrued, 0, e.entry_id
      FROM pg_temp.mig_i i JOIN pg_temp.mig_new_loan x ON x.legacy = i.loan
      JOIN pg_temp.mig_loan_entry e ON e.loan_id = x.loan_id AND e.kind = 'ACCRUE'
     WHERE i.interest_accrued > 0;
    INSERT INTO lending.penalty_charge (tenant_id, loan_id, installment_no, business_date, amount, entry_id)
    SELECT v_tid, x.loan_id, i.no, v_cut, i.penalty_charged, e.entry_id
      FROM pg_temp.mig_i i JOIN pg_temp.mig_new_loan x ON x.legacy = i.loan
      JOIN pg_temp.mig_loan_entry e ON e.loan_id = x.loan_id AND e.kind = 'PENALTY' AND e.installment_no = i.no;

    -- what was paid before the cut-over, allocated to the instalments it paid; money paid ahead is held as credit
    INSERT INTO lending.repayment (tenant_id, repayment_id, loan_id, amount, unallocated, currency, channel, provider_ref,
           journal_entry_id, received_at)
    SELECT v_tid, e.entry_id, x.loan_id, (SELECT sum(l.amount) FROM pg_temp.mig_loan_line l WHERE l.entry_id = e.entry_id AND l.side = 'C'),
           x.credit, v_ccy, 'MIGRATION', 'migration:' || x.legacy, e.entry_id, v_received
      FROM pg_temp.mig_loan_entry e JOIN pg_temp.mig_new_loan x USING (loan_id) WHERE e.kind = 'REPAID';
    INSERT INTO lending.repayment_allocation (tenant_id, repayment_id, line_no, installment_no, component, amount)
    SELECT v_tid, e.entry_id, row_number() OVER (PARTITION BY e.entry_id ORDER BY i.no, c.ord), i.no, c.component, c.amount
      FROM pg_temp.mig_loan_entry e JOIN pg_temp.mig_new_loan x USING (loan_id) JOIN pg_temp.mig_i i ON i.loan = x.legacy
     CROSS JOIN LATERAL (VALUES (1, 'PENALTY', i.penalty_paid), (2, 'INTEREST', i.interest_paid), (3, 'PRINCIPAL', i.principal_paid))
           c(ord, component, amount)
     WHERE e.kind = 'REPAID' AND c.amount > 0;

    INSERT INTO migration.loan_map (tenant_id, legacy_loan, loan_id, loan_number, application_id, disbursed_on)
    SELECT v_tid, legacy, loan_id, loan_number, application_id, disbursed FROM pg_temp.mig_new_loan;
END $$;

-- ---------------------------------------------------------------------------
-- migration.validate and migration.apply take the loans in
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v text := pg_get_functiondef('migration.validate(jsonb)'::regprocedure);
    a text := '       AND x.account IS DISTINCT FROM v_shares.gl_share_capital
';
    b text := '    ORDER BY 1, 2, 3;
    PERFORM set_config(''app.tenant_id'', coalesce(v_prev, ''''), true);';
BEGIN
    IF position(a IN v) = 0 OR position(b IN v) = 0 THEN
        RAISE EXCEPTION 'V45: migration.validate is not as expected';
    END IF;
    -- loan accounts are no longer refused: the loan files open them and must agree with the trial balance
    v := replace(v, a, a || '       AND NOT migration.is_loan_account(v_tid, x.account)
');
    v := replace(v, b, '    UNION ALL SELECT lp.severity, lp.item, lp.message FROM migration.loan_problems(m, v_tid, v_cut, v_today) lp
' || b);
    EXECUTE v;

    v := pg_get_functiondef('migration.apply(jsonb, text, text, boolean)'::regprocedure);
    a := '           AND t.account IS DISTINCT FROM v_shares.gl_share_capital;';
    b := '        -- every deferred database check now';
    IF position(a IN v) = 0 OR position(b IN v) = 0 OR position('''warnings'', v_warnings);' IN v) = 0 THEN
        RAISE EXCEPTION 'V45: migration.apply is not as expected';
    END IF;
    -- the loan accounts are opened by the loans, not by trial balance lines
    v := replace(v, a, '           AND t.account IS DISTINCT FROM v_shares.gl_share_capital
           AND NOT migration.is_loan_account(v_tid, t.account);');
    v := replace(v, b, '        PERFORM migration.apply_loans(m, v_tid, v_today, v_cut, v_clear, v_ccy, v_prepared, v_reviewed, btrim(p_applied_by));

' || b);
    IF position('''entries'', (SELECT count(*) FROM pg_temp.mig_entry),' IN v) = 0 THEN
        RAISE EXCEPTION 'V45: migration.apply summary is not as expected';
    END IF;
    v := replace(v, '''entries'', (SELECT count(*) FROM pg_temp.mig_entry),',
                 '''entries'', (SELECT count(*) FROM pg_temp.mig_entry) + (SELECT count(*) FROM pg_temp.mig_loan_entry),');
    v := replace(v, '''warnings'', v_warnings);', '''loans'', (SELECT count(*) FROM pg_temp.mig_new_loan),
            ''loans_principal_outstanding'', (SELECT coalesce(sum(outstanding), 0) FROM pg_temp.mig_new_loan),
            ''loans_with_credit'', (SELECT count(*) FROM pg_temp.mig_new_loan WHERE credit > 0),
            ''guarantees'', (SELECT count(*) FROM pg_temp.mig_new_guarantee),
            ''warnings'', v_warnings);');
    EXECUTE v;
END $$;

REVOKE ALL ON FUNCTION migration.loan_problems(jsonb, uuid, date, date), migration.apply_loans(jsonb, uuid, date, date, varchar, char, text, text, text),
                       migration.is_loan_account(uuid, varchar), migration.accrued_to_date(numeric, date, date, date, varchar) FROM PUBLIC;

-- V44's clearing rule, tightened: migration entries post to the clearing account only while the migration is applied.
CREATE OR REPLACE FUNCTION migration.check_clearing_line() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM migration.clearing m WHERE m.tenant_id = NEW.tenant_id AND m.account_code = NEW.account_code)
       AND NOT (migration.in_progress(NEW.tenant_id)
                AND EXISTS (SELECT 1 FROM ledger.journal_entry e WHERE e.tenant_id = NEW.tenant_id AND e.entry_id = NEW.entry_id
                              AND e.source = 'MIGRATION' AND e.idempotency_key LIKE 'migration:%')) THEN
        RAISE EXCEPTION 'MIGRATION_CLEARING_DIRECT_POSTING: % is the opening balance clearing account; only the balance migration posts to it',
            NEW.account_code USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
