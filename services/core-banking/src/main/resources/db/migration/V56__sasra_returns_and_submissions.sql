-- =============================================================================
-- V56 (increment 63, ADR-0063): SASRA returns in the official layout and their certified submissions.
--
-- Sacco Societies (Deposit-taking Sacco Business) Regulations 2010 (LN 95/2010), Second Schedule:
--   Form 1 capital adequacy (Reg 11, monthly), Form 2 liquidity statement (Reg 14(2), monthly),
--   Form 3 statement of deposit return (Reg 24, monthly), Form 4 risk classification of assets and
--   provisioning (Reg 46, quarterly), Form 5 investment return (Reg 51, quarterly); each received by the
--   15th of the following month and signed by two authorising signatories.
--
-- * Form 5 needs three more mapping lines (land and buildings, other non-earning assets, financial
--   investments) and the Reg 48 limits, kept in the prudential settings (defaults from the Regulations).
-- * Form 3 sorts deposits into non-withdrawable, savings and term deposits: each savings product says
--   which kind it is (savings by default); fixed deposits are term deposits.
-- * ledger.return_submission keeps what was certified: the exact content (JSON text) and its SHA-256, who
--   prepared it, the two signatories (different people, neither the preparer), and the submission
--   reference. Content never changes; a wrong return is withdrawn with a reason (before submission) and
--   prepared again; one live return per form and period.
-- =============================================================================

INSERT INTO ledger.regulatory_line (line, account_class, description) VALUES
  ('LAND_AND_BUILDINGS',        'ASSET', 'Land and buildings, net (non-earning; at most 5% of total assets, Reg 48(1); Form 5 line 1.6)'),
  ('OTHER_NON_EARNING_ASSETS',  'ASSET', 'Other non-earning assets and equipment (with land and buildings at most 10% of total assets, Reg 48(1); Form 5 line 1.4)'),
  ('FINANCIAL_INVESTMENTS',     'ASSET', 'Financial investments in non-government securities (at most 40% of core capital and 5% of total deposits, Reg 48(4); Form 5 line 1.5)');

ALTER TABLE ledger.prudential_settings
    ADD COLUMN max_land_buildings_pct      numeric(5,2) NOT NULL DEFAULT 5  CHECK (max_land_buildings_pct BETWEEN 0 AND 100),
    ADD COLUMN max_non_earning_pct         numeric(5,2) NOT NULL DEFAULT 10 CHECK (max_non_earning_pct BETWEEN 0 AND 100),
    ADD COLUMN max_investments_core_pct    numeric(5,2) NOT NULL DEFAULT 40 CHECK (max_investments_core_pct BETWEEN 0 AND 100),
    ADD COLUMN max_investments_deposit_pct numeric(5,2) NOT NULL DEFAULT 5  CHECK (max_investments_deposit_pct BETWEEN 0 AND 100);

ALTER TABLE savings.deposit_product
    ADD COLUMN sasra_deposit_type varchar(16) NOT NULL DEFAULT 'SAVINGS' CHECK (sasra_deposit_type IN ('SAVINGS', 'NON_WITHDRAWABLE')),
    ADD COLUMN sasra_type_set_by  varchar(100),
    ADD COLUMN sasra_type_set_at  timestamptz;
GRANT UPDATE (sasra_deposit_type, sasra_type_set_by, sasra_type_set_at) ON savings.deposit_product TO mfi_app;

CREATE TABLE ledger.return_submission (
    tenant_id            uuid          NOT NULL REFERENCES tenancy.tenant (tenant_id),
    submission_id        uuid          NOT NULL,
    return_code          varchar(30)   NOT NULL CHECK (return_code IN ('FORM1_CAPITAL', 'FORM2_LIQUIDITY', 'FORM3_DEPOSITS',
                                                                       'FORM4_CLASSIFICATION', 'FORM5_INVESTMENTS')),
    period_end           date          NOT NULL,
    due_date             date          NOT NULL,
    content              text          NOT NULL CHECK (length(content) BETWEEN 2 AND 2000000),
    sha256               char(64)      NOT NULL,
    status               varchar(10)   NOT NULL DEFAULT 'PREPARED' CHECK (status IN ('PREPARED', 'CERTIFIED', 'SUBMITTED', 'WITHDRAWN')),
    prepared_by          varchar(100)  NOT NULL,
    prepared_at          timestamptz   NOT NULL DEFAULT clock_timestamp(),
    signatory1           varchar(100),
    signed1_at           timestamptz,
    signatory2           varchar(100),
    signed2_at           timestamptz,
    submitted_reference  varchar(100),
    submitted_on         date,
    submitted_by         varchar(100),
    withdrawn_by         varchar(100),
    withdrawn_reason     varchar(300),
    PRIMARY KEY (tenant_id, submission_id),
    CHECK (sha256 = encode(sha256(convert_to(content, 'UTF8')), 'hex')),
    -- monthly forms end on a month end, quarterly ones on a quarter end; due on the 15th of the next month
    CHECK (period_end = (date_trunc('month', period_end) + interval '1 month - 1 day')::date),
    CHECK (return_code NOT IN ('FORM4_CLASSIFICATION', 'FORM5_INVESTMENTS') OR extract(month FROM period_end) IN (3, 6, 9, 12)),
    CHECK (due_date = (period_end + interval '15 days')::date),
    CHECK ((signatory1 IS NULL) = (signed1_at IS NULL) AND (signatory2 IS NULL) = (signed2_at IS NULL)),
    CHECK (signatory2 IS NULL OR signatory1 IS NOT NULL),
    CHECK (signatory1 IS NULL OR signatory1 <> prepared_by),
    CHECK (signatory2 IS NULL OR (signatory2 <> prepared_by AND signatory2 <> signatory1)),
    CHECK ((status IN ('CERTIFIED', 'SUBMITTED')) = (signatory2 IS NOT NULL AND status <> 'WITHDRAWN')
           OR (status = 'WITHDRAWN')),
    CHECK ((status = 'SUBMITTED') = (submitted_reference IS NOT NULL)),
    CHECK ((submitted_reference IS NULL) = (submitted_on IS NULL) AND (submitted_on IS NULL) = (submitted_by IS NULL)),
    CHECK (submitted_on IS NULL OR submitted_on > period_end),
    CHECK ((status = 'WITHDRAWN') = (withdrawn_by IS NOT NULL)),
    CHECK (status <> 'WITHDRAWN' OR (withdrawn_reason IS NOT NULL AND length(btrim(withdrawn_reason)) >= 3))
);
-- A rejection's reason: "length(NULL) >= 3" is NULL, which a CHECK lets through, so V38, V46 and V55 also need IS NOT NULL.
ALTER TABLE ledger.year_end_close ADD CONSTRAINT year_end_close_reject_reason
    CHECK (status <> 'REJECTED' OR (decision_reason IS NOT NULL AND length(btrim(decision_reason)) >= 3));
ALTER TABLE termdep.early_request ADD CONSTRAINT early_request_reject_reason
    CHECK (status <> 'REJECTED' OR (decision_reason IS NOT NULL AND length(btrim(decision_reason)) >= 3));
ALTER TABLE ledger.appropriation ADD CONSTRAINT appropriation_reject_reason
    CHECK (status <> 'REJECTED' OR (decision_reason IS NOT NULL AND length(btrim(decision_reason)) >= 3));

CREATE UNIQUE INDEX return_submission_one_live ON ledger.return_submission (tenant_id, return_code, period_end) WHERE status <> 'WITHDRAWN';
CREATE INDEX return_submission_period ON ledger.return_submission (tenant_id, period_end);

CREATE FUNCTION ledger.guard_return_submission() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_closed date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'RETURN_IMMUTABLE: returns are never deleted' USING ERRCODE = 'P0001';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PREPARED' OR NEW.signatory1 IS NOT NULL OR NEW.submitted_reference IS NOT NULL THEN
            RAISE EXCEPTION 'RETURN_INVALID: a return starts prepared and unsigned' USING ERRCODE = 'P0001';
        END IF;
        SELECT max(business_date) INTO v_closed FROM ledger.eod_run WHERE tenant_id = NEW.tenant_id AND status = 'COMPLETED';
        IF v_closed IS NULL OR NEW.period_end > v_closed THEN
            RAISE EXCEPTION 'RETURN_PERIOD_OPEN: % is not a closed business day yet (last closed %)', NEW.period_end, v_closed
                USING ERRCODE = 'P0001';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.submission_id, NEW.return_code, NEW.period_end, NEW.due_date, NEW.content, NEW.sha256, NEW.prepared_by, NEW.prepared_at)
       IS DISTINCT FROM (OLD.submission_id, OLD.return_code, OLD.period_end, OLD.due_date, OLD.content, OLD.sha256, OLD.prepared_by,
        OLD.prepared_at) THEN
        RAISE EXCEPTION 'RETURN_IMMUTABLE: a prepared return''s content never changes' USING ERRCODE = 'P0001';
    END IF;
    IF OLD.status IN ('SUBMITTED', 'WITHDRAWN') THEN
        RAISE EXCEPTION 'RETURN_IMMUTABLE: return already %', OLD.status USING ERRCODE = 'P0001';
    END IF;
    IF (OLD.signatory1, OLD.signed1_at) IS DISTINCT FROM (NEW.signatory1, NEW.signed1_at) AND OLD.signatory1 IS NOT NULL THEN
        RAISE EXCEPTION 'RETURN_IMMUTABLE: a signature is never changed' USING ERRCODE = 'P0001';
    END IF;
    IF (OLD.signatory2, OLD.signed2_at) IS DISTINCT FROM (NEW.signatory2, NEW.signed2_at) AND OLD.signatory2 IS NOT NULL THEN
        RAISE EXCEPTION 'RETURN_IMMUTABLE: a signature is never changed' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'SUBMITTED' AND OLD.status <> 'CERTIFIED' THEN
        RAISE EXCEPTION 'RETURN_NOT_CERTIFIED: only a return signed by two authorising signatories is submitted' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.status = 'WITHDRAWN' AND (NEW.signatory2 IS DISTINCT FROM OLD.signatory2 OR NEW.signatory1 IS DISTINCT FROM OLD.signatory1) THEN
        RAISE EXCEPTION 'RETURN_INVALID: withdrawing does not sign' USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER return_submission_rules BEFORE INSERT OR UPDATE OR DELETE ON ledger.return_submission
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_return_submission();

ALTER TABLE ledger.return_submission ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.return_submission FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.return_submission
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE ON ledger.return_submission TO mfi_app;
