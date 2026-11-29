#!/usr/bin/env bash
# =============================================================================
# Unpacks a release archive into /opt/mfi/releases/<version> after checking it (ADR-0046).
# Does not touch the running release; activate it with mfi-release-activate.sh. Run as root.
#
# Usage:  mfi-release-install.sh <mfi-version.tar.gz>
#         The .sha256 file next to the archive is checked when present; every file inside the
#         archive is checked against its SHA256SUMS. An existing version is never overwritten.
# Env:    MFI_HOME (default /opt/mfi)
# =============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
[[ $# -eq 1 && -f "$1" ]] || { echo "usage: $0 <release.tar.gz>" >&2; exit 2; }
archive="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
home="${MFI_HOME:-/opt/mfi}"

if [[ -f "$archive.sha256" ]]; then
  (cd "$(dirname "$archive")" && sha256sum --quiet --check "$(basename "$archive").sha256") \
    || { echo "REFUSED: the archive does not match its .sha256 file" >&2; exit 1; }
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tar -C "$work" --no-same-owner -xzf "$archive"
dirs=( "$work"/mfi-* )
[[ ${#dirs[@]} -eq 1 && -f "${dirs[0]}/MANIFEST" ]] || { echo "REFUSED: not a release archive" >&2; exit 1; }
rel="${dirs[0]}"
if ! (cd "$rel" && sha256sum --quiet --check SHA256SUMS); then
  echo "REFUSED: files in the archive do not match its SHA256SUMS" >&2; exit 1
fi
listed=$(wc -l < "$rel/SHA256SUMS")
present=$(cd "$rel" && find . -type f ! -name SHA256SUMS | wc -l)
[[ "$listed" == "$present" ]] || { echo "REFUSED: $present files present but $listed listed" >&2; exit 1; }

version="$(sed -n 's/^version=//p' "$rel/MANIFEST")"
[[ "$version" =~ ^[0-9A-Za-z][0-9A-Za-z._-]{0,40}$ && "$(basename "$rel")" == "mfi-$version" ]] \
  || { echo "REFUSED: bad version in MANIFEST" >&2; exit 1; }
target="$home/releases/$version"
[[ ! -e "$target" ]] || { echo "REFUSED: release $version is already installed at $target" >&2; exit 1; }

chown -R root:root "$rel"
find "$rel" -type d -exec chmod 0755 {} +
find "$rel" -type f -exec chmod 0644 {} +
chmod 0755 "$rel"/scripts/bash/*.sh
mv "$rel" "$target"
echo "installed release $version ($(sed -n 's/^schema_version=/schema V/p' "$target/MANIFEST"), commit $(sed -n 's/^commit=//p' "$target/MANIFEST" | cut -c1-12)) at $target"
