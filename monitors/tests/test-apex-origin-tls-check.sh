#!/usr/bin/env bash
# Unit tests for monitors/apex-origin-tls-check.sh (stubbed openssl & datamailer;
# no root, no network, no real mail).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO/monitors/apex-origin-tls-check.sh"
INSTALLER="$REPO/monitors/install-apex-origin-tls-check.sh"
CRON="$REPO/monitors/apex-origin-tls-check.cron"

PASS=0
FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }
check_grep() {
  if grep -qF "$2" "$1"; then pass "$3"; else fail "$3 (missing: $2)"; fi
}

# ---- T1: syntax ----
if bash -n "$SCRIPT" && bash -n "$INSTALLER"; then
  pass "T1 bash -n (monitor + installer)"
else
  fail "T1 bash -n"
fi

# ---- T2: safe defaults in repo ----
check_grep "$SCRIPT" 'TARGET_IP="${TARGET_IP:-169.58.119.163}"' "T2a pinned Contabo-A IP"
check_grep "$SCRIPT" 'SNI_HOSTS="${SNI_HOSTS:-datatalks.club www.datatalks.club}"' "T2b pinned SNI hosts"
check_grep "$SCRIPT" 'WARN_DAYS="${WARN_DAYS:-21}"' "T2c warn at 21 days"
check_grep "$SCRIPT" 'CRIT_DAYS="${CRIT_DAYS:-10}"' "T2d crit at 10 days"
check_grep "$SCRIPT" 'ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"' "T2e dev-only alert routing"
check_grep "$SCRIPT" 'RUNBOOK_LINK="edge/origin-tls-enforce/APEX-TLS-RUNBOOK.md"' "T2f runbook link"
check_grep "$CRON" '/usr/local/sbin/apex-origin-tls-check.sh' "T2g cron uses stable path"

# ---- Stub environment ----
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/stubbin" "$TMP/state"

cat > "$TMP/stubbin/datamailer" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${DATAMAILER_CONFIG:-}" == "$RELAY_CONFIG_EXPECTED" ]]
[[ -z "${DATAMAILER_API_KEY:-}" && -z "${DATAMAILER_URL:-}" ]]
echo "RELAY_ARGS: $*" >> "$MAILBOX"
cat >> "$MAILBOX"
echo "---MAIL-END---" >> "$MAILBOX"
EOF
chmod +x "$TMP/stubbin/datamailer"

cat > "$TMP/stubbin/openssl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
sub="$1"
shift
if [[ "$sub" == "s_client" ]]; then
  if [[ "${STUB_TLS_MODE:-ok}" == "untrusted" ]]; then
    echo "CONNECTED(00000003)"
    echo "-----BEGIN CERTIFICATE-----"
    echo "STUBCERT"
    echo "-----END CERTIFICATE-----"
    echo "Verify return code: 18 (self-signed certificate)"
    exit 1
  fi
  echo "CONNECTED(00000003)"
  echo "-----BEGIN CERTIFICATE-----"
  echo "STUBCERT"
  echo "-----END CERTIFICATE-----"
  echo "    Verify return code: 0 (ok)"
  exit 0
elif [[ "$sub" == "x509" ]]; then
  cat >/dev/null
  echo "subject=CN = datatalks.club"
  echo "issuer=C = US, O = Let's Encrypt, CN = YE1"
  echo "notBefore=Dec  5 15:11:49 2026 GMT"
  echo "notAfter=${STUB_NOT_AFTER:-Mar  5 15:11:48 2027 GMT}"
  echo "sha256 Fingerprint=DC:23:75:5D:5A:65:17:3D:52:15:B9:D8:52:AA:11:A6:FA:2B:BE:56:9F:01:B0:41:FA:A8:51:4C:D8:EB:B2:15"
  echo "X509v3 Subject Alternative Name: "
  echo "    ${STUB_SANS:-DNS:datatalks.club, DNS:www.datatalks.club}"
  exit 0
fi
exit 2
EOF
chmod +x "$TMP/stubbin/openssl"

export DATAMAILER_BIN="$TMP/stubbin/datamailer"
export RELAY_MONITOR_CONFIG="$TMP/relay.toml"
export RELAY_CONFIG_EXPECTED="$TMP/relay.toml"
: > "$RELAY_MONITOR_CONFIG"
export OPENSSL_BIN="$TMP/stubbin/openssl"
export DIGEST_SCRIPT="/nonexistent/digest"
export ALERT_TO="alexey@invalid.test,dev@invalid.test"
export ALERT_OPS_TO="alexey@invalid.test,dev@invalid.test"
export STATE_DIR="$TMP/state"
export MAILBOX="$TMP/mailbox"
export STUB_NOT_AFTER="Mar  5 15:11:48 2027 GMT"
NOT_AFTER_EPOCH="$(date -u -d "$STUB_NOT_AFTER" +%s)"

run_mon() {
  : > "$MAILBOX"
  TLS_NOW="$1" bash "$SCRIPT" >"$TMP/out" 2>&1
}

# ---- T3: 90 days remaining -> OK, no mail ----
if run_mon "$(( NOT_AFTER_EPOCH - 90 * 86400 ))"; then
  if [[ ! -s "$MAILBOX" ]] && grep -q "OK host=datatalks.club" "$TMP/out" && grep -q "OK host=www.datatalks.club" "$TMP/out"; then
    pass "T3 90d remaining -> OK, no mail"
  else
    fail "T3 unexpected mail or output"
  fi
else
  fail "T3 expected exit 0"
fi

# ---- T4: 21 days remaining -> WARN, mail to dev@ only, runbook included ----
if run_mon "$(( NOT_AFTER_EPOCH - 21 * 86400 ))"; then
  fail "T4 expected non-zero exit at 21d"
else
  if grep -q '\[apex-origin-tls\] WARN:' "$MAILBOX" \
    && grep -q 'dev@invalid.test' "$MAILBOX" \
    && ! grep -q 'alexey@invalid.test' "$MAILBOX" \
    && grep -q 'edge/origin-tls-enforce/APEX-TLS-RUNBOOK.md' "$MAILBOX"; then
    pass "T4 21d remaining -> WARN, dev-only mail with runbook"
  else
    fail "T4 WARN mail assertions failed"; cat "$MAILBOX"
  fi
fi

# ---- T5: dedupe while still WARN ----
if run_mon "$(( NOT_AFTER_EPOCH - 21 * 86400 + 3600 ))"; then
  fail "T5 expected non-zero exit"
else
  if [[ ! -s "$MAILBOX" ]] && grep -q 'dedupe: still WARN' "$TMP/out"; then
    pass "T5 WARN deduped within ALERT_REPEAT_MIN"
  else
    fail "T5 expected dedupe"
  fi
fi

# ---- T6: escalation WARN -> CRIT at 10 days ----
if run_mon "$(( NOT_AFTER_EPOCH - 10 * 86400 ))"; then
  fail "T6 expected non-zero exit at 10d"
else
  if grep -q '\[apex-origin-tls\] CRIT:' "$MAILBOX"; then
    pass "T6 10d remaining -> escalates to CRIT immediately"
  else
    fail "T6 expected CRIT escalation"; cat "$MAILBOX"
  fi
fi

# ---- T7: recovery CRIT -> OK ----
if run_mon "$(( NOT_AFTER_EPOCH - 89 * 86400 ))"; then
  if grep -q '\[apex-origin-tls\] RECOVERED:' "$MAILBOX"; then
    pass "T7 recovery sends RECOVERED mail"
  else
    fail "T7 expected RECOVERED mail"; cat "$MAILBOX"
  fi
else
  fail "T7 expected exit 0"
fi

# ---- T8: untrusted CA -> CRIT ----
rm -f "$STATE_DIR/status.state"
if STUB_TLS_MODE=untrusted run_mon "$(( NOT_AFTER_EPOCH - 89 * 86400 ))"; then
  fail "T8 expected non-zero on untrusted CA"
else
  if grep -q '\[apex-origin-tls\] CRIT:' "$MAILBOX" && grep -q 'Verify return code: 18' "$MAILBOX"; then
    pass "T8 untrusted CA -> CRIT"
  else
    fail "T8 untrusted CA assertions failed"
  fi
fi

# ---- T9: SAN mismatch -> CRIT ----
rm -f "$STATE_DIR/status.state"
if STUB_SANS="DNS:datatalks.club" run_mon "$(( NOT_AFTER_EPOCH - 89 * 86400 ))"; then
  fail "T9 expected non-zero on SAN mismatch"
else
  if grep -q 'error=san_mismatch' "$TMP/out" && grep -q '\[apex-origin-tls\] CRIT:' "$MAILBOX"; then
    pass "T9 SAN mismatch -> CRIT"
  else
    fail "T9 SAN mismatch assertions failed"
  fi
fi

# ---- T10: DRY_RUN=1 exits 2 and sends no mail ----
rm -f "$STATE_DIR/status.state"
rc=0
: > "$MAILBOX"
DRY_RUN=1 TLS_NOW="$(( NOT_AFTER_EPOCH - 5 * 86400 ))" bash "$SCRIPT" >"$TMP/out" 2>&1 || rc=$?
if [[ "$rc" -eq 2 ]] && [[ ! -s "$MAILBOX" ]]; then
  pass "T10 DRY_RUN=1 exits 2 and sends no mail"
else
  fail "T10 DRY_RUN=1 rc=$rc"
fi

echo "SUMMARY: PASS=$PASS FAIL=$FAILN"
[[ "$FAILN" -eq 0 ]]
