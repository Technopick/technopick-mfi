#!/usr/bin/env bash
# =============================================================================
# Puts back the release that was active before the current one (ADR-0046). Run as root.
# Uses the release history; activation checks the files and waits for readiness as usual.
# Database migrations are not undone (see the runbook).
#
# Usage:  mfi-release-rollback.sh          Env: MFI_HOME (default /opt/mfi)
# =============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
home="${MFI_HOME:-/opt/mfi}"
current="$(basename "$(readlink "$home/current")")"
previous="$(sed -nE "s/^[^ ]+ ACTIVATED $current \(previous ([^)]+)\)$/\1/p" "$home/release-history.log" | tail -1)"
[[ -n "$previous" && "$previous" != "none" ]] || { echo "no earlier release recorded for $current" >&2; exit 1; }
[[ -d "$home/releases/$previous" ]] || { echo "release $previous is no longer installed" >&2; exit 1; }
echo "rolling back from $current to $previous"
exec "$(dirname "${BASH_SOURCE[0]}")/mfi-release-activate.sh" "$previous" --no-rollback
