#!/usr/bin/env bash
# contabo-a, as root. Switch the website primary from pg-shared (contabo-b) to the local standby inside one
# PgBouncer PAUSE:  PAUSE -> B LSN -> replay catch-up -> pg_promote -> publication + logical slot -> repoint -> RESUME.
# Writes are held for the whole sequence (target 1-3 s); queries wait in PgBouncer, nothing fails.
#
#   MODE=check ./cutover.sh                                  # preflight only (default), changes nothing
#   MODE=execute CUTOVER_CONFIRM=yes BACKUP_REF=<path|s3 key> ./cutover.sh
# Prod defaults; the dev rehearsal overrides:
#   DB=website_dev PGB_FILTER=website-pgbouncer-dev TARGET=pg-website-rehearsal PUB=website_dev_rev ...
# Safe abort points: anything before pg_promote -> RESUME on B, nothing changed. After pg_promote but before
# RESUME no write has reached the target yet, so "RESUME without repoint" keeps the site on B with zero loss
# (the promoted target must then be rebuilt). The script does exactly that if any step after promote fails.
# Runbook: deployments/website-db-move/RUNBOOK.md
set -uo pipefail
# RETIRED 2026-12-16: the website primary is pg-website on contabo-c and production reaches it directly; the
# `website` database left in pg-shared on contabo-b is a read-only leftover (default_transaction_read_only=on since
# 2026-12-24). Running this against production would point it at a retired database, as the stale pooler env did
# on 2026-12-15. Kept as the record of the 2026-12 move; it refuses DB=website.
if [[ "${DB:-website}" == website && "${I_KNOW_THE_WEBSITE_PRIMARY_MOVED_TO_CONTABO_C:-}" != yes ]]; then
  echo "ABORT: retired script: the website primary is pg-website on contabo-c (see RUNBOOK.md, 'Status')." >&2
  exit 64
fi
MODE="${MODE:-check}"
DB="${DB:-website}"                          # PgBouncer database name = Postgres database name
PGB_FILTER="${PGB_FILTER:-website-pgbouncer-prod}"
TARGET="${TARGET:-pg-website}"               # local standby container (also its coolify DNS name)
PUB="${PUB:-website_rev}"                    # publication + logical slot name on the new primary
MAX_GAP_BYTES="${MAX_GAP_BYTES:-16777216}"   # preflight: standby must be within 16 MiB of B
CATCHUP_TIMEOUT_S="${CATCHUP_TIMEOUT_S:-10}"
PAUSE_TIMEOUT_S="${PAUSE_TIMEOUT_S:-15}"
WINDOW="${WINDOW:-02:00-04:00}"              # Europe/Berlin; IGNORE_WINDOW=1 for the dev rehearsal
log() { printf '%s %s\n' "$(date -u '+%H:%M:%S.%3N')" "$*"; }
die() { log "ABORT: $*"; exit 1; }
ms() { echo $(( ($(date +%s%N) - $1) / 1000000 )); }
[[ "$DB" =~ ^[a-z0-9_]+$ && "$PUB" =~ ^[a-z0-9_]+$ && "$TARGET" =~ ^[a-z0-9-]+$ ]] || die "bad DB/PUB/TARGET"

PGB=$(docker ps -q --filter "name=${PGB_FILTER}" | head -1)
[[ -n "$PGB" ]] || die "no running PgBouncer container matching ${PGB_FILTER}"
pgb()  { docker exec "$PGB" psql -h /tmp -p 6432 -U pgb_admin pgbouncer -XAtq -F'|' -c "$1"; }
tsql() { docker exec -u postgres "$TARGET" psql -XAtq -U pgadmin -d "$1" -v ON_ERROR_STOP=1 -c "$2"; }
RPW=$(grep -oP "primary_conninfo = '.*?password=\K[^ ']+" "/srv/${TARGET}/postgresql.auto.conf")
b_lsn() { docker exec -e PGPASSWORD="$RPW" "$TARGET" psql "host=10.100.0.2 port=5432 user=replicator dbname=replication replication=true" -XAtc "IDENTIFY_SYSTEM" | cut -d'|' -f3; }

# ---------------- preflight (read-only) ----------------
log "preflight: PgBouncer=$PGB db=$DB target=$TARGET pub=$PUB mode=$MODE"
row=$(pgb "SHOW DATABASES" | awk -F'|' -v d="$DB" '$1==d')
OLD_HOST=$(cut -d'|' -f2 <<<"$row"); OLD_PORT=$(cut -d'|' -f3 <<<"$row")
[[ -n "$OLD_HOST" && -n "$OLD_PORT" ]] || die "database $DB not in PgBouncer SHOW DATABASES"
[[ "$OLD_HOST" != "$TARGET" ]] || die "PgBouncer already points $DB at $TARGET"
log "PgBouncer $DB upstream now: $OLD_HOST:$OLD_PORT"
docker exec "$PGB" grep -c "host=$OLD_HOST port=$OLD_PORT dbname=$DB " /tmp/pgb/pgbouncer.ini >/dev/null || die "pgbouncer.ini has no 'host=$OLD_HOST port=$OLD_PORT dbname=$DB ' line"
st=$(tsql postgres "select pg_is_in_recovery()||'|'||current_setting('wal_level')||'|'||coalesce((select status from pg_stat_wal_receiver),'none')") || die "target not answering"
[[ "$st" == "t|logical|streaming" ]] || die "target state '$st' (want t|logical|streaming)"
B0=$(b_lsn) || die "cannot read B LSN (IDENTIFY_SYSTEM)"
gap=$(tsql postgres "select pg_wal_lsn_diff('$B0', pg_last_wal_replay_lsn())::bigint")
(( gap < MAX_GAP_BYTES )) || die "target is $gap bytes behind B"
tsql "$DB" "select 1 from pg_publication where pubname='$PUB'" | grep -q 1 && die "publication $PUB already exists on target"
tsql postgres "select 1 from pg_replication_slots where slot_name='$PUB'" | grep -q 1 && die "slot $PUB already exists on target"
pgb "SHOW POOLS" | awk -F'|' -v d="$DB" '$1==d {print "pool "$1" user="$2" cl_active="$3" cl_waiting="$4" sv_active="$6" sv_idle="$7}' 
if [[ "${IGNORE_WINDOW:-0}" != 1 ]]; then
  now=$(TZ=Europe/Berlin date +%H:%M); [[ "$now" > "${WINDOW%-*}" && "$now" < "${WINDOW#*-}" ]] || die "outside window $WINDOW Europe/Berlin (now $now)"
fi
log "preflight OK: target streaming, ${gap} B behind B"
[[ "$MODE" == execute ]] || { log "MODE=$MODE: stopping before any change"; exit 0; }
[[ "${CUTOVER_CONFIRM:-}" == yes ]] || die "set CUTOVER_CONFIRM=yes"
[[ -n "${BACKUP_REF:-}" ]] || die "set BACKUP_REF to the verified pre-cutover backup (AC3)"
log "backup gate: $BACKUP_REF"

# ---------------- hold ----------------
T0=$(date +%s%N)
log "PAUSE"
timeout "$PAUSE_TIMEOUT_S" docker exec "$PGB" psql -h /tmp -p 6432 -U pgb_admin pgbouncer -XAtqc "PAUSE" \
  || { pgb "RESUME"; die "PAUSE did not complete in ${PAUSE_TIMEOUT_S}s; RESUMEd on B, nothing changed"; }
log "paused after $(ms "$T0") ms"
X=$(b_lsn) || { pgb "RESUME"; die "B LSN read failed; RESUMEd on B"; }
log "B LSN after pause: $X"
deadline=$(( $(date +%s) + CATCHUP_TIMEOUT_S ))
until [[ "$(tsql postgres "select pg_last_wal_replay_lsn() >= '$X'::pg_lsn")" == t ]]; do
  (( $(date +%s) < deadline )) || { pgb "RESUME"; die "replay did not reach $X in ${CATCHUP_TIMEOUT_S}s; RESUMEd on B"; }
  sleep 0.05
done
log "target replayed $X after $(ms "$T0") ms"
p=$(tsql postgres "select pg_promote(true, 30)")
[[ "$p" == t ]] || { pgb "RESUME"; die "pg_promote returned '$p'; RESUMEd on B (rebuild the target)"; }
log "promoted after $(ms "$T0") ms"
if ! tsql "$DB" "CREATE PUBLICATION $PUB FOR ALL TABLES" >/dev/null \
   || ! SLOT_LSN=$(tsql "$DB" "select lsn from pg_create_logical_replication_slot('$PUB','pgoutput')"); then
  pgb "RESUME"; die "publication/slot failed; RESUMEd on B without repoint, zero loss (rebuild the target)"
fi
log "publication + slot $PUB at $SLOT_LSN after $(ms "$T0") ms"
docker exec "$PGB" sed -i "s/host=$OLD_HOST port=$OLD_PORT dbname=$DB /host=$TARGET port=5432 dbname=$DB /" /tmp/pgb/pgbouncer.ini \
  && pgb "RELOAD" >/dev/null \
  && pgb "SHOW DATABASES" | awk -F'|' -v d="$DB" -v t="$TARGET" '$1==d && $2!=t {bad=1} END{exit bad}' \
  || { docker exec "$PGB" sed -i "s/host=$TARGET port=5432 dbname=$DB /host=$OLD_HOST port=$OLD_PORT dbname=$DB /" /tmp/pgb/pgbouncer.ini; pgb "RELOAD"; pgb "RESUME"; die "repoint failed; restored $OLD_HOST and RESUMEd on B, zero loss (rebuild the target)"; }
pgb "RESUME" >/dev/null
log "RESUMED on $TARGET. writes held $(ms "$T0") ms"
pgb "SHOW DATABASES" | awk -F'|' -v d="$DB" '$1~"^"d {print "pgbouncer "$1" -> "$2":"$3}'
echo "OLD_HOST=$OLD_HOST OLD_PORT=$OLD_PORT B_LSN=$X SLOT_LSN=$SLOT_LSN" | tee "/root/website-cutover-${DB}-$(date -u +%Y%m%dT%H%M%SZ).env"
log "NEXT (outside the hold): persist PGB_UPSTREAM_HOST=$TARGET PGB_UPSTREAM_PORT=5432 in Coolify, run reverse-subscribe.sh on contabo-b, update healthcheck env. See RUNBOOK.md"
