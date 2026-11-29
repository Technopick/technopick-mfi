#!/usr/bin/env bash
# =============================================================================
# Makes an installed release the running one, and puts the previous one back if it does not come
# up ready (ADR-0046, runbook docs/operations/runbooks/release-and-rollback.md). Run as root.
#
#   1. re-checks the release's files against its SHA256SUMS
#   2. points /opt/mfi/current at it (one atomic rename; nginx serves the new staff app at once)
#   3. restarts core banking (which applies any new database migrations) and waits for readiness,
#      then the integration runtime, and waits again
#   4. if either is not ready in time: points current back at the previous release, restarts both,
#      waits, and exits 1 ("rolled back") - or 2 if the previous release does not come up either
#
# Database migrations are not undone by a rollback. Releases must keep the schema usable by the
# release before them (expand first, remove later); the script says when the schema moves.
#
# Usage:  mfi-release-activate.sh <version> [--no-rollback]
# Env:    MFI_HOME (default /opt/mfi), MFI_READY_TIMEOUT seconds per service (default 240),
#         MFI_CORE_READY_URL, MFI_INTEGRATION_READY_URL (defaults on 127.0.0.1:8080 / :8081)
# =============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
[[ $# -ge 1 ]] || { echo "usage: $0 <version> [--no-rollback]" >&2; exit 2; }
version="$1"
rollback=true
[[ "${2:-}" == "--no-rollback" ]] && rollback=false
home="${MFI_HOME:-/opt/mfi}"
timeout="${MFI_READY_TIMEOUT:-240}"
core_ready="${MFI_CORE_READY_URL:-http://127.0.0.1:8080/actuator/health/readiness}"
integration_ready="${MFI_INTEGRATION_READY_URL:-http://127.0.0.1:8081/actuator/health/readiness}"
history="$home/release-history.log"
target="$home/releases/$version"

log() { echo "$(date -u +%H:%M:%S) $*"; }
record() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$history"; }

[[ -f "$target/MANIFEST" ]] || { echo "release $version is not installed in $home/releases" >&2; exit 1; }
(cd "$target" && sha256sum --quiet --check SHA256SUMS) || { echo "REFUSED: release $version's files have changed since install" >&2; exit 1; }

previous=""
if [[ -L "$home/current" ]]; then previous="$(basename "$(readlink "$home/current")")"; fi
[[ "$previous" != "$version" ]] || { echo "release $version is already active" >&2; exit 1; }

schema_of() { sed -n 's/^schema_version=//p' "$home/releases/$1/MANIFEST"; }
if [[ -n "$previous" ]]; then
  old_schema="$(schema_of "$previous")"; new_schema="$(schema_of "$version")"
  if (( new_schema > old_schema )); then
    log "NOTE: database schema moves from V$old_schema to V$new_schema; a rollback keeps V$new_schema"
  elif (( new_schema < old_schema )); then
    log "NOTE: release $version knows schema up to V$new_schema; the database stays at V$old_schema or later"
  fi
fi

point_at() { # atomic switch of the current link
  ln -sfn "releases/$1" "$home/current.next"
  mv -T "$home/current.next" "$home/current"
}

wait_ready() { # <unit> <url>
  local unit="$1" url="$2" waited=0
  while (( waited < timeout )); do
    if grep -q '"status":"UP"' <<<"$(curl -fsS --max-time 5 "$url" 2> /dev/null || true)"; then
      log "  $unit ready after ${waited}s"; return 0
    fi
    if [[ "$(systemctl show -p ActiveState --value "$unit")" == "failed" ]]; then
      log "  $unit failed to start"; break
    fi
    sleep 3; waited=$((waited + 3))
  done
  log "  $unit not ready; last log lines:"
  journalctl -u "$unit" -n 25 --no-pager -o cat 2> /dev/null | sed 's/^/    | /' || true
  return 1
}

start_all() {
  systemctl reset-failed mfi-core-banking.service mfi-integration.service 2> /dev/null || true
  systemctl restart mfi-core-banking.service
  wait_ready mfi-core-banking.service "$core_ready" || return 1
  systemctl restart mfi-integration.service
  wait_ready mfi-integration.service "$integration_ready" || return 1
}

log "activating $version (previous: ${previous:-none})"
point_at "$version"
if start_all; then
  record "ACTIVATED $version (previous ${previous:-none})"
  log "release $version is active"
  exit 0
fi

record "FAILED $version"
if ! $rollback || [[ -z "$previous" ]]; then
  log "release $version did not come up; no rollback ($([[ -z "$previous" ]] && echo 'no previous release' || echo 'switched off'))"
  exit 1
fi
log "rolling back to $previous"
point_at "$previous"
if start_all; then
  record "ROLLED BACK to $previous after $version failed"
  log "release $version failed and $previous is active again"
  exit 1
fi
record "ROLLBACK FAILED: $previous did not come up either"
log "ROLLBACK FAILED: $previous did not come up either - manual action needed (see the runbook)"
exit 2
