#!/usr/bin/env bash
# Offline test for STANDBY_CHECKS / SLOT_CHECKS in coolify-healthcheck.sh (78768c42).
# Runs the real script with a stub docker that returns canned psql rows.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../coolify-healthcheck.sh"
PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == "ps" ]] && exit 0
[[ "${1:-}" == "exec" ]] || exit 0
for a in "$@"; do
  case "$a" in
    *pg_stat_wal_receiver*) echo "${STUB_STANDBY_ROW}"; exit "${STUB_RC:-0}";;
    *pg_replication_slots*) [[ -n "${STUB_SLOT_ROW}" ]] && echo "${STUB_SLOT_ROW}"; exit 0;;
  esac
done
exit 0
STUB
for b in curl msmtp sendmail; do printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/$b"; done
chmod +x "$TMP/bin/"*
run() { # env assignments... -> output
  local st; st="$(mktemp -d "$TMP/st.XXXX")"
  env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" COOLIFY_HEALTHCHECK_ENV_FILE=/nonexistent \
    STATE_DIR="$st" LOCK_FILE="$st/lock" LOG_FILE="$st/log" SKIP_PG_SHARED=1 SKIP_PG_RELAY=1 \
    SKIP_BACKUP_CHECKS=1 SKIP_DISK_CHECK=1 SKIP_PUBLIC_HTTP_CHECKS=1 ALERT_TO=dev@example.invalid \
    RELAY_ALERTS_URL= SES_SMTP_HOST= PG_SHARED_CONTAINER=fake-shared "$@" bash "$SCRIPT" 2>&1 || true
}
expect() { # label pattern output
  if grep -qE "$2" <<<"$3"; then pass "$1"; else fail "$1 (want /$2/)"; echo "$3" | tail -5; fi
}
o=$(run STANDBY_CHECKS="website=pg-website" STUB_STANDBY_ROW="t|streaming|0|4")
expect "standby healthy -> OK" 'OK check=pgstandby-website: streaming' "$o"
o=$(run STANDBY_CHECKS="website=pg-website" STUB_STANDBY_ROW="f|none|0|-1")
expect "promoted standby -> FAIL" 'FAIL check=pgstandby-website: not in recovery' "$o"
o=$(run STANDBY_CHECKS="website=pg-website" STUB_STANDBY_ROW="t|waiting|0|4")
expect "receiver not streaming -> FAIL" "FAIL check=pgstandby-website: WAL receiver status 'waiting'" "$o"
o=$(run STANDBY_CHECKS="website=pg-website:1000" STUB_STANDBY_ROW="t|streaming|5000|4")
expect "replay gap over custom limit -> FAIL" 'FAIL check=pgstandby-website: replay gap 5000 bytes > 1000' "$o"
o=$(run STANDBY_CHECKS="website=pg-website" STUB_STANDBY_ROW="t|streaming|0|900")
expect "silent primary -> FAIL" 'FAIL check=pgstandby-website: no message from the primary for 900s' "$o"
o=$(run STANDBY_CHECKS="website=pg-website" STUB_STANDBY_ROW="psql: error" STUB_RC=2)
expect "standby unreachable -> FAIL" 'FAIL check=pgstandby-website: query via pg-website: rc=2' "$o"
o=$(run SLOT_CHECKS="website_a_target" STUB_SLOT_ROW="t|reserved|30000")
expect "slot healthy -> OK" 'OK check=pgslot-website_a_target: active' "$o"
o=$(run SLOT_CHECKS="website_a_target" STUB_SLOT_ROW="")
expect "slot missing -> FAIL" 'FAIL check=pgslot-website_a_target: slot missing' "$o"
o=$(run SLOT_CHECKS="website_a_target" STUB_SLOT_ROW="f|extended|30000")
expect "slot inactive -> FAIL" 'FAIL check=pgslot-website_a_target: slot inactive' "$o"
o=$(run SLOT_CHECKS="website_a_target:100" STUB_SLOT_ROW="t|reserved|30000")
expect "slot retention over limit -> FAIL" 'FAIL check=pgslot-website_a_target: retains 30000 bytes of WAL > 100' "$o"
o=$(run SLOT_CHECKS="website_a_target" STUB_SLOT_ROW="t|lost|-1")
expect "lost slot -> FAIL" 'FAIL check=pgslot-website_a_target: wal_status lost' "$o"
echo "passed=$PASS failed=$FAILN"
[[ "$FAILN" -eq 0 ]]
