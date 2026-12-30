#!/usr/bin/env bash
# Dapier: the checks on its host, and the dead-man's copy to the on-call inbox.
# Real scripts. Docker, ssh, curl, mail and the inbox command are stubs.
set -euo pipefail
MON="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; echo "$OUT" | tail -20; }
has() { [[ "$OUT" == *"$1"* ]]; }
mails() { grep -c '^Subject:' "$TMP/mail" || true; }
mkdir -p "$TMP/bin" "$TMP/inbox"

cat > "$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
# DOWN=<service> stopped, GONE=<service> absent, SICK=<service> unhealthy.
[[ "${DOCKER_BROKEN:-}" != 1 ]] || exit 1
case "$1" in
  ps) [[ "$*" == *com.docker.compose.project=dapier* ]] || exit 99
      s="$*"; s="${s#*compose.service=}"; s="${s%% *}"; [[ "$s" == "${GONE:-}" ]] || echo "id-$s" ;;
  inspect) s="${*: -1}"; s="${s#id-}"
      if [[ "$s" == "${DOWN:-}" ]]; then echo 'exited|none'; elif [[ "$s" == "${SICK:-}" ]]; then echo 'running|unhealthy'; else echo 'running|healthy'; fi ;;
  exec) [[ "$*" == "exec id-dapier-alarms python -m src.dapier.postgres.alarms --once" ]] || exit 99
      printf '%b\n' "${ALARMS:-no alarms}"; exit "${ALARMS_RC:-0}" ;;
  *) echo "mutating docker call: $*" >> "$FORBIDDEN"; exit 99 ;;
esac
EOF
cat > "$TMP/bin/msmtp" <<'EOF'
#!/usr/bin/env bash
cat >> "$MAIL"; echo >> "$MAIL"; exit "${MAIL_RC:-0}"
EOF
cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do case "$1" in -o) out="$2"; shift 2;; *) url="$1"; shift;; esac; done
if [[ "$url" == *"${HTTP_DOWN:-nothing}"* ]]; then echo 503; else printf '{"ok": true, "service": "dapier"}' > "$out"; echo 200; fi
EOF
cat > "$TMP/bin/ssh" <<'EOF'
#!/usr/bin/env bash
[[ "${SSH_DOWN:-}" != 1 ]] || exit 255
now="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
if [[ "$*" == *DAPIER_STATUS* ]]; then
  [[ "${HOST_STATUS:-OK}" == none ]] || echo "${HOST_AT:-$now} DAPIER_STATUS ${HOST_STATUS:-OK}"
else echo "$now ALL_OK"; fi
EOF
cat > "$TMP/bin/inbox" <<'EOF'
#!/usr/bin/env bash
[[ "$SENDER/$OPS_INBOX_QUEUE_ONLY" == contabo-deadman/1 ]] || exit 1
[[ "${INBOX_RC:-2}" == [02] ]] || exit "$INBOX_RC"
cat >> "$INBOX"; exit "${INBOX_RC:-2}"
EOF
chmod +x "$TMP"/bin/*
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/datamailer"; chmod +x "$TMP/bin/datamailer"
export MAIL="$TMP/mail" INBOX="$TMP/inbox/text" FORBIDDEN="$TMP/forbidden"
: > "$MAIL"; : > "$INBOX"; : > "$FORBIDDEN"
printf '%s\n' SKIP_PG_SHARED=1 SKIP_PG_RELAY=1 SKIP_DISK_CHECK=1 SKIP_BACKUP_CHECKS=1 SKIP_CREATED_CHECK=1 \
  ALERT_TO=dev@example.invalid CHECK_DAPIER=1 "DAPIER_CERTIFICATES='$TMP/certs/*/aws.crt'" > "$TMP/env"

host() { # host <state> [VAR=value ...]
  local state="$TMP/$1"; shift; mkdir -p "$state"
  OUT="$(env "$@" COOLIFY_HEALTHCHECK_ENV_FILE="$TMP/env" STATE_DIR="$state" LOCK_FILE="$state.lock" \
    APP_URLS="" CONTENT_CHECKS="" LATENCY_PROBES="" LATENCY_PUSH_ENABLED=0 DATAMAILER_BIN="$TMP/bin/datamailer" \
    PATH="$TMP/bin:/usr/bin:/bin" bash "$MON/coolify-healthcheck.sh" 2>&1)" && RC=0 || RC=$?
}
later() { local f; for f in "$TMP/$1"/*.first-fail; do [[ ! -f "$f" ]] || echo 1000 > "$f"; done; }

certificate() { # certificate <service> <days>
  mkdir -p "$TMP/certs/$1"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days "$2" -subj /CN=x -keyout /dev/null -out "$TMP/certs/$1/aws.crt" 2>/dev/null
}
certificate api 90; certificate worker 46

host a
if [[ $RC == 0 ]] && has 'OK check=dapier-services' && has 'OK check=dapier-events' && has 'OK check=dapier-certificates' && has 'DAPIER_STATUS OK' && has ALL_OK; then pass "H1 all green"; else fail H1; fi

host b DOWN=dapier-worker
if [[ $RC == 0 ]] && has 'WARN check=dapier-services' && has 'DAPIER_STATUS OK' && [[ "$(mails)" == 0 ]]; then pass "H2 one bad run (a deploy) does not page"; else fail H2; fi
later b; host b DOWN=dapier-worker
if [[ $RC == 1 ]] && has 'dapier-worker (exited' && has 'DAPIER_STATUS dapier-services' && [[ "$(mails)" == 1 ]]; then pass "H3 a lasting stop pages once"; else fail H3; fi
host b DOWN=dapier-worker ALARMS='EventQueue-age: The oldest unfinished message in EventQueue is 31 minutes old.' ALARMS_RC=1
later b
host b DOWN=dapier-worker ALARMS='EventQueue-age: The oldest unfinished message in EventQueue is 36 minutes old.' ALARMS_RC=1
if has 'DAPIER_STATUS dapier-services dapier-alarms' && [[ "$(mails)" == 2 ]] && grep -q ESCALATION "$MAIL"; then pass "H4 a second cause joins the incident and escalates"; else fail H4; fi
host b DOWN=dapier-worker ALARMS='EventQueue-age: The oldest unfinished message in EventQueue is 41 minutes old.' ALARMS_RC=1
if has 'HOLD check=dapier-alarms' && [[ "$(mails)" == 2 ]]; then pass "H5 the changing age is not a new cause"; else fail H5; fi
host b
sed -i 's/^GREEN_SINCE=.*/GREEN_SINCE=1000/' "$TMP/b/svc-dapier.incident"; host b
if has 'DAPIER_STATUS OK' && [[ "$(mails)" == 3 ]] && grep -q RECOVERED "$MAIL"; then pass "H6 one RECOVERED"; else fail H6; fi

: > "$MAIL"
for v in GONE=dapier-jobs SICK=dapier-api DOCKER_BROKEN=1; do
  host "c-$v" "$v"; later "c-$v"; host "c-$v" "$v"
  if has 'DAPIER_STATUS dapier-services'; then pass "H7 $v"; else fail "H7 $v"; fi
done
for v in 2 124 137; do
  host "d-$v" ALARMS_RC=$v ALARMS=x; later "d-$v"; host "d-$v" ALARMS_RC=$v ALARMS=x
  if has 'DAPIER_STATUS dapier-alarms' && ! has 'check=dapier-events'; then pass "H8 alarm check exits with $v"; else fail "H8 $v"; fi
done
host e ALARMS_RC=1 ALARMS=''; later e; host e ALARMS_RC=1 ALARMS='Traceback'
if has 'without a reason'; then pass "H9 a crash is not read as green"; else fail H9; fi

: > "$MAIL"
E='EventQueue-dead-letters: 2 messages in EventQueue failed every attempt.\nfailed-jobs: These clock jobs failed three times: backup.'
host f ALARMS_RC=1 ALARMS="$E"; later f; host f ALARMS_RC=1 ALARMS="$E"
if has 'FAIL check=dapier-events' && has 'DAPIER_STATUS OK' && [[ "$(mails)" == 1 ]]; then pass "H10 dead letters and failed jobs page, apart from the outage"; else fail H10; fi
sed -i 's/^OPEN_SINCE=.*/OPEN_SINCE=1000/' "$TMP/f/svc-dapier-events.incident"; host f ALARMS_RC=1 ALARMS="$E"
if [[ "$(mails)" == 1 ]]; then pass "H11 no hourly repeats for them"; else fail H11; fi
host f ALARMS_RC=1 ALARMS="$E" GONE=dapier-api; later f; host f ALARMS_RC=1 ALARMS="$E" GONE=dapier-api
if [[ "$(mails)" == 2 ]]; then pass "H12 and they do not hide an outage"; else fail H12; fi
if [[ ! -s "$FORBIDDEN" ]]; then pass "H13 no changing docker call"; else fail H13; fi
: > "$MAIL"
certificate worker 29; host g; later g; host g; host g
if has 'within 30 days: worker.' && has 'DAPIER_STATUS OK' && [[ "$(mails)" == 1 && -f "$TMP/g/svc-dapier-certificates.incident" && ! -f "$TMP/g/svc-dapier.incident" ]]; then pass "H15 a certificate near its end pages once, not as an outage"; else fail H15; fi
rm -r "$TMP/certs"; host h; later h; host h
if has 'none found'; then pass "H16 missing certificates are not read as green"; else fail H16; fi
certificate api 90
sed -i 's/CHECK_DAPIER=1/CHECK_DAPIER=0/' "$TMP/env"; host off
if ! has check=dapier && ! has DAPIER_STATUS; then pass "H14 off unless CHECK_DAPIER=1"; else fail H14; fi

# ---- dead-man ----
dm() { # dm <state> [VAR=value ...]
  local state="$TMP/$1"; shift; mkdir -p "$state"; : > "$INBOX"; : > "$MAIL"
  OUT="$(env DEADMAN_DIRECT_CMD="$TMP/bin/inbox -" DEADMAN_DAPIER_HOST=host-b "$@" CONTABO_DEADMAN_ENV_FILE=/nonexistent \
    STATE_DIR="$state" LOCK_FILE="$state.lock" DEADMAN_HOSTS=host-b LATENCY_PROBES="" LATENCY_PUSH_ENABLED=0 DEADMAN_URL_FAILURE_SEC=0 \
    DEADMAN_URLS='other=https://other.test/ dapier_health=https://dapier.test/health::"service":"dapier"' \
    ALERT_TO=dev@example.invalid ALERT_OPS_TO=dev@example.invalid PATH="$TMP/bin:/usr/bin:/bin" bash "$MON/contabo-deadman.sh" 2>&1)" && RC=0 || RC=$?
}
texts() { grep -c '^\[.*contabo-deadman\]' "$INBOX" || true; }

dm g
if [[ $RC == 0 && ! -s "$INBOX" && ! -s "$MAIL" ]] && has 'OK check=dapier-onhost'; then pass "D1 green"; else fail D1; fi
dm g HTTP_DOWN=dapier.test
if grep -q 'OUTAGE.*ext-dapier_health' "$INBOX" && [[ "$(texts)/$(mails)" == 1/1 ]]; then pass "D2 Dapier down: mail and direct copy"; else fail D2; fi
dm g HTTP_DOWN=dapier.test
if [[ "$(texts)/$(mails)" == 0/0 ]]; then pass "D3 one copy per incident"; else fail D3; fi
dm g HTTP_DOWN=.test
if grep -q 'ext-other' "$INBOX"; then pass "D4 while Dapier is down, other pages are copied too"; else fail D4; fi
dm h HTTP_DOWN=other.test
if [[ "$(texts)/$(mails)" == 0/1 ]]; then pass "D5 while Dapier is up, they are not"; else fail D5; fi
dm i SSH_DOWN=1
if grep -q 'node-host-b' "$INBOX" && [[ "$(texts)" == 1 ]] && has 'SKIP check=dapier-onhost'; then pass "D6 Dapier's host unreachable: direct copy, once"; else fail D6; fi
dm j HOST_STATUS='dapier-services dapier-alarms'
if grep -q 'failing: dapier-services dapier-alarms' "$INBOX" && [[ "$(texts)/$(mails)" == 1/0 ]]; then pass "D7 the host's finding goes direct, without a second mail"; else fail D7; fi
dm j HOST_STATUS='dapier-services dapier-alarms'
if [[ "$(texts)" == 0 ]]; then pass "D8 once"; else fail D8; fi
dm j; sed -i 's/^GREEN_SINCE=.*/GREEN_SINCE=1000/' "$TMP/j/svc-dapier-onhost.incident"; dm j
if grep -q RECOVERED "$INBOX" && [[ "$(texts)/$(mails)" == 1/0 ]]; then pass "D9 and one RECOVERED"; else fail D9; fi
dm k HOST_STATUS=none; k1="$(texts)"; dm l HOST_AT=2026-01-01T00:00:00Z
if [[ "$k1/$(texts)" == 1/1 ]]; then pass "D10 no status, or an old one, is a failure"; else fail D10; fi
dm m HTTP_DOWN=dapier.test INBOX_RC=1
if [[ $RC == 1 && "$(mails)" == 1 ]] && has 'on-call inbox not reached'; then pass "D11 inbox failure does not stop the mail"; else fail D11; fi
dm m HTTP_DOWN=dapier.test
if grep -q 'ext-dapier_health' "$INBOX" && [[ "$(mails)" == 0 ]]; then pass "D12 the copy is sent on the next run"; else fail D12; fi
dm n HTTP_DOWN=dapier.test MAIL_RC=75
if [[ "$(texts)" == 1 ]]; then pass "D13 mail failure does not stop the copy"; else fail D13; fi
dm o HTTP_DOWN=dapier.test DEADMAN_DIRECT_CMD= DEADMAN_DAPIER_HOST=
if [[ "$(mails)" == 1 && ! -s "$INBOX" ]] && ! has dapier-onhost; then pass "D14 off by default"; else fail D14; fi
dm p DEADMAN_FORCE_FAIL=1 DRILL=1; p1="$(texts)"; dm q DEADMAN_FORCE_FAIL=1 DRILL=1 DEADMAN_DIRECT_DRILL=1
if [[ "$p1/$(texts)" == 0/1 ]] && grep -q '^\[DRILL\]' "$INBOX"; then pass "D15 a drill is copied only on request, and says so"; else fail D15; fi

echo "---- $PASS passed, $FAILN failed ----"
[[ "$FAILN" == 0 ]]
