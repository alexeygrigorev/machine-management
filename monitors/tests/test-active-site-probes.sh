#!/usr/bin/env bash
# Keep active site probes while retiring the old courses hosts.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
HEALTHCHECK="$REPO/monitors/coolify-healthcheck.sh"
DEADMAN="$REPO/monitors/contabo-deadman.sh"
HEALTH_ENV_EXAMPLE="$REPO/monitors/coolify-healthcheck.env.example"
DEADMAN_ENV_EXAMPLE="$REPO/monitors/contabo-deadman.env.example"

PASS=0
FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }

required_probes=(
  'aisl_home=https://aishippinglabs.com/::aisl'
  'aisl_content=https://aishippinglabs.com/blog/what-does-an-ai-engineer-do::aisl'
  'relay_health=https://relay.datatalks.club/health/::relay'
  'website_home=https://datatalks.club/::website'
  'website_events_past=https://datatalks.club/events/past::website'
)

for f in "$HEALTHCHECK" "$DEADMAN"; do
  name="$(basename "$f")"
  defaults="$(grep -E '^LATENCY_PROBES=' "$f" || true)"
  for probe in "${required_probes[@]}"; do
    if [[ "$defaults" == *"$probe"* ]]; then
      pass "$name LATENCY_PROBES includes $probe"
    else
      fail "$name LATENCY_PROBES missing $probe"
    fi
  done
done

for f in "$HEALTH_ENV_EXAMPLE" "$DEADMAN_ENV_EXAMPLE"; do
  for probe in "${required_probes[@]}"; do
    if grep -qF "$probe" "$f"; then
      pass "$(basename "$f") documents $probe"
    else
      fail "$(basename "$f") missing $probe"
    fi
  done
done

for f in "$HEALTHCHECK" "$DEADMAN" "$HEALTH_ENV_EXAMPLE" "$DEADMAN_ENV_EXAMPLE"; do
  if grep -Eq 'https?://(dev\.)?courses\.datatalks\.club' "$f"; then
    fail "$(basename "$f") includes a retired courses probe"
  else
    pass "$(basename "$f") excludes the retired courses hosts"
  fi
done

if [[ "$FAILN" -eq 0 ]]; then
  echo "PASS: monitors include active page probes ($PASS checks)"
  exit 0
fi
echo "FAIL: $FAILN latency-probe check(s) failed ($PASS passed)"
exit 1
