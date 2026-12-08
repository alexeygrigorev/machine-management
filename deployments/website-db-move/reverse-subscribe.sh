#!/usr/bin/env bash
# contabo-b, as root, right after cutover.sh: keep B's copy of the database current from the new primary on A
# (logical replication A -> B over WireGuard through pg-website-wg-bridge on 10.100.0.1), so a rollback loses
# nothing. copy_data=false: B already holds exactly the state at the promotion point; the slot was created
# inside the PAUSE, before the first write on A. B as a subscriber needs no restart (wal_level is irrelevant).
#   DB=website PUB=website_rev BRIDGE_PORT=5546 ./reverse-subscribe.sh
# The pgadmin password (same on both sides: A is a byte copy) is taken from the Coolify container env; never printed.
set -euo pipefail
DB="${DB:-website}"; PUB="${PUB:-website_rev}"; BRIDGE_PORT="${BRIDGE_PORT:-5546}"
C="${B_CONTAINER:-ekm57uezdngrrscn0aqzidr8}"
[[ "$DB" =~ ^[a-z0-9_]+$ && "$PUB" =~ ^[a-z0-9_]+$ && "$BRIDGE_PORT" =~ ^[0-9]+$ ]] || { echo "bad args"; exit 2; }
PW=$(docker inspect "$C" --format '{{range .Config.Env}}{{println .}}{{end}}' | sed -n 's/^POSTGRES_PASSWORD=//p')
[[ -n "$PW" ]] || { echo "no POSTGRES_PASSWORD in $C env"; exit 1; }
bsql() { docker exec -i -u postgres "$C" psql -XAtq -U pgadmin -d "$DB" -v ON_ERROR_STOP=1; }
docker exec -e PGPASSWORD="$PW" "$C" pg_isready -h 10.100.0.1 -p "$BRIDGE_PORT" -d "$DB" -U pgadmin
# Gate: nothing but the subscription may write B's copy. Show any remaining client sessions on it.
echo "select 'b_sessions|'||count(*) from pg_stat_activity where datname='$DB' and pid<>pg_backend_pid() and backend_type='client backend';" | bsql
printf "CREATE SUBSCRIPTION %s CONNECTION 'host=10.100.0.1 port=%s dbname=%s user=pgadmin password=%s application_name=%s' PUBLICATION %s WITH (copy_data=false, create_slot=false, slot_name='%s', enabled=true);\n" \
  "$PUB" "$BRIDGE_PORT" "$DB" "$PW" "$PUB" "$PUB" "$PUB" | bsql
sleep 3
echo "select 'subscription|'||subname||'|'||coalesce(pid::text,'no worker')||'|'||coalesce(latest_end_lsn::text,'-') from pg_stat_subscription where subname='$PUB';" | bsql
