#!/usr/bin/env bash
# Website production worker watch (a58be1a5, 2026-12-14).
# Out-of-process Docker check for the singleton
# coolify.resourceName=website-production-worker on contabo-a.
# Mock target health transitions with stub docker; verify the actual enabled
# independent monitor (coolify-healthcheck.sh) with sanitized evidence.
# No outage drills on the production worker, no attendee sends.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO/monitors/coolify-healthcheck.sh"

PASS=0
FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }

if ! bash -n "$SCRIPT"; then fail "syntax bash -n"; echo "---- $PASS passed, $FAILN failed ----"; exit 1; fi
pass "syntax bash -n"

grep -qF 'check_website_worker' "$SCRIPT" || { fail "check_website_worker missing"; echo "---- $PASS passed, $FAILN failed ----"; exit 1; }
pass "check_website_worker present"
grep -qF 'CHECK_WEBSITE_WORKER' "$SCRIPT" || { fail "CHECK_WEBSITE_WORKER knob missing"; }
grep -qF 'website-worker' "$SCRIPT" || { fail "website-worker check name missing"; }
# Alert-only: no mutating docker calls outside comments.
if sed -n '/^check_website_worker()/,/^}/p' "$SCRIPT" | grep -vE '^\s*#' | grep -Eq 'docker (start|restart|rm) |docker exec'; then
  fail "alert-only violated (restart/start found in check_website_worker)"
else
  pass "alert-only (no docker start/restart/rm/exec)"
fi
grep -qF 'valid_checks["website-worker"]=1' "$SCRIPT" || { fail "prune valid_checks missing website-worker"; }
pass "prune keeps website-worker state"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/wbin"
cat > "$TMP/wbin/docker" <<'EOF'
#!/usr/bin/env bash
# Stub docker for website-worker transitions. Read-only: ps + inspect only.
set -uo pipefail
mode="${STUB_WW_MODE:-healthy}"
if [[ "${1:-}" == "start" || "${1:-}" == "restart" || "${1:-}" == "rm" ]]; then
  echo "stub docker: mutating call forbidden in alert-only check: $*" >&2
  exit 99
fi
if [[ "${1:-}" == "exec" ]]; then
  echo "stub docker: exec forbidden in alert-only check: $*" >&2
  exit 99
fi
if [[ "${1:-}" == "ps" ]]; then
  if [[ "$mode" == "absent" ]]; then exit 0; fi
  if [[ "$mode" == "multi" ]]; then printf 'deadbeef0001\ndeadbeef0002\n'; exit 0; fi
  echo "a30f8b65e997"
  exit 0
fi
if [[ "${1:-}" == "inspect" ]]; then
  cid="${@: -1}"
  cname="worker-k7iwuoavkuajhiyhrvpgovr2"
  [[ "$mode" == "multi" && "$cid" == "deadbeef0001" ]] && cname="worker-old-stopped"
  status="running"; health="healthy"; failing="0"
  started="2026-12-14T12:17:53Z"
  case "$mode" in
    healthy) ;;
    unhealthy) health="unhealthy"; failing="5"; started="2026-12-14T10:36:00Z" ;;
    stopped) status="exited"; health="none"; started="2026-12-14T10:36:00Z" ;;
    starting-fresh) health="starting"; started="$(date -u '+%Y-%m-%dT%H:%M:%SZ')" ;;
    starting-stale) health="starting"; started="2026-12-14T10:36:00Z" ;;
    heartbeat-fresh|heartbeat-stale|no-health) health="none" ;;
    multi)
      if [[ "$cid" == "deadbeef0001" ]]; then status="exited"; health="none"; started="2026-12-14T10:36:00Z"
      else status="running"; health="healthy"; started="2026-12-14T12:17:53Z"; fi
      ;;
  esac
  echo inspect >> "$TRACE"
  [[ "$*" == *".State.Pid"* && "$*" == *".State.Status"* && "$*" == *".Config.Image"* ]] || exit 99
  echo "/${cname}|${status}|${health}|${failing}|${started}|ghcr.io/datatalksclub/website:20261214-test|99999999"
  exit 0
fi
echo "stub docker: unsupported: $*" >&2; exit 99
EOF
cat > "$TMP/wbin/stat" <<'STUB'
#!/usr/bin/env bash
if [[ "${*: -1}" == /proc/99999999/root/tmp/jobs-worker.heartbeat ]]; then
  case "$STUB_WW_MODE" in
    heartbeat-fresh) date +%s ;;
    heartbeat-stale) echo "$(($(date +%s) - 120))" ;;
    *) exit 1 ;;
  esac
else
  exec /usr/bin/stat "$@"
fi
STUB
chmod +x "$TMP/wbin/stat"
cat > "$TMP/wbin/curl" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"--unix-socket"* ]]; then
  echo api >> "$TRACE"
  [[ "$*" == *"http://localhost/v1.44/containers/a30f8b65e997/json" ]] || exit 99
  case "${API_MODE:-}" in
    valid) echo '{"Name":"/mock","State":{"Status":"running","Health":{"Status":"unhealthy","FailingStreak":4},"Pid":1,"StartedAt":"2026-12-14T10:36:00Z"},"Config":{"Image":"test","Env":["SECRET=no-output"]}}' ;;
    malformed) echo '{"State":{"Status":"running"}}' ;;
    *) exit 28 ;;
  esac
  exit 0
fi
echo "200"; exit 0
EOF
cat > "$TMP/wbin/msmtp" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${HC_MAIL_LOG:-}" ]]; then printf 'MSMTP %s\n' "$*" >> "$HC_MAIL_ARGS"; cat >> "$HC_MAIL_LOG"; exit 0; fi
cat >/dev/null; exit 0
EOF
cp "$TMP/wbin/msmtp" "$TMP/wbin/sendmail"
cat > "$TMP/wbin/datamailer" <<'EOF'
#!/usr/bin/env bash
printf 'ARGS: %s\n' "$*" >> "${HC_RELAY_ARGS:-/dev/null}"
cat >> "${HC_RELAY_BODY:-/dev/null}"
exit 0
EOF
chmod +x "$TMP/wbin/docker" "$TMP/wbin/curl" "$TMP/wbin/msmtp" "$TMP/wbin/sendmail" "$TMP/wbin/datamailer"

# run_ww <mode> <check:0|1> <grace> <statedir> : runs script, preserves rc in $WW_RC, output in $WW_OUT
WW_RC=0
WW_OUT=""
run_ww() {
  local mode="$1" check="${2:-1}" grace="${3:-180}" statedir="$4"
  mkdir -p "$statedir"
  : > "$TMP/mail"; : > "$TMP/mail-args"; : > "$TMP/relay-args"; : > "$TMP/relay-body"
  printf '%s\n' 'SKIP_PG_SHARED=1' 'SKIP_PG_RELAY=1' 'SKIP_DISK_CHECK=1' 'SKIP_BACKUP_CHECKS=1' 'SKIP_CREATED_CHECK=1' 'ALERT_TO=test@example.invalid.test' > "$TMP/env-ww"
  set +e
  : > "$TMP/trace"
  WW_OUT="$(TRACE="$TMP/trace" DOCKER_CONTEXT="" DOCKER_HOST="" STUB_WW_MODE="$mode" \
  COOLIFY_HEALTHCHECK_ENV_FILE="$TMP/env-ww" \
  STATE_DIR="$statedir" \
  LOCK_FILE="$TMP/wlock-$RANDOM" \
  APP_URLS="" CONTENT_CHECKS="" LATENCY_PROBES="" LATENCY_PUSH_ENABLED=0 \
  CHECK_WEBSITE_WORKER="$check" WEBSITE_WORKER_START_GRACE_SEC="$grace" \
  HC_MAIL_LOG="$TMP/mail" HC_MAIL_ARGS="$TMP/mail-args" \
  HC_RELAY_ARGS="$TMP/relay-args" HC_RELAY_BODY="$TMP/relay-body" \
  DATAMAILER_BIN="$TMP/wbin/datamailer" RELAY_MONITOR_CONFIG="$TMP/relay.toml" \
  PATH="$TMP/wbin:/usr/bin:/bin" \
  bash "$SCRIPT" 2>&1)"
  WW_RC=$?
  set -e
}

mkstate() { mktemp -d -p "$TMP"; }

# W1: healthy running worker -> ALL_OK
s="$(mkstate)"; run_ww healthy 1 180 "$s"
if [[ $WW_RC -eq 0 && "$WW_OUT" == *'OK check=website-worker'* && "$WW_OUT" == *'ALL_OK'* ]]; then pass "W1 healthy worker green"; else fail "W1 healthy (rc=$WW_RC) -- $WW_OUT"; fi

if [[ "$(cat "$TMP/trace")" == inspect ]]; then pass "single inspect"; else fail "inspect count"; fi
s="$(mkstate)"; WEBSITE_WORKER_LOCAL_API=1 API_MODE=valid run_ww healthy 1 180 "$s"
if [[ $WW_RC -ne 0 && "$WW_OUT" == *health=unhealthy* && "$WW_OUT" != *SECRET* && "$(cat "$TMP/trace")" == api ]] && ! grep -q SECRET "$TMP/relay-body"; then
  pass "API unhealthy wins without leaking metadata"
else fail "API unhealthy"; fi
for mode in malformed timeout; do
  s="$(mkstate)"; WEBSITE_WORKER_LOCAL_API=1 API_MODE="$mode" run_ww healthy 1 180 "$s"
  if [[ $WW_RC -eq 0 && "$(cat "$TMP/trace")" == $'api\ninspect' ]]; then pass "$mode fallback"; else fail "$mode fallback"; fi
done

# W2: unhealthy (stale heartbeat, 12:36-13:17 CET shape) -> FAIL pages dev@
s="$(mkstate)"; run_ww unhealthy 1 180 "$s"
if [[ $WW_RC -ne 0 && "$WW_OUT" == *'FAIL check=website-worker'* && "$WW_OUT" == *'health=unhealthy'* ]]; then pass "W2 unhealthy FAILs with health detail"; else fail "W2 unhealthy (rc=$WW_RC) -- $WW_OUT"; fi
if grep -q 'Website production worker not healthy' "$TMP/relay-body" && grep -q 'health=unhealthy' "$TMP/relay-body"; then pass "W2b alert body sanitized with status detail"; else fail "W2b alert body -- $(cat "$TMP/relay-body")"; fi
if grep -qiE 'MOD_API_TOKEN|PGPASSWORD|SECRET|TOKEN=' "$TMP/relay-body"; then fail "W2c alert leaks secrets"; else pass "W2c alert carries no secrets"; fi

# W3: stopped/exited -> FAIL
s="$(mkstate)"; run_ww stopped 1 180 "$s"
if [[ $WW_RC -ne 0 && "$WW_OUT" == *'FAIL check=website-worker'* && "$WW_OUT" == *'status=exited'* ]]; then pass "W3 stopped worker FAILs"; else fail "W3 stopped (rc=$WW_RC) -- $WW_OUT"; fi

# W4: absent (no container) -> FAIL
s="$(mkstate)"; run_ww absent 1 180 "$s"
if [[ $WW_RC -ne 0 && "$WW_OUT" == *'FAIL check=website-worker: absent'* ]]; then pass "W4 absent worker FAILs"; else fail "W4 absent (rc=$WW_RC) -- $WW_OUT"; fi

# W5: starting within grace -> OK (fresh recreate, no page)
s="$(mkstate)"; run_ww starting-fresh 1 180 "$s"
if [[ $WW_RC -eq 0 && "$WW_OUT" == *'OK check=website-worker'* ]]; then pass "W5 starting within grace green"; else fail "W5 starting-fresh (rc=$WW_RC) -- $WW_OUT"; fi

# W6: starting beyond grace -> FAIL (stuck starting)
s="$(mkstate)"; run_ww starting-stale 1 180 "$s"
if [[ $WW_RC -ne 0 && "$WW_OUT" == *'FAIL check=website-worker'* ]]; then pass "W6 stuck starting FAILs"; else fail "W6 starting-stale (rc=$WW_RC) -- $WW_OUT"; fi

# W7: running without healthcheck -> FAIL (misconfig, fail-closed)
s="$(mkstate)"; run_ww no-health 1 180 "$s"
if [[ $WW_RC -ne 0 && "$WW_OUT" == *'FAIL check=website-worker'* ]]; then pass "W7 missing healthcheck FAILs closed"; else fail "W7 no-health (rc=$WW_RC) -- $WW_OUT"; fi

s="$(mkstate)"; run_ww heartbeat-fresh 1 180 "$s"
if [[ $WW_RC -eq 0 && "$WW_OUT" == *'OK check=website-worker'* ]]; then pass "fresh external heartbeat"; else fail "fresh heartbeat $WW_OUT"; fi
s="$(mkstate)"; run_ww heartbeat-stale 1 180 "$s"
if [[ $WW_RC -ne 0 && "$WW_OUT" == *'FAIL check=website-worker'* ]]; then pass "stale external heartbeat"; else fail "stale heartbeat $WW_OUT"; fi

# W8: deploy overlap (one stopped + one healthy) -> OK
s="$(mkstate)"; run_ww multi 1 180 "$s"
if [[ $WW_RC -eq 0 && "$WW_OUT" == *'OK check=website-worker'* ]]; then pass "W8 overlap with one healthy green"; else fail "W8 multi (rc=$WW_RC) -- $WW_OUT"; fi

# W9: disabled check SKIPs even when absent (contabo-b never pages)
s="$(mkstate)"; run_ww absent 0 180 "$s"
if [[ $WW_RC -eq 0 && "$WW_OUT" == *'SKIP check=website-worker'* && "$WW_OUT" == *'ALL_OK'* ]]; then pass "W9 disabled SKIPs on non-worker host"; else fail "W9 disabled (rc=$WW_RC) -- $WW_OUT"; fi

# W10: dedupe — second FAIL in the same incident HOLDs (one FAIL mail per incident)
s10="$(mkstate)"; run_ww unhealthy 1 180 "$s10"
rc1=$WW_RC; body1="$(cat "$TMP/relay-body")"
run_ww unhealthy 1 180 "$s10"
rc2=$WW_RC; out2="$WW_OUT"
if [[ $rc1 -ne 0 && $rc2 -ne 0 && -n "$body1" && ! -s "$TMP/relay-body" && "$out2" == *'HOLD check=website-worker'* ]]; then
  pass "W10 second FAIL HOLDs (deduplicated ops alert)"
else
  fail "W10 dedupe (rc=$rc1/$rc2) -- $out2 / relay-bytes=$(wc -c <"$TMP/relay-body")"
fi

# W11: recovery — green after incident sends one RECOVERED for the website service
svcfile="$s10/svc-website.incident"
if [[ -f "$svcfile" ]]; then python3 - "$svcfile" <<'PY'
import sys, time
p = sys.argv[1]
s = open(p).read()
now = int(time.time())
s = s.replace('GREEN_SINCE=0', f'GREEN_SINCE={now-400}')
open(p, 'w').write(s)
PY
fi
run_ww healthy 1 180 "$s10"
if [[ $WW_RC -eq 0 && "$WW_OUT" == *'OK check=website-worker'* && "$WW_OUT" == *'RECOVERED'* ]] && grep -q 'RECOVERED' "$TMP/relay-args"; then
  pass "W11 recovery sends one website RECOVERED"
else
  fail "W11 recovery (rc=$WW_RC) -- $WW_OUT"
fi

echo "---- $PASS passed, $FAILN failed ----"
[[ "$FAILN" -eq 0 ]]
