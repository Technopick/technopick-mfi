#!/usr/bin/env bash
# Runs the ledger database invariant tests against a throwaway PostgreSQL database.
#
# Usage: run-ledger-db-tests.sh
# Env:   PGHOST, PGPORT, PGUSER  admin connection (able to CREATE DATABASE and CREATE ROLE)
#        MFI_APP_HOST           host the app role connects through (default: PGHOST or localhost)
#        MFI_TEST_APP_PASSWORD (optional; a random one is generated if unset)
#
# In CI this runs against a PostgreSQL service container; Testcontainers-based JUnit
# tests will wrap the same SQL once the networked build is available.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MIGRATIONS="$HERE/../../main/resources/db/migration"
DB="mfi_ledger_test_$$"
APP_PW="${MFI_TEST_APP_PASSWORD:-$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')}"

cleanup() {
  psql -v ON_ERROR_STOP=0 -q -d postgres -c "DROP DATABASE IF EXISTS $DB" >/dev/null 2>&1 || true
}
trap cleanup EXIT

psql -v ON_ERROR_STOP=1 -q -d postgres <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_app') THEN
    CREATE ROLE mfi_app LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mfi_relay') THEN
    CREATE ROLE mfi_relay LOGIN NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE;
  END IF;
END \$\$;
ALTER ROLE mfi_app PASSWORD '$APP_PW';
CREATE DATABASE $DB;
SQL

echo "== applying migrations to $DB"
for f in $(ls "$MIGRATIONS"/V*__*.sql | sort -V); do
  echo "   $(basename "$f")"
  psql -v ON_ERROR_STOP=1 -q -d "$DB" -f "$f"
done

echo "== seeding tenants (platform administration, as owner)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" <<'SQL'
INSERT INTO tenancy.tenant (tenant_id, code, legal_name, licence_type, deposits_allowed, base_currency) VALUES
 ('00000000-0000-0000-0000-0000000000a1', 'TEST-MFB-A', 'TEST ONLY Microfinance Bank A', 'MICROFINANCE_BANK', true, 'KES'),
 ('00000000-0000-0000-0000-0000000000b2', 'TEST-SACCO-B', 'TEST ONLY Sacco B', 'DEPOSIT_TAKING_SACCO', true, 'KES');
SQL

echo "== invariant tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/ledger_invariants_test.sql"

echo "== savings and hold tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/savings_holds_test.sql"

echo "== lending tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/lending_test.sql"

echo "== business date and EOD tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/eod_test.sql"

echo "== M-Pesa STK Push tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/mpesa_stk_test.sql"

echo "== M-Pesa B2C disbursement tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/mpesa_b2c_test.sql"

echo "== M-Pesa manual resolution tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/mpesa_resolution_test.sql"

echo "== Customer and KYC tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/customer_test.sql"

echo "== teller configuration (platform administration, as owner)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" <<'SQL'
INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency, requires_subledger) VALUES
 ('00000000-0000-0000-0000-0000000000a1', '2111-TEST-SAVINGS', 'TEST savings control', 'LIABILITY', 'KES', true),
 ('00000000-0000-0000-0000-0000000000a1', '1001-TEST-CASH', 'TEST branch cash', 'ASSET', 'KES', false),
 ('00000000-0000-0000-0000-0000000000a1', '1002-TEST-TILL-1', 'TEST till 1', 'ASSET', 'KES', false),
 ('00000000-0000-0000-0000-0000000000a1', '1003-TEST-TILL-2', 'TEST till 2', 'ASSET', 'KES', false),
 ('00000000-0000-0000-0000-0000000000a1', '5200-TEST-SHORTAGE', 'TEST teller shortages', 'EXPENSE', 'KES', false),
 ('00000000-0000-0000-0000-0000000000a1', '2950-TEST-OVERAGE', 'TEST teller overages', 'LIABILITY', 'KES', false),
 ('00000000-0000-0000-0000-0000000000a1', '5300-TEST-INT-EXP', 'TEST savings interest expense', 'EXPENSE', 'KES', false),
 ('00000000-0000-0000-0000-0000000000a1', '2120-TEST-INT-PAY', 'TEST savings interest payable', 'LIABILITY', 'KES', false),
 ('00000000-0000-0000-0000-0000000000a1', '2960-TEST-WHT', 'TEST withholding tax payable', 'LIABILITY', 'KES', false);
INSERT INTO savings.deposit_product (tenant_id, product_code, name, currency, gl_control_account, interest_rate,
    interest_min_balance, withholding_tax_rate, gl_interest_expense, gl_interest_payable, gl_withholding_tax) VALUES
 ('00000000-0000-0000-0000-0000000000a1', 'SAVT', 'TEST savings', 'KES', '2111-TEST-SAVINGS', 7.3, 1000, 15,
  '5300-TEST-INT-EXP', '2120-TEST-INT-PAY', '2960-TEST-WHT');
INSERT INTO savings.branch_cash_account (tenant_id, branch_code, currency, gl_cash) VALUES
 ('00000000-0000-0000-0000-0000000000a1', 'NBO01', 'KES', '1001-TEST-CASH');
UPDATE savings.branch_cash_account SET gl_shortage = '5200-TEST-SHORTAGE', gl_overage = '2950-TEST-OVERAGE';
INSERT INTO savings.till (tenant_id, till_id, till_code, branch_code, currency, gl_cash) VALUES
 ('00000000-0000-0000-0000-0000000000a1', '7e000000-0000-0000-0000-000000000001', 'NBO01-T1', 'NBO01', 'KES', '1002-TEST-TILL-1'),
 ('00000000-0000-0000-0000-0000000000a1', '7e000000-0000-0000-0000-000000000002', 'NBO01-T2', 'NBO01', 'KES', '1003-TEST-TILL-2');
INSERT INTO savings.teller_policy (tenant_id, currency, withdrawal_approval_above, deposit_approval_above) VALUES
 ('00000000-0000-0000-0000-0000000000a1', 'KES', 50000, 1000000);
SQL

echo "== savings accounts and teller tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/savings_teller_test.sql"

echo "== teller till tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/till_test.sql"

echo "== savings interest tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/savings_interest_test.sql"

echo "== Loan origination tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/loan_origination_test.sql"

echo "== loan closure and credit tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/loan_closure_test.sql"

echo "== write-off policy (platform administration, as owner)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" <<'SQL'
INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency, requires_subledger) VALUES
 ('00000000-0000-0000-0000-0000000000a1', '4900-TEST-RECOVERIES', 'TEST recoveries of written-off loans', 'INCOME', 'KES', false);
INSERT INTO lending.write_off_policy (tenant_id, min_days_past_due) VALUES ('00000000-0000-0000-0000-0000000000a1', 90);
SQL

echo "== write-off tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/write_off_test.sql"

echo "== reconciliation tests as application role mfi_app"
RECON_SQL="$(mktemp /tmp/recon-XXXXXX.sql)"
python3 - "$HERE/../../main/java/ke/co/technopick/mfi/core/accounting/application/ReconciliationService.java" "$RECON_SQL" <<'PY'
import sys
s = open(sys.argv[1]).read()
start = s.index('CHECKS = """') + len('CHECKS = """')
open(sys.argv[2], 'w').write(s[start:s.index('""";', start)].strip() + ";\n")
PY
chmod 644 "$RECON_SQL"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -v recon_sql="$RECON_SQL" -f "$HERE/reconciliation_test.sql"
rm -f "$RECON_SQL"

echo "== concurrency: two sessions racing for the same funds"
bash "$HERE/concurrency_hold_race_test.sh" "$DB" "$APP_PW" "${MFI_APP_HOST:-${PGHOST:-localhost}}"

echo "== immutability tests as schema owner"
psql -d "$DB" -f "$HERE/owner_immutability_test.sql"
echo "== manual journal and period close tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/journals_periods_test.sql"

echo "== audit trail tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/audit_test.sql"

echo "== audit trail tamper detection as owner"
psql -d "$DB" -f "$HERE/audit_tamper_test.sql"

echo "== end-of-day schedule and attempt tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/eod_schedule_test.sql"

echo "== prudential settings and regulatory mapping tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/prudential_test.sql"

echo "== interest suspension tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/interest_suspense_test.sql"

echo "== early settlement and credit refund tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/settlement_refund_test.sql"

echo "== member self-service tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/member_test.sql"

echo "== member PIN and USSD tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/pin_test.sql"

echo "== SMS notification tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/sms_test.sql"

echo "== IFRS 9 provisioning tests (owner records a closed month end, then mfi_app)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" -f "$HERE/ecl_test.sql"

echo "== loan rescheduling tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/reschedule_test.sql"

echo "== M-Pesa statement reconciliation tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/statement_test.sql"

echo "== M-Pesa B2C status query and float tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/b2c_status_float_test.sql"

echo "== Share capital tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/shares_test.sql"

echo "== Fixed deposit tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/termdep_test.sql"

echo "== Member exit tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/member_exit_test.sql"

echo "== Loan limit and guarantor tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/loan_limits_test.sql"

echo "== Guarantor call tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/guarantor_calls_test.sql"

echo "== operational health tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/ops_health_test.sql"

echo "== tenant onboarding tests as the administrator (last: it adds a tenant)"
psql -v ON_ERROR_STOP=1 -d "$DB" -v def="$(cat "$HERE/../../../../../infrastructure/onboarding/example-sacco-TEST-ONLY.json")" \
  -f "$HERE/onboarding_test.sql"

echo "== balance migration tests as the administrator (after onboarding: uses TEST-MAVUNO)"
EX="$HERE/../../../../../infrastructure/migration/example-TEST-ONLY"
{
  echo "SET client_min_messages = warning;"
  echo "DO \$\$ BEGIN PERFORM migration.prepare(); END \$\$;"
  echo "\\copy pg_temp.mig_member (legacy_number, first_name, middle_name, last_name, date_of_birth, id_type, id_number, kra_pin, phone, email, branch, joined_on, kyc_verified) FROM '$EX/members.csv' WITH (FORMAT csv, HEADER MATCH)"
  echo "\\copy pg_temp.mig_savings (legacy_account, legacy_member, product, branch, balance, opened_on, status) FROM '$EX/savings.csv' WITH (FORMAT csv, HEADER MATCH)"
  echo "\\copy pg_temp.mig_share (legacy_member, amount) FROM '$EX/shares.csv' WITH (FORMAT csv, HEADER MATCH)"
  echo "\\copy pg_temp.mig_tb (account_code, branch, debit, credit) FROM '$EX/trial_balance.csv' WITH (FORMAT csv, HEADER MATCH)"
  echo "\\copy pg_temp.mig_loan (legacy_loan, legacy_member, product, branch, principal, disbursed_on, credit) FROM '$EX/loans.csv' WITH (FORMAT csv, HEADER MATCH)"
  echo "\\copy pg_temp.mig_installment (legacy_loan, installment_no, due_date, principal, interest, principal_paid, interest_paid, interest_accrued, penalty_charged, penalty_paid) FROM '$EX/loan_installments.csv' WITH (FORMAT csv, HEADER MATCH)"
  echo "\\copy pg_temp.mig_guarantor (legacy_loan, legacy_guarantor, legacy_account, amount, consent_reference) FROM '$EX/guarantors.csv' WITH (FORMAT csv, HEADER MATCH)"
  echo "\\i $HERE/migration_test.sql"
} | psql -v ON_ERROR_STOP=1 -d "$DB" -v manifest="$(cat "$EX/manifest.json")"

echo "== year-end close tests (owner sets up TEST tenant C with two years of books, then mfi_app)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" <<'SQL'
INSERT INTO tenancy.tenant (tenant_id, code, legal_name, licence_type, deposits_allowed, base_currency) VALUES
 ('00000000-0000-0000-0000-0000000000c9', 'TEST-YE-C', 'TEST ONLY Sacco C (year-end close)', 'DEPOSIT_TAKING_SACCO', true, 'KES');
INSERT INTO tenancy.branch (tenant_id, branch_code, name) VALUES
 ('00000000-0000-0000-0000-0000000000c9', 'YE1', 'TEST branch 1'), ('00000000-0000-0000-0000-0000000000c9', 'YE2', 'TEST branch 2');
INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency, requires_subledger) VALUES
 ('00000000-0000-0000-0000-0000000000c9', '1001-YE-CASH', 'TEST cash', 'ASSET', 'KES', false),
 ('00000000-0000-0000-0000-0000000000c9', '3100-YE-RETAINED', 'TEST retained earnings', 'EQUITY', 'KES', false),
 ('00000000-0000-0000-0000-0000000000c9', '3400-YE-USD', 'TEST USD reserve', 'EQUITY', 'USD', false),
 ('00000000-0000-0000-0000-0000000000c9', '3900-YE-CONTROL', 'TEST equity with a subledger', 'EQUITY', 'KES', true),
 ('00000000-0000-0000-0000-0000000000c9', '4100-YE-INTEREST', 'TEST interest income', 'INCOME', 'KES', false),
 ('00000000-0000-0000-0000-0000000000c9', '4200-YE-FEES', 'TEST fee income', 'INCOME', 'KES', false),
 ('00000000-0000-0000-0000-0000000000c9', '5100-YE-STAFF', 'TEST staff costs', 'EXPENSE', 'KES', false);
INSERT INTO ledger.accounting_period (tenant_id, period_id, start_date, end_date)
SELECT '00000000-0000-0000-0000-0000000000c9', to_char(m, 'YYYY-MM'), m::date, (m + interval '1 month - 1 day')::date
  FROM generate_series(date '2025-12-01', date '2027-01-01', interval '1 month') m ORDER BY m;
CREATE FUNCTION pg_temp.ye_post(p_date date, p_key text, p_branch text, p_account text, p_side char, p_amount numeric) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE e uuid := gen_random_uuid();
BEGIN
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES ('00000000-0000-0000-0000-0000000000c9', e, p_key, p_date, 'TEST', p_key, 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    ('00000000-0000-0000-0000-0000000000c9', e, 1, p_account, p_side, p_amount, 'KES', p_branch),
    ('00000000-0000-0000-0000-0000000000c9', e, 2, '1001-YE-CASH', CASE p_side WHEN 'D' THEN 'C' ELSE 'D' END, p_amount, 'KES', p_branch);
END $$;
DO $$ BEGIN PERFORM pg_temp.ye_post('2025-12-15', 'ye-s1', 'YE1', '4100-YE-INTEREST', 'C', 1000),
       pg_temp.ye_post('2025-12-15', 'ye-s2', 'YE1', '5100-YE-STAFF', 'D', 300),
       pg_temp.ye_post('2026-06-10', 'ye-s3', 'YE1', '4100-YE-INTEREST', 'C', 5000),
       pg_temp.ye_post('2026-06-10', 'ye-s4', 'YE1', '4200-YE-FEES', 'C', 700),
       pg_temp.ye_post('2026-06-10', 'ye-s5', 'YE1', '5100-YE-STAFF', 'D', 2000),
       pg_temp.ye_post('2026-06-10', 'ye-s6', 'YE2', '4100-YE-INTEREST', 'C', 1200),
       pg_temp.ye_post('2026-12-20', 'ye-s7', 'YE2', '4200-YE-FEES', 'D', 50),
       pg_temp.ye_post('2026-12-20', 'ye-s8', 'YE2', '5100-YE-STAFF', 'D', 1500); END $$;
INSERT INTO tenancy.business_date (tenant_id, current_date_) VALUES ('00000000-0000-0000-0000-0000000000c9', '2027-01-02');
UPDATE ledger.accounting_period SET status = 'CLOSED', closed_by = 'test'
 WHERE tenant_id = '00000000-0000-0000-0000-0000000000c9' AND period_id BETWEEN '2025-12' AND '2026-11';
SQL
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/year_end_test.sql"
echo "== appropriation tests (owner adds TEST reserve accounts to tenant C, then mfi_app)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" <<'SQL'
INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency, requires_subledger) VALUES
 ('00000000-0000-0000-0000-0000000000c9', '3500-YE-STATUTORY', 'TEST statutory reserve', 'EQUITY', 'KES', false),
 ('00000000-0000-0000-0000-0000000000c9', '3600-YE-EDUCATION', 'TEST education fund', 'EQUITY', 'KES', false),
 ('00000000-0000-0000-0000-0000000000c9', '3700-YE-GENERAL', 'TEST general reserve', 'EQUITY', 'KES', false),
 ('00000000-0000-0000-0000-0000000000c9', '2700-YE-HONORARIA', 'TEST honoraria payable', 'LIABILITY', 'KES', false);
SQL
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/appropriation_test.sql"

echo "== till limit and denomination tests (owner sets up TEST tenant D, then mfi_app)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" <<'SQL'
INSERT INTO tenancy.tenant (tenant_id, code, legal_name, licence_type, deposits_allowed, base_currency) VALUES
 ('00000000-0000-0000-0000-0000000000d4', 'TEST-TILL-D', 'TEST ONLY Sacco D (till limits)', 'DEPOSIT_TAKING_SACCO', true, 'KES');
INSERT INTO tenancy.branch (tenant_id, branch_code, name) VALUES ('00000000-0000-0000-0000-0000000000d4', 'TD1', 'TEST branch');
INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency) VALUES
 ('00000000-0000-0000-0000-0000000000d4', '1001-TD-VAULT', 'TEST vault', 'ASSET', 'KES'),
 ('00000000-0000-0000-0000-0000000000d4', '1002-TD-TILL', 'TEST till', 'ASSET', 'KES'),
 ('00000000-0000-0000-0000-0000000000d4', '2110-TD-SAVINGS', 'TEST deposits (no subledger)', 'LIABILITY', 'KES'),
 ('00000000-0000-0000-0000-0000000000d4', '3000-TD-CAPITAL', 'TEST capital', 'EQUITY', 'KES'),
 ('00000000-0000-0000-0000-0000000000d4', '5200-TD-SHORT', 'TEST shortages', 'EXPENSE', 'KES'),
 ('00000000-0000-0000-0000-0000000000d4', '2950-TD-OVER', 'TEST overages', 'LIABILITY', 'KES');
INSERT INTO ledger.accounting_period (tenant_id, period_id, start_date, end_date) VALUES
 ('00000000-0000-0000-0000-0000000000d4', '2026-12', '2026-12-01', '2026-12-31');
INSERT INTO tenancy.business_date (tenant_id, current_date_) VALUES ('00000000-0000-0000-0000-0000000000d4', '2026-12-10');
INSERT INTO savings.branch_cash_account (tenant_id, branch_code, currency, gl_cash, gl_shortage, gl_overage) VALUES
 ('00000000-0000-0000-0000-0000000000d4', 'TD1', 'KES', '1001-TD-VAULT', '5200-TD-SHORT', '2950-TD-OVER');
INSERT INTO savings.till (tenant_id, till_id, till_code, branch_code, currency, gl_cash) VALUES
 ('00000000-0000-0000-0000-0000000000d4', 'd4000000-0000-0000-0000-000000000001', 'TD1-T1', 'TD1', 'KES', '1002-TD-TILL');
DO $$ DECLARE e uuid := gen_random_uuid(); BEGIN
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES ('00000000-0000-0000-0000-0000000000d4', e, 'td-capital', '2026-12-10', 'TEST', 'td', 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code) VALUES
    ('00000000-0000-0000-0000-0000000000d4', e, 1, '1001-TD-VAULT', 'D', 100000, 'KES', 'TD1'),
    ('00000000-0000-0000-0000-0000000000d4', e, 2, '3000-TD-CAPITAL', 'C', 100000, 'KES', 'TD1');
END $$;
SQL
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/till_limits_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/vault_counts_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/forced_till_count_test.sql"

echo "== account closure setup for TEST-ONLY tenant D (as owner)"
psql -v ON_ERROR_STOP=1 -q -d "$DB" <<'SQL'
INSERT INTO ledger.gl_account (tenant_id, account_code, name, account_class, currency, requires_subledger) VALUES
 ('00000000-0000-0000-0000-0000000000d4', '2111-TD-SAV', 'TEST savings control', 'LIABILITY', 'KES', true),
 ('00000000-0000-0000-0000-0000000000d4', '5300-TD-INT', 'TEST savings interest', 'EXPENSE', 'KES', false),
 ('00000000-0000-0000-0000-0000000000d4', '2120-TD-INTPAY', 'TEST interest payable', 'LIABILITY', 'KES', false),
 ('00000000-0000-0000-0000-0000000000d4', '2960-TD-WHT', 'TEST withholding tax', 'LIABILITY', 'KES', false);
INSERT INTO savings.deposit_product (tenant_id, product_code, name, currency, gl_control_account, interest_rate,
    interest_min_balance, withholding_tax_rate, gl_interest_expense, gl_interest_payable, gl_withholding_tax) VALUES
 ('00000000-0000-0000-0000-0000000000d4', 'SAVD', 'TEST savings', 'KES', '2111-TD-SAV', 6, 1000, 15,
  '5300-TD-INT', '2120-TD-INTPAY', '2960-TD-WHT');
INSERT INTO savings.teller_policy (tenant_id, currency, withdrawal_approval_above, deposit_approval_above) VALUES
 ('00000000-0000-0000-0000-0000000000d4', 'KES', 50000, 1000000);
INSERT INTO customer.customer (tenant_id, customer_id, customer_number, idempotency_key, first_name, last_name, date_of_birth,
    id_type, id_number, msisdn, branch_code, consent_version, consent_at, created_by) VALUES
 ('00000000-0000-0000-0000-0000000000d4', 'cd000000-0000-0000-0000-000000000001', 'CU26-0000901', 'td-cust-1', 'Test', 'Member',
  '1985-01-01', 'NATIONAL_ID', '90000001', '254700000901', 'TD1', 'DPA-2026-01', now(), 'user:officer'),
 ('00000000-0000-0000-0000-0000000000d4', 'cd000000-0000-0000-0000-000000000002', 'CU26-0000902', 'td-cust-2', 'Other', 'Member',
  '1985-01-01', 'NATIONAL_ID', '90000002', '254700000902', 'TD1', 'DPA-2026-01', now(), 'user:officer');
UPDATE customer.customer SET status = 'ACTIVE', verified_by = 'user:manager', verification_note = 'TEST-ONLY ID sighted'
 WHERE tenant_id = '00000000-0000-0000-0000-0000000000d4';
INSERT INTO savings.deposit_account (tenant_id, account_id, account_number, customer_ref, customer_id, product_code, currency,
    branch_code, gl_control_account, opened_on) VALUES
 ('00000000-0000-0000-0000-0000000000d4', 'ad000000-0000-0000-0000-000000000001', '2000000901', 'CU26-0000901',
  'cd000000-0000-0000-0000-000000000001', 'SAVD', 'KES', 'TD1', '2111-TD-SAV', '2026-12-01'),
 ('00000000-0000-0000-0000-0000000000d4', 'ad000000-0000-0000-0000-000000000002', '2000000902', 'CU26-0000901',
  'cd000000-0000-0000-0000-000000000001', 'SAVD', 'KES', 'TD1', '2111-TD-SAV', '2026-12-01'),
 ('00000000-0000-0000-0000-0000000000d4', 'ad000000-0000-0000-0000-000000000003', '2000000903', 'CU26-0000902',
  'cd000000-0000-0000-0000-000000000002', 'SAVD', 'KES', 'TD1', '2111-TD-SAV', '2026-12-01');
DO $$
DECLARE e uuid := gen_random_uuid();
BEGIN
  PERFORM set_config('app.tenant_id', '00000000-0000-0000-0000-0000000000d4', true);
  INSERT INTO ledger.journal_entry (tenant_id, entry_id, idempotency_key, business_date, source, correlation_id, actor)
  VALUES ('00000000-0000-0000-0000-0000000000d4', e, 'td-fund-901', '2026-12-10', 'TEST', 'td', 'test');
  INSERT INTO ledger.journal_line (tenant_id, entry_id, line_no, account_code, side, amount, currency, branch_code, subledger_account_id) VALUES
    ('00000000-0000-0000-0000-0000000000d4', e, 1, '3000-TD-CAPITAL', 'D', 5000, 'KES', 'TD1', NULL),
    ('00000000-0000-0000-0000-0000000000d4', e, 2, '2111-TD-SAV', 'C', 5000, 'KES', 'TD1', 'ad000000-0000-0000-0000-000000000001');
END $$;
SQL

echo "== account closure tests as application role mfi_app"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/account_closure_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/statement_register_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/sms_resend_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/return_submission_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/holiday_calendar_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/recurring_journal_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/statement_posting_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/vault_limits_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/member_payment_limits_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/savings_rates_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/capitalisation_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/credit_refund_methods_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/cash_orders_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/closure_payouts_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/disclosure_registers_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/prudential_settings_history_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/branch_bank_accounts_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/sim_swap_checks_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/insider_lending_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/reversal_cancellation_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/exit_fee_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/banded_tiers_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/account_tax_exemptions_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/sim_swap_login_test.sql"
PGPASSWORD="$APP_PW" psql -h "${MFI_APP_HOST:-${PGHOST:-localhost}}" -U mfi_app -d "$DB" -f "$HERE/default_language_test.sql"

echo "== done"
