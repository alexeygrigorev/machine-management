#!/usr/bin/env bash
# Host selection, missing-path paging, and retirement/retry of wrong-host FAILs.
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/coolify-healthcheck.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/hostname" <<'STUB'
#!/usr/bin/env bash
echo "$TEST_HOST"
STUB
cat > "$TMP/bin/datamailer" <<'STUB'
#!/usr/bin/env bash
echo "RELAY_ARGS: $*" >> "$TEST_MAIL"
cat >> "$TEST_MAIL"
[[ "${TEST_MAIL_FAIL:-0}" == 0 ]]
STUB
# The healthcheck falls back to direct SES (msmtp, else sendmail) when Relay
# delivery fails. Without these stubs the "mail failure" case used the host's
# real msmtp: on a box with a working `alerts` account (the Hetzner operator
# box) the fallback delivered, the run passed, and the test both failed and
# handed a real message for test@invalid to SES. Stub both, same failure switch.
for mta in msmtp sendmail; do
  cat > "$TMP/bin/$mta" <<'STUB'
#!/usr/bin/env bash
echo "FALLBACK_MTA_ARGS: $(basename "$0") $*" >> "$TEST_MAIL"
cat >> "$TEST_MAIL"
[[ "${TEST_MAIL_FAIL:-0}" == 0 ]]
STUB
  chmod +x "$TMP/bin/$mta"
done
chmod +x "$TMP/bin/hostname" "$TMP/bin/datamailer"
export DATAMAILER_BIN="$TMP/bin/datamailer"
export RELAY_MONITOR_CONFIG="$TMP/relay.toml"
run() {
  local host="$1" state="$2" skip="$3"
  mkdir -p "$TMP/$state"
  env -u SKIP_BACKUP_CHECKS PATH="$TMP/bin:$PATH" TEST_HOST="$host" \
    TEST_MAIL="$TMP/mail" TEST_MAIL_FAIL="${TEST_MAIL_FAIL:-0}" \
    COOLIFY_HEALTHCHECK_ENV_FILE="$TMP/env" STATE_DIR="$TMP/$state" LOCK_FILE="$TMP/lock" \
    DUMP_DIR="$TMP/missing-dumps" WAL_SHIPPER_STATE_DIR="$TMP/missing-wal" \
    EXPECT_DBS=missing WAL_STACKS=pg-shared WAL_IDLE_VERIFY=0 \
    SKIP_PG_SHARED=1 SKIP_PG_RELAY=1 SKIP_DISK_CHECK=1 SKIP_CREATED_CHECK=1 \
    PG_SHARED_CONTAINER=unused PG_RELAY_CONTAINER=unused \
    APP_URLS= CONTENT_CHECKS= LATENCY_PROBES= LATENCY_PUSH_ENABLED=0 \
    ALERT_TO=test@invalid DRILL_MODE=1 DIGEST_SCRIPT="$TMP/no-digest" \
    bash -c '[[ "$1" == unset ]] || export SKIP_BACKUP_CHECKS="$1"; exec bash "$2"' _ "$skip" "$SCRIPT" > "$TMP/log" 2>&1
}
run RMTHZ operator unset
! grep -q 'check=dump-\|check=wal-' "$TMP/log"
test ! -f "$TMP/mail"
echo 'PASS RMTHZ skips absent local paths without mail'
for host in vmd210005 contabo-b; do
  if run "$host" data unset; then echo 'FAIL missing backups passed'; exit 1; fi
  grep -q 'FAIL check=dump-missing' "$TMP/log"
  grep -q 'FAIL check=wal-pg-shared' "$TMP/log"
done
echo 'PASS data host still alerts when both directories disappear'
rm -f "$TMP/mail"
if run RMTHZ drill 0; then echo 'FAIL missing-path drill passed'; exit 1; fi
grep -q 'RELAY_ARGS: send --from alerts --to test@invalid --subject .* FAIL (dump-missing)' "$TMP/mail"
grep -q 'RELAY_ARGS: send --from alerts --to test@invalid --subject .* FAIL (wal-pg-shared)' "$TMP/mail"
echo 'PASS explicit missing-path drill alerts through captured MTA'
# Reuse actual FAIL state created by the dry run; failed recovery must retry.
: > "$TMP/mail"
if TEST_MAIL_FAIL=1 run RMTHZ drill unset; then echo 'FAIL mail failure passed'; exit 1; fi
grep -q '^STATUS=FAIL$' "$TMP/drill/dump-missing.state"
# Both transports were tried and both failed: Relay first, then the SES fallback.
grep -q 'RELAY_ARGS: send .* RECOVERED (dump-missing)' "$TMP/mail"
grep -q '^FALLBACK_MTA_ARGS: msmtp ' "$TMP/mail"
: > "$TMP/mail"
run RMTHZ drill unset
! grep -q '^FALLBACK_MTA_ARGS' "$TMP/mail"
grep -q 'RELAY_ARGS: send --from alerts --to test@invalid --subject .* RECOVERED (dump-missing)' "$TMP/mail"
grep -q 'Local backup check retired on RMTHZ' "$TMP/mail"
grep -q '^STATUS=OK$' "$TMP/drill/dump-missing.state"
grep -q '^STATUS=OK$' "$TMP/drill/wal-pg-shared.state"
: > "$TMP/mail"
run RMTHZ drill unset
test ! -s "$TMP/mail"
echo 'PASS wrong-host retirement sends recovery, retries failed delivery, then stays quiet'
run vmd210005 explicit-skip 1
grep -q 'SKIP_BACKUP_CHECKS=1' "$TMP/log"
echo 'PASS explicit skip remains supported'
