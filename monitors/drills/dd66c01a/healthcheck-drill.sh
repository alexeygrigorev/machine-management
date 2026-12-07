#!/usr/bin/env bash
# Live coolify-healthcheck drill on contabo-b (dd66c01a). Run as root.
# Throwaway 127.0.0.1 targets only; mail to dev@dtcdev.click only via Relay.
# usage: healthcheck-drill.sh <fail-recover|masked> <port> <outdir> [script]
set -euo pipefail
SC="$1" PORT="$2" OUT="$3" SCRIPT="${4:-/usr/local/sbin/coolify-healthcheck.sh}"
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$OUT/state"; chmod 700 "$OUT"
MODE="$OUT/mode"; SRV=""
cleanup() { [[ -n "$SRV" ]] && kill "$SRV" 2>/dev/null || true; }
trap cleanup EXIT
start_server() { python3 -I "$HERE/drill-server.py" "$PORT" "$MODE" 2>>"$OUT/server.log" & SRV=$!; sleep 1; }
case "$SC" in
  fail-recover)
    APP='website_drill=http://127.0.0.1:'"$PORT"'/health/ready'
    CONTENT='website_dnsdrill=https://retired-probe-dd66c01a.invalid/health/ready::"status":"ready"' ;;
  masked)
    APP='website_drill=http://127.0.0.1:'"$PORT"'/health/ready'
    CONTENT='' ;;
esac
cat > "$OUT/env" <<ENV
ALERT_TO=dev@dtcdev.click
ALERT_OPS_TO=dev@dtcdev.click
LATENCY_ALERT_TO=dev@dtcdev.click
ALERT_FROM=alerts@dtcdev.click
RELAY_MONITOR_CONFIG=/etc/relay-monitors.toml
DATAMAILER_BIN=$HERE/datamailer-wrap
DRILL_DIR=$OUT
STATE_DIR=$OUT/state
LOCK_FILE=$OUT/lock
DIGEST_SCRIPT=/nonexistent
SKIP_PG_SHARED=1
SKIP_PG_RELAY=1
SKIP_BACKUP_CHECKS=1
SKIP_DISK_CHECK=1
SKIP_CREATED_CHECK=1
CHECK_AISL_Q=0
CHECK_CMP_CALLBACKS=0
SKIP_PUBLIC_HTTP_CHECKS=0
LATENCY_PROBES=
LATENCY_PUSH_ENABLED=0
APP_URLS='$APP'
CONTENT_CHECKS='$CONTENT'
ENV
run() {
  echo "=== run $(date -u +%FT%TZ) mode=$(cat "$MODE" 2>/dev/null || echo down)" >> "$OUT/run.log"
  COOLIFY_HEALTHCHECK_ENV_FILE="$OUT/env" bash "$SCRIPT" >> "$OUT/run.log" 2>&1 || true
}
case "$SC" in
  fail-recover)
    echo 503 > "$MODE"; start_server
    for i in 1 2 3; do run; sleep 60; done             # FAIL at once; misconfig once after 120 s
    echo ok > "$MODE"
    for i in $(seq 1 7); do run; sleep 60; done        # RECOVERED after 300 s green
    ;;
  masked)
    for i in 1 2; do run; sleep 60; done               # reason A: connection refused -> FAIL
    echo 503 > "$MODE"; start_server
    for i in 1 2; do run; sleep 60; done               # reason B: HTTP 503 -> ESCALATION once
    echo ok > "$MODE"
    for i in $(seq 1 7); do run; sleep 60; done        # RECOVERED
    ;;
esac
echo "=== done $(date -u +%FT%TZ)" >> "$OUT/run.log"
