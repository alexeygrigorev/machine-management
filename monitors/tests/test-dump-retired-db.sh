#!/usr/bin/env bash
# Retired dump DBs (RETIRED_DUMP_DBS, default cmp): never expected, and an
# already-open dump-<db> incident closes with one RECOVERED (intake e0a31656:
# cmp was dropped 2026-12-14 but dump-cmp paged for days).
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/coolify-healthcheck.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/dumps" "$TMP/wal"
cat > "$TMP/bin/hostname" <<'STUB'
#!/usr/bin/env bash
echo vmd210005
STUB
cat > "$TMP/bin/datamailer" <<'STUB'
#!/usr/bin/env bash
echo "RELAY_ARGS: $*" >> "$TEST_MAIL"
cat >> "$TEST_MAIL"
STUB
chmod +x "$TMP/bin/hostname" "$TMP/bin/datamailer"
export DATAMAILER_BIN="$TMP/bin/datamailer"
export RELAY_MONITOR_CONFIG="$TMP/relay.toml"
# Healthy, fresh artifacts for the DBs that still exist (and a fresh WAL marker).
date -u '+%Y-%m-%dT%H:%M:%SZ' > "$TMP/wal/last-success-pg-shared"
for db in aisl website relay; do
  printf 'x%.0s' $(seq 1 2048) > "$TMP/dumps/${db}-pg-x-$(date -u '+%Y%m%dT%H%M').dump.gz"
done

run() {
  # $1=state dir; remaining args: extra env assignments
  local state="$1"; shift
  mkdir -p "$TMP/$state"
  env -u RETIRED_DUMP_DBS -u EXPECT_DBS PATH="$TMP/bin:$PATH" TEST_MAIL="$TMP/mail" \
    COOLIFY_HEALTHCHECK_ENV_FILE="$TMP/absent-env" STATE_DIR="$TMP/$state" LOCK_FILE="$TMP/lock" \
    SKIP_BACKUP_CHECKS=0 DUMP_DIR="$TMP/dumps" WAL_SHIPPER_STATE_DIR="$TMP/wal" \
    WAL_STACKS=pg-shared WAL_IDLE_VERIFY=0 \
    SKIP_PG_SHARED=1 SKIP_PG_RELAY=1 SKIP_DISK_CHECK=1 SKIP_CREATED_CHECK=1 \
    PG_SHARED_CONTAINER=unused PG_RELAY_CONTAINER=unused \
    APP_URLS= CONTENT_CHECKS= LATENCY_PROBES= LATENCY_PUSH_ENABLED=0 \
    ALERT_TO=test@invalid DIGEST_SCRIPT="$TMP/no-digest" \
    "$@" bash "$SCRIPT" > "$TMP/log" 2>&1
}

# Default config: cmp is not expected at all — no check, no mail.
run fresh && rc=0 || rc=$?
[[ "$rc" == 0 ]] || { cat "$TMP/log"; echo 'FAIL default config did not pass'; exit 1; }
! grep -q 'check=dump-cmp' "$TMP/log"
grep -q 'OK check=dump-aisl' "$TMP/log"
test ! -s "$TMP/mail"
test ! -e "$TMP/fresh/dump-cmp.state"
echo 'PASS default config does not expect the dropped cmp DB'

# Missing-dump detection still pages for a DB that is not retired.
if run live EXPECT_DBS="cmp aisl" RETIRED_DUMP_DBS=; then
  cat "$TMP/log"; echo 'FAIL missing cmp dump passed while not retired'; exit 1
fi
grep -q 'FAIL check=dump-cmp: no local .dump.gz' "$TMP/log"
grep -q 'RELAY_ARGS: send --from alerts --to test@invalid --subject .* FAIL (dump-cmp)' "$TMP/mail"
grep -q '^STATUS=FAIL$' "$TMP/live/dump-cmp.state"
grep -q '^OPEN=1$' "$TMP/live/svc-dump-cmp.incident"
echo 'PASS a non-retired missing dump still opens an incident'

# Old env file still lists cmp; default retirement holds the incident green
# without a new FAIL/ESCALATION ...
: > "$TMP/mail"
run live EXPECT_DBS="cmp aisl website relay" || { cat "$TMP/log"; echo 'FAIL retired run failed'; exit 1; }
grep -q 'RETIRED check=dump-cmp: db=cmp is retired' "$TMP/log"
! grep -q 'FAIL check=dump-cmp' "$TMP/log"
grep -q "incident held open" "$TMP/log"
grep -q '^STATUS=OK$' "$TMP/live/dump-cmp.state"
test ! -s "$TMP/mail"
echo 'PASS retired cmp stops failing even when the env still lists it'

# ... then closes it with exactly one RECOVERED once green long enough.
run live EXPECT_DBS="cmp aisl website relay" INCIDENT_GREEN_SEC=0 || { cat "$TMP/log"; exit 1; }
grep -q 'RELAY_ARGS: send --from alerts --to test@invalid --subject .* RECOVERED (svc-dump-cmp)' "$TMP/mail"
[[ "$(grep -c '^RELAY_ARGS' "$TMP/mail")" == 1 ]]
grep -q '^OPEN=0$' "$TMP/live/svc-dump-cmp.incident"
test -e "$TMP/live/dump-cmp.state"
! grep -q 'PRUNE check=dump-cmp' "$TMP/log"
: > "$TMP/mail"
run live INCIDENT_GREEN_SEC=0 || { cat "$TMP/log"; exit 1; }
test ! -s "$TMP/mail"
echo 'PASS retired incident closes with one RECOVERED, then stays quiet'
