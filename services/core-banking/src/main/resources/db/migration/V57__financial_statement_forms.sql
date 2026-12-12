-- =============================================================================
-- V57 (increment 64, ADR-0064): grouped financial statements with comparatives - SASRA Forms 6, 7 and 8 -
-- and the pre-closing trial balance.
--
-- LN 95/2010 Second Schedule, Reg 52(3): Form 6 statement of financial position and Form 8 other
-- disclosures, due within three months after the financial year; Form 7 statement of comprehensive income,
-- within 15 days after each month (or three months after the year). Columns: current year and prior year.
--
-- * ledger.statement_line: the lines of Forms 6 and 7 that ledger accounts are mapped to (leaf lines only;
--   group lines and totals are computed), with the account classes each accepts and whether the line is
--   shown debit-positive (assets, expenses) or credit-positive (liabilities, equity, income).
-- * ledger.statement_mapping: each balance-sheet or income account maps to at most one line, of a class
--   the line accepts; changes are recorded with who made them.
-- * ledger.return_submission accepts the three new forms: Form 7 at month ends, due on the 15th; Forms 6
--   and 8 at the financial year end (31 December), due three months later.
-- =============================================================================

CREATE TABLE ledger.statement_line (
    line_ref         varchar(12)  PRIMARY KEY,
    form             varchar(5)   NOT NULL CHECK (form IN ('FORM6', 'FORM7')),
    ref              varchar(6)   NOT NULL,
    label            varchar(120) NOT NULL,
    account_classes  varchar(9)[] NOT NULL,
    debit_positive   boolean      NOT NULL,
    sort_order       int          NOT NULL,
    UNIQUE (form, ref)
);

INSERT INTO ledger.statement_line (line_ref, form, ref, label, account_classes, debit_positive, sort_order) VALUES
  ('F6-1.1',  'FORM6', '1.1',  'Cash in hand',                                       '{ASSET}', true, 110),
  ('F6-1.2',  'FORM6', '1.2',  'Cash at bank (placements with financial institutions)', '{ASSET}', true, 120),
  ('F6-2',    'FORM6', '2',    'Prepayments and sundry receivables',                 '{ASSET}', true, 200),
  ('F6-3.1',  'FORM6', '3.1',  'Government securities',                              '{ASSET}', true, 310),
  ('F6-3.2',  'FORM6', '3.2',  'Other securities',                                   '{ASSET}', true, 320),
  ('F6-3.3',  'FORM6', '3.3',  'Other investments',                                  '{ASSET}', true, 330),
  ('F6-4.1',  'FORM6', '4.1',  'Gross loan portfolio',                               '{ASSET}', true, 410),
  ('F6-4.2',  'FORM6', '4.2',  'Allowance for loan loss',                            '{ASSET,LIABILITY}', true, 420),
  ('F6-5.1',  'FORM6', '5.1',  'Tax recoverable',                                    '{ASSET}', true, 510),
  ('F6-5.2',  'FORM6', '5.2',  'Deferred tax assets',                                '{ASSET}', true, 520),
  ('F6-5.3',  'FORM6', '5.3',  'Retirement benefit assets',                          '{ASSET}', true, 530),
  ('F6-6.1',  'FORM6', '6.1',  'Investment properties',                              '{ASSET}', true, 610),
  ('F6-6.2',  'FORM6', '6.2',  'Property and equipment',                             '{ASSET}', true, 620),
  ('F6-6.3',  'FORM6', '6.3',  'Prepaid lease rentals',                              '{ASSET}', true, 630),
  ('F6-6.4',  'FORM6', '6.4',  'Intangible assets',                                  '{ASSET}', true, 640),
  ('F6-6.5',  'FORM6', '6.5',  'Other assets',                                       '{ASSET}', true, 650),
  ('F6-7',    'FORM6', '7',    'Savings deposits',                                   '{LIABILITY}', false, 700),
  ('F6-8',    'FORM6', '8',    'Short-term deposits',                                '{LIABILITY}', false, 800),
  ('F6-9',    'FORM6', '9',    'Non-withdrawable deposits',                          '{LIABILITY}', false, 900),
  ('F6-10.1', 'FORM6', '10.1', 'Tax payable',                                        '{LIABILITY}', false, 1010),
  ('F6-10.2', 'FORM6', '10.2', 'Dividends payable',                                  '{LIABILITY}', false, 1020),
  ('F6-10.3', 'FORM6', '10.3', 'Deferred tax liability',                             '{LIABILITY}', false, 1030),
  ('F6-10.4', 'FORM6', '10.4', 'Retirement benefits liability',                      '{LIABILITY}', false, 1040),
  ('F6-10.5', 'FORM6', '10.5', 'Other liabilities',                                  '{LIABILITY}', false, 1050),
  ('F6-10.6', 'FORM6', '10.6', 'External borrowings',                                '{LIABILITY}', false, 1060),
  ('F6-11',   'FORM6', '11',   'Share capital',                                      '{EQUITY}', false, 1100),
  ('F6-12',   'FORM6', '12',   'Grants and donations',                               '{EQUITY}', false, 1200),
  ('F6-13.1', 'FORM6', '13.1', 'Prior years'' retained earnings',                    '{EQUITY}', false, 1310),
  ('F6-14.1', 'FORM6', '14.1', 'Statutory reserve',                                  '{EQUITY}', false, 1410),
  ('F6-14.2', 'FORM6', '14.2', 'Other reserves',                                     '{EQUITY}', false, 1420),
  ('F6-14.3', 'FORM6', '14.3', 'Revaluation reserve',                                '{EQUITY}', false, 1430),
  ('F6-14.4', 'FORM6', '14.4', 'Proposed dividends',                                 '{EQUITY}', false, 1440),
  ('F6-14.5', 'FORM6', '14.5', 'Adjustments to equity',                              '{EQUITY}', false, 1450),
  ('F7-2.1',  'FORM7', '2.1',  'Interest on loan portfolio',                         '{INCOME,EXPENSE}', false, 210),
  ('F7-2.2',  'FORM7', '2.2',  'Fees and commission on loan portfolio',              '{INCOME,EXPENSE}', false, 220),
  ('F7-3.1',  'FORM7', '3.1',  'Government securities',                              '{INCOME,EXPENSE}', false, 310),
  ('F7-3.2',  'FORM7', '3.2',  'Deposits and balances with banks and other financial institutions', '{INCOME,EXPENSE}', false, 320),
  ('F7-3.3',  'FORM7', '3.3',  'Other investments',                                  '{INCOME,EXPENSE}', false, 330),
  ('F7-3.4',  'FORM7', '3.4',  'Other operating income',                             '{INCOME,EXPENSE}', false, 340),
  ('F7-4.1',  'FORM7', '4.1',  'Financial expense on funding liabilities',           '{INCOME,EXPENSE}', true, 410),
  ('F7-4.2',  'FORM7', '4.2',  'Interest expense on deposits',                       '{INCOME,EXPENSE}', true, 420),
  ('F7-4.3',  'FORM7', '4.3',  'Cost of external borrowings',                        '{INCOME,EXPENSE}', true, 430),
  ('F7-4.4',  'FORM7', '4.4',  'Dividend expenses',                                  '{INCOME,EXPENSE}', true, 440),
  ('F7-4.5',  'FORM7', '4.5',  'Other financial expense',                            '{INCOME,EXPENSE}', true, 450),
  ('F7-4.6',  'FORM7', '4.6',  'Fees and commissions expense',                       '{INCOME,EXPENSE}', true, 460),
  ('F7-4.7',  'FORM7', '4.7',  'Other expense',                                      '{INCOME,EXPENSE}', true, 470),
  ('F7-6.1',  'FORM7', '6.1',  'Provision for loan losses',                          '{INCOME,EXPENSE}', true, 610),
  ('F7-6.2',  'FORM7', '6.2',  'Value of loans recovered (reduces the charge)',      '{INCOME,EXPENSE}', true, 620),
  ('F7-7.1',  'FORM7', '7.1',  'Personnel expenses',                                 '{INCOME,EXPENSE}', true, 710),
  ('F7-7.2',  'FORM7', '7.2',  'Governance expenses',                                '{INCOME,EXPENSE}', true, 720),
  ('F7-7.3',  'FORM7', '7.3',  'Marketing expenses',                                 '{INCOME,EXPENSE}', true, 730),
  ('F7-7.4',  'FORM7', '7.4',  'Depreciation and amortization charges',              '{INCOME,EXPENSE}', true, 740),
  ('F7-7.5',  'FORM7', '7.5',  'Administrative expenses',                            '{INCOME,EXPENSE}', true, 750),
  ('F7-9.1',  'FORM7', '9.1',  'Non-operating income',                               '{INCOME,EXPENSE}', false, 910),
  ('F7-9.2',  'FORM7', '9.2',  'Non-operating expense',                              '{INCOME,EXPENSE}', true, 920),
  ('F7-11.1', 'FORM7', '11.1', 'Current tax',                                        '{INCOME,EXPENSE}', true, 1110),
  ('F7-11.2', 'FORM7', '11.2', 'Deferred tax',                                       '{INCOME,EXPENSE}', true, 1120),
  ('F7-13.1', 'FORM7', '13.1', 'Donations for loan capital',                         '{INCOME,EXPENSE}', false, 1310),
  ('F7-13.2', 'FORM7', '13.2', 'Donations for operating expenses',                   '{INCOME,EXPENSE}', false, 1320);
GRANT SELECT ON ledger.statement_line TO mfi_app;

CREATE TABLE ledger.statement_mapping (
    tenant_id     uuid         NOT NULL REFERENCES tenancy.tenant (tenant_id),
    account_code  varchar(40)  NOT NULL,
    line_ref      varchar(12)  NOT NULL REFERENCES ledger.statement_line (line_ref),
    mapped_by     varchar(100) NOT NULL,
    mapped_at     timestamptz  NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (tenant_id, account_code),
    FOREIGN KEY (tenant_id, account_code) REFERENCES ledger.gl_account (tenant_id, account_code)
);

CREATE FUNCTION ledger.check_statement_mapping() RETURNS trigger
    LANGUAGE plpgsql
AS $$
DECLARE
    v_class varchar;
    v_allowed varchar[];
BEGIN
    SELECT account_class INTO v_class FROM ledger.gl_account WHERE tenant_id = NEW.tenant_id AND account_code = NEW.account_code;
    SELECT account_classes INTO v_allowed FROM ledger.statement_line WHERE line_ref = NEW.line_ref;
    IF NOT (v_class = ANY (v_allowed)) THEN
        RAISE EXCEPTION 'STATEMENT_MAPPING_CLASS: % is a % account; line % takes %', NEW.account_code, v_class, NEW.line_ref,
            array_to_string(v_allowed, ' or ') USING ERRCODE = 'P0001';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER statement_mapping_class BEFORE INSERT OR UPDATE ON ledger.statement_mapping
    FOR EACH ROW EXECUTE FUNCTION ledger.check_statement_mapping();

ALTER TABLE ledger.statement_mapping ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger.statement_mapping FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_isolation ON ledger.statement_mapping
    USING (tenant_id = tenancy.current_tenant()) WITH CHECK (tenant_id = tenancy.current_tenant());
GRANT SELECT, INSERT, UPDATE, DELETE ON ledger.statement_mapping TO mfi_app;

-- The register takes Forms 6, 7 and 8 (V56's checks on the code, the quarter ends and the due date are replaced).
DO $$
DECLARE c record;
BEGIN
    FOR c IN SELECT conname FROM pg_constraint
              WHERE conrelid = 'ledger.return_submission'::regclass AND contype = 'c'
                AND (pg_get_constraintdef(oid) LIKE '%FORM4_CLASSIFICATION%' OR pg_get_constraintdef(oid) LIKE '%due_date =%')
    LOOP
        EXECUTE format('ALTER TABLE ledger.return_submission DROP CONSTRAINT %I', c.conname);
    END LOOP;
END $$;

ALTER TABLE ledger.return_submission
    ADD CONSTRAINT return_submission_code CHECK (return_code IN ('FORM1_CAPITAL', 'FORM2_LIQUIDITY', 'FORM3_DEPOSITS',
        'FORM4_CLASSIFICATION', 'FORM5_INVESTMENTS', 'FORM6_FINANCIAL_POSITION', 'FORM7_COMPREHENSIVE_INCOME', 'FORM8_OTHER_DISCLOSURES')),
    ADD CONSTRAINT return_submission_period CHECK (
        (return_code NOT IN ('FORM4_CLASSIFICATION', 'FORM5_INVESTMENTS') OR extract(month FROM period_end) IN (3, 6, 9, 12))
        AND (return_code NOT IN ('FORM6_FINANCIAL_POSITION', 'FORM8_OTHER_DISCLOSURES') OR extract(month FROM period_end) = 12)),
    ADD CONSTRAINT return_submission_due CHECK (due_date = CASE
        WHEN return_code IN ('FORM6_FINANCIAL_POSITION', 'FORM8_OTHER_DISCLOSURES')
            THEN (date_trunc('month', period_end) + interval '4 months - 1 day')::date
        ELSE (period_end + interval '15 days')::date END);
