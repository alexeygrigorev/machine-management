#!/usr/bin/env bash
# Daily independent digest of short 5xx windows from F4 metrics.
# Runs on Hetzner and queries VictoriaMetrics over SSH; mail goes directly via
# msmtp/sendmail and never through Relay.
set -euo pipefail

ENV_FILE="${CONTABO_DEADMAN_ENV_FILE:-$HOME/.contabo-deadman.env}"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARSER="${DIGEST_PARSER:-$HERE/contabo-503-digest.py}"
# 2026-12-15/16 split: VictoriaMetrics runs on contabo-obs (:8428), and the two
# scraped Coolify Traefik proxies are contabo-b (10.100.0.2:8082) and
# contabo-ci-2 (10.100.0.5:8082; former contabo-a became contabo-ci without Coolify).
VM_SSH_HOST="${VM_SSH_HOST:-contabo-obs}"
VM_SSH_TIMEOUT="${VM_SSH_TIMEOUT:-30}"
VM_SSH_ATTEMPTS="${VM_SSH_ATTEMPTS:-4}"
VM_SSH_RETRY_BASE_SEC="${VM_SSH_RETRY_BASE_SEC:-5}"
VM_API_URL="${VM_API_URL:-http://127.0.0.1:8428}"
TRAEFIK_HOSTS="${TRAEFIK_HOSTS:-contabo-b contabo-ci-2}"
STATE_DIR="${STATE_DIR:-$HOME/.local/state/contabo-deadman}"
LOCK_FILE="${LOCK_FILE:-$STATE_DIR/503-digest.lock}"
GAP_REPEAT_SEC="${METRICS_GAP_REPEAT_SEC:-3600}"
ALERT_FROM="${ALERT_FROM:-alerts@dtcdev.click}"
ALERT_FROM_NAME="${ALERT_FROM_NAME:-DTC Alerts}"
ALERT_MSMTP_ACCOUNT="${ALERT_MSMTP_ACCOUNT:-alerts}"
TO="dev@dtcdev.click"
PROM_QUERY='sum by (host, router) (increase(traefik_router_requests_total{code=~"502|503|504"}[1m]))'
UP_QUERY='min by (host) (up{job="traefik"})'
MODE="${1:---send}"

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
[[ "$MODE" == "--send" || "$MODE" == "--dry-run" ]] || { echo "usage: $0 [--send|--dry-run]" >&2; exit 2; }
[[ "$GAP_REPEAT_SEC" =~ ^[0-9]+$ ]] || { log "ERROR METRICS_GAP_REPEAT_SEC must be a non-negative integer"; exit 2; }
[[ "$VM_SSH_ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || { log "ERROR VM_SSH_ATTEMPTS must be a positive integer"; exit 2; }
[[ "$VM_SSH_RETRY_BASE_SEC" =~ ^[0-9]+$ ]] || { log "ERROR VM_SSH_RETRY_BASE_SEC must be a non-negative integer"; exit 2; }
command -v ssh >/dev/null 2>&1 || { log "ERROR missing required binary: ssh"; exit 1; }
command -v timeout >/dev/null 2>&1 || { log "ERROR missing required binary: timeout"; exit 1; }
command -v flock >/dev/null 2>&1 || { log "ERROR missing required binary: flock"; exit 1; }
command -v python3 >/dev/null 2>&1 || { log "ERROR missing required binary: python3"; exit 1; }
[[ -r "$PARSER" ]] || { log "ERROR missing digest parser: $PARSER"; exit 1; }
umask 077
mkdir -p "$STATE_DIR"
exec 9>"$LOCK_FILE"
flock -n 9 || { log "WARN another 503 digest run is active; skipping"; exit 0; }

END="$(date +%s)"
START=$((END - 86400))
fetch_vm_query() {
  local endpoint="$1" query="$2" start="$3" end="$4" payload
  # NOTE: $(...) strips the printf trailing newline, so each appended command
  # must start with its own newline or it glues onto the API= line and the
  # remote bash fails (2026-12-12 live dry-run: "API: unbound variable").
  payload="$(printf 'set -euo pipefail\nSTART=%q\nEND=%q\nQUERY=%q\nAPI=%q' \
    "$start" "$end" "$query" "$VM_API_URL")"
  if [[ "$endpoint" == "query_range" ]]; then
    payload+=$'\ncurl -fsSG --max-time 30 --data-urlencode "query=$QUERY" --data-urlencode "start=$START" --data-urlencode "end=$END" --data-urlencode "step=60" "$API/api/v1/query_range"\n'
  else
    payload+=$'\ncurl -fsSG --max-time 15 --data-urlencode "query=$QUERY" --data-urlencode "time=$END" "$API/api/v1/query"\n'
  fi
  # Retry transient ssh rc=255 drops (contabo-obs public sshd MaxStartups; 2fff41a)
  # while keeping retry diagnostics out of stdout so successful retries return clean JSON.
  local attempt=1 rc=0 out="" delay
  while :; do
    rc=0
    out="$(printf '%s' "$payload" | timeout "$VM_SSH_TIMEOUT" ssh -o BatchMode=yes -o ConnectTimeout=10 "$VM_SSH_HOST" bash -s 2>&1)" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      printf '%s\n' "$out"
      return 0
    fi
    if [[ "$rc" -ne 255 || "$attempt" -ge "$VM_SSH_ATTEMPTS" ]]; then
      printf '%s\n' "$out" >&2
      return "$rc"
    fi
    delay=$(( VM_SSH_RETRY_BASE_SEC * attempt ))
    sleep "$delay"
    attempt=$(( attempt + 1 ))
  done
}

send_mail() {
  local subject="$1" body="$2" from_header="$ALERT_FROM" py
  [[ -z "$ALERT_FROM_NAME" ]] || from_header="$ALERT_FROM_NAME <$ALERT_FROM>"
  py="$(command -v python3 2>/dev/null || echo /usr/bin/python3)"
  build_digest_mime() {
    "$py" - "$from_header" "$TO" "$subject" "$body" <<'PY'
import html, re, sys
from email import policy
from email.message import EmailMessage
from_h, to_h, subj, body = sys.argv[1:5]
url_re = re.compile(r'https?://[^\s<>"]+')
def linkify(line):
    out, pos = [], 0
    for m in url_re.finditer(line):
        if m.start() > pos: out.append(html.escape(line[pos:m.start()], quote=False))
        u, tr = m.group(0), ""
        while u and u[-1] in ".,;:!?)":
            if u[-1] == ")" and u.count("(") >= u.count(")"): break
            tr, u = u[-1] + tr, u[:-1]
        if u: out.append(f'<a href="{html.escape(u, quote=True)}">{html.escape(u, quote=False)}</a>')
        if tr: out.append(html.escape(tr, quote=False))
        pos = m.end()
    if pos < len(line): out.append(html.escape(line[pos:], quote=False))
    return "".join(out)
norm = (body or "").replace("\r\n", "\n").replace("\r", "\n").strip("\n")
paras = re.split(r"\n[ \t]*\n+", norm) if norm.strip() else [""]
html_body = "\n".join("<p>" + "<br>".join(linkify(l) for l in p.split("\n")) + "</p>" for p in paras)
msg = EmailMessage(policy=policy.default.clone(max_line_length=0))
msg["From"], msg["To"], msg["Subject"] = from_h, to_h, subj
msg.set_content(body, cte="8bit")
msg.add_alternative(html_body, subtype="html", cte="8bit")
sys.stdout.write(msg.as_string())
PY
  }
  if command -v msmtp >/dev/null 2>&1; then
    build_digest_mime | msmtp -a "$ALERT_MSMTP_ACCOUNT" -f "$ALERT_FROM" -- "$TO"
  elif command -v sendmail >/dev/null 2>&1; then
    build_digest_mime | sendmail -t -f "$ALERT_FROM"
  else
    log "ERROR no direct mail transport is installed; cannot notify $TO"
    return 1
  fi
}

gap_state="$STATE_DIR/503-metrics-gap.state"
notify_gap() {
  local detail="$1" last_alert=0 status=""
  if [[ -f "$gap_state" ]]; then
    # shellcheck disable=SC1090
    source "$gap_state" || true
    last_alert="${LAST_ALERT:-0}"; status="${STATUS:-}"
  fi
  if [[ "$status" == "FAIL" ]] && (( END - last_alert < GAP_REPEAT_SEC )); then
    log "FAIL metrics monitoring gap remains; alert repeat suppressed until ${GAP_REPEAT_SEC}s"
    return 0
  fi
  local body="F4 503 digest cannot confirm the Traefik metrics path: ${detail}. Check VictoriaMetrics, the Traefik scrape targets, and the Hetzner SSH path."
  [[ "$MODE" == "--dry-run" ]] && { printf '[monitoring-gap] %s\n' "$body"; return 0; }
  if ! send_mail "[contabo-deadman] [monitoring-gap] F4 metrics monitoring gap" "$body"; then
    log "ERROR F4 metrics monitoring gap mail failed; will retry next run"
    return 1
  fi
  printf 'STATUS=FAIL\nLAST_ALERT=%s\n' "$END" > "$gap_state"
  log "ALERT F4 metrics monitoring gap sent through direct mail to $TO"
}

clear_gap() {
  local status=""
  if [[ -f "$gap_state" ]]; then
    # shellcheck disable=SC1090
    source "$gap_state" || true
    status="${STATUS:-}"
  fi
  [[ "$status" == "FAIL" ]] || return 0
  if [[ "$MODE" == "--dry-run" ]]; then
    printf '[monitoring-gap] recovered\n'
    return 0
  fi
  if ! send_mail "[contabo-deadman] [monitoring-gap] F4 metrics monitoring recovered" \
    "VictoriaMetrics and both Traefik scrape targets are responding again."; then
    log "ERROR F4 metrics recovery mail failed; the failed state remains recorded"
    return 1
  fi
  printf 'STATUS=OK\nLAST_ALERT=0\n' > "$gap_state"
  log "RECOVERED F4 metrics path notified through direct mail to $TO"
}

if ! up_json="$(fetch_vm_query query "$UP_QUERY" "$START" "$END" 2>&1)"; then
  notify_gap "VictoriaMetrics query failed over SSH: $(printf '%s' "$up_json" | head -c 240)"
  exit 1
fi
if ! python3 - "$up_json" "$TRAEFIK_HOSTS" <<'PY'
import json, sys
try:
    result = json.loads(sys.argv[1])
    expected = set(sys.argv[2].split())
    rows = result["data"]["result"]
    by_host = {row.get("metric", {}).get("host"): float(row["value"][1]) for row in rows}
except Exception:
    raise SystemExit(1)
if not expected or set(by_host) != expected or any(value < 1 for value in by_host.values()):
    raise SystemExit(1)
PY
then
  notify_gap "the instant up{job=traefik} query is missing either host or reports a scrape target down"
  exit 1
fi
if ! range_json="$(fetch_vm_query query_range "$PROM_QUERY" "$START" "$END" 2>&1)"; then
  notify_gap "VictoriaMetrics 5xx range query failed over SSH: $(printf '%s' "$range_json" | head -c 240)"
  exit 1
fi
if ! body="$(printf '%s' "$range_json" | python3 "$PARSER" "$START" "$END" 2>&1)"; then
  notify_gap "5xx range response could not be parsed: $(printf '%s' "$body" | head -c 240)"
  exit 1
fi
clear_gap

if [[ "$MODE" == "--dry-run" ]]; then
  printf '%s\n' "$body"
  exit 0
fi
# Silent on clean days: a digest that always mails trains operators to ignore
# it. The per-day stamp below only records days an actual digest went out.
if grep -q 'No short 5xx windows' <<<"$body"; then
  log "OK daily short 503 digest: no sub-2m windows in the past 24h; staying silent"
  exit 0
fi
digest_date="$(date -u -d "@$END" '+%Y-%m-%d')"
sent_date_file="$STATE_DIR/503-digest-last-sent-date"
if [[ -f "$sent_date_file" ]] && [[ "$(cat "$sent_date_file")" == "$digest_date" ]]; then
  log "OK daily short 503 digest already sent for ${digest_date}"
  exit 0
fi
send_mail "[contabo-deadman] daily short 503 digest" "$body"
printf '%s\n' "$digest_date" > "$sent_date_file"
log "OK daily short 503 digest sent through direct mail to $TO"
