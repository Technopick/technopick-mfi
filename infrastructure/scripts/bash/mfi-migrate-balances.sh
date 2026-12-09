#!/usr/bin/env bash
# =============================================================================
# Brings members, savings balances, share balances and running loans across from a previous system
# (ADR-0048, ADR-0049, runbook docs/operations/runbooks/balance-migration.md).
#
# The folder holds manifest.json, members.csv, savings.csv, shares.csv and trial_balance.csv, and for
# running loans loans.csv with loan_installments.csv, and guarantors.csv when loans are guaranteed
# (headers exactly as in infrastructure/migration/example-TEST-ONLY). The files are loaded into
# temporary tables of one database session, so the personal data in them is kept nowhere else.
#
# Without --apply (the default) nothing is kept: every problem is listed, then a dry run creates every
# member, account and opening entry, runs every database check and proves the ledger equals the old
# trial balance - and rolls it all back. With --apply the folder's combined SHA-256 must equal
# --expect-sha256, the hash the reviewer signed off. Applying writes old-to-new number lists.
#
# Usage:  mfi-migrate-balances.sh <folder> --operator "<name>" [--apply --expect-sha256 <hex>] [--out <dir>]
# Env:    PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE   the schema owner (mfi_owner)
# =============================================================================
set -euo pipefail

usage() { echo "usage: $0 <folder> --operator \"<name>\" [--apply --expect-sha256 <hex>] [--out <dir>]" >&2; exit 2; }
[[ $# -ge 1 ]] || usage
dir="$(cd "$1" && pwd)"; shift
operator=""; apply=false; expect=""; out="."
while [[ $# -gt 0 ]]; do
  case "$1" in
    --operator) operator="${2:-}"; shift 2 ;;
    --apply) apply=true; shift ;;
    --expect-sha256) expect="${2:-}"; shift 2 ;;
    --out) out="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done
[[ -n "$operator" ]] || { echo "--operator (who is running this) is required" >&2; exit 2; }
if $apply && [[ ! "$expect" =~ ^[0-9a-f]{64}$ ]]; then
  echo "--apply needs --expect-sha256 <the combined hash the reviewer signed off>" >&2; exit 2
fi
files=(manifest.json members.csv savings.csv shares.csv trial_balance.csv)
for f in "${files[@]}"; do [[ -f "$dir/$f" ]] || { echo "missing $dir/$f" >&2; exit 2; }; done
# running loans: loans.csv and loan_installments.csv together; guarantors.csv only with them
if [[ -f "$dir/loans.csv" || -f "$dir/loan_installments.csv" || -f "$dir/guarantors.csv" ]]; then
  for f in loans.csv loan_installments.csv; do [[ -f "$dir/$f" ]] || { echo "missing $dir/$f (running loans need loans.csv and loan_installments.csv)" >&2; exit 2; }; done
  files+=(loans.csv loan_installments.csv)
  [[ -f "$dir/guarantors.csv" ]] && files+=(guarantors.csv)
fi
has() { [[ " ${files[*]} " == *" $1 "* ]]; }

sums="$(cd "$dir" && sha256sum "${files[@]}")"
sha="$(sha256sum <<<"$sums" | cut -d' ' -f1)"
echo "folder: $dir"
sed 's/^/  /' <<<"$sums"
echo "combined sha256 (sign this): $sha"

# \copy does not take psql variables, so file paths go into the script as quoted literals.
lit() { printf "'%s'" "${1//\'/\'\'}"; }
# One session: staging tables, the files, then the given SQL.
loan_copies() {
  if has loans.csv; then
    echo "\\copy pg_temp.mig_loan (legacy_loan, legacy_member, product, branch, principal, disbursed_on, credit) FROM $(lit "$dir/loans.csv") WITH (FORMAT csv, HEADER MATCH)"
    echo "\\copy pg_temp.mig_installment (legacy_loan, installment_no, due_date, principal, interest, principal_paid, interest_paid, interest_accrued, penalty_charged, penalty_paid) FROM $(lit "$dir/loan_installments.csv") WITH (FORMAT csv, HEADER MATCH)"
  fi
  if has guarantors.csv; then
    echo "\\copy pg_temp.mig_guarantor (legacy_loan, legacy_guarantor, legacy_account, amount, consent_reference) FROM $(lit "$dir/guarantors.csv") WITH (FORMAT csv, HEADER MATCH)"
  fi
}
session() {
  psql -X -q -v ON_ERROR_STOP=1 -A -t -v manifest="$(cat "$dir/manifest.json")" -v sha="$sha" -v op="$operator" <<SQL
SET client_min_messages = warning;
DO \$\$ BEGIN PERFORM migration.prepare(); END \$\$;
\\copy pg_temp.mig_member (legacy_number, first_name, middle_name, last_name, date_of_birth, id_type, id_number, kra_pin, phone, email, branch, joined_on, kyc_verified) FROM $(lit "$dir/members.csv") WITH (FORMAT csv, HEADER MATCH)
\\copy pg_temp.mig_savings (legacy_account, legacy_member, product, branch, balance, opened_on, status) FROM $(lit "$dir/savings.csv") WITH (FORMAT csv, HEADER MATCH)
\\copy pg_temp.mig_share (legacy_member, amount) FROM $(lit "$dir/shares.csv") WITH (FORMAT csv, HEADER MATCH)
\\copy pg_temp.mig_tb (account_code, branch, debit, credit) FROM $(lit "$dir/trial_balance.csv") WITH (FORMAT csv, HEADER MATCH)
$(loan_copies)
$1
SQL
}

echo
echo "== checks"
problems="$(session "SELECT severity || ' | ' || item || ' | ' || message FROM migration.validate(:'manifest'::jsonb);")" \
  || { echo "the files could not be loaded (check the headers against the example) or the database refused them" >&2; exit 1; }
if [[ -z "$problems" ]]; then echo "no problems"; else echo "$problems"; fi
if grep -q '^ERROR' <<<"$problems"; then
  echo; echo "RESULT: $(grep -c '^ERROR' <<<"$problems") error(s); fix the files and have them reviewed again"; exit 1
fi

echo
echo "== dry run (everything is made, checked and compared with the old trial balance, then rolled back)"
session "SELECT 'would bring ' || (s->>'members') || ' member(s) (' || (s->>'members_pending_verification') || ' to verify), '
             || (s->>'savings_accounts') || ' savings account(s) holding ' || (s->>'savings_total') || ', '
             || (s->>'share_holders') || ' share holding(s) of ' || (s->>'shares_total') || ', '
             || (s->>'loans') || ' running loan(s) with ' || (s->>'loans_principal_outstanding') || ' principal outstanding and '
             || (s->>'guarantees') || ' guarantee(s), '
             || (s->>'trial_balance_lines') || ' trial balance line(s); ' || (s->>'entries') || ' opening entries dated '
             || (s->>'business_date') || '; clearing account back to 0; ledger equals the old trial balance'
           FROM (SELECT migration.apply(:'manifest'::jsonb, NULL, :'op', true) AS s) x;"

if ! $apply; then
  echo
  echo "RESULT: dry run passed; nothing was kept. To apply exactly these files:"
  echo "  $0 $dir --operator \"$operator\" --apply --expect-sha256 $sha"
  exit 0
fi

[[ "$expect" =~ ^[0-9a-f]{64}$ ]] || { echo "--apply needs --expect-sha256 <the combined hash the reviewer signed off>" >&2; exit 2; }
if [[ "$expect" != "$sha" ]]; then
  echo "REFUSED: the files' combined SHA-256 is $sha, not the reviewed $expect; they have changed since review" >&2; exit 1
fi

echo
echo "== apply"
mkdir -p "$out"
code="$(psql -X -A -t -v m="$(cat "$dir/manifest.json")" <<<"SELECT :'m'::jsonb->>'tenant_code';")"
session "SELECT 'applied: ' || (migration.apply(:'manifest'::jsonb, :'sha', :'op', false)->>'members') || ' member(s)';
SELECT set_config('app.tenant_id', (SELECT tenant_id::text FROM tenancy.tenant WHERE code = '$code'), false) \\g /dev/null
\\copy (SELECT legacy_number, customer_number FROM migration.member_map ORDER BY legacy_number) TO $(lit "$out/$code-member-numbers.csv") WITH (FORMAT csv, HEADER)
\\copy (SELECT legacy_account, account_number FROM migration.account_map ORDER BY legacy_account) TO $(lit "$out/$code-account-numbers.csv") WITH (FORMAT csv, HEADER)
\\copy (SELECT legacy_loan, loan_number FROM migration.loan_map ORDER BY legacy_loan) TO $(lit "$out/$code-loan-numbers.csv") WITH (FORMAT csv, HEADER)"
echo "old and new numbers: $out/$code-member-numbers.csv, $out/$code-account-numbers.csv, $out/$code-loan-numbers.csv"
echo "RESULT: applied"
