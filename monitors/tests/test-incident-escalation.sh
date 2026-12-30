#!/usr/bin/env bash
# dd66c01a (t4278u/t4279u): incident escalation + monitor-misconfig class.
#  * A name-resolution failure is class monitor-misconfig: ONE mail per
#    episode, never opens or holds the service incident.
#  * A held incident escalates when the failure reason changes, or once it is
#    30 min old, at most hourly; otherwise one FAIL + one RECOVERED.
# Real scripts, stubbed clock/network/mail; no external services, no real mail.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MON="$(cd "$HERE/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }
check() { local d="$1"; shift; if "$@"; then pass "$d"; else fail "$d"; echo "   got: $*"; fi; }

# ---------------------------------------------------------------- gate unit
gate() { # runs a snippet with the gate sourced; STATE_DIR=$G
  STATE_DIR="$G" bash -c 'log(){ echo "LOG $*" >&2; }; source "$1"; shift; eval "$*"' _ "$MON/incident-gate.sh" "$@"
}
G="$TMP/gate"; mkdir -p "$G"
v() { gate "NOW=$1; incident_fail website $2 \"$3\""; }

check "U1 reason signatures: dns/connect/timeout/http/marker" test \
  "$(gate 'for t in "curl: (6) Could not resolve host" "curl rc=7." "curl: (28) timed out" "returned status 503 (want 2xx/3xx)." "returned HTTP 502." "returned HTTP 200 but the body lacks marker x"; do incident_reason_sig "$t"; done' | tr '\n' ' ')" \
  = "dns connect timeout http-503 http-502 marker "

r1="$(v 1000000 http-website 'curl: (7) Failed to connect')"
r2="$(v 1000300 http-website 'curl: (7) Failed to connect')"
r3="$(v 1000300 content-website_ready 'Content check failed: curl rc=7: x')"
check "U2 first FAIL sends; same reason (any sibling) inside 30 min holds" test "$r1|$r2|$r3" = "send|hold|hold"

r4="$(v 1000600 http-website 'HTTP check returned status 503 (want 2xx/3xx).')"
check "U3 masked case: new reason (connect -> http-503) escalates at once" test "${r4%% *}" = escalate
check "U3b escalation note names the new reason and the earlier one" \
  grep -q 'still failing, new reason: http-503 .*earlier reasons: connect' <<<"$r4"

r5="$(v 1000900 http-website 'curl: (28) Operation timed out')"
check "U4 another new reason inside the hour is held (rate limit)" test "$r5" = hold
r6="$(v 1004200 http-website 'curl: (28) Operation timed out')"
check "U4b ...and escalates once the hour is up (never swallowed)" grep -q '^escalate still failing, new reason: timeout' <<<"$r6"
r7="$(v 1004500 http-website 'curl: (28) Operation timed out')"
check "U4c known reasons stay quiet after the escalation" test "$r7" = hold

G="$TMP/gate2"; mkdir -p "$G"
t1="$(v 2000000 http-aishl 'returned status 503')"
t2="$(v 2001700 http-aishl 'returned status 503')"
t3="$(v 2001800 http-aishl 'returned status 503')"
t4="$(v 2002400 http-aishl 'returned status 503')"
t5="$(v 2005400 http-aishl 'returned status 503')"
check "U5 same reason: hold until 30 min, then ONE escalation, then hourly" test \
  "$t1|$t2|${t3%% *}|$t4|${t5%% *}" = "send|hold|escalate|hold|escalate"
check "U5b time escalation says how long it has been failing" grep -q 'still failing after 30m, reason: http-503' <<<"$t3"

# Recovery: one RECOVERED; the next outage starts with fresh reasons.
G="$TMP/gate3"; mkdir -p "$G"
v 3000000 http-x 'returned status 503' >/dev/null
g1="$(gate 'NOW=3000100; incident_green website http-x')"
g2="$(gate 'NOW=3000400; incident_green website http-x')"
g3="$(gate 'NOW=3000700; incident_green website http-x')"
n1="$(v 3010000 http-x 'returned status 503')"
check "U6 one RECOVERED after 5 min green; next outage is a new FAIL (send)" test "$g1|$g2|$g3|$n1" = "hold|recover|none|send"

# monitor-misconfig episode: confirm window, once, clear, new episode.
G="$TMP/gate4"; mkdir -p "$G"
m() { gate "NOW=$1; monitor_misconfig content-website_ready"; }
check "U7 misconfig: silent inside confirm window, one send, then never again" test \
  "$(m 4000000)|$(m 4000060)|$(m 4000120)|$(m 4000300)|$(m 4090000)" = "hold|hold|send|hold|hold"
gate 'NOW=4090100; monitor_misconfig_clear content-website_ready' 2>"$TMP/clear.log"
check "U7b clearing logs the closed episode" grep -q 'MISCONFIG-CLEARED check=content-website_ready' "$TMP/clear.log"
check "U7c a new episode after clearing mails once more" test "$(m 4100000)|$(m 4100300)" = "hold|send"

cat > "$TMP/resolve-fail" <<'EOF'
#!/usr/bin/env bash
exit 2
EOF
cat > "$TMP/resolve-ok" <<'EOF'
#!/usr/bin/env bash
echo "127.0.0.1 STREAM $2"
EOF
chmod +x "$TMP/resolve-"*
prf() { MONITOR_RESOLVE_CMD="$1" gate "probe_resolution_failure $2 '$3' && echo yes || echo no"; }
check "U8 resolution classifier: rc6 yes; rc7 unresolvable yes; rc7 resolvable/IP no; rc28/22 no" test \
  "$(prf "$TMP/resolve-ok" 6 https://retired.invalid/x)|$(prf "$TMP/resolve-fail" 7 https://gone.invalid/)|$(prf "$TMP/resolve-ok" 7 https://datatalks.club/health/ready)|$(prf "$TMP/resolve-fail" 7 http://127.0.0.1:9/)|$(prf "$TMP/resolve-fail" 28 https://x.invalid/)|$(prf "$TMP/resolve-fail" 22 https://x.invalid/)" \
  = "yes|yes|no|no|no|no"

# ------------------------------------------------- coolify-healthcheck e2e
B="$TMP/bin"; mkdir -p "$B"
cat > "$B/docker" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$B/date" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == '+%s' ]]; then echo "$STUB_NOW"; else /bin/date "$@"; fi
EOF
cat > "$B/datamailer" <<'EOF'
#!/usr/bin/env bash
to=""; subject=""; prev=""
for arg in "$@"; do
  case "$prev" in --to) to="$arg";; --subject) subject="$arg";; esac
  prev="$arg"
done
printf 'RELAY_TO: %s\nRELAY_SUBJECT: %s\n' "$to" "$subject" >> "$STUB_MAIL"
cat >> "$STUB_MAIL"; printf '\n---\n' >> "$STUB_MAIL"
EOF
cat > "$B/msmtp" <<'EOF'
#!/usr/bin/env bash
echo 'unexpected direct SMTP' >&2; exit 99
EOF
cp "$B/msmtp" "$B/sendmail"
# curl stub. Per-host behaviour from STUB_<KEY> where KEY is web|ready:
#   ok | dns | refused | 503
cat > "$B/curl" <<'EOF'
#!/usr/bin/env bash
out=''; url=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2;;
    -w|--connect-timeout|--max-time) shift 2;;
    -*) shift;;
    *) url="$1"; shift;;
  esac
done
case "$url" in
  https://mcp.test/*) mode="${STUB_MCP:-discovery}" ;;
  https://ready.test/*) mode="${STUB_READY:-ok}" ;;
  https://web.test/*) mode="${STUB_WEB:-ok}" ;;
  *) mode=ok ;;
esac
case "$mode" in
  dns) echo "curl: (6) Could not resolve host: ${url#https://}" >&2; printf '000'; exit 6 ;;
  refused) echo "curl: (7) Failed to connect to host port 443: Connection refused" >&2; printf '000'; exit 7 ;;
  503) [[ -n "$out" ]] && printf 'unavailable' > "$out"; printf '503'; exit 0 ;;
  discovery) printf '{"resource_name": "DataOps MCP"}' > "$out"; printf '200'; exit 0 ;;
  dataops) printf '{"status": "ok"}' > "$out"; printf '200'; exit 0 ;;
  *) [[ -n "$out" ]] && printf '{"status":"ready"}' > "$out"; printf '200'; exit 0 ;;
esac
EOF
chmod +x "$B/"*

hc() { # dir now ready-mode web-mode
  local d="$1"; mkdir -p "$d"; touch "$d/mail"
  COOLIFY_HEALTHCHECK_ENV_FILE=/nonexistent STATE_DIR="$d" LOCK_FILE="$d/lock" \
    SKIP_PG_SHARED=1 SKIP_PG_RELAY=1 SKIP_BACKUP_CHECKS=1 SKIP_DISK_CHECK=1 \
    CHECK_AISL_Q=0 CHECK_CMP_CALLBACKS=0 LATENCY_PROBES='' LATENCY_PUSH_ENABLED=0 \
    ALERT_TO=dev@invalid.test ALERT_REPEAT_MIN=60 SKIP_PUBLIC_HTTP_CHECKS=0 \
    DATAMAILER_BIN="$B/datamailer" RELAY_MONITOR_CONFIG="$TMP/relay.toml" \
    MONITOR_RESOLVE_CMD="$TMP/resolve-ok" \
    APP_URLS='website=https://web.test/' \
    CONTENT_CHECKS='website_ready=https://ready.test/health/ready::"status":"ready"' \
    STUB_NOW="$2" STUB_READY="$3" STUB_WEB="$4" STUB_MAIL="$d/mail" \
    PATH="$B:/usr/bin:/bin" bash "$MON/coolify-healthcheck.sh" >> "$d/log" 2>&1 || true
}
subj() { grep -c "^RELAY_SUBJECT: .*$2" "$1/mail" || true; }
mails() { grep -c '^RELAY_SUBJECT:' "$1/mail" || true; }

# H1: the 2026-12-07 shape. Readiness probe on a retired (unresolvable) name
# from 23:00Z; website itself healthy. No incident, one misconfig mail.
D="$TMP/h1"
hc "$D" 1000000 dns ok
hc "$D" 1000300 dns ok
for i in $(seq 1 12); do hc "$D" $(( 1000300 + i * 3600 )) dns ok; done
check "H1 DNS failure on a probe: exactly ONE monitor-misconfig mail over 12 h, no FAIL" test \
  "$(subj "$D" 'MONITOR-MISCONFIG (misconfig-content-website_ready)')|$(mails "$D")" = "1|1"
check "H1b ...and it never opened the website service incident" \
  bash -c "! grep -q '^OPEN=1' '$D/svc-website.incident' 2>/dev/null"
check "H1c ...misconfig mail goes to dev only and explains the masking risk" \
  bash -c "grep -q '^RELAY_TO: dev@invalid.test$' '$D/mail' && grep -q 'does not open or hold' '$D/mail'"

# H2: real outage while the retired probe is still red: the 503 pages now.
hc "$D" 1050000 dns 503
check "H2 real 503 during a DNS-misconfigured probe pages a FAIL immediately (not masked)" test \
  "$(subj "$D" 'FAIL (http-website)')" = 1
hc "$D" 1050300 dns ok
hc "$D" 1050600 dns ok
check "H2b ...and one RECOVERED follows after 5 min green" test "$(subj "$D" 'RECOVERED (svc-website)')" = 1

# H3: masked-incident case on one check: incident open on reason A
# (connection refused), then reason B (HTTP 503) -> ESCALATION, once.
D="$TMP/h3"
hc "$D" 2000000 ok refused
hc "$D" 2000300 ok refused
hc "$D" 2000600 ok 503
hc "$D" 2000900 ok 503
check "H3 reason A (connect) then B (http-503): one FAIL + one ESCALATION, no duplicates" test \
  "$(subj "$D" ' FAIL (http-website)')|$(subj "$D" 'ESCALATION still failing (http-website)')|$(mails "$D")" = "1|1|2"
check "H3b escalation body says 'still failing, new reason: http-503'" grep -q 'still failing, new reason: http-503' "$D/mail"
hc "$D" 2001200 ok ok
hc "$D" 2001500 ok ok
check "H3c one RECOVERED closes it (FAIL+ESCALATION+RECOVERED = 3 mails)" test \
  "$(subj "$D" 'RECOVERED (svc-website)')|$(mails "$D")" = "1|3"

# H4: a real outage on a resolving host is never treated as misconfig.
D="$TMP/h4"
hc "$D" 3000000 refused ok
check "H4 rc7 on a resolving host is a real FAIL, not misconfig" test \
  "$(subj "$D" 'FAIL (content-website_ready)')|$(subj "$D" MONITOR-MISCONFIG)" = "1|0"

# H5: a probe that turns DNS-broken mid-incident leaves the incident (it can
# no longer hold it open) and the incident recovers on the other checks.
D="$TMP/h5"
hc "$D" 4000000 503 ok
hc "$D" 4000300 dns ok
hc "$D" 4000600 dns ok
check "H5 DNS-broken probe drops out of the incident: one FAIL, one misconfig, one RECOVERED" test \
  "$(subj "$D" 'FAIL (content-website_ready)')|$(subj "$D" MONITOR-MISCONFIG)|$(subj "$D" 'RECOVERED (svc-website)')" = "1|1|1"

# ------------------------------------------------------ contabo-deadman e2e
cat > "$B/msmtp" <<'EOF'
#!/usr/bin/env bash
subj="$(sed -n 's/^Subject: //p' | head -1)"
while [[ $# -gt 0 && "$1" != -- ]]; do shift; done; shift
for to in "$@"; do printf 'RELAY_SUBJECT: %s\nRELAY_TO: %s\n---\n' "$subj" "$to" >> "$STUB_MAIL"; done
EOF
# ssh stub: the node is reachable with a fresh completed run (an empty
# DEADMAN_HOSTS would fall back to the real default hosts).
cat > "$B/ssh" <<'EOF2'
#!/usr/bin/env bash
echo "$(/bin/date -u -d '60 seconds ago' '+%Y-%m-%dT%H:%M:%SZ') ALL_OK"
EOF2
chmod +x "$B/msmtp" "$B/ssh"
dm() { # dir now ready-mode [urls] [mcp-mode]
  local d="$1"; mkdir -p "$d"; touch "$d/mail"
  HOME="$d/home" CONTABO_DEADMAN_ENV_FILE=/nonexistent STATE_DIR="$d" LOCK_FILE="$d/lock" LOG_FILE="$d/cron.log" \
    DEADMAN_HOSTS=stubnode DEADMAN_MAX_LOG_AGE_SEC=999999999 LATENCY_PROBES='' LATENCY_PUSH_ENABLED=0 \
    ALERT_TO=dev@invalid.test ALERT_OPS_TO=dev@invalid.test LATENCY_ALERT_TO=dev@invalid.test \
    DEADMAN_URLS="${4:-website_ready=https://ready.test/health/ready::\"status\":\"ready\"}" \
    MONITOR_RESOLVE_CMD="$TMP/resolve-ok" DIGEST_SCRIPT=/nonexistent \
    STUB_NOW="$2" STUB_READY="$3" STUB_MCP="${5:-discovery}" STUB_MAIL="$d/mail" \
    PATH="$B:/usr/bin:/bin" bash "$MON/contabo-deadman.sh" >> "$d/log" 2>&1 || true
}
D="$TMP/d1"
for i in 0 1 2 3 4 5; do dm "$D" $(( 5000000 + i * 60 )) dns; done
for h in $(seq 1 10); do dm "$D" $(( 5000000 + h * 3600 )) dns; done
check "D1 deadman: 10 h of DNS failure on ext-website_ready = ONE misconfig mail, no FAIL" test \
  "$(subj "$D" 'MONITOR-MISCONFIG (misconfig-ext-website_ready)')|$(subj "$D" ' FAIL ')|$(mails "$D")" = "1|0|1"
check "D1b ...and no website incident opened" bash -c "! grep -q '^OPEN=1' '$D/svc-website.incident' 2>/dev/null"

D="$TMP/d2"
dm "$D" 6000000 503; dm "$D" 6000060 503; dm "$D" 6000120 503; dm "$D" 6000180 503
check "D2 deadman: non-200 for 2 min pages ONE FAIL (fe5a0b4b AC4 rule intact)" test \
  "$(subj "$D" 'FAIL (ext-website_ready)')|$(mails "$D")" = "1|1"
dm "$D" 6000240 refused
check "D2b deadman: reason change (http-503 -> connect) escalates once" test \
  "$(subj "$D" 'ESCALATION still failing (ext-website_ready)')" = 1
for t in 6000300 6000600 6000660; do dm "$D" "$t" ok; done
check "D2c deadman: one RECOVERED (FAIL+ESCALATION+RECOVERED)" test \
  "$(subj "$D" 'RECOVERED (svc-website)')|$(mails "$D")" = "1|3"

D="$TMP/dataops"
dataops_urls='dataops_health=https://ready.test/api/health::"status":"ok" dataops_mcp_discovery=https://mcp.test/.well-known/oauth-protected-resource/mcp::"resource_name":"dataopsmcp"'
dm "$D" 7000000 503 "$dataops_urls" 503
dm "$D" 7000060 503 "$dataops_urls" 503
check "DataOps waits for the 120-second threshold" test "$(mails "$D")" = 0
dm "$D" 7000120 503 "$dataops_urls" 503
check "API and MCP failures share one outage notification to the ops route" test \
  "$(subj "$D" '\[OUTAGE\].*FAIL (ext-dataops_health)')|$(mails "$D")|$(grep -c '^RELAY_TO: dev@invalid.test$' "$D/mail")" = "1|1|1"
dm "$D" 7000180 dataops "$dataops_urls" 503
dm "$D" 7000480 dataops "$dataops_urls" 503
check "DataOps stays open while discovery is failing" test "$(mails "$D")" = 1
dm "$D" 7000540 dataops "$dataops_urls" discovery
dm "$D" 7000840 dataops "$dataops_urls" discovery
dm "$D" 7000900 dataops "$dataops_urls" discovery
check "DataOps sends one recovery once API and discovery have both been green for 5 minutes" test \
  "$(subj "$D" 'RECOVERED (svc-dataops_health)')|$(mails "$D")" = "1|2"

echo "---- $PASS passed, $FAILN failed ----"
[[ "$FAILN" -eq 0 ]]
