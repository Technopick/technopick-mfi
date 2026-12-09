#!/usr/bin/env bash
# =============================================================================
# Builds a release archive from already-built artifacts (ADR-0046):
#   mfi-<version>.tar.gz (+ .sha256) containing
#     core-banking.jar, integration.jar     the service jars
#     staff-web/                            the built staff app (no config.json: that is per server), with its
#                                           IIS web.config (nginx refuses to serve that file)
#     deploy/                               systemd units, environment examples, nginx configuration;
#                                           deploy/windows-server: WinSW template, settings examples, IIS
#     scripts/                              backup, restore and release scripts with their SQL (bash, powershell)
#     monitoring/                           Prometheus alert rules
#     onboarding/                           the onboarding file reference and a TEST-ONLY example
#     migration/                            the balance migration file reference and a TEST-ONLY example
#     MANIFEST                              version, commit, build time, database schema version
#     SHA256SUMS                            checksums of everything above
#
# Usage:  mfi-release-build.sh <version> <output-dir>
#         Build first:  mvn -pl services/core-banking,services/integration -am package -DskipTests
#                       (cd apps/staff-web && npm ci && npm run build)
# =============================================================================
set -euo pipefail

[[ $# -eq 2 ]] || { echo "usage: $0 <version> <output-dir>" >&2; exit 2; }
version="$1"
out="$(mkdir -p "$2" && cd "$2" && pwd)"
[[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,40}$ ]] || { echo "version: letters, digits, . _ - only" >&2; exit 2; }
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

one() { # exactly one file must match
  local matches=( $1 )
  [[ ${#matches[@]} -eq 1 && -f "${matches[0]}" ]] || { echo "expected one file for $1, found: ${matches[*]:-none}" >&2; exit 1; }
  echo "${matches[0]}"
}
core_jar="$(one "$REPO/services/core-banking/target/core-banking-*-exec.jar")"
integration_jar="$(one "$REPO/services/integration/target/integration-*-exec.jar")"
[[ -f "$REPO/apps/staff-web/dist/index.html" ]] || { echo "staff web not built (apps/staff-web/dist)" >&2; exit 1; }

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
r="$stage/mfi-$version"
mkdir -p "$r"/{deploy,scripts,monitoring}
cp "$core_jar" "$r/core-banking.jar"
cp "$integration_jar" "$r/integration.jar"
cp -r "$REPO/apps/staff-web/dist" "$r/staff-web"
rm -f "$r/staff-web/config.json"
cp "$REPO/infrastructure/deployment/windows-server/iis/staff-web.config" "$r/staff-web/web.config"
cp -r "$REPO/infrastructure/deployment/linux/systemd" "$REPO/infrastructure/deployment/linux/env" \
      "$REPO/infrastructure/deployment/linux/nginx" "$r/deploy/"
mkdir -p "$r/deploy/windows-server"
cp -r "$REPO/infrastructure/deployment/windows-server/winsw" "$REPO/infrastructure/deployment/windows-server/config" \
      "$REPO/infrastructure/deployment/windows-server/iis" "$r/deploy/windows-server/"
cp "$REPO/apps/staff-web/public/config.example.json" "$r/deploy/staff-web-config.example.json"
cp -r "$REPO/infrastructure/scripts/sql" "$r/scripts/sql"
mkdir -p "$r/scripts/bash"
cp "$REPO"/infrastructure/scripts/bash/mfi-*.sh "$r/scripts/bash/"
mkdir -p "$r/scripts/powershell"
cp "$REPO"/infrastructure/scripts/powershell/*.ps1 "$r/scripts/powershell/"
cp "$REPO/infrastructure/monitoring/prometheus/mfi-alerts.yml" "$r/monitoring/"
cp -r "$REPO/infrastructure/onboarding" "$r/onboarding"
cp -r "$REPO/infrastructure/migration" "$r/migration"

schema="$(ls "$REPO/services/core-banking/src/main/resources/db/migration" | sed -nE 's/^V([0-9]+)__.*/\1/p' | sort -n | tail -1)"
commit="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)"
changes="$(git -C "$REPO" status --porcelain 2>/dev/null || true)"
dirty="$(grep -qv '^??' <<<"$changes" && [[ -n "$changes" ]] && echo yes || echo no)"
{
  echo "version=$version"
  echo "commit=$commit"
  echo "uncommitted_changes=$dirty"
  echo "built_at_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "schema_version=$schema"
  echo "java=25"
} > "$r/MANIFEST"

(cd "$r" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
tar -C "$stage" -czf "$out/mfi-$version.tar.gz" "mfi-$version"
(cd "$out" && sha256sum "mfi-$version.tar.gz" > "mfi-$version.tar.gz.sha256")
echo "built $out/mfi-$version.tar.gz (schema V$schema, commit ${commit:0:12}$([[ $dirty == yes ]] && echo ', UNCOMMITTED CHANGES'))"
