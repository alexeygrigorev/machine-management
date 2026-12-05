#!/usr/bin/env bash
# Read-only Contabo apex/www origin TLS expiry & trust monitor.
#
# Connects directly to Contabo-A (169.58.119.163:443) with pinned viewer SNI
# for datatalks.club and www.datatalks.club, verifies trusted CA chain + SAN
# coverage, and alerts via Relay `alerts` sender (dev@dtcdev.click) when:
#   - Warning: leaf expires in <= WARN_DAYS (default 21 days)
#   - Critical: leaf expires in <= CRIT_DAYS (default 10 days), expired,
#     untrusted CA / verify error, SAN mismatch, or TLS handshake failure.
#
# Read-only: never mutates DNS, course routing, Contabo files, or AWS/IAM.
# Owner renewal runbook: edge/origin-tls-enforce/APEX-TLS-RUNBOOK.md
#
# Env overrides (all optional):
#   TARGET_IP=169.58.119.163
#   TARGET_PORT=443
#   SNI_HOSTS="datatalks.club www.datatalks.club"
#   WARN_DAYS=21
#   CRIT_DAYS=10
#   CONNECT_TIMEOUT=15
#   ALERT_TO=dev@dtcdev.click
#   ALERT_OPS_TO=dev@dtcdev.click
#   ALERT_REPEAT_MIN=240
#   STATE_DIR=~/.local/state/apex-origin-tls-check
#   OPENSSL_BIN=openssl
#   TLS_NOW=<epoch> (tests only)
#   DRY_RUN=1 — evaluate + print what WOULD alert, send nothing, exit 2 on non-OK
#   APEX_TLS_DRILL=1 — force a FAIL alert to ALERT_OPS_TO only (proves mail path)
#
# Cron: twice daily (see apex-origin-tls-check.cron).
# Install: ./monitors/install-apex-origin-tls-check.sh
set -euo pipefail

# shellcheck disable=SC1090
source "${RELAY_ALERT_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/relay-alert-lib.sh}"

TARGET_IP="${TARGET_IP:-169.58.119.163}"
TARGET_PORT="${TARGET_PORT:-443}"
SNI_HOSTS="${SNI_HOSTS:-datatalks.club www.datatalks.club}"
WARN_DAYS="${WARN_DAYS:-21}"
CRIT_DAYS="${CRIT_DAYS:-10}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-15}"
ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"
ALERT_OPS_TO="${ALERT_OPS_TO:-dev@dtcdev.click}"
ALERT_REPEAT_MIN="${ALERT_REPEAT_MIN:-240}"
STATE_DIR="${STATE_DIR:-$HOME/.local/state/apex-origin-tls-check}"
OPENSSL_BIN="${OPENSSL_BIN:-openssl}"
DRY_RUN="${DRY_RUN:-0}"
APEX_TLS_DRILL="${APEX_TLS_DRILL:-0}"
DIGEST_SCRIPT="${DIGEST_SCRIPT:-/usr/local/sbin/ops-daily-digest.sh}"
RUNBOOK_LINK="edge/origin-tls-enforce/APEX-TLS-RUNBOOK.md"

mkdir -p "$STATE_DIR"

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

NOW="${TLS_NOW:-$(date +%s)}"
case "$NOW" in ''|*[!0-9]*) NOW="$(date +%s)";; esac

# Infra alerts go ONLY to dev@dtcdev.click. Strip personal addresses.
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

for _dev_only_var in ALERT_TO ALERT_OPS_TO; do
  if [[ "${!_dev_only_var:-}" =~ ([Aa][Ll][Ee][Xx][Ee][Yy]@|[Aa][Ll][Ee][Xx][Ee][Yy]\.[Ss]\.[Gg][Rr][Ii][Gg][Oo][Rr][Ii][Ee][Vv]@|[Oo][Rr][Ii][Nn]@) ]]; then
    printf -v "$_dev_only_var" '%s' "$(dev_only_recipients "${!_dev_only_var}")"
  fi
done
unset _dev_only_var

enqueue_digest() {
  local src="$1" check="$2" sev="$3" summary="$4"
  if [[ -x "$DIGEST_SCRIPT" ]]; then
    "$DIGEST_SCRIPT" --enqueue "$src" "$check" "$sev" "$summary" 2>/dev/null || true
  fi
}

san_matches_host() {
  local san_text="$1" host="${2,,}"
  local token
  while IFS= read -r token; do
    token="${token,,}"
    token="${token#"${token%%[![:space:]]*}"}"
    token="${token%"${token##*[![:space:]]}"}"
    token="${token#dns:}"
    [[ -n "$token" ]] || continue
    if [[ "$token" == "$host" ]]; then
      return 0
    fi
  done < <(printf '%s\n' "$san_text" | tr ',' '\n')
  return 1
}

overall_sev="OK"
report_lines=()

if [[ "$APEX_TLS_DRILL" == "1" ]]; then
  overall_sev="CRIT"
  report_lines+=("DRILL: forced apex origin TLS expiry alert (no production impact)")
fi

for sni_host in $SNI_HOSTS; do
  s_out=""
  s_rc=0
  s_out="$(echo | timeout "$CONNECT_TIMEOUT" "$OPENSSL_BIN" s_client \
    -connect "${TARGET_IP}:${TARGET_PORT}" \
    -servername "$sni_host" \
    -verify_return_error 2>&1)" || s_rc=$?

  if [[ "$s_rc" -ne 0 ]] || ! printf '%s\n' "$s_out" | grep -q 'Verify return code: 0 (ok)'; then
    verify_line="$(printf '%s\n' "$s_out" | grep -m1 'Verify return code:' || echo "handshake_failed_rc=$s_rc")"
    overall_sev="CRIT"
    report_lines+=("CRIT host=${sni_host} target=${TARGET_IP}:${TARGET_PORT} verify=${verify_line}")
    continue
  fi

  cert_meta=""
  cert_rc=0
  cert_meta="$(printf '%s\n' "$s_out" | "$OPENSSL_BIN" x509 -noout \
    -subject -issuer -dates -fingerprint -sha256 -ext subjectAltName 2>&1)" || cert_rc=$?

  if [[ "$cert_rc" -ne 0 ]]; then
    overall_sev="CRIT"
    report_lines+=("CRIT host=${sni_host} target=${TARGET_IP}:${TARGET_PORT} error=x509_parse_failed")
    continue
  fi

  subject="$(printf '%s\n' "$cert_meta" | sed -n 's/^subject=//p' | head -n1)"
  issuer="$(printf '%s\n' "$cert_meta" | sed -n 's/^issuer=//p' | head -n1)"
  not_after_raw="$(printf '%s\n' "$cert_meta" | sed -n 's/^notAfter=//p' | head -n1)"
  fingerprint="$(printf '%s\n' "$cert_meta" | sed -n 's/^sha256 Fingerprint=//pi' | head -n1)"
  san_line="$(printf '%s\n' "$cert_meta" | grep -A1 'Subject Alternative Name' | tail -n1)"

  if ! san_matches_host "$san_line" "$sni_host"; then
    overall_sev="CRIT"
    report_lines+=("CRIT host=${sni_host} target=${TARGET_IP}:${TARGET_PORT} error=san_mismatch sans=${san_line} subject=${subject} issuer=${issuer} notAfter=${not_after_raw} sha256=${fingerprint}")
    continue
  fi

  not_after_epoch=""
  not_after_iso=""
  if not_after_epoch="$(date -u -d "$not_after_raw" +%s 2>/dev/null)"; then
    not_after_iso="$(date -u -d "@$not_after_epoch" '+%Y-%m-%dT%H:%M:%SZ')"
  else
    overall_sev="CRIT"
    report_lines+=("CRIT host=${sni_host} target=${TARGET_IP}:${TARGET_PORT} error=unparseable_notAfter raw=${not_after_raw}")
    continue
  fi

  rem_sec=$(( not_after_epoch - NOW ))
  rem_days=$(( rem_sec / 86400 ))

  host_sev="OK"
  if [[ "$rem_sec" -le 0 ]] || [[ "$rem_days" -le "$CRIT_DAYS" ]]; then
    host_sev="CRIT"
  elif [[ "$rem_days" -le "$WARN_DAYS" ]]; then
    host_sev="WARN"
  fi

  if [[ "$host_sev" == "CRIT" ]]; then
    overall_sev="CRIT"
  elif [[ "$host_sev" == "WARN" && "$overall_sev" == "OK" ]]; then
    overall_sev="WARN"
  fi

  report_lines+=("${host_sev} host=${sni_host} target=${TARGET_IP}:${TARGET_PORT} days_remaining=${rem_days} notAfter=${not_after_iso} issuer=\"${issuer}\" subject=\"${subject}\" sha256=${fingerprint} verify=ok")
done

summary_body="$(printf '%s\n' "${report_lines[@]}")"
for line in "${report_lines[@]}"; do
  log "$line"
done

state_file="${STATE_DIR}/status.state"
last_status="OK"
last_alert=0
if [[ -f "$state_file" ]]; then
  # shellcheck disable=SC1090
  source "$state_file" || true
  last_status="${STATUS:-OK}"
  last_alert="${LAST_ALERT:-0}"
fi

write_state() {
  local st="$1" al="$2"
  printf 'STATUS=%s\nLAST_ALERT=%s\n' "$st" "$al" > "${state_file}.tmp"
  mv "${state_file}.tmp" "$state_file"
}

renewal_guidance=$(cat <<EOF
Actionable root-safe rotation (existing DNS-01 procedure; do NOT mutate DNS or course routing, do NOT restart coolify-proxy):
1. Runbook: ${RUNBOOK_LINK}
2. Issue cert via DNS-01: certbot certonly --manual --preferred-challenges dns -d datatalks.club -d www.datatalks.club
3. Validate locally: python3 edge/origin-tls-enforce/install_apex_cert.py --validate-only --cert <fullchain.pem> --key <privkey.pem>
4. Root-safe install: python3 edge/origin-tls-enforce/install_apex_cert.py --apply --cert <fullchain.pem> --key <privkey.pem>
5. Verify SNI & origin guard: python3 edge/origin-tls-enforce/install_apex_cert.py --verify-sni && python3 edge/origin-tls-enforce/verify_origin.py
EOF
)

if [[ "$overall_sev" == "OK" ]]; then
  if [[ "$last_status" != "OK" ]]; then
    subject="[apex-origin-tls] RECOVERED: Contabo origin TLS healthy (${SNI_HOSTS})"
    body="$(printf 'Recovered on %s:\n\n%s\n' "$(hostname -f 2>/dev/null || hostname)" "$summary_body")"
    if [[ "$DRY_RUN" == "1" ]]; then
      log "DRY_RUN would send RECOVERED to ${ALERT_OPS_TO}: ${subject}"
    else
      if relay_send_alert "$ALERT_OPS_TO" "$subject" "$body"; then
        log "sent RECOVERED to ${ALERT_OPS_TO}"
      else
        log "WARN: failed to send RECOVERED via Relay"
      fi
      enqueue_digest "apex-origin-tls" "sni-expiry" "RECOVERED" "Contabo apex origin TLS recovered"
    fi
  fi
  if [[ "$DRY_RUN" != "1" ]]; then
    write_state "OK" 0
  fi
  exit 0
fi

# Non-OK (WARN or CRIT)
should_send=0
if [[ "$last_status" == "OK" ]]; then
  should_send=1
elif [[ "$last_status" == "WARN" && "$overall_sev" == "CRIT" ]]; then
  should_send=1
else
  elapsed_min=$(( (NOW - last_alert) / 60 ))
  if [[ "$elapsed_min" -ge "$ALERT_REPEAT_MIN" ]]; then
    should_send=1
  else
    log "dedupe: still ${overall_sev}, last alert ${elapsed_min}m ago (< ${ALERT_REPEAT_MIN}m)"
  fi
fi

target_rcpt="$ALERT_TO"
if [[ "$APEX_TLS_DRILL" == "1" ]]; then
  target_rcpt="$ALERT_OPS_TO"
fi

subject="[apex-origin-tls] ${overall_sev}: Contabo apex origin TLS (${TARGET_IP}:${TARGET_PORT})"
body="$(printf 'Host: %s\nTarget: %s:%s\nThresholds: warn<=%sd, crit<=%sd\n\n%s\n\n%s\n' \
  "$(hostname -f 2>/dev/null || hostname)" \
  "$TARGET_IP" "$TARGET_PORT" "$WARN_DAYS" "$CRIT_DAYS" \
  "$summary_body" "$renewal_guidance")"

if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY_RUN would_send=${should_send} to=${target_rcpt} subject=\"${subject}\""
  printf '%s\n' "$body"
  exit 2
fi

if [[ "$should_send" -eq 1 ]]; then
  if relay_send_alert "$target_rcpt" "$subject" "$body"; then
    log "sent ${overall_sev} alert to ${target_rcpt}"
    write_state "$overall_sev" "$NOW"
  else
    log "ERROR: failed to send ${overall_sev} alert via Relay"
    write_state "$overall_sev" "$last_alert"
  fi
  enqueue_digest "apex-origin-tls" "sni-expiry" "$overall_sev" "${overall_sev} on ${TARGET_IP}:${TARGET_PORT} (${SNI_HOSTS})"
else
  write_state "$overall_sev" "$last_alert"
fi

exit 1
