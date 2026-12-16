#!/usr/bin/env bash
# =============================================================================
# TEST-ONLY release drill (ADR-0046) on a throwaway Linux host with systemd (a CI runner):
# prepares the host, installs and activates a release with the services in PRODUCTION mode
# (startup checks on, secrets generated for this run), puts nginx with TLS in front, upgrades,
# activates a broken release and sees it rolled back automatically, refuses a tampered archive,
# and rolls back by hand. Never run it on a real server.
#
# Usage:  sudo env PGHOST=.. PGUSER=.. PGPASSWORD=.. JAVA_HOME=.. RABBIT_USER=.. RABBIT_PASSWORD=.. release-drill.sh
#         (artifacts already built)
# Env:    PGHOST PGPORT PGUSER PGPASSWORD   administrator of the TEST database server
#         JAVA_HOME                         Java 25
#         RABBIT_USER RABBIT_PASSWORD       TEST broker on localhost
# =============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root (see Usage)" >&2; exit 1; }
: "${PGHOST:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${JAVA_HOME:?}" "${RABBIT_USER:?}" "${RABBIT_PASSWORD:?}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
B="$REPO/infrastructure/scripts/bash"
WORK="$(mktemp -d)"
failures=0
ok() { echo "DRILL PASS $*"; }
bad() { echo "DRILL FAIL $*"; failures=$((failures + 1)); }
secret() { head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32; }
current() { basename "$(readlink /opt/mfi/current)"; }

echo "== TEST database roles and database (passwords generated for this run)"
APP_PW="$(secret)"; RELAY_PW="$(secret)"
psql -X -q -v ON_ERROR_STOP=1 -d postgres <<SQL
CREATE ROLE mfi_app LOGIN PASSWORD '$APP_PW' NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE;
CREATE ROLE mfi_relay LOGIN PASSWORD '$RELAY_PW' NOSUPERUSER NOBYPASSRLS NOCREATEDB NOCREATEROLE;
CREATE DATABASE mfi;
SQL
psql -X -q -d mfi -c "CREATE EXTENSION IF NOT EXISTS btree_gist"

echo "== release archives"
bash "$B/mfi-release-build.sh" 1.0.0-ci "$WORK/dist"
bash "$B/mfi-release-build.sh" 1.0.1-ci "$WORK/dist"
# broken: the core jar is not a jar, but the archive is internally consistent (passes install)
mkdir "$WORK/broken" && tar -C "$WORK/broken" -xzf "$WORK/dist/mfi-1.0.1-ci.tar.gz"
mv "$WORK/broken/mfi-1.0.1-ci" "$WORK/broken/mfi-1.0.2-ci"
sed -i 's/^version=.*/version=1.0.2-ci/' "$WORK/broken/mfi-1.0.2-ci/MANIFEST"
head -c 4096 /dev/urandom > "$WORK/broken/mfi-1.0.2-ci/core-banking.jar"
(cd "$WORK/broken/mfi-1.0.2-ci" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
tar -C "$WORK/broken" -czf "$WORK/dist/mfi-1.0.2-ci.tar.gz" mfi-1.0.2-ci
# tampered: one file changed after the checksums were written
mkdir "$WORK/tampered" && tar -C "$WORK/tampered" -xzf "$WORK/dist/mfi-1.0.1-ci.tar.gz"
mv "$WORK/tampered/mfi-1.0.1-ci" "$WORK/tampered/mfi-1.0.3-ci"
sed -i 's/^version=.*/version=1.0.3-ci/' "$WORK/tampered/mfi-1.0.3-ci/MANIFEST"
(cd "$WORK/tampered/mfi-1.0.3-ci" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
echo "// changed" >> "$WORK/tampered/mfi-1.0.3-ci/staff-web/index.html"
tar -C "$WORK/tampered" -czf "$WORK/dist/mfi-1.0.3-ci.tar.gz" mfi-1.0.3-ci

echo "== host setup"
bash "$B/mfi-host-setup.sh" "$WORK/dist/mfi-1.0.0-ci.tar.gz" "$JAVA_HOME"
cat > /etc/mfi/core-banking.env <<EOF
MFI_ENVIRONMENT=production
MFI_DB_URL=jdbc:postgresql://localhost:5432/mfi
MFI_DB_APP_USER=mfi_app
MFI_DB_APP_PASSWORD=$APP_PW
MFI_DB_OWNER_USER=$PGUSER
MFI_DB_OWNER_PASSWORD=$PGPASSWORD
SPRING_SECURITY_OAUTH2_RESOURCESERVER_JWT_ISSUER_URI=https://idp.example.invalid/realms/technopick
SERVER_ADDRESS=127.0.0.1
SERVER_PORT=8080
SERVER_FORWARD_HEADERS_STRATEGY=native
MFI_JOBS_ENABLED=true
JAVA_OPTS=-Xms256m -Xmx768m -XX:+ExitOnOutOfMemoryError
EOF
cat > /etc/mfi/integration.env <<EOF
MFI_ENVIRONMENT=production
MFI_DB_URL=jdbc:postgresql://localhost:5432/mfi
MFI_DB_RELAY_PASSWORD=$RELAY_PW
MFI_RABBITMQ_HOST=localhost
MFI_RABBITMQ_USER=$RABBIT_USER
MFI_RABBITMQ_PASSWORD=$RABBIT_PASSWORD
MFI_CORE_BASE_URL=http://localhost:8080
MFI_CORE_TOKEN_URI=https://idp.example.invalid/realms/technopick/protocol/openid-connect/token
MFI_CORE_CLIENT_SECRET=$(secret)
MFI_DARAJA_STK_CONSUMER_ENABLED=false
MFI_DARAJA_B2C_CONSUMER_ENABLED=false
MFI_DARAJA_RECONCILER_ENABLED=false
MFI_DARAJA_B2C_QUERIES_ENABLED=false
MFI_SMS_ENABLED=false
SERVER_ADDRESS=127.0.0.1
MFI_INTEGRATION_PORT=8081
SERVER_FORWARD_HEADERS_STRATEGY=native
JAVA_OPTS=-Xms128m -Xmx384m -XX:+ExitOnOutOfMemoryError
EOF
cp /etc/mfi-public/staff-web-config.example.json /etc/mfi-public/staff-web-config.json
chmod 0644 /etc/mfi-public/staff-web-config.json
chown root:mfi /etc/mfi/*.env
chmod 0640 /etc/mfi/*.env
[[ "$(stat -c '%U:%G %a' /etc/mfi/core-banking.env)" == "root:mfi 640" && "$(stat -c '%a' /etc/mfi)" == 750 ]] \
  && ok "settings readable by the service group only" || bad "settings file permissions"

echo "== install and activate 1.0.0 (production mode)"
bash "$B/mfi-release-install.sh" "$WORK/dist/mfi-1.0.0-ci.tar.gz"
if bash "$B/mfi-release-activate.sh" 1.0.0-ci; then ok "1.0.0 active, both services ready in production mode"; else bad "1.0.0 did not start"; fi
journalctl -u mfi-core-banking -o cat --no-pager > "$WORK/core.log"; journalctl -u mfi-integration -o cat --no-pager > "$WORK/integration.log"
grep -q "Startup checks for environment 'production' passed" "$WORK/core.log" \
  && ok "core banking ran its production startup checks" || bad "core banking production checks not logged"
if grep -q "Startup checks for environment 'production' passed" "$WORK/integration.log"; then
  ok "integration runtime ran its production startup checks"
else
  bad "integration production checks not logged"; head -60 "$WORK/integration.log" | sed 's/^/    | /'
fi
for u in mfi-core-banking mfi-integration; do
  pid="$(systemctl show -p MainPID --value $u.service)"
  [[ "$(ps -o user= -p "$pid")" == "mfi" ]] && ok "$u runs as user mfi" || bad "$u does not run as mfi"
done
listeners="$(ss -ltn | grep -E ':(8080|8081) ' || true)"
if [[ -n "$listeners" ]] && ! grep -qv '127.0.0.1' <<<"$listeners"; then ok "services listen on 127.0.0.1 only"
else bad "listeners: $listeners"; fi

echo "== systemd hardening"
for u in mfi-core-banking mfi-integration; do
  systemd-analyze verify /etc/systemd/system/$u.service && ok "$u unit verifies" || bad "$u unit does not verify"
  score="$(systemd-analyze security $u.service --no-pager | sed -nE 's/.*Overall exposure level for .*: ([0-9.]+).*/\1/p')"
  echo "   $u exposure $score (0 = fully confined, 10 = unprotected)"
  awk -v s="$score" 'BEGIN { exit !(s != "" && s <= 3.5) }' && ok "$u exposure $score <= 3.5" || bad "$u exposure '$score'"
done

echo "== nginx with TLS in front (self-signed TEST-ONLY certificates)"
HTTP_PORT=18080; HTTPS_PORT=18443
for n in staff callbacks; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$n.example.co.ke" \
    -addext "subjectAltName=DNS:$n.example.co.ke" -keyout /etc/mfi/tls/$n.key -out /etc/mfi/tls/$n.crt 2> /dev/null
done
chmod 0600 /etc/mfi/tls/*.key
rm -f /etc/nginx/sites-enabled/default
# The CI machine may already use 80 or 443; the drill runs the shipped configuration with only the
# port numbers changed (TEST copy), so every other line is exactly what a server gets.
echo "   listening on 80/443 before nginx: $(ss -ltnpH '( sport = :443 or sport = :80 )' 2>/dev/null | awk '{print $4, $6}' | tr '\n' ';')"
sed -E 's/listen (\[::\]:)?80 /listen \1'"$HTTP_PORT"' /; s/listen (\[::\]:)?443 /listen \1'"$HTTPS_PORT"' /' \
  /opt/mfi/current/deploy/nginx/mfi.conf > /etc/nginx/conf.d/mfi.conf
[[ "$(grep -cE 'listen +(\[::\]:)?(80|443)[ ;]' /etc/nginx/conf.d/mfi.conf || true)" == 0 ]] || bad "port rewrite missed a listen line"
if nginx -t 2>&1 | tail -3; then systemctl reload-or-restart nginx || systemctl status nginx --no-pager | tail -15; fi
nginx -t > /dev/null 2>&1 && ok "nginx configuration accepted" || bad "nginx configuration refused"
S=(--resolve staff.example.co.ke:$HTTPS_PORT:127.0.0.1 --resolve callbacks.example.co.ke:$HTTPS_PORT:127.0.0.1
   --resolve other.example.co.ke:$HTTPS_PORT:127.0.0.1 -k -s)
code() { curl "${S[@]}" -o /dev/null -w '%{http_code}' "$@" || true; }
[[ "$(code https://staff.example.co.ke:$HTTPS_PORT/)" == 200 ]] && grep -q '<div id="root">' <<<"$(curl "${S[@]}" https://staff.example.co.ke:$HTTPS_PORT/)" \
  && ok "staff app served over TLS" || bad "staff app not served"
headers="$(curl "${S[@]}" -D - -o /dev/null https://staff.example.co.ke:$HTTPS_PORT/)"
for h in "strict-transport-security: max-age=31536000" "content-security-policy: default-src 'self'" "x-frame-options: DENY" \
         "x-content-type-options: nosniff"; do
  grep -qi "^$h" <<<"$headers" && ok "header $h" || bad "missing header $h"
done
grep -q oidcAuthority <<<"$(curl "${S[@]}" https://staff.example.co.ke:$HTTPS_PORT/config.json)" && ok "per-server config.json served" || bad "config.json"
[[ "$(code https://staff.example.co.ke:$HTTPS_PORT/api/v1/lending/guarantor-calls)" == 401 ]] && ok "API reached through nginx (401 without a token)" \
  || bad "API through nginx"
[[ "$(code https://staff.example.co.ke:$HTTPS_PORT/actuator/prometheus)" == 404 ]] && ok "metrics not published through nginx" || bad "metrics exposed"
[[ "$(code https://staff.example.co.ke:$HTTPS_PORT/web.config)" == 404 ]] && ok "the IIS web.config is not served by nginx" || bad "web.config served"
[[ "$(curl -s -o /dev/null -w '%{http_code}' --resolve staff.example.co.ke:$HTTP_PORT:127.0.0.1 http://staff.example.co.ke:$HTTP_PORT/)" == 301 ]] \
  && ok "plain http redirects to https" || bad "http not redirected"
[[ "$(code https://callbacks.example.co.ke:$HTTPS_PORT/api/v1/lending/guarantor-calls)" == 404 ]] && ok "callback host does not expose the API" \
  || bad "API on callback host"
[[ "$(code https://callbacks.example.co.ke:$HTTPS_PORT/ussd/abc)" == 403 ]] && ok "callback host refuses GET" || bad "GET on callback path"
c="$(code -X POST -d 'x=1' https://callbacks.example.co.ke:$HTTPS_PORT/ussd/not-a-configured-token)"
[[ "$c" =~ ^(400|401|403|404)$ ]] && ok "callback POST reaches the runtime and is refused there ($c)" || bad "callback POST gave $c"
if curl "${S[@]}" -o /dev/null https://other.example.co.ke:$HTTPS_PORT/; then bad "unknown host answered"; else ok "unknown host name dropped"; fi

echo "== upgrade to 1.0.1"
bash "$B/mfi-release-install.sh" "$WORK/dist/mfi-1.0.1-ci.tar.gz"
bash "$B/mfi-release-activate.sh" 1.0.1-ci && [[ "$(current)" == 1.0.1-ci ]] && ok "1.0.1 active" || bad "upgrade to 1.0.1"

echo "== a broken release is rolled back automatically"
bash "$B/mfi-release-install.sh" "$WORK/dist/mfi-1.0.2-ci.tar.gz"
set +e; MFI_READY_TIMEOUT=60 bash "$B/mfi-release-activate.sh" 1.0.2-ci; rc=$?; set -e
[[ $rc -eq 1 && "$(current)" == 1.0.1-ci ]] && ok "1.0.2 failed, 1.0.1 active again (exit $rc)" || bad "automatic rollback (exit $rc, current $(current))"
[[ "$(code https://staff.example.co.ke:$HTTPS_PORT/api/v1/lending/guarantor-calls)" == 401 ]] && ok "service answering after the rollback" || bad "down after rollback"

echo "== archives that fail checks are refused"
cp "$WORK/dist/mfi-1.0.1-ci.tar.gz" "$WORK/dist/copy.tar.gz"; cp "$WORK/dist/mfi-1.0.1-ci.tar.gz.sha256" "$WORK/dist/copy.tar.gz.sha256"
sed -i 's/mfi-1.0.1-ci.tar.gz/copy.tar.gz/' "$WORK/dist/copy.tar.gz.sha256"
# flip byte 2000 (writing a fixed value would change nothing when the byte already had it)
byte=$(od -An -tu1 -j2000 -N1 "$WORK/dist/copy.tar.gz" | tr -d ' ')
printf "\\$(printf '%03o' $((255 - byte)))" | dd of="$WORK/dist/copy.tar.gz" bs=1 seek=2000 conv=notrunc status=none
out="$(bash "$B/mfi-release-install.sh" "$WORK/dist/copy.tar.gz" 2>&1 || true)"; grep -q "does not match its .sha256" <<<"$out" && ok "damaged archive refused" || bad "damaged archive"
out="$(bash "$B/mfi-release-install.sh" "$WORK/dist/mfi-1.0.3-ci.tar.gz" 2>&1 || true)"; grep -q "do not match its SHA256SUMS" <<<"$out" && ok "changed file refused" || bad "tampered release"
out="$(bash "$B/mfi-release-install.sh" "$WORK/dist/mfi-1.0.1-ci.tar.gz" 2>&1 || true)"; grep -q "already installed" <<<"$out" && ok "reinstall over a release refused" || bad "reinstall"
cp /opt/mfi/releases/1.0.0-ci/staff-web/index.html "$WORK/index.html"
echo "tamper" >> /opt/mfi/releases/1.0.0-ci/staff-web/index.html
out="$(bash "$B/mfi-release-activate.sh" 1.0.0-ci 2>&1 || true)"; grep -q "changed since install" <<<"$out" && ok "activation refuses a release changed on disk" || bad "changed release activated"
cp "$WORK/index.html" /opt/mfi/releases/1.0.0-ci/staff-web/index.html

echo "== rollback by hand"
bash "$B/mfi-release-rollback.sh" && [[ "$(current)" == 1.0.0-ci ]] && ok "rolled back by hand to 1.0.0" || bad "manual rollback"
cat /opt/mfi/release-history.log | sed 's/^/   /'

systemctl stop mfi-integration mfi-core-banking
echo
if [[ $failures -gt 0 ]]; then echo "DRILL RESULT: $failures failure(s)"; exit 1; fi
echo "DRILL RESULT: all checks passed"
