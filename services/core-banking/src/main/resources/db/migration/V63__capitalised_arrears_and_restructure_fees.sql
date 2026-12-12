-- =============================================================================
-- V63 (increment 70, ADR-0070): capitalised arrears and restructure fees.
--
--   RC1 finance sets, per tenant, whether restructures may capitalise arrears (off by default) and the
--       restructure fee: a flat amount plus a percentage of the principal outstanding, optionally capped
--       (0 by default); changed, never removed
--   RC2 a restructure request says whether to capitalise arrears and carries the fee in force for the principal
--       outstanding at the request; both only for restructures; never changed afterwards
--   RC3 on approval, capitalising pays the overdue interest and penalties (instalments due on or before the
--       business date) by an INTERNAL repayment 'CAPITALISE:<reschedule>' whose entry moves exactly those amounts
--       from the interest and penalty receivables to loan principal; refused while the loan holds interest in
--       suspense; afterwards nothing overdue but principal remains
--   RC4 the fee is added to principal against the product's fee income account by its own entry
--   RC5 the loan's contract principal is what was disbursed plus everything capitalised; every schedule version
--       sums to the contract principal as of that version; principal outstanding, end-of-day snapshots and the
--       LOAN_PRINCIPAL reconciliation include it
-- =============================================================================

-- RC1 ------------------------------------------------------------------------
CREATE TABLE lending.restructure_settings (
    tenant_id            uuid          NOT NULL PRIMARY KEY REFERENCES tenancy.tenant (tenant_id),
    capitalise_allowed   boolean       NOT NULL DEFAULT false,
    fee_flat             numeric(19,2) NOT NULL DEFAULT 0 CHECK (fee_flat >= 0 AND fee_flat <= 1000000),
    fee_percent          numeric(7,4)  NOT NULL DEFAULT 0 CHECK (fee_percent >= 0 AND fee_percent <= 10),
    fee_max              numeric(19,2) CHECK (fee_max IS NULL OR fee_max > 0),
    updated_by           varchar(100)  NOT NULL,
    updated_at           timestamptz   NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER restructure_settings_no_delete BEFORE DELETE ON lending.restructure_settings
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_mutation();

-- The fee for restructuring a principal outstanding, under the settings now (0 without settings).
CREATE FUNCTION lending.restructure_fee(p_tenant uuid, p_outstanding numeric) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE((SELECT CASE WHEN s.fee_max IS NULL THEN f ELSE LEAST(f, s.fee_max) END
                       FROM lending.restructure_settings s,
                            LATERAL (SELECT round(s.fee_flat + p_outstanding * s.fee_percent / 100, 2) AS f) x
                      WHERE s.tenant_id = p_tenant), 0)
$$;

CREATE FUNCTION lending.capitalise_allowed(p_tenant uuid) RETURNS boolean
    LANGUAGE sql STABLE
AS $$
    SELECT COALESCE((SELECT capitalise_allowed FROM lending.restructure_settings WHERE tenant_id = p_tenant), false)
$$;

-- RC2 ------------------------------------------------------------------------
ALTER TABLE lending.loan_reschedule
    ADD COLUMN capitalise boolean       NOT NULL DEFAULT false,
    ADD COLUMN fee        numeric(19,2) NOT NULL DEFAULT 0 CHECK (fee >= 0);
ALTER TABLE lending.loan_reschedule
    ADD CONSTRAINT loan_reschedule_capitalise_restructure CHECK (kind = 'RESTRUCTURE' OR (NOT capitalise AND fee = 0));

-- RC3 RC4 --------------------------------------------------------------------
CREATE TABLE lending.loan_capitalisation (
    tenant_id         uuid          NOT NULL,
    reschedule_id     uuid          NOT NULL,
    loan_id           uuid          NOT NULL,
    schedule_version  int           NOT NULL CHECK (schedule_version >= 2),
    business_date     date          NOT NULL,
    interest          numeric(19,2) NOT NULL CHECK (interest >= 0),
    penalty           numeric(19,2) NOT NULL CHECK (penalty >= 0),
    fee               numeric(19,2) NOT NULL CHECK (fee >= 0),
    repayment_id      uuid,
    fee_entry_id      uuid,
    created_by        varchar(100)  NOT NULL,
    created_at        timestamptz   NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, reschedule_id),
    UNIQUE (tenant_id, loan_id, schedule_version),
    UNIQUE (tenant_id, repayment_id),
    UNIQUE (tenant_id, fee_entry_id),
    FOREIGN KEY (tenant_id, reschedule_id) REFERENCES lending.loan_reschedule (tenant_id, reschedule_id),
    FOREIGN KEY (tenant_id, loan_id) REFERENCES lending.loan (tenant_id, loan_id),
    FOREIGN KEY (tenant_id, repayment_id) REFERENCES lending.repayment (tenant_id, repayment_id),
    FOREIGN KEY (tenant_id, fee_entry_id) REFERENCES ledger.journal_entry (tenant_id, entry_id),
    CHECK (interest + penalty + fee > 0),
    CHECK ((interest + penalty > 0) = (repayment_id IS NOT NULL)),
    CHECK ((fee > 0) = (fee_entry_id IS NOT NULL))
);
CREATE TRIGGER loan_capitalisation_immutable BEFORE UPDATE OR DELETE ON lending.loan_capitalisation
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_mutation();

-- RC5: the principal the member owes under the contract, as of a schedule version (NULL = now).
CREATE FUNCTION lending.loan_contract_principal(p_tenant uuid, p_loan uuid, p_version int DEFAULT NULL) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT l.principal + COALESCE((SELECT sum(c.interest + c.penalty + c.fee) FROM lending.loan_capitalisation c
                                    WHERE c.tenant_id = p_tenant AND c.loan_id = p_loan
                                      AND (p_version IS NULL OR c.schedule_version <= p_version)), 0)
      FROM lending.loan l WHERE l.tenant_id = p_tenant AND l.loan_id = p_loan
$$;

-- Interest accrued and not paid on instalments due on or before a date (due dates from the latest schedule).
CREATE FUNCTION lending.loan_overdue_interest(p_tenant uuid, p_loan uuid, p_as_of date) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    WITH s AS (
        SELECT installment_no FROM lending.schedule_installment
         WHERE tenant_id = p_tenant AND loan_id = p_loan AND due_date <= p_as_of
           AND schedule_version = (SELECT max(schedule_version) FROM lending.schedule_installment
                                    WHERE tenant_id = p_tenant AND loan_id = p_loan))
    SELECT COALESCE(sum(GREATEST(
               COALESCE((SELECT sum(a.amount) FROM lending.loan_accrual a
                          WHERE a.tenant_id = p_tenant AND a.loan_id = p_loan AND a.installment_no = s.installment_no), 0)
             - COALESCE((SELECT sum(al.amount) FROM lending.repayment_allocation al
                           JOIN lending.repayment r ON r.tenant_id = al.tenant_id AND r.repayment_id = al.repayment_id
                          WHERE r.tenant_id = p_tenant AND r.loan_id = p_loan AND al.installment_no = s.installment_no
                            AND al.component = 'INTEREST'), 0), 0)), 0)
      FROM s
$$;

CREATE FUNCTION lending.check_loan_capitalisation() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    r   lending.loan_reschedule%ROWTYPE;
    p   lending.repayment%ROWTYPE;
    v   lending.loan_product_version%ROWTYPE;
    v_today date;
    v_bad text;
BEGIN
    SELECT * INTO r FROM lending.loan_reschedule WHERE tenant_id = NEW.tenant_id AND reschedule_id = NEW.reschedule_id;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    SELECT pv.* INTO v FROM lending.loan l
      JOIN lending.loan_product_version pv ON pv.tenant_id = l.tenant_id AND pv.version_id = l.product_version_id
     WHERE l.tenant_id = NEW.tenant_id AND l.loan_id = NEW.loan_id;
    IF r.status IS DISTINCT FROM 'APPROVED' OR r.kind <> 'RESTRUCTURE' OR r.loan_id <> NEW.loan_id
       OR r.to_version IS DISTINCT FROM NEW.schedule_version OR NEW.business_date <> r.business_date
       OR NEW.business_date IS DISTINCT FROM v_today THEN
        RAISE EXCEPTION 'CAPITALISATION_INVALID: capitalisation belongs to an approved restructure of this loan, today'
            USING ERRCODE = 'P0001';
    END IF;
    IF NEW.fee <> r.fee OR (NEW.interest + NEW.penalty > 0 AND NOT r.capitalise) THEN
        RAISE EXCEPTION 'CAPITALISATION_INVALID: fee % or arrears differ from what was requested (fee %, capitalise %)',
            NEW.fee, r.fee, r.capitalise USING ERRCODE = 'P0001';
    END IF;
    IF NEW.repayment_id IS NOT NULL THEN
        SELECT * INTO p FROM lending.repayment WHERE tenant_id = NEW.tenant_id AND repayment_id = NEW.repayment_id;
        IF p.loan_id <> NEW.loan_id OR p.channel <> 'INTERNAL' OR p.provider_ref <> 'CAPITALISE:' || NEW.reschedule_id
           OR p.amount <> NEW.interest + NEW.penalty OR p.unallocated <> 0 THEN
            RAISE EXCEPTION 'CAPITALISATION_REPAYMENT: the repayment does not match the arrears capitalised' USING ERRCODE = 'P0001';
        END IF;
        SELECT reason INTO v_bad FROM (
            SELECT 'interest allocated ' || COALESCE(sum(amount) FILTER (WHERE component = 'INTEREST'), 0) || ', penalties '
                   || COALESCE(sum(amount) FILTER (WHERE component = 'PENALTY'), 0) AS reason
              FROM lending.repayment_allocation WHERE tenant_id = NEW.tenant_id AND repayment_id = NEW.repayment_id
            HAVING COALESCE(sum(amount) FILTER (WHERE component = 'INTEREST'), 0) <> NEW.interest
                OR COALESCE(sum(amount) FILTER (WHERE component = 'PENALTY'), 0) <> NEW.penalty
                OR count(*) FILTER (WHERE component NOT IN ('INTEREST', 'PENALTY')) > 0
            UNION ALL
            SELECT 'instalment ' || al.installment_no || ' was not due on ' || NEW.business_date
              FROM lending.repayment_allocation al
              JOIN lending.schedule_installment s ON s.tenant_id = al.tenant_id AND s.loan_id = NEW.loan_id
                   AND s.schedule_version = r.from_version AND s.installment_no = al.installment_no
             WHERE al.tenant_id = NEW.tenant_id AND al.repayment_id = NEW.repayment_id AND s.due_date > NEW.business_date
            UNION ALL
            SELECT 'the entry is not principal against the interest and penalty receivables'
              FROM ledger.journal_line jl
             WHERE jl.tenant_id = NEW.tenant_id AND jl.entry_id = p.journal_entry_id
            HAVING COALESCE(sum(amount) FILTER (WHERE side = 'D' AND account_code = v.gl_principal), 0) <> NEW.interest + NEW.penalty
                OR COALESCE(sum(amount) FILTER (WHERE side = 'D'), 0) <> NEW.interest + NEW.penalty
                OR COALESCE(sum(amount) FILTER (WHERE side = 'C'), 0) <> NEW.interest + NEW.penalty
                OR COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code IN (v.gl_interest_receivable, v.gl_penalty_receivable)), 0)
                   <> NEW.interest + NEW.penalty
                OR (v.gl_interest_receivable <> v.gl_penalty_receivable AND (
                       COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v.gl_interest_receivable), 0) <> NEW.interest
                    OR COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v.gl_penalty_receivable), 0) <> NEW.penalty))
        ) problems LIMIT 1;
        IF v_bad IS NOT NULL THEN
            RAISE EXCEPTION 'CAPITALISATION_REPAYMENT: %', v_bad USING ERRCODE = 'P0001';
        END IF;
        IF COALESCE((SELECT sum(amount) FROM lending.interest_suspense
                      WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id), 0) <> 0 THEN
            RAISE EXCEPTION 'CAPITALISATION_SUSPENSE: the loan holds interest in suspense; it cannot be capitalised'
                USING ERRCODE = 'P0001';
        END IF;
    END IF;
    IF NEW.fee_entry_id IS NOT NULL AND EXISTS (
           SELECT 1 FROM ledger.journal_line jl WHERE jl.tenant_id = NEW.tenant_id AND jl.entry_id = NEW.fee_entry_id
           HAVING COALESCE(sum(amount) FILTER (WHERE side = 'D' AND account_code = v.gl_principal), 0) <> NEW.fee
               OR COALESCE(sum(amount) FILTER (WHERE side = 'D'), 0) <> NEW.fee
               OR COALESCE(sum(amount) FILTER (WHERE side = 'C' AND account_code = v.gl_fee_income), 0) <> NEW.fee
               OR COALESCE(sum(amount) FILTER (WHERE side = 'C'), 0) <> NEW.fee) THEN
        RAISE EXCEPTION 'CAPITALISATION_FEE: the fee entry is not principal against fee income of %', NEW.fee
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER loan_capitalisation_verified AFTER INSERT ON lending.loan_capitalisation
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lending.check_loan_capitalisation();

-- RC3: an approved restructure with a fee has its capitalisation record; one that capitalises leaves nothing overdue
-- but principal.
CREATE FUNCTION lending.check_restructure_capitalised() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.status <> 'APPROVED' OR (NOT NEW.capitalise AND NEW.fee = 0) THEN
        RETURN NULL;
    END IF;
    IF NEW.fee > 0 AND NOT EXISTS (SELECT 1 FROM lending.loan_capitalisation
                                    WHERE tenant_id = NEW.tenant_id AND reschedule_id = NEW.reschedule_id) THEN
        RAISE EXCEPTION 'CAPITALISATION_MISSING: the restructure fee of % was not added', NEW.fee USING ERRCODE = 'P0001';
    END IF;
    IF NEW.capitalise AND (lending.loan_overdue_interest(NEW.tenant_id, NEW.loan_id, NEW.business_date) <> 0
                           OR lending.loan_penalty_unpaid(NEW.tenant_id, NEW.loan_id) <> 0) THEN
        RAISE EXCEPTION 'CAPITALISATION_MISSING: overdue interest or penalties were left after capitalising'
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER loan_reschedule_capitalised AFTER UPDATE ON lending.loan_reschedule
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lending.check_restructure_capitalised();

-- Earlier rules, now with capitalisation (generated from V3, V19, V20, V21 and V34).
CREATE OR REPLACE FUNCTION lending.check_schedule_sum() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_principal numeric;
    v_sum numeric;
    v_count int;
    v_max int;
BEGIN
    v_principal := lending.loan_contract_principal(NEW.tenant_id, NEW.loan_id, NEW.schedule_version);  -- V63 RC5
    SELECT sum(principal), count(*), max(installment_no) INTO v_sum, v_count, v_max
      FROM lending.schedule_installment
     WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id AND schedule_version = NEW.schedule_version;
    IF v_sum <> v_principal THEN
        RAISE EXCEPTION 'LENDING_SCHEDULE_MISMATCH: schedule v% principal % <> contract principal %',
            NEW.schedule_version, v_sum, v_principal USING ERRCODE = 'P0001';
    END IF;
    IF v_count <> v_max THEN
        RAISE EXCEPTION 'LENDING_SCHEDULE_GAP: installments are not numbered 1..%', v_max USING ERRCODE = 'P0001';
    END IF;
    RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION lending.loan_principal_outstanding(p_tenant uuid, p_loan uuid) RETURNS numeric
    LANGUAGE sql STABLE
AS $$
    SELECT lending.loan_contract_principal(p_tenant, p_loan) - COALESCE((SELECT sum(al.amount) FROM lending.repayment_allocation al
                                     JOIN lending.repayment r ON r.tenant_id = al.tenant_id AND r.repayment_id = al.repayment_id
                                    WHERE r.tenant_id = p_tenant AND r.loan_id = p_loan AND al.component = 'PRINCIPAL'), 0)
      FROM lending.loan l WHERE l.tenant_id = p_tenant AND l.loan_id = p_loan
$$;

CREATE OR REPLACE FUNCTION lending.check_snapshot() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_principal numeric;
    v_repaid numeric;
BEGIN
    IF (SELECT status FROM lending.loan WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id) <> 'ACTIVE' THEN
        RAISE EXCEPTION 'LENDING_LOAN_NOT_ACTIVE: snapshots are for ACTIVE loans' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM tenancy.business_date b
                     JOIN ledger.eod_run r ON r.tenant_id = b.tenant_id AND r.business_date = b.current_date_
                    WHERE b.tenant_id = NEW.tenant_id AND b.current_date_ = NEW.as_of AND r.status = 'RUNNING') THEN
        RAISE EXCEPTION 'EOD_WRONG_DATE: snapshots are taken during the EOD of %', NEW.as_of USING ERRCODE = 'P0001';
    END IF;
    v_principal := lending.loan_contract_principal(NEW.tenant_id, NEW.loan_id);  -- V63 RC5
    SELECT COALESCE(sum(al.amount), 0) INTO v_repaid
      FROM lending.repayment_allocation al
      JOIN lending.repayment r ON r.tenant_id = al.tenant_id AND r.repayment_id = al.repayment_id
     WHERE al.tenant_id = NEW.tenant_id AND r.loan_id = NEW.loan_id AND al.component = 'PRINCIPAL';
    IF NEW.outstanding_principal <> v_principal - v_repaid THEN
        RAISE EXCEPTION 'EOD_SNAPSHOT_PRINCIPAL: % is not principal % less repaid %', NEW.outstanding_principal,
            v_principal, v_repaid USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION lending.check_repayment_insert() RETURNS trigger
    LANGUAGE plpgsql
AS $$
BEGIN
    IF (SELECT status FROM lending.loan WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id) <> 'ACTIVE' THEN
        RAISE EXCEPTION 'LENDING_LOAN_NOT_ACTIVE: repayments need an ACTIVE loan' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.channel = 'INTERNAL' AND NEW.provider_ref LIKE 'CREDIT:%'
       AND (NEW.amount > lending.loan_credit(NEW.tenant_id, NEW.loan_id) OR NEW.unallocated <> 0) THEN
        RAISE EXCEPTION 'LENDING_CREDIT_EXCEEDED: % is more than the credit held (%) or not fully allocated',
            NEW.amount, lending.loan_credit(NEW.tenant_id, NEW.loan_id) USING ERRCODE = 'P0001';
    END IF;
    -- V63 RC3: capitalising arrears is an INTERNAL repayment of an approved restructure that asked for it
    IF NEW.provider_ref LIKE 'CAPITALISE:%' AND (NEW.channel <> 'INTERNAL' OR NEW.unallocated <> 0 OR NOT EXISTS (
           SELECT 1 FROM lending.loan_reschedule r
            WHERE r.tenant_id = NEW.tenant_id AND r.loan_id = NEW.loan_id AND r.status = 'APPROVED' AND r.capitalise
              AND 'CAPITALISE:' || r.reschedule_id = NEW.provider_ref)) THEN
        RAISE EXCEPTION 'CAPITALISATION_REPAYMENT: % is not an approved restructure that capitalises arrears', NEW.provider_ref
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION lending.check_loan_reschedule() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_today date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'RESCHEDULE_IMMUTABLE: reschedules are never deleted' USING ERRCODE = 'P0001';
    END IF;
    SELECT current_date_ INTO v_today FROM tenancy.business_date WHERE tenant_id = NEW.tenant_id;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'REQUESTED' OR NEW.business_date IS DISTINCT FROM v_today THEN
            RAISE EXCEPTION 'RESCHEDULE_INVALID: a reschedule is requested for today''s business date' USING ERRCODE = 'P0001';
        END IF;
        IF (SELECT status FROM lending.loan WHERE tenant_id = NEW.tenant_id AND loan_id = NEW.loan_id) IS DISTINCT FROM 'ACTIVE' THEN
            RAISE EXCEPTION 'RESCHEDULE_LOAN_NOT_ACTIVE: only active loans are rescheduled' USING ERRCODE = 'P0001';
        END IF;
        -- V63 RC1 RC2
        IF NEW.capitalise AND NOT lending.capitalise_allowed(NEW.tenant_id) THEN
            RAISE EXCEPTION 'CAPITALISE_NOT_ALLOWED: capitalising arrears is switched off for this institution' USING ERRCODE = 'P0001';
        END IF;
        IF NEW.kind = 'RESTRUCTURE' AND NEW.fee <> lending.restructure_fee(NEW.tenant_id, NEW.outstanding) THEN
            RAISE EXCEPTION 'RESTRUCTURE_FEE: the fee for % outstanding is %, not %', NEW.outstanding,
                lending.restructure_fee(NEW.tenant_id, NEW.outstanding), NEW.fee USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'REQUESTED' THEN
        RAISE EXCEPTION 'RESCHEDULE_IMMUTABLE: reschedule already %', OLD.status USING ERRCODE = 'P0001';
    END IF;
    IF (NEW.reschedule_id, NEW.idempotency_key, NEW.loan_id, NEW.kind, NEW.business_date, NEW.from_version, NEW.instalments,
        NEW.grace_months, NEW.prepayment, NEW.prepayment_mode, NEW.outstanding, NEW.reason, NEW.requested_by, NEW.requested_at,
        NEW.capitalise, NEW.fee)
       IS DISTINCT FROM (OLD.reschedule_id, OLD.idempotency_key, OLD.loan_id, OLD.kind, OLD.business_date, OLD.from_version,
        OLD.instalments, OLD.grace_months, OLD.prepayment, OLD.prepayment_mode, OLD.outstanding, OLD.reason, OLD.requested_by,
        OLD.requested_at, OLD.capitalise, OLD.fee) THEN
        RAISE EXCEPTION 'RESCHEDULE_IMMUTABLE: only the decision is recorded later' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'APPROVED' AND NEW.business_date <> v_today THEN
        RAISE EXCEPTION 'RESCHEDULE_STALE: requested on %, the business date is now %; request again', NEW.business_date, v_today
            USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

ALTER TABLE lending.restructure_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE lending.restructure_settings FORCE ROW LEVEL SECURITY;
ALTER TABLE lending.loan_capitalisation ENABLE ROW LEVEL SECURITY;
ALTER TABLE lending.loan_capitalisation FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON lending.restructure_settings
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
CREATE POLICY tenant_isolation ON lending.loan_capitalisation
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON lending.restructure_settings TO mfi_app;
GRANT SELECT, INSERT ON lending.loan_capitalisation TO mfi_app;
GRANT EXECUTE ON FUNCTION lending.restructure_fee(uuid, numeric), lending.capitalise_allowed(uuid),
    lending.loan_contract_principal(uuid, uuid, int), lending.loan_overdue_interest(uuid, uuid, date) TO mfi_app;
