#!/usr/bin/env bash
# Independent off-Contabo dead-man for the Contabo fleet (t1143u R14/SO-07).
#
# Runs on HETZNER (or any off-Contabo operator box) as a user cron job
# (see contabo-deadman.cron) — never on the Contabo hosts it watches.
# This is the monitor of last resort: if the Contabo nodes go dark, the
# on-node healthchecks die with them, and THIS script is what pages humans.
#
# What it checks:
#   1. Reachability + check freshness per node (DEADMAN_HOSTS): SSH in and
#      read the last completed healthcheck run. FAILs only when the node is
#      unreachable or its checks stopped advancing (stale/missing log).
#      A node that is alive but reporting FAIL stays the on-node healthcheck's
#      job — the dead-man does not double-page its content.
#   2. External public probes (DEADMAN_URLS, name=url[::marker] entries):
#      non-200 or missing marker pages after a sustained 2-minute failure,
#      fetched from THIS box — an off-Contabo vantage no Contabo outage can silence.
#
# Fault drill (safe, no production impact): run once with
#   DEADMAN_FORCE_FAIL=1 ./monitors/contabo-deadman.sh
# to prove the Hetzner mail path end to end (one FAIL mail), then run again
# normally to get the RECOVERED mail. Never blocks real checks.
#
# Secrets: NEVER in git. SMTP lives in ~/.msmtprc (root/user-only 600),
# built privately from ~/.secrets (see install-contabo-deadman.sh notes).
# Exit code: 0 if every check passed, 1 if any check failed.
set -euo pipefail

ENV_FILE="${CONTABO_DEADMAN_ENV_FILE:-$HOME/.contabo-deadman.env}"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
fi

# Spec (t4280u GAP-07): DRILL=1 forces drill routing for the whole run — every
# alert goes ops-only (never Alexey) with a [DRILL] subject prefix instead of
# [OUTAGE]. Canonical flag; maps onto the long-standing DRILL_MODE gate below.
if [[ "${DRILL:-0}" == "1" ]]; then DRILL_MODE=1; fi

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

# Split a "url::marker" rest-string on the LAST '::' outside IPv6 brackets:
# http://[::1]/health::ok must split before the marker's '::', not inside
# [::1] (8138f287: the old first-'::' split probed url "http://[").
split_url_rest() {
  # $1=rest; sets __split_url, __split_marker, and __split_found.
  local rest="$1" i n cut=-1 bracket=0
  n=${#rest}
  for ((i = 0; i < n - 1; i++)); do
    case "${rest:i:1}" in
      '[') bracket=1 ;;
      ']') bracket=0 ;;
      ':') if [[ "$bracket" -eq 0 && "${rest:i+1:1}" == ":" ]]; then cut=$i; fi ;;
    esac
  done
  if [[ "$cut" -ge 0 ]]; then
    __split_url="${rest:0:cut}"
    __split_marker="${rest:cut+2}"
    __split_found=1
  else
    __split_url="$rest"
    __split_marker=""
    __split_found=0
  fi
}

# ---- config (overridable via env file) ----
STATE_DIR="${STATE_DIR:-$HOME/.local/state/contabo-deadman}"
LOCK_FILE="${LOCK_FILE:-$HOME/.local/state/contabo-deadman.lock}"
LOG_FILE="${LOG_FILE:-$HOME/.local/state/contabo-deadman/cron.log}"
# Space-separated SSH targets: the hosts that run prod Coolify workloads AND
# write /var/log/coolify-healthcheck.log (installed by
# install-coolify-healthcheck.sh). contabo-b: Coolify + pg-shared/pg-relay;
# contabo-c: website app/worker + pg-website (healthcheck since 2026-12-18).
# contabo-a was repurposed as contabo-ci (CI runners, no Coolify, no
# healthcheck log) on 2026-12-16 and must NOT be listed: its runners are
# watched for their CI role by gha-runner-monitor.sh (intake 96fdca46).
DEADMAN_HOSTS="${DEADMAN_HOSTS:-contabo-b contabo-c}"
DEADMAN_SSH_TIMEOUT="${DEADMAN_SSH_TIMEOUT:-10}"
# Remote healthcheck log; only ALL_OK/CHECKS_FAILED prove a completed run.
DEADMAN_REMOTE_LOG="${DEADMAN_REMOTE_LOG:-/var/log/coolify-healthcheck.log}"
# Alert if no completed run falls within this long (5-min on-node
# cadence + skew margin).
DEADMAN_MAX_LOG_AGE_SEC="${DEADMAN_MAX_LOG_AGE_SEC:-600}"
# External public probes, name=url[::marker] (marker is optional; if present,
# body is lowercased + whitespace-stripped before fixed-string match).
# A marker of the form codes=200,302 accepts those HTTP statuses instead of
# matching the body (used for endpoints that redirect when logged out, e.g.
# mod.dtcdev.click -> 302 to the login page; any 5xx/timeout/TLS error still
# FAILs). Coverage: website, Relay, AISL plus Hub,
# DataOps, Dapier, mod and the certificate canary — all off-Contabo from here.
DEADMAN_URLS="${DEADMAN_URLS:-website_ready=https://datatalks.club/health/ready::\"status\":\"ready\" relay_health=https://relay.datatalks.club/health/::\"service\":\"relay\" aishl_ping=https://aishippinglabs.com/ping hub_health=https://hub.dtcdev.click/health::\"service\":\"hub2\" dataops_health=https://ops.dtcdev.click/api/health::\"status\":\"ok\" dapier_health=https://dapier.dtcdev.click/health::\"service\":\"dapier\" mod_home=https://mod.dtcdev.click/::codes=200,302 certificates_canary=https://certificate.datatalks.club/index.html::amazonroute53gettingstarted}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-15}"
DEADMAN_HTTP_TIMEOUT="${DEADMAN_HTTP_TIMEOUT:-8}"
DEADMAN_HTTP_RETRIES="${DEADMAN_HTTP_RETRIES:-0}"
DEADMAN_URL_FAILURE_SEC="${DEADMAN_URL_FAILURE_SEC:-120}"
DEADMAN_HTTP_RETRY_SLEEP_SEC="${DEADMAN_HTTP_RETRY_SLEEP_SEC:-0}"
DEADMAN_FORCE_FAIL="${DEADMAN_FORCE_FAIL:-0}"

# --- latency probes (f5d8e22b AC2: off-Contabo TTFB/total into VM) ---
# AISHL home + one content page, Relay /health,
# website home + /events/past, plus the 3 AWS-hosted services (hub/ops/dapier
# behind CloudFront/ALB — they never pass
# through the Contabo Traefik proxies, so probes are their only AC1 coverage).
# Hetzner has no WireGuard to 10.100.0.1, so push goes via SSH to contabo-a
# by default. Health endpoint checks remain separate from these page probes.
# Hub/ops/dapier latency targets are health endpoints (cheap and meaningful;
# the old bare "/" pages returned 200 while saying nothing about API health).
LATENCY_PROBES="${LATENCY_PROBES:-aisl_home=https://aishippinglabs.com/::aisl aisl_content=https://aishippinglabs.com/blog/what-does-an-ai-engineer-do::aisl relay_health=https://relay.datatalks.club/health/::relay website_home=https://datatalks.club/::website website_events_past=https://datatalks.club/events/past::website hub_home=https://hub.dtcdev.click/health::hub ops_home=https://ops.dtcdev.click/api/health::ops dapier_home=https://dapier.dtcdev.click/health::dapier}"
LATENCY_PUSH_ENABLED="${LATENCY_PUSH_ENABLED:-1}"
LATENCY_PUSH_URL="${LATENCY_PUSH_URL:-http://10.100.0.1:8429/api/v1/import/prometheus}"
LATENCY_PUSH_SSH_HOST="${LATENCY_PUSH_SSH_HOST:-contabo-a}"
LATENCY_PUSH_TIMEOUT="${LATENCY_PUSH_TIMEOUT:-10}"
LATENCY_TTFB_WARN_SEC="${LATENCY_TTFB_WARN_SEC:-3}"
LATENCY_TTFB_RECOVER_SEC="${LATENCY_TTFB_RECOVER_SEC:-2.5}"
LATENCY_SUSTAIN_SEC="${LATENCY_SUSTAIN_SEC:-600}"
LATENCY_ALERT_TO="${LATENCY_ALERT_TO:-dev@dtcdev.click}"

[[ "$DEADMAN_URL_FAILURE_SEC" =~ ^[0-9]+$ ]] || {
  log "ERROR: DEADMAN_URL_FAILURE_SEC must be a non-negative integer"
  exit 2
}

ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"
# Drills (DEADMAN_FORCE_FAIL) page ops only — never Alexey (t1273u/t1274u).
ALERT_OPS_TO="${ALERT_OPS_TO:-dev@dtcdev.click}"
ALERT_FROM="${ALERT_FROM:-alerts@dtcdev.click}"
ALERT_FROM_NAME="${ALERT_FROM_NAME:-DTC Alerts}"
ALERT_MSMTP_ACCOUNT="${ALERT_MSMTP_ACCOUNT:-alerts}"
ALERT_REPEAT_MIN="${ALERT_REPEAT_MIN:-60}"
# Mail to dev@ is delivered by Dapier. While Dapier or its host is down, a page about it
# waits in SQS (up to 4 days). So those pages are also given straight to the on-call
# inbox on this machine. Empty = off. The command reads the text on stdin, for example
#   DEADMAN_DIRECT_CMD="env PATH=/home/alexey/.local/bin:/home/alexey/bin:/usr/bin:/bin /home/alexey/bin/oncall-send -"
# oncall-send exits with 0 or 2 once the text is saved.
DEADMAN_DIRECT_CMD="${DEADMAN_DIRECT_CMD:-}"
DEADMAN_DIRECT_SERVICES="${DEADMAN_DIRECT_SERVICES:-dapier contabo}"
# Host whose healthcheck log has DAPIER_STATUS lines (CHECK_DAPIER=1 there). Empty = off.
DEADMAN_DAPIER_HOST="${DEADMAN_DAPIER_HOST:-}"
DIGEST_SCRIPT="${DIGEST_SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ops-daily-digest.sh}"

strip_personal_recipients() {
  local raw="${1// /,}" tok
  local -a kept=()
  IFS=',' read -r -a parts <<< "$raw"
  for tok in "${parts[@]}"; do
    [[ -n "$tok" ]] || continue
    case "${tok,,}" in
      alexey@*|*alexey.s.grigoriev@*|orin@*) continue ;;
      *) kept+=("$tok") ;;
    esac
  done
  if [[ "${#kept[@]}" -eq 0 ]]; then
    echo "${ALERT_OPS_TO:-dev@dtcdev.click}"
  else
    local IFS=','
    echo "${kept[*]}"
  fi
}

# Infra alerts go ONLY to dev@dtcdev.click (intake 19fefe6f). Remove personal
# (alexey@*, alexey.s.grigoriev@*) and orin@* recipients from every configured
# recipient list once, up front, so no env override or alert level can page a
# personal inbox. Lists without such addresses are left byte-identical.
dev_only_recipients() {
  local raw="${1// /,}" tok
  local -a kept=()
  IFS=',' read -r -a parts <<< "$raw"
  for tok in "${parts[@]}"; do
    [[ -n "$tok" ]] || continue
    case "${tok,,}" in
      alexey@*|*alexey.s.grigoriev@*|orin@*) continue ;;
      *) kept+=("$tok") ;;
    esac
  done
  if [[ "${#kept[@]}" -eq 0 ]]; then
    echo "dev@dtcdev.click"
  else
    local IFS=','
    echo "${kept[*]}"
  fi
}
for _dev_only_var in ALERT_TO ALERT_OPS_TO LATENCY_ALERT_TO; do
  if [[ "${!_dev_only_var:-}" =~ ([Aa][Ll][Ee][Xx][Ee][Yy]@|[Aa][Ll][Ee][Xx][Ee][Yy]\.[Ss]\.[Gg][Rr][Ii][Gg][Oo][Rr][Ii][Ee][Vv]@|[Oo][Rr][Ii][Nn]@) ]]; then
    printf -v "$_dev_only_var" '%s' "$(dev_only_recipients "${!_dev_only_var}")"
  fi
done
unset _dev_only_var

enqueue_digest() {
  local chk="$1" lvl="$2" msg="$3"
  if [[ -x "$DIGEST_SCRIPT" ]]; then
    DIGEST_STATE_DIR="${DIGEST_STATE_DIR:-$STATE_DIR/digest}" \
      "$DIGEST_SCRIPT" --enqueue "contabo-deadman" "$chk" "$lvl" "$msg" 2>/dev/null || true
  fi
}

command -v ssh >/dev/null 2>&1 || { log "ERROR: missing required binary: ssh"; exit 1; }
command -v curl >/dev/null 2>&1 || { log "ERROR: missing required binary: curl"; exit 1; }
command -v flock >/dev/null 2>&1 || { log "ERROR: missing required binary: flock"; exit 1; }
command -v timeout >/dev/null 2>&1 || { log "ERROR: missing required binary: timeout"; exit 1; }

mkdir -p "$STATE_DIR"
exec 9>"$LOCK_FILE"
flock -n 9 || { log "WARN: another dead-man run is in progress (lock: $LOCK_FILE); skipping"; exit 0; }

FAILED=0
NOW="$(date +%s)"
# Nodes that failed their reachability/freshness check in THIS run; used to
# diagnose provider outages. Public URL probes page independently after their
# configured sustained-failure window, even when both nodes pass SSH checks.
DEADMAN_NODE_BAD=0
# shellcheck source=incident-gate.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/incident-gate.sh"

direct_send() {
  # $1=key $2=text. A text that could not be saved is tried again on the next run.
  [[ -n "$DEADMAN_DIRECT_CMD" ]] || return 0
  local waiting="${STATE_DIR}/direct-${1}.waiting" rc=0
  # shellcheck disable=SC2086
  printf '%s\n' "$2" | SENDER=contabo-deadman OPS_INBOX_QUEUE_ONLY=1 \
    timeout 30 $DEADMAN_DIRECT_CMD >/dev/null 2>&1 9>&- || rc=$?
  if [[ "$rc" == 0 || "$rc" == 2 ]]; then
    rm -f -- "$waiting"
    log "DIRECT check=${1}: saved to the on-call inbox"
  else
    printf '%s\n' "$2" > "$waiting"
    log "FAIL check=direct-${1}: on-call inbox not reached (rc=${rc}); retrying next run"
    FAILED=1
  fi
}

direct_retry() {
  local f key
  for f in "$STATE_DIR"/direct-*.waiting; do
    [[ -f "$f" ]] || continue
    key="${f##*/direct-}"
    direct_send "${key%.waiting}" "$(cat "$f")"
  done
}

direct_wanted() {
  # $1=check. Pages about Dapier and the host nodes, and every page while Dapier fails.
  local svc STATUS=OK LAST_ALERT FAIL_SINCE
  svc="$(incident_service "${1#svc-}")"
  [[ "$1" != latency-* && "$1" != misconfig-* ]] || return 1
  [[ " $DEADMAN_DIRECT_SERVICES " != *" $svc "* ]] || return 0
  if [[ "$1" == drill-forced ]]; then [[ "${DEADMAN_DIRECT_DRILL:-0}" == 1 ]]; return; fi
  # shellcheck disable=SC1090
  [[ ! -f "$STATE_DIR/ext-dapier_health.state" ]] || source "$STATE_DIR/ext-dapier_health.state"
  [[ "$STATUS" != OK ]]
}

send_alert() {
  # $1=check-name $2=subject-suffix $3=body [$4=optional to-csv override]
  # Drill path passes ALERT_OPS_TO so FORCE_FAIL never pages alexey@ (t1273u).
  local name="$1" subject="$2" body="$3"
  SEND_ALERT_DELIVERED=0
  local to_override="${4:-}"
  local state_file="${STATE_DIR}/${name}.state"
  local last_alert=0 last_status=""
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_alert="${LAST_ALERT:-0}"; last_status="${STATUS:-}"
  fi
  local is_recovery=0
  [[ "$subject" == RECOVERED* ]] && is_recovery=1
  # gated=1: prod FAIL decided by incident-gate.sh alone (a changed failure
  # reason must never be swallowed by the per-check repeat timer, dd66c01a);
  # gated=2: dev/staging; gated=0: recovery/override/latency/misconfig.
  local gated=0
  if [[ "$is_recovery" -eq 0 && -z "$to_override" && "$name" != latency-* && "$name" != misconfig-* ]]; then
    gated=1
    [[ "$(incident_class "$name")" == dev ]] && gated=2
  fi
  if [[ "$is_recovery" -eq 0 && "$last_status" == "FAIL" && "$gated" -ne 1 && "$name" != misconfig-* ]]; then
    local elapsed_min=$(( (NOW - last_alert) / 60 ))
    if [[ "$elapsed_min" -lt "$ALERT_REPEAT_MIN" ]]; then
      SEND_ALERT_DELIVERED=1
      return 0
    fi
  fi
  if [[ "$gated" -ne 0 ]]; then
    if [[ "$gated" -eq 2 ]]; then
      incident_dev_note "$name" "$subject" "$body"
      printf 'STATUS=FAIL\nLAST_ALERT=%s\n' "$NOW" > "$state_file"
      SEND_ALERT_DELIVERED=1
      return 0
    fi
    local svc verdict
    svc="$(incident_service "$name")"
    verdict="$(incident_fail "$svc" "$name" "$body")"
    if [[ "$verdict" == escalate* ]]; then
      local note="${verdict#escalate }"
      log "ESCALATE check=${name}: service incident '${svc}' ${note}"
      subject="ESCALATION still failing"
      body="ESCALATION: '${svc}' ${note}.
The incident's FAIL mail went out earlier; this is not a new incident. Escalations are sent when the failure reason changes or the incident is older than $(( INCIDENT_ESCALATE_AFTER_SEC / 60 )) min, at most every $(( INCIDENT_ESCALATE_EVERY_SEC / 60 )) min. One RECOVERED follows after 5 min green.
${body}"
    elif [[ "$verdict" != send ]]; then
      log "HOLD check=${name}: part of service incident '${svc}' reason=$(incident_reason_sig "$body") (one FAIL mail per incident; new reasons escalate)"
      printf 'STATUS=FAIL\nLAST_ALERT=0\n' > "$state_file"
      SEND_ALERT_DELIVERED=1
      return 0
    else
      body="Incident: '${svc}' (first failing check: ${name}). Sibling checks fail into this incident without extra mail; a changed failure reason or an incident older than $(( INCIDENT_ESCALATE_AFTER_SEC / 60 )) min sends one ESCALATION (at most hourly); one RECOVERED follows after 5 min green.
${body}"
    fi
  fi
  local full_subject="[contabo-deadman] ${subject} (${name})"
  # Routing policy (t4280u): prod user-facing FAIL/ESCALATION pages wake the
  # Developer, so they carry [OUTAGE]; drill runs ([DRILL]) stay ops-only and
  # never wake. Latency/misconfig/digest/dev checks keep their plain subjects.
  if [[ "$subject" == FAIL* || "$subject" == ESCALATION* ]]; then
    if [[ "${DRILL_MODE:-0}" == "1" ]]; then
      full_subject="[DRILL] ${full_subject}"
    elif [[ "$gated" == 1 ]]; then
      full_subject="[OUTAGE] ${full_subject}"
    fi
  fi
  # Before the mail, so that a failed mail cannot stop it.
  if [[ -n "${DEADMAN_DIRECT_CMD:-}" ]] && direct_wanted "$name"; then
    direct_send "$name" "${full_subject}
Direct copy from $(hostname -s), not through Dapier. The mail to dev@ is the same alert and can arrive late.
${body}"
  fi
  local sent="no"
  local to_csv
  if [[ -n "$to_override" ]]; then
    to_csv="${to_override// /,}"
  else
    to_csv="${ALERT_TO// /,}"
  fi
  # Policy (t1885u / 3bf25bda AC2 & AC4, 9806fc14):
  # 1. RECOVERED notifications, drills, and test checks NEVER email alexey@.
  # 2. Any invocation using a non-prod STATE_DIR while real /usr/bin/msmtp is on PATH
  #    strips alexey@ so ad-hoc test/drill runs cannot leak to personal inbox.
  local msmtp_resolved
  msmtp_resolved="$(command -v msmtp 2>/dev/null || true)"
  if [[ "$is_recovery" -eq 1 || "$subject" == WARN* || "$name" == *drill* || "$name" == *DRILL* || "$name" == *test* || "$name" == *TEST* || "${DRILL_MODE:-0}" == "1" || "${TEST_MODE:-0}" == "1" ]]; then
    enqueue_digest "$name" "$subject" "$body"
    to_csv="$(strip_personal_recipients "$to_csv")"
  elif [[ "$STATE_DIR" != "$HOME/.local/state/contabo-deadman" && "$msmtp_resolved" == "/usr/bin/msmtp" ]]; then
    to_csv="$(strip_personal_recipients "$to_csv")"
  fi
  local to_header="${to_csv//,/, }"
  local -a to_args=()
  IFS=',' read -r -a to_args <<< "$to_csv"

  local envelope_from from_header
  local from_pat='<([^>]+)>'
  if [[ "$ALERT_FROM" =~ $from_pat ]]; then
    envelope_from="${BASH_REMATCH[1]}"
    from_header="$ALERT_FROM"
  elif [[ -n "${ALERT_FROM_NAME:-}" ]]; then
    envelope_from="$ALERT_FROM"
    from_header="${ALERT_FROM_NAME} <${ALERT_FROM}>"
  else
    envelope_from="$ALERT_FROM"
    from_header="$ALERT_FROM"
  fi

  local msmtp_args=()
  [[ -n "${ALERT_MSMTP_ACCOUNT:-}" ]] && msmtp_args+=("-a" "$ALERT_MSMTP_ACCOUNT")
  [[ -n "$envelope_from" ]] && msmtp_args+=("-f" "$envelope_from")

  build_deadman_mime() {
    local py
    py="$(command -v python3 2>/dev/null || echo /usr/bin/python3)"
    "$py" - "$from_header" "$to_header" "$full_subject" "$body" <<'PY'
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
    if build_deadman_mime | msmtp "${msmtp_args[@]}" -- "${to_args[@]}" 2>/dev/null; then
      sent="msmtp"
    else
      log "WARN: msmtp failed for ${name}"
    fi
  elif command -v sendmail >/dev/null 2>&1; then
    local sendmail_args=("-t")
    local sendmail_bin
    sendmail_bin="$(command -v sendmail)"
    if [[ "$(readlink -f "$sendmail_bin" 2>/dev/null || echo "$sendmail_bin")" == *msmtp* ]]; then
      [[ -n "${ALERT_MSMTP_ACCOUNT:-}" ]] && sendmail_args+=("-a" "$ALERT_MSMTP_ACCOUNT")
    fi
    [[ -n "$envelope_from" ]] && sendmail_args+=("-f" "$envelope_from")
    if build_deadman_mime | sendmail "${sendmail_args[@]}" 2>/dev/null; then
      sent="sendmail"
    else
      log "WARN: sendmail failed for ${name}"
    fi
  else
    log "WARN: no MTA (sendmail/msmtp) on this host — alert for ${name} logged only; install msmtp (see install-contabo-deadman.sh)"
  fi
  log "ALERT check=${name} subject='${full_subject}' via=${sent} to=${to_csv}"
  # A failed delivery must retry next run, including a failed recovery mail.
  # Keep the previously delivered state rather than starting the dedupe timer.
  if [[ "$sent" == "no" ]]; then
    log "FAIL check=mail-${name}: delivery failed; retaining state for retry"
    FAILED=1
    return 0
  fi
  SEND_ALERT_DELIVERED=1
  printf 'STATUS=%s\nLAST_ALERT=%s\n' "$([ "$is_recovery" -eq 1 ] && echo OK || echo FAIL)" \
    "$([ "$is_recovery" -eq 1 ] && echo 0 || echo "$NOW")" > "$state_file"
}

mark_ok() {
  # $1=check-name. RECOVERED is one mail per service incident, sent only after
  # INCIDENT_GREEN_SEC of continuous green (incident-gate.sh).
  local name="$1" svc verdict
  local state_file="${STATE_DIR}/${name}.state"
  svc="$(incident_service "$name")"
  verdict="$(incident_green "$svc" "$name")"
  printf 'STATUS=OK\nLAST_ALERT=0\n' > "$state_file"
  if [[ "$verdict" == recover ]]; then
    send_alert "svc-${svc}" "RECOVERED" "Service '${svc}' incident closed at $(date -u '+%Y-%m-%dT%H:%M:%SZ'): all checks green for $(( INCIDENT_GREEN_SEC / 60 )) min." "$ALERT_OPS_TO"
  fi
}

mark_ok_ops() {
  # Like mark_ok but RECOVERED goes to ALERT_OPS_TO only (drills).
  local name="$1"
  local state_file="${STATE_DIR}/${name}.state"
  local last_status=""
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_status="${STATUS:-}"
  fi
  if [[ "$last_status" == "FAIL" ]]; then
    send_alert "$name" "RECOVERED" "Check '${name}' is green again at $(date -u '+%Y-%m-%dT%H:%M:%SZ')." "$ALERT_OPS_TO"
  else
    printf 'STATUS=OK\nLAST_ALERT=%s\n' "${LAST_ALERT:-0}" > "$state_file"
  fi
}

check_node() {
  # $1=ssh target — reachability + on-node check freshness
  local name="node-${1}" host="$1" out rc last_line completed_at epoch age
  # Bound the entire SSH operation: ConnectTimeout alone cannot stop a
  # connected but hung remote command from holding our lock forever.
  out="$(timeout "$DEADMAN_SSH_TIMEOUT" ssh -o BatchMode=yes -o ConnectTimeout="$DEADMAN_SSH_TIMEOUT" "$host" \
    "tail -n 2000 '$DEADMAN_REMOTE_LOG' 2>/dev/null | grep -E ' (ALL_OK|CHECKS_FAILED)$' | tail -n 1" 2>&1)" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    log "FAIL check=${name}: ssh unreachable (rc=${rc}): $(echo "$out" | head -c 200)"
    send_alert "$name" "FAIL" "Off-Contabo dead-man cannot SSH to ${host} (rc=${rc}): ${out} — node may be down or the network path broken. On-node checks cannot page while unreachable."
    DEADMAN_NODE_BAD=$(( DEADMAN_NODE_BAD + 1 )); FAILED=1; return
  fi
  last_line="${out##*$'\n'}"
  completed_at="${last_line%% *}"
  epoch="$(date -d "$completed_at" +%s 2>/dev/null || true)"
  if [[ ! "$completed_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ || ! "$epoch" =~ ^[0-9]+$ || ! "$last_line" =~ \ (ALL_OK|CHECKS_FAILED)$ ]]; then
    log "FAIL check=${name}: completed run missing/unreadable"
    send_alert "$name" "FAIL" "Dead-man reached ${host} but no completed healthcheck run is readable in ${DEADMAN_REMOTE_LOG}."
    DEADMAN_NODE_BAD=$(( DEADMAN_NODE_BAD + 1 )); FAILED=1; return
  fi
  age=$(( $(date +%s) - epoch ))
  if [[ "$age" -gt "$DEADMAN_MAX_LOG_AGE_SEC" ]]; then
    log "FAIL check=${name}: on-node checks stale — completed run age ${age}s (> ${DEADMAN_MAX_LOG_AGE_SEC}s), last='${last_line:0:120}'"
    send_alert "$name" "FAIL" "On-node healthcheck on ${host} stopped completing: ${DEADMAN_REMOTE_LOG} last completed run age ${age}s (threshold ${DEADMAN_MAX_LOG_AGE_SEC}s). Cron may be dead or a check hung — the node is up but unwatched."
    DEADMAN_NODE_BAD=$(( DEADMAN_NODE_BAD + 1 )); FAILED=1; return
  fi
  log "OK check=${name}: reachable, checks fresh (completed run age ${age}s, last='${last_line:0:100}')"
  mark_ok "$name"
}

check_dapier_host() {
  # The Dapier host mails its own findings to dev@. That mail needs Dapier, so this passes
  # the finding to the on-call inbox. No second mail. One text per incident and one at its end.
  local svc=dapier-onhost out line at epoch detail="" verdict
  out="$(timeout "$DEADMAN_SSH_TIMEOUT" ssh -o BatchMode=yes -o ConnectTimeout="$DEADMAN_SSH_TIMEOUT" "$DEADMAN_DAPIER_HOST" \
    "tail -n 2000 '$DEADMAN_REMOTE_LOG' 2>/dev/null | grep ' DAPIER_STATUS ' | tail -n 1" 2>/dev/null)" || out=""
  if [[ "$DEADMAN_NODE_BAD" -gt 0 && -z "$out" ]]; then
    log "SKIP check=${svc}: ${DEADMAN_DAPIER_HOST} is not readable; the node check reports that"
    return
  fi
  line="${out##*$'\n'}"; at="${line%% *}"
  epoch="$(date -d "${at:-invalid}" +%s 2>/dev/null || echo 0)"
  if (( $(date +%s) - epoch > DEADMAN_MAX_LOG_AGE_SEC )); then
    detail="no Dapier status in ${DEADMAN_REMOTE_LOG} for ${DEADMAN_MAX_LOG_AGE_SEC}s"
  elif [[ "$line" != *" DAPIER_STATUS OK" ]]; then
    detail="failing: ${line#* DAPIER_STATUS }"
  fi
  if [[ -z "$detail" ]]; then
    log "OK check=${svc}: ${line}"
    verdict="$(incident_green "$svc" "$svc")"
    [[ "$verdict" != recover ]] || direct_send "$svc" "[contabo-deadman] RECOVERED (${svc})
Dapier checks on ${DEADMAN_DAPIER_HOST} have been green for $(( INCIDENT_GREEN_SEC / 60 )) min."
    return
  fi
  FAILED=1
  verdict="$(incident_fail "$svc" "$svc" "$detail")"
  log "FAIL check=${svc}: ${detail} (${verdict%% *})"
  [[ "$verdict" != hold ]] || return 0
  direct_send "$svc" "[contabo-deadman] ${verdict%% *}: FAIL (${svc})
Direct copy from $(hostname -s), not through Dapier. Dapier on ${DEADMAN_DAPIER_HOST}: ${detail}.
Details: grep check=dapier ${DEADMAN_REMOTE_LOG} on that host. While Dapier is down, mail to dev@ waits."
}

check_url() {
  # $1=name $2=url $3=marker
  local name="ext-${1}" url="$2" marker="$3" code="" rc=0 body_file attempt=0
  body_file="$(mktemp)" || { log "FAIL check=${name}: mktemp failed"; FAILED=1; return; }
  while true; do
    attempt=$(( attempt + 1 ))
    code="$(curl -sS -o "$body_file" -w '%{http_code}' --connect-timeout 3 --max-time "$DEADMAN_HTTP_TIMEOUT" "$url" 2>&1)" && rc=0 || rc=$?
    if [[ "$rc" -eq 0 && "$code" == 200 ]]; then
      break
    fi
    if [[ "$attempt" -gt "$DEADMAN_HTTP_RETRIES" ]]; then
      break
    fi
    [[ "${DEADMAN_HTTP_RETRY_SLEEP_SEC:-0}" != "0" ]] && sleep "$DEADMAN_HTTP_RETRY_SLEEP_SEC"
  done
  if [[ "$rc" -ne 0 ]] && probe_resolution_failure "$rc" "$url"; then
    rm -f "$body_file"
    report_misconfig "$name" "$url" "$rc" "$code"
    return
  fi
  monitor_misconfig_clear "$name"
  if [[ "$rc" -ne 0 ]]; then
    record_url_failure "$name" "External probe for '${1}' (${url}) failed: curl rc=${rc}."
    rm -f "$body_file"; return
  fi
  if [[ "$marker" =~ ^codes=[0-9][0-9,]*$ ]]; then
    # Accepted-status probe (e.g. mod_home ::codes=200,302): the endpoint
    # redirects logged-out browsers, so 200-or-redirect is healthy while any
    # 5xx/timeout/TLS error FAILs. No body-marker matching on this path.
    local accept=",${marker#codes=},"
    if [[ "$accept" == *",${code},"* ]]; then
      log "OK check=${name}: ${url} -> ${code} (accepted: ${marker#codes=})"
      mark_ok "$name"
    else
      record_url_failure "$name" "External probe for '${1}' (${url}) returned HTTP ${code} (accepted: ${marker#codes=})."
    fi
    rm -f "$body_file"; return
  fi
  if [[ "$code" != 200 ]]; then
    record_url_failure "$name" "External probe for '${1}' (${url}) returned HTTP ${code}."
    rm -f "$body_file"; return
  fi
  if [[ -z "$marker" ]] || tr '[:upper:]' '[:lower:]' < "$body_file" | tr -d '[:space:]' | grep -F -- "$marker" >/dev/null; then
    log "OK check=${name}: ${url} -> ${code} marker='${marker}'"
    mark_ok "$name"
  else
    record_url_failure "$name" "External probe for '${1}' (${url}) returned HTTP ${code} but the expected marker was absent."
  fi
  rm -f "$body_file"
}

# report_misconfig <check> <url> <curl-rc> <detail>: the probe target does not
# resolve (dd66c01a). Class monitor-misconfig: one mail per episode to ops,
# and the check leaves any service incident (mark_ok), so a retired hostname
# can neither open nor hold the incident that a real outage needs to page.
report_misconfig() {
  local name="$1" url="$2" rc="$3" detail="$4" host svc verdict since
  host="$(_probe_url_host "$url")"
  svc="$(incident_service "$name")"
  detail="$(printf '%s' "$detail" | tr -d '\n' | head -c 200)"
  log "MISCONFIG check=${name}: ${url} host '${host}' does not resolve (curl rc=${rc}: ${detail}); class=monitor-misconfig, service incident '${svc}' not opened"
  mark_ok "$name"
  verdict="$(monitor_misconfig "$name")"
  if [[ "$verdict" == send ]]; then
    since="$(monitor_misconfig_since "$name")"
    send_alert "misconfig-${name}" "MONITOR-MISCONFIG" "Monitor misconfiguration (off-Contabo dead-man on $(hostname)): probe '${name}' cannot resolve '${host}' (${url}; curl rc=${rc}: ${detail}) since $(date -u -d "@${since}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "${since}").
This probe is NOT watching service '${svc}' until its target is fixed (retired alias? typo? env file drift in ${ENV_FILE}?). It does not open or hold the '${svc}' service incident, so real failures from other probes still page.
If '${host}' is supposed to exist, this can also be a real DNS outage: check 'dig ${host}'.
Sent once per episode (class monitor-misconfig); no hourly repeats." "$ALERT_OPS_TO"
  fi
  FAILED=1
}

record_url_failure() {
  # $1=check name $2=diagnostic. The off-Contabo cron runs every minute; a
  # public endpoint must remain bad for DEADMAN_URL_FAILURE_SEC before paging.
  local name="$1" detail="$2" state_file="${STATE_DIR}/${1}.state"
  local previous_status="" fail_since=0 duration=0
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    previous_status="${STATUS:-}"
    fail_since="${FAIL_SINCE:-0}"
  fi
  if [[ "$previous_status" == "FAIL" ]]; then
    # A page already went out; let send_alert's repeat timer control repeats.
    fail_since=$(( NOW - DEADMAN_URL_FAILURE_SEC ))
  elif [[ ! "$fail_since" =~ ^[0-9]+$ || "$fail_since" -eq 0 ]]; then
    fail_since="$NOW"
  fi
  duration=$(( NOW - fail_since ))
  if [[ "$duration" -lt "$DEADMAN_URL_FAILURE_SEC" ]]; then
    printf 'STATUS=PENDING\nLAST_ALERT=0\nFAIL_SINCE=%s\n' "$fail_since" > "$state_file"
    log "WARN check=${name}: public probe still failing (${duration}s; page threshold=${DEADMAN_URL_FAILURE_SEC}s)"
    FAILED=1
    return 0
  fi
  log "FAIL check=${name}: public probe failed continuously for ${duration}s"
  send_alert "$name" "FAIL" "$detail Public probe has failed continuously for ${duration}s (threshold ${DEADMAN_URL_FAILURE_SEC}s)."
  FAILED=1
}

send_latency_alert() {
  # Latency pages go ONLY to LATENCY_ALERT_TO (dev@), never ALERT_TO.
  local probe="$1" subject="$2" body="$3"
  local name="latency-${probe}"
  local state_file="${STATE_DIR}/${name}.state"
  local STATUS="" LAST_ALERT=0 FIRST_EXCEED=0 FAIL_SINCE=0
  local last_alert=0 last_status="" first_exceed=0
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_alert="${LAST_ALERT:-0}"; last_status="${STATUS:-}"; first_exceed="${FIRST_EXCEED:-0}"
  fi
  local is_recovery=0
  [[ "$subject" == RECOVERED* ]] && is_recovery=1
  if [[ "$is_recovery" -eq 0 && "$last_status" == "FAIL" ]]; then
    local elapsed_min=$(( (NOW - last_alert) / 60 ))
    if [[ "$elapsed_min" -lt 60 ]]; then
      printf 'STATUS=FAIL\nLAST_ALERT=%s\nFIRST_EXCEED=%s\n' "$last_alert" "$first_exceed" > "$state_file"
      return 0
    fi
  fi
  send_alert "$name" "$subject" "$body" "$LATENCY_ALERT_TO"
  [[ "${SEND_ALERT_DELIVERED:-0}" == "1" ]] || return 0
  if [[ -f "$state_file" ]]; then
    if [[ "$is_recovery" -eq 1 ]]; then
      printf 'STATUS=OK\nLAST_ALERT=0\nFIRST_EXCEED=0\n' > "$state_file"
    else
      local cur_alert=0
      # shellcheck disable=SC1090
      source "$state_file" || true
      cur_alert="${LAST_ALERT:-$NOW}"
      printf 'STATUS=FAIL\nLAST_ALERT=%s\nFIRST_EXCEED=%s\n' "$cur_alert" "${first_exceed:-$NOW}" > "$state_file"
    fi
  fi
}

LATENCY_METRICS_FILE=""
trap '[[ -z "${LATENCY_METRICS_FILE:-}" ]] || rm -f -- "$LATENCY_METRICS_FILE"' EXIT
latency_metrics_init() { LATENCY_METRICS_FILE="$(mktemp)" || return 1; }
latency_metrics_emit() {
  local probe="$1" service="$2" uhost="$3" status="$4" ttfb="$5" total="$6"
  {
    printf 'probe_ttfb_seconds{probe="%s",service="%s",url_host="%s",status="%s",host="%s"} %s\n' \
      "$probe" "$service" "$uhost" "$status" "hetzner" "$ttfb"
    printf 'probe_total_seconds{probe="%s",service="%s",url_host="%s",status="%s",host="%s"} %s\n' \
      "$probe" "$service" "$uhost" "$status" "hetzner" "$total"
  } >> "$LATENCY_METRICS_FILE"
}
latency_metrics_push() {
  [[ "${LATENCY_PUSH_ENABLED:-1}" == "1" ]] || return 0
  [[ -s "${LATENCY_METRICS_FILE:-}" ]] || return 0
  # Try direct push, else via SSH to contabo-a (Hetzner has no WG route).
  if curl -fsS --max-time "$LATENCY_PUSH_TIMEOUT" --data-binary "@$LATENCY_METRICS_FILE" \
      "$LATENCY_PUSH_URL" -o /dev/null 2>/dev/null; then
    log "OK latency-push: direct push ok ($(grep -c '^probe_' "$LATENCY_METRICS_FILE") series)"
  elif [[ -n "${LATENCY_PUSH_SSH_HOST:-}" ]]; then
    if timeout "$LATENCY_PUSH_TIMEOUT" ssh -o BatchMode=yes -o ConnectTimeout=5 \
        "$LATENCY_PUSH_SSH_HOST" "curl -fsS --max-time 10 --data-binary @- '$LATENCY_PUSH_URL' -o /dev/null" \
        < "$LATENCY_METRICS_FILE" 2>/dev/null; then
      log "OK latency-push: pushed via SSH ${LATENCY_PUSH_SSH_HOST}"
    else
      log "WARN latency-push: direct + SSH push failed (metrics in log only)"
    fi
  else
    log "WARN latency-push: push failed (metrics in log only)"
  fi
  rm -f "$LATENCY_METRICS_FILE"
  LATENCY_METRICS_FILE=""
}
probe_latency() {
  local probe="$1" url="$2" service="$3"
  local uhost status ttfb total rc out
  uhost="${url#*://}"; uhost="${uhost%%/*}"
  if [[ "$uhost" == "["*"]"* ]]; then
    uhost="${uhost%%]*}]"
  else
    uhost="${uhost%%:*}"
  fi
  out="$(curl -sS -L -o /dev/null -w '%{http_code} %{time_starttransfer} %{time_total}' \
    --connect-timeout 5 --max-time "$HTTP_TIMEOUT" "$url" 2>&1)" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    status="000"; ttfb="-1"; total="-1"
    log "WARN latency probe=${probe} service=${service} url_host=${uhost}: curl rc=${rc}"
  else
    status="$(echo "$out" | awk '{print $1}')"
    ttfb="$(echo "$out" | awk '{print $2}')"
    total="$(echo "$out" | awk '{print $3}')"
    [[ "$ttfb" =~ ^[0-9.]+$ ]] || ttfb="-1"
    [[ "$total" =~ ^[0-9.]+$ ]] || total="-1"
    [[ "$status" =~ ^[0-9]{3}$ ]] || status="000"
    log "OK latency probe=${probe} service=${service} url_host=${uhost} status=${status} ttfb=${ttfb}s total=${total}s"
  fi
  if [[ -n "${LATENCY_METRICS_FILE:-}" ]]; then
    latency_metrics_emit "$probe" "$service" "$uhost" "$status" "$ttfb" "$total"
  fi
  local state_file="${STATE_DIR}/latency-${probe}.state"
  local STATUS="" LAST_ALERT=0 FIRST_EXCEED=0 FAIL_SINCE=0
  local last_status="" first_exceed=0
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_status="${STATUS:-}"; first_exceed="${FIRST_EXCEED:-0}"
  fi
  local is_slow=0 is_recovered=0
  if [[ "$ttfb" != "-1" ]] && awk "BEGIN{exit !( $ttfb > $LATENCY_TTFB_WARN_SEC )}"; then
    is_slow=1
  fi
  if [[ "$ttfb" != "-1" ]] && awk "BEGIN{exit !( $ttfb < $LATENCY_TTFB_RECOVER_SEC )}"; then
    is_recovered=1
  fi
  if [[ "$is_slow" -eq 1 ]]; then
    [[ "$first_exceed" -gt 0 ]] || first_exceed="$NOW"
    printf 'STATUS=%s\nLAST_ALERT=%s\nFIRST_EXCEED=%s\n' \
      "${last_status:-PENDING}" "${LAST_ALERT:-0}" "$first_exceed" > "$state_file"
    local sustained=$(( NOW - first_exceed ))
    if [[ "$sustained" -ge "$LATENCY_SUSTAIN_SEC" ]]; then
      log "FAIL latency probe=${probe}: TTFB ${ttfb}s sustained ${sustained}s"
      send_latency_alert "$probe" "FAIL" "Slowness (deadman vantage): probe '${probe}' (${service} ${uhost}) TTFB ${ttfb}s > ${LATENCY_TTFB_WARN_SEC}s sustained ${sustained}s."
      FAILED=1
    fi
  else
    if [[ "$last_status" == "FAIL" && "$is_recovered" -eq 1 ]]; then
      send_latency_alert "$probe" "RECOVERED" "Slowness recovered (deadman vantage): probe '${probe}' TTFB ${ttfb}s."
    elif [[ "$last_status" == "FAIL" ]]; then
      FAILED=1
    elif [[ "$last_status" != "FAIL" ]]; then
      printf 'STATUS=OK\nLAST_ALERT=0\nFIRST_EXCEED=0\n' > "$state_file"
    fi
  fi
}

# ---- run ----
if [[ "$DEADMAN_FORCE_FAIL" == "1" ]]; then
  log "FAIL check=drill-forced: DEADMAN_FORCE_FAIL=1 (safe mail-path drill, no production impact; ops-only recipients)"
  send_alert "drill-forced" "FAIL" "Dead-man drill: forced failure to prove the Hetzner mail path. Re-run without DEADMAN_FORCE_FAIL=1 to restore green + RECOVERED notice. Recipients: ops-only (${ALERT_OPS_TO})." "$ALERT_OPS_TO"
  FAILED=1
else
  # Close out a previous drill with a RECOVERED notice on the next green run
  # (silent when no drill ever failed). Ops-only — never alexey@.
  mark_ok_ops "drill-forced"
fi

retire_unlisted_nodes() {
  # A node-* check that is no longer in DEADMAN_HOSTS will never run again,
  # so it would sit in the contabo incident's FAILING list forever: the
  # incident never closes and a later real node failure is HELD as "part of
  # the open incident" instead of paging (96fdca46: contabo-a -> contabo-ci).
  # Drop such members (and their FAIL state) once, as a green retirement.
  local t h listed
  _incident_load contabo
  for t in $I_FAILING; do
    [[ "$t" == node-* ]] || continue
    listed=0
    # shellcheck disable=SC2086
    for h in $DEADMAN_HOSTS; do [[ "node-${h}" == "$t" ]] && listed=1; done
    [[ "$listed" -eq 1 ]] && continue
    log "RETIRED check=${t}: host not in DEADMAN_HOSTS (${DEADMAN_HOSTS}); removed from service incident 'contabo'"
    mark_ok "$t"
  done
}
retire_unlisted_nodes

# shellcheck disable=SC2086
for host in $DEADMAN_HOSTS; do
  check_node "$host"
done

direct_retry
if [[ -n "$DEADMAN_DAPIER_HOST" ]]; then check_dapier_host; fi

if [[ -n "${DEADMAN_URLS:-}" ]]; then
  # shellcheck disable=SC2086
  for entry in $DEADMAN_URLS; do
    app="${entry%%=*}"; rest="${entry#*=}"
    split_url_rest "$rest"; url="$__split_url"; marker="$__split_marker"
    if [[ -z "$app" || -z "$url" || "$entry" == "$rest" || ( "$__split_found" -eq 1 && -z "$marker" ) ]]; then
      log "WARN: skipping malformed DEADMAN_URLS entry: ${entry} (want name=url or name=url::marker)"
      continue
    fi
    check_url "$app" "$url" "$marker"
  done
else
  log "WARN: DEADMAN_URLS is empty — no external probes configured"
fi

latency_metrics_init || log "WARN latency: mktemp failed"
if [[ -n "${LATENCY_PROBES:-}" ]]; then
  # shellcheck disable=SC2086
  for entry in $LATENCY_PROBES; do
    probe="${entry%%=*}"; rest="${entry#*=}"
    split_url_rest "$rest"; url="$__split_url"; service="$__split_marker"
    if [[ -z "$probe" || -z "$url" || -z "$service" || "$url" == "$rest" || "$service" == "$rest" ]]; then
      log "WARN: skipping malformed LATENCY_PROBES entry: ${entry}"
      continue
    fi
    probe_latency "$probe" "$url" "$service"
  done
else
  log "WARN: LATENCY_PROBES is empty — no TTFB/total metrics recorded"
fi
latency_metrics_push

if [[ "$FAILED" -ne 0 ]]; then
  log "CHECKS_FAILED"
  exit 1
fi
log "ALL_OK"
