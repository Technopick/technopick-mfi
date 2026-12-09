#!/usr/bin/env bash
# =============================================================================
# Onboards a new institution from a reviewed definition file (ADR-0047, runbook
# docs/operations/runbooks/tenant-onboarding.md).
#
# Without --apply (the default) nothing is kept: the file is validated and then dry-run - every insert
# and every database check is made and rolled back - and the result is printed.
# With --apply the file's SHA-256 must equal --expect-sha256, the hash the reviewer signed off, so
# exactly the reviewed file is applied. The tenant is created in one transaction and recorded in
# onboarding.run; a CSV of the staff to create in the identity provider is written.
#
# Usage:  mfi-tenant-onboard.sh <definition.json> --operator "<name>" [--apply --expect-sha256 <hex>] [--out <dir>]
# Env:    PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE   the schema owner (mfi_owner) - not the application role
# =============================================================================
set -euo pipefail

usage() { echo "usage: $0 <definition.json> --operator \"<name>\" [--apply --expect-sha256 <hex>] [--out <dir>]" >&2; exit 2; }
[[ $# -ge 1 ]] || usage
file="$1"; shift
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
[[ -f "$file" ]] || { echo "no such file: $file" >&2; exit 2; }
[[ -n "$operator" ]] || { echo "--operator (who is running this) is required" >&2; exit 2; }

sha="$(sha256sum "$file" | cut -d' ' -f1)"
echo "definition: $file"
echo "sha256:     $sha"
psql_run() { psql -X -q -v ON_ERROR_STOP=1 -A -t -v def="$(cat "$file")" -v sha="$sha" -v op="$operator" "$@"; }

echo
echo "== checks"
problems="$(psql_run -F ' | ' <<'SQL'
SELECT severity, item, message FROM onboarding.validate(:'def'::jsonb);
SQL
)" || { echo "the file could not be read as JSON or the database refused it" >&2; exit 1; }
if [[ -z "$problems" ]]; then echo "no problems"; else echo "$problems"; fi
if grep -q '^ERROR' <<<"$problems"; then
  echo; echo "RESULT: $(grep -c '^ERROR' <<<"$problems") error(s); fix the file and have it reviewed again"; exit 1
fi

echo
echo "== dry run (everything is made and checked, then rolled back)"
psql_run <<'SQL'
SELECT 'would create: ' || (s#>>'{created,branches}') || ' branch(es), ' || (s#>>'{created,accounts}') || ' accounts, '
       || (s#>>'{created,savings_products}') || ' savings product(s), ' || (s#>>'{created,loan_products}') || ' loan product(s), '
       || (s#>>'{created,tills}') || ' till(s), ' || (s#>>'{created,paybills}') || ' paybill(s), '
       || (s#>>'{created,b2c_accounts}') || ' B2C account(s); business date ' || (s->>'business_date')
       || '; open months ' || (SELECT string_agg(p, ', ') FROM jsonb_array_elements_text(s->'periods') p)
  FROM (SELECT onboarding.apply(:'def'::jsonb, NULL, :'op', true) AS s) x;
SQL

if ! $apply; then
  echo
  echo "RESULT: dry run passed; nothing was kept. To apply exactly this file:"
  echo "  $0 $file --operator \"$operator\" --apply --expect-sha256 $sha"
  exit 0
fi

[[ "$expect" =~ ^[0-9a-f]{64}$ ]] || { echo "--apply needs --expect-sha256 <the hash the reviewer signed off>" >&2; exit 2; }
if [[ "$expect" != "$sha" ]]; then
  echo "REFUSED: the file's SHA-256 is $sha, not the reviewed $expect; it has changed since review" >&2; exit 1
fi

echo
echo "== apply"
mkdir -p "$out"
result="$(psql_run <<'SQL'
SELECT onboarding.apply(:'def'::jsonb, :'sha', :'op', false)::text;
SQL
)"
tenant_id="$(psql -X -A -t -v r="$result" <<<"SELECT :'r'::jsonb->>'tenant_id';")"
code="$(psql -X -A -t -v r="$result" <<<"SELECT :'r'::jsonb->>'tenant_code';")"
csv="$out/$code-staff-for-identity-provider.csv"
psql -X -A -t -v r="$result" > "$csv" <<'SQL'
SELECT 'username,roles,branch,tenant_id'
UNION ALL
SELECT * FROM (SELECT s->>'username' || ',' || (SELECT string_agg(r, ' ') FROM jsonb_array_elements_text(s->'roles') r) || ','
                      || coalesce(s->>'branch', '') || ',' || (s->>'tenant_id')
                 FROM jsonb_array_elements(:'r'::jsonb->'staff_for_identity_provider') s ORDER BY s->>'username') x;
SQL
echo "created tenant $code with id $tenant_id"
echo "staff to create in the identity provider (tenant_id claim $tenant_id): $csv"
echo "RESULT: applied"
