#!/usr/bin/env bash
# dd66c01a (t4278u/t4279u): retired hostnames must never come back as monitor
# targets. On 2026-12-06 23:00Z the retired website alias stopped resolving
# while coolify-healthcheck and contabo-deadman still probed it; the permanent
# DNS FAIL held the 'website' incident open and masked the real 2026-12-07
# 09:30Z outage. This suite fails the build if a retired host reappears in any
# monitor script, config default, env example, installer, README or test.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }

# Built from pieces so this file never contains the literal retired name.
RETIRED_RE='prod''[._-]datatalks([._-]club)?'
RETIRED_URL_RE='https?://prod''\.datatalks\.club'

# Non-probe files that may name the alias: the Coolify app domain snapshot
# (router config, not a monitor target) and dated, immutable inventory records.
url_allowed() {
  case "$1" in
    deployments/coolify-rolling-web.json) return 0 ;;
    inventory/*-20[0-9][0-9]-[0-9][0-9]-[0-9][0-9].md) return 0 ;;
  esac
  return 1
}

scan_monitor_tree() { # $1=root -> prints offending file:line
  local root="$1" d
  for d in monitors observability; do
    [[ -d "$root/$d" ]] || continue
    grep -rniE --binary-files=without-match "$RETIRED_RE" "$root/$d" 2>/dev/null || true
  done
}

scan_urls() { # $1=root -> prints offending relpath:line
  local root="$1" line rel
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    rel="${line#"$root"/}"; rel="${rel%%:*}"
    url_allowed "$rel" || printf '%s\n' "${line#"$root"/}"
  done < <(grep -rnE --binary-files=without-match --exclude-dir=.git --exclude-dir=.local \
             "$RETIRED_URL_RE" "$root" 2>/dev/null || true)
}

# R1: no retired host anywhere under monitors/ or observability/ (any form).
hits="$(scan_monitor_tree "$REPO")"
if [[ -z "$hits" ]]; then pass "R1 monitors/ + observability/ never name the retired website alias"
else fail "R1 retired host in monitor files:"; printf '  %s\n' "$hits"; fi

# R2: no probe URL to the retired host anywhere in the repo (runbooks, edge
# tests, deploy verifiers), outside the allowlisted non-probe records.
hits="$(scan_urls "$REPO")"
if [[ -z "$hits" ]]; then pass "R2 no retired-host probe URL anywhere in the repo"
else fail "R2 retired-host URL outside the allowlist:"; printf '  %s\n' "$hits"; fi

# R3: the shipped defaults probe the live apex.
default_urls="$(sed -n 's/^DEADMAN_URLS="\${DEADMAN_URLS:-\(.*\)}"$/\1/p' "$REPO/monitors/contabo-deadman.sh")"
if [[ "$default_urls" == *'website_ready=https://datatalks.club/health/ready::'* ]]; then
  pass "R3a contabo-deadman default website_ready probes https://datatalks.club/health/ready"
else fail "R3a contabo-deadman default website_ready: '${default_urls}'"; fi
if grep -q "website_ready=https://datatalks.club/health/ready::" "$REPO/monitors/coolify-healthcheck.env.example" \
   && grep -q "website_ready=https://datatalks.club/health/ready::" "$REPO/monitors/contabo-deadman.env.example"; then
  pass "R3b env examples (installer seeds) probe https://datatalks.club/health/ready"
else fail "R3b env examples do not probe the apex website_ready URL"; fi

# R4: the guard itself works (a planted retired host is caught in every form).
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/monitors" "$TMP/docs" "$TMP/inventory"
H="prod"".datatalks.club"; A="prod""_datatalks"
printf 'X=https://%s/health/ready\n' "$H" > "$TMP/monitors/x.env.example"
printf 'curl https://%s/\n' "$H" > "$TMP/docs/runbook.md"
printf 'curl https://%s/\n' "$H" > "$TMP/inventory/old-record-2026-10-29.md"
printf '    %s*) echo website ;;\n' "$A" > "$TMP/monitors/gate.sh"
m="$(scan_monitor_tree "$TMP")"; u="$(scan_urls "$TMP")"
if [[ "$m" == *x.env.example* && "$m" == *gate.sh* && "$u" == *docs/runbook.md* && "$u" != *inventory/* ]]; then
  pass "R4 guard self-test: planted retired host is flagged; dated inventory record allowlisted"
else fail "R4 guard self-test: monitor='${m}' url='${u}'"; fi

echo "---- $PASS passed, $FAILN failed ----"
[[ "$FAILN" -eq 0 ]]
