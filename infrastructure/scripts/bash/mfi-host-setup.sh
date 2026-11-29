#!/usr/bin/env bash
# =============================================================================
# One-time preparation of a Linux server for Technopick MFI releases (ADR-0046). Run as root.
# Safe to run again: it creates only what is missing and never overwrites settings or secrets.
#
#   - system user and group "mfi" (no login shell, no home)
#   - /opt/mfi/releases (root-owned; the service user can only read releases)
#   - /etc/mfi (root:mfi 0750) with the environment examples copied as *.example; /etc/mfi/tls (root 0700)
#   - /etc/mfi-public (0755) for the staff app's public settings (config.json), read by nginx
#   - the systemd units from a release, enabled (they start once a release is active)
#
# Usage:  mfi-host-setup.sh <unpacked-release-dir-or-archive> <java-home>
#         java-home: a Java 25 runtime; /opt/mfi/jre points to it.
# =============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
[[ $# -eq 2 ]] || { echo "usage: $0 <release-dir-or-archive> <java-home>" >&2; exit 2; }
src="$1"
java_home="$2"
java_version="$("$java_home/bin/java" -version 2>&1 || true)"
grep -qE 'version "25' <<<"$java_version" || { echo "$java_home is not a Java 25 runtime" >&2; exit 1; }

work=""
if [[ -f "$src" ]]; then
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' EXIT
  tar -C "$work" -xzf "$src"
  src="$(ls -d "$work"/mfi-*)"
fi
[[ -f "$src/MANIFEST" ]] || { echo "$src is not a release" >&2; exit 1; }

getent group mfi > /dev/null || groupadd --system mfi
getent passwd mfi > /dev/null || useradd --system --gid mfi --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin mfi

install -d -o root -g root -m 0755 /opt/mfi /opt/mfi/releases
ln -sfn "$java_home" /opt/mfi/jre
install -d -o root -g mfi -m 0750 /etc/mfi
install -d -o root -g root -m 0700 /etc/mfi/tls
for f in "$src"/deploy/env/*.example; do
  install -o root -g mfi -m 0640 "$f" "/etc/mfi/$(basename "$f")"
done
# public settings of the staff app (no secrets), read by the web server
install -d -o root -g root -m 0755 /etc/mfi-public
install -o root -g root -m 0644 "$src/deploy/staff-web-config.example.json" /etc/mfi-public/

for unit in "$src"/deploy/systemd/*.service; do
  install -o root -g root -m 0644 "$unit" /etc/systemd/system/
done
systemctl daemon-reload
systemctl enable mfi-core-banking.service mfi-integration.service > /dev/null

missing=()
for f in /etc/mfi/core-banking.env /etc/mfi/integration.env /etc/mfi-public/staff-web-config.json; do [[ -f "$f" ]] || missing+=("$f"); done
echo "host ready: user mfi, /opt/mfi, /etc/mfi, units enabled; Java $( "$java_home/bin/java" -version 2>&1 | head -1)"
if [[ ${#missing[@]} -gt 0 ]]; then
  echo "still to write (start from the .example files; env files root:mfi 0640, from the secret store): ${missing[*]}"
fi
