#!/usr/bin/env bash
# Live website dump freshness on contabo-c (DUMP_NESTED=1) and the contabo-b
# default that no longer expects `website`.
#
# 2026-12-24: the website primary had moved to pg-website on contabo-c, but
# contabo-c ran SKIP_BACKUP_CHECKS=1 and contabo-b's default EXPECT_DBS kept
# dump-website green on the dump of a leftover copy. These cases pin:
# - a fresh dump in <DUMP_DIR>/YYYY/MM/DD/ is OK
# - a stale one FAILs and pages
# - a file in a dot-named staging dir (a dump still being written, or one
#   that keeps failing) never counts as fresh
# - explicit empty WAL_STACKS= runs no WAL check
# - the default EXPECT_DBS does not include website
set -euo pipefail
SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/coolify-healthcheck.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/wal" "$TMP/flat"
cat > "$TMP/bin/hostname" <<'STUB'
#!/usr/bin/env bash
echo contabo-c
STUB
cat > "$TMP/bin/datamailer" <<'STUB'
#!/usr/bin/env bash
echo "RELAY_ARGS: $*" >> "$TEST_MAIL"
cat >> "$TEST_MAIL"
STUB
chmod +x "$TMP/bin/hostname" "$TMP/bin/datamailer"
export DATAMAILER_BIN="$TMP/bin/datamailer"
export RELAY_MONITOR_CONFIG="$TMP/relay.toml"

LIVE="$TMP/website-primary/coolify/postgres/pg-website/website"
DAY="$LIVE/2026/12/24"
mkdir -p "$DAY" "$LIVE/2026/12/23"
DUMP="$DAY/website-pg-website-20261224T023001+0100.dump.gz"
head -c 4096 /dev/zero > "$DUMP"
head -c 4096 /dev/zero > "$LIVE/2026/12/23/website-pg-website-20261223T023001+0100.dump.gz"
touch -d '26 hours ago' "$LIVE/2026/12/23/website-pg-website-20261223T023001+0100.dump.gz"

run() {
  # $1=state dir; remaining args: extra env assignments
  local state="$1"; shift
  mkdir -p "$TMP/$state"
  env -u RETIRED_DUMP_DBS -u EXPECT_DBS -u DUMP_NESTED -u WAL_STACKS \
    PATH="$TMP/bin:$PATH" TEST_MAIL="$TMP/mail" \
    COOLIFY_HEALTHCHECK_ENV_FILE="$TMP/absent-env" STATE_DIR="$TMP/$state" LOCK_FILE="$TMP/lock" \
    SKIP_BACKUP_CHECKS=0 WAL_SHIPPER_STATE_DIR="$TMP/wal" WAL_IDLE_VERIFY=0 \
    SKIP_PG_SHARED=1 SKIP_PG_RELAY=1 SKIP_DISK_CHECK=1 SKIP_CREATED_CHECK=1 \
    PG_SHARED_CONTAINER=unused PG_RELAY_CONTAINER=unused \
    APP_URLS= CONTENT_CHECKS= LATENCY_PROBES= LATENCY_PUSH_ENABLED=0 \
    ALERT_TO=test@invalid DIGEST_SCRIPT="$TMP/no-digest" \
    "$@" bash "$SCRIPT" > "$TMP/log" 2>&1
}
live() { local state="$1"; shift; run "$state" EXPECT_DBS=website DUMP_NESTED=1 DUMP_DIR="$LIVE" WAL_STACKS= "$@"; }

# 1. Real state: fresh dump in today's date directory -> green, no mail, no WAL check.
: > "$TMP/mail"
live c && rc=0 || rc=$?
[[ "$rc" == 0 ]] || { cat "$TMP/log"; echo 'FAIL fresh nested dump did not pass'; exit 1; }
grep -q 'OK check=dump-website: website-pg-website-20261224T023001+0100.dump.gz age=' "$TMP/log"
! grep -q 'check=wal-' "$TMP/log"
grep -q 'ALL_OK' "$TMP/log"
test ! -s "$TMP/mail"
echo 'PASS fresh nested live dump is green (and WAL_STACKS= runs no WAL check)'

# 2. Stale input: newest dump is 40h old -> FAIL + one page naming the file.
touch -d '40 hours ago' "$DUMP"
touch -d '64 hours ago' "$LIVE/2026/12/23/website-pg-website-20261223T023001+0100.dump.gz"
if live c; then cat "$TMP/log"; echo 'FAIL stale nested dump passed'; exit 1; fi
grep -Eq 'FAIL check=dump-website: age=[0-9]+s > 129600s file=website-pg-website-20261224T023001\+0100\.dump\.gz' "$TMP/log"
grep -q 'RELAY_ARGS: send --from alerts --to test@invalid --subject .* FAIL (dump-website)' "$TMP/mail"
grep -q 'Dump for db=website is stale: website-pg-website-20261224T023001+0100.dump.gz' "$TMP/mail"
grep -q '^STATUS=FAIL$' "$TMP/c/dump-website.state"
echo 'PASS stale nested live dump goes red and pages'

# 3. A fresh file in a dot-named staging dir must not hide the stale dump.
mkdir -p "$LIVE/.stage.AbC123" "$LIVE/2026/12/24/.partial"
head -c 4096 /dev/zero > "$LIVE/.stage.AbC123/website-pg-website-20261225T023001+0100.dump.gz"
head -c 4096 /dev/zero > "$LIVE/2026/12/24/.partial/website-pg-website-20261225T023002+0100.dump.gz"
if live c2; then cat "$TMP/log"; echo 'FAIL staging file counted as a fresh dump'; exit 1; fi
grep -Eq 'FAIL check=dump-website: age=[0-9]+s > 129600s file=website-pg-website-20261224T023001\+0100\.dump\.gz' "$TMP/log"
echo 'PASS dump still being written (dot staging dir) is not counted as fresh'

# 4. No dump at all under the nested dir -> FAIL (missing), not a silent pass.
if live c3 DUMP_DIR="$TMP/nowhere"; then cat "$TMP/log"; echo 'FAIL missing nested dir passed'; exit 1; fi
grep -q 'FAIL check=dump-website: no local .dump.gz under' "$TMP/log"
echo 'PASS missing nested dump dir goes red'

# 5. Back to fresh -> green again.
touch "$DUMP"
live c4 || { cat "$TMP/log"; echo 'FAIL refreshed dump did not pass'; exit 1; }
grep -q 'OK check=dump-website' "$TMP/log"
echo 'PASS refreshed dump is green again'

# 6. contabo-b default: website is not expected, so a leftover (even fresh)
# website dump is not evaluated and cannot report a green dump-website.
for db in aisl website relay; do
  head -c 2048 /dev/zero > "$TMP/flat/${db}-pg-x-$(date -u '+%Y%m%dT%H%M').dump.gz"
done
date -u '+%Y-%m-%dT%H:%M:%SZ' > "$TMP/wal/last-success-pg-shared"
: > "$TMP/mail"
run b DUMP_DIR="$TMP/flat" || { cat "$TMP/log"; echo 'FAIL default flat config did not pass'; exit 1; }
grep -q 'OK check=dump-aisl' "$TMP/log"
grep -q 'OK check=dump-relay' "$TMP/log"
grep -q 'OK check=wal-pg-shared' "$TMP/log"
! grep -q 'check=dump-website' "$TMP/log"
test ! -e "$TMP/b/dump-website.state"
test ! -s "$TMP/mail"
echo 'PASS default EXPECT_DBS (contabo-b) no longer evaluates the leftover website dump'

# 7. Flat lookup is unchanged: a dump in a subdirectory is not picked up without DUMP_NESTED.
mkdir -p "$TMP/flat2/manual-1"
head -c 2048 /dev/zero > "$TMP/flat2/manual-1/aisl-pg-x-20261224T0230.dump.gz"
if run b2 DUMP_DIR="$TMP/flat2" EXPECT_DBS=aisl; then cat "$TMP/log"; echo 'FAIL flat lookup descended into a subdirectory'; exit 1; fi
grep -q 'FAIL check=dump-aisl: no local .dump.gz' "$TMP/log"
echo 'PASS flat layout still ignores subdirectories'

# 8. contabo-c WAL marker (written by backups/dtc-website-backup.sh): fresh is
# green; a 40-min-old marker with an unverifiable archiver fails closed and pages.
date -u '+%Y-%m-%dT%H:%M:%SZ' > "$TMP/wal/last-success-pg-website"
: > "$TMP/mail"
live w WAL_STACKS=pg-website PG_WEBSITE_CONTAINER=pg-website PGUSER_WEBSITE=pgadmin \
  || { cat "$TMP/log"; echo 'FAIL fresh pg-website WAL marker did not pass'; exit 1; }
grep -q 'OK check=wal-pg-website: last=' "$TMP/log"
test ! -s "$TMP/mail"
date -u -d '40 minutes ago' '+%Y-%m-%dT%H:%M:%SZ' > "$TMP/wal/last-success-pg-website"
if live w WAL_STACKS=pg-website PG_WEBSITE_CONTAINER=pg-website PGUSER_WEBSITE=pgadmin WAL_IDLE_VERIFY=1; then
  cat "$TMP/log"; echo 'FAIL stale pg-website WAL marker passed'; exit 1
fi
grep -Eq 'FAIL check=wal-pg-website: age=[0-9]+s > 1200s' "$TMP/log"
grep -q 'RELAY_ARGS: send --from alerts --to test@invalid --subject .* FAIL (wal-pg-website)' "$TMP/mail"
echo 'PASS pg-website WAL marker: fresh is green, stale + unverifiable archiver pages'

# Direct S3 check: confirm the unknown streak, route only to dev@, and keep a
# stale response in the same incident through the normal escalation deadline.
cat > "$TMP/bin/website-backup-s3" <<'STUB'
#!/usr/bin/env bash
cat "$TEST_WEBSITE_RESPONSE"
STUB
cat > "$TMP/bin/msmtp" <<'STUB'
#!/usr/bin/env bash
printf 'SMTP_ARGS: %s\n' "$*" >> "$TEST_MAIL"
cat >> "$TEST_MAIL"
STUB
cat > "$TMP/bin/date" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == '+%s' ]]; then
  cat "$TEST_WEBSITE_CLOCK"
else
  exec /bin/date "$@"
fi
STUB
chmod +x "$TMP/bin/website-backup-s3" "$TMP/bin/msmtp" "$TMP/bin/date"
export TEST_WEBSITE_RESPONSE="$TMP/website-response" TEST_WEBSITE_CLOCK="$TMP/website-clock"
export WEBSITE_BACKUP_S3=1 WEBSITE_BACKUP_PROBE="$TMP/bin/website-backup-s3"
export ALERT_FROM=wrong@invalid
now="$(date +%s)"
printf '%s\n' "$now" > "$TEST_WEBSITE_CLOCK"
printf '{"dump":{"state":"unknown","reason":"AccessDenied"}}\n' > "$TEST_WEBSITE_RESPONSE"
: > "$TMP/mail"
live s3
grep -q 'consecutive unknown reads: 1' "$TMP/log"
test ! -s "$TMP/mail"
if live s3; then echo 'FAIL second unknown passed'; exit 1; fi
grep -q 'consecutive unknown reads: 2' "$TMP/log"
printf '%s\n' "$(( now + 3600 ))" > "$TEST_WEBSITE_CLOCK"
printf '{"dump":{"state":"confirmed","timestamp":%s,"bytes":4096,"key":"stale"}}\n' "$(( now - 93600 ))" > "$TEST_WEBSITE_RESPONSE"
if live s3; then echo 'FAIL stale S3 dump passed'; exit 1; fi
grep -q 'HOLD check=dump-website' "$TMP/log"
printf '{"dump":{"state":"confirmed","timestamp":%s,"bytes":4096,"key":"fresh"}}\n' "$(( now + 3600 ))" > "$TEST_WEBSITE_RESPONSE"
live s3
[[ "$(grep -c '^SMTP_ARGS:' "$TMP/mail")" == 1 ]]
printf '%s\n' "$(( now + 3900 ))" > "$TEST_WEBSITE_CLOCK"
live s3
live s3
[[ "$(grep -c '^SMTP_ARGS:.*-f alerts@dtcdev.click -- dev@dtcdev.click$' "$TMP/mail")" == 2 ]]
[[ "$(grep -c '^SMTP_ARGS:' "$TMP/mail")" == 2 ]]
[[ "$(grep -c '^Subject: .* FAIL (dump-website)' "$TMP/mail")" == 1 ]]
[[ "$(grep -c '^Subject: .* RECOVERED (svc-dump-website)' "$TMP/mail")" == 1 ]]
echo 'PASS website S3 alert sends once after two unknown reads and recovers once after continuous green'
