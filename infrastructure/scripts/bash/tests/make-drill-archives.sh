#!/usr/bin/env bash
# =============================================================================
# TEST-ONLY: the release archives a release drill needs, from already-built artifacts (ADR-0046, ADR-0050).
#   mfi-1.0.0-ci, mfi-1.0.1-ci   real releases
#   mfi-1.0.2-ci                 broken: the core jar is not a jar, but the archive is consistent (installs)
#   mfi-1.0.3-ci                 tampered: a file changed after its checksums were written (refused)
#   copy.tar.gz (+ .sha256)      1.0.1 with one byte changed after its .sha256 was written (refused)
# Usage:  make-drill-archives.sh <output-dir>      (runs in Git Bash on Windows too)
# =============================================================================
set -euo pipefail
[[ $# -eq 1 ]] || { echo "usage: $0 <output-dir>" >&2; exit 2; }
B="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="$(mkdir -p "$1" && cd "$1" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

bash "$B/mfi-release-build.sh" 1.0.0-ci "$out"
bash "$B/mfi-release-build.sh" 1.0.1-ci "$out"

variant() { # <new-version> <how>
  local v="$1"
  mkdir "$work/$v" && tar -C "$work/$v" -xzf "$out/mfi-1.0.1-ci.tar.gz"
  mv "$work/$v/mfi-1.0.1-ci" "$work/$v/mfi-$v"
  sed -i "s/^version=.*/version=$v/" "$work/$v/mfi-$v/MANIFEST"
  [[ "$2" == broken ]] && head -c 4096 /dev/urandom > "$work/$v/mfi-$v/core-banking.jar"
  (cd "$work/$v/mfi-$v" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  [[ "$2" == tampered ]] && echo "// changed" >> "$work/$v/mfi-$v/staff-web/index.html"
  tar -C "$work/$v" -czf "$out/mfi-$v.tar.gz" "mfi-$v"
}
variant 1.0.2-ci broken
variant 1.0.3-ci tampered

cp "$out/mfi-1.0.1-ci.tar.gz" "$out/copy.tar.gz"
sed 's/mfi-1.0.1-ci.tar.gz/copy.tar.gz/' "$out/mfi-1.0.1-ci.tar.gz.sha256" > "$out/copy.tar.gz.sha256"
# flip byte 2000 (writing a fixed value would change nothing when the byte already had it)
byte=$(od -An -tu1 -j2000 -N1 "$out/copy.tar.gz" | tr -d ' ')
printf "\\$(printf '%03o' $((255 - byte)))" | dd of="$out/copy.tar.gz" bs=1 seek=2000 conv=notrunc status=none
ls -l "$out"
