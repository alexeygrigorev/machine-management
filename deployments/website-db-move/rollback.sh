#!/usr/bin/env bash
# contabo-a, as root. Move the website primary back to pg-shared on contabo-b after a cutover, inside one PAUSE:
#   PAUSE -> wait until B's subscription has applied A's current LSN -> copy sequences A -> B
#   -> repoint PgBouncer to B -> RESUME -> disable the subscription on B.
# Needs the reverse subscription (reverse-subscribe.sh) healthy. Logical replication does not carry sequences
# or DDL, hence the setval step and the migration freeze during the rollback window (RUNBOOK.md).
#   scp rollback.sh contabo-a:/tmp/ ; then from the operator host (password from B's Coolify env, piped, never shown):
#   ssh contabo-b "sudo docker inspect ekm57uezdngrrscn0aqzidr8 --format '{{range .Config.Env}}{{println .}}{{end}}'" \
#     | sed -n 's/^POSTGRES_PASSWORD=//p' | ssh contabo-a 'sudo MODE=check bash /tmp/rollback.sh'   # MODE=execute ROLLBACK_CONFIRM=yes
# Reads: if READ_DATABASE_URL points at the promoted target, other users read as of the rollback moment
# until the web apps' READ_DATABASE_URL is moved back to pg-standby-shared (RUNBOOK.md, rollback step 4).
set -uo pipefail
# RETIRED 2026-12-16: the website primary is pg-website on contabo-c and production reaches it directly; the
# `website` database left in pg-shared on contabo-b is a read-only leftover (default_transaction_read_only=on since
# 2026-12-24). Running this against production would point it at a retired database, as the stale pooler env did
# on 2026-12-15. Kept as the record of the 2026-12 move; it refuses DB=website.
if [[ "${DB:-website}" == website && "${I_KNOW_THE_WEBSITE_PRIMARY_MOVED_TO_CONTABO_C:-}" != yes ]]; then
  echo "ABORT: retired script: the website primary is pg-website on contabo-c (see RUNBOOK.md, 'Status')." >&2
  exit 64
fi
MODE="${MODE:-check}"; DB="${DB:-website}"; PGB_FILTER="${PGB_FILTER:-website-pgbouncer-prod}"
TARGET="${TARGET:-pg-website}"; PUB="${PUB:-website_rev}"; B_HOST="${B_HOST:-10.100.0.2}"; B_PORT="${B_PORT:-5432}"
APPLY_TIMEOUT_S="${APPLY_TIMEOUT_S:-20}"
log() { printf '%s %s\n' "$(date -u '+%H:%M:%S.%3N')" "$*"; }
die() { log "ABORT: $*"; exit 1; }
ms() { echo $(( ($(date +%s%N) - $1) / 1000000 )); }
PGB=$(docker ps -q --filter "name=${PGB_FILTER}" | head -1); [[ -n "$PGB" ]] || die "no PgBouncer ${PGB_FILTER}"
pgb()  { docker exec "$PGB" psql -h /tmp -p 6432 -U pgb_admin pgbouncer -XAtq -F'|' -c "$1"; }
tsql() { docker exec -i -u postgres "$TARGET" psql -XAtq -U pgadmin -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
# B is reached from the target container over WireGuard with the same pgadmin credentials (A is a byte copy).
PW="${PGADMIN_PASSWORD:-}"; [[ -n "$PW" ]] || read -r PW || true   # else first line of stdin; never echoed
[[ -n "$PW" ]] || die "pgadmin password needed: PGADMIN_PASSWORD env or first line of stdin"
bsql() { docker exec -i -e PGPASSWORD="$PW" "$TARGET" psql -h "$B_HOST" -p "$B_PORT" -XAtq -U pgadmin -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
row=$(pgb "SHOW DATABASES" | awk -F'|' -v d="$DB" '$1==d'); [[ "$(cut -d'|' -f2 <<<"$row")" == "$TARGET" ]] || die "PgBouncer $DB does not point at $TARGET"
[[ "$(tsql -c 'select pg_is_in_recovery()')" == f ]] || die "target is not a primary"
sub=$(bsql -c "select coalesce(pid::text,'-')||'|'||subenabled from pg_stat_subscription s join pg_subscription p on p.oid=s.subid where s.subname='$PUB'") || die "cannot query B"
[[ "$sub" =~ ^[0-9]+\|t$ ]] || die "subscription $PUB on B not running ('$sub')"
lag=$(tsql -c "select pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::bigint from pg_replication_slots where slot_name='$PUB'")
log "preflight OK: subscription running, B confirmed ${lag} B behind"
[[ "$MODE" == execute ]] || { log "MODE=$MODE: stopping before any change"; exit 0; }
[[ "${ROLLBACK_CONFIRM:-}" == yes ]] || die "set ROLLBACK_CONFIRM=yes"
T0=$(date +%s%N)
timeout 15 docker exec "$PGB" psql -h /tmp -p 6432 -U pgb_admin pgbouncer -XAtqc "PAUSE" || { pgb "RESUME"; die "PAUSE timed out; RESUMEd on A"; }
Y=$(tsql -c "select pg_current_wal_lsn()"); log "paused; A LSN $Y"
deadline=$(( $(date +%s) + APPLY_TIMEOUT_S ))
until [[ "$(tsql -c "select confirmed_flush_lsn >= '$Y'::pg_lsn from pg_replication_slots where slot_name='$PUB'")" == t ]]; do
  (( $(date +%s) < deadline )) || { pgb "RESUME"; die "B did not apply up to $Y in ${APPLY_TIMEOUT_S}s; RESUMEd on A"; }
  sleep 0.1
done
log "B applied $Y after $(ms "$T0") ms"
tsql -c "SELECT format('SELECT setval(%L, %s, true);', quote_ident(schemaname)||'.'||quote_ident(sequencename), last_value) FROM pg_sequences WHERE last_value IS NOT NULL" \
  | bsql >/dev/null || { pgb "RESUME"; die "sequence copy failed; RESUMEd on A"; }
log "sequences copied after $(ms "$T0") ms"
docker exec "$PGB" sed -i "s/host=$TARGET port=5432 dbname=$DB /host=$B_HOST port=$B_PORT dbname=$DB /" /tmp/pgb/pgbouncer.ini && pgb "RELOAD" >/dev/null \
  || { pgb "RESUME"; die "repoint failed; RESUMEd on A"; }
bsql -c "ALTER SUBSCRIPTION $PUB DISABLE" >/dev/null || log "WARN: disable subscription on B failed; do it by hand before any write reaches A"
pgb "RESUME" >/dev/null
log "RESUMED on B ($B_HOST:$B_PORT). writes held $(ms "$T0") ms"
log "NEXT: PGB_UPSTREAM_HOST=$B_HOST in Coolify; READ_DATABASE_URL back to pg-standby-shared (rolling deploy); healthcheck env; rebuild $TARGET as a standby."
