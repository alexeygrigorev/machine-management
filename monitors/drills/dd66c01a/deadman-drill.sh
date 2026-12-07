#!/usr/bin/env bash
# Live deadman drill (dd66c01a). Throwaway 127.0.0.1 targets only; mail to
# dev@dtcdev.click only through the real msmtp/SES alerts account.
# usage: deadman-drill.sh <scenario: fail-recover|masked> <port> <outdir> [script]
set -euo pipefail
SC="$1" PORT="$2" OUT="$3" SCRIPT="${4:-/usr/local/sbin/contabo-deadman.sh}"
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$OUT/bin" "$OUT/state"
ln -sf "$HERE/msmtp-wrap" "$OUT/bin/msmtp"
MODE="$OUT/mode"; SRV=""
cleanup() { [[ -n "$SRV" ]] && kill "$SRV" 2>/dev/null || true; }
trap cleanup EXIT
start_server() { python3 -I "$HERE/drill-server.py" "$PORT" "$MODE" 2>>"$OUT/server.log" & SRV=$!; sleep 1; }
run() {
  echo "=== run $(date -u +%FT%TZ) mode=$(cat "$MODE" 2>/dev/null || echo down) server=${SRV:-down}" >> "$OUT/run.log"
  HOME=/home/alexey CONTABO_DEADMAN_ENV_FILE=/nonexistent DRILL_DIR="$OUT" \
  STATE_DIR="$OUT/state" LOCK_FILE="$OUT/lock" LOG_FILE="$OUT/run.log" \
  DEADMAN_HOSTS='' LATENCY_PROBES='' LATENCY_PUSH_ENABLED=0 DIGEST_SCRIPT=/nonexistent \
  ALERT_TO=dev@dtcdev.click ALERT_OPS_TO=dev@dtcdev.click LATENCY_ALERT_TO=dev@dtcdev.click \
  DEADMAN_URLS="$URLS" PATH="$OUT/bin:/usr/local/bin:/usr/bin:/bin" \
    bash "$SCRIPT" >> "$OUT/run.log" 2>&1 || true
}
case "$SC" in
  fail-recover)
    # 503 target from the start + a retired-style unresolvable probe target.
    URLS="website_drill=http://127.0.0.1:${PORT}/health/ready::\"status\":\"ready\" website_dnsdrill=https://retired-probe-dd66c01a.invalid/health/ready::\"status\":\"ready\""
    echo 503 > "$MODE"; start_server
    for i in 1 2 3 4 5; do run; sleep 60; done          # FAIL after 120 s; misconfig once
    echo ok > "$MODE"
    for i in $(seq 1 8); do run; sleep 60; done         # RECOVERED after 300 s green
    ;;
  masked)
    # Reason A: target down (connection refused) opens the incident.
    URLS="website_drill=http://127.0.0.1:${PORT}/health/ready::\"status\":\"ready\""
    for i in 1 2 3 4; do run; sleep 60; done           # FAIL (connect) after 120 s
    echo 503 > "$MODE"; start_server                    # Reason B: HTTP 503
    for i in 1 2 3; do run; sleep 60; done             # ESCALATION once, then held
    echo ok > "$MODE"
    for i in $(seq 1 8); do run; sleep 60; done         # RECOVERED
    ;;
esac
echo "=== done $(date -u +%FT%TZ)" >> "$OUT/run.log"
