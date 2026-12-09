#!/usr/bin/env bash
# TEST-ONLY: onboards the end-to-end stack's fictitious institution with the real onboarding tool
# (ADR-0047), go-live today. The "review" here is the stack itself; real onboarding needs two people.
set -euo pipefail
sed "s/__TODAY__/$(date +%F)/" /seed/onboarding-e2e-TEST-ONLY.json > /tmp/onboarding-e2e.json
sha="$(sha256sum /tmp/onboarding-e2e.json | cut -d' ' -f1)"
bash /scripts/bash/mfi-tenant-onboard.sh /tmp/onboarding-e2e.json --operator "e2e seed (TEST-ONLY)" --apply --expect-sha256 "$sha" --out /tmp
echo "TEST-ONLY seed loaded"
