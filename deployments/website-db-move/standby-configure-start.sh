#!/usr/bin/env bash
# contabo-a, as root, after standby-basebackup.sh: turn the copy into a hot standby on its slot and start it.
#   NAME=pg-website SLOT=website_a_target PORT=5546 ./standby-configure-start.sh
# Listens on 127.0.0.1:<PORT> and on the coolify docker network (alias <NAME>) only.
set -euo pipefail
NAME="${NAME:-pg-website}"; SLOT="${SLOT:-website_a_target}"; PORT="${PORT:-5546}"
D="/srv/${NAME}"
[[ -f "$D/PG_VERSION" && -f "$D/backup_label" ]] || { echo "no completed base backup in $D"; exit 1; }
docker ps -a --format '{{.Names}}' | grep -qx "$NAME" && { echo "$NAME exists"; exit 1; }
PW=$(grep -oP "primary_conninfo = '.*?password=\K[^ ']+" /srv/pg-standby-shared/postgresql.auto.conf)
[[ -n "$PW" ]] || { echo "no password"; exit 1; }
cp -p "$D/postgresql.auto.conf" "$D/postgresql.auto.conf.from-pg-shared"
# wal_level=logical: the promoted instance can then feed reverse logical replication to B without a restart.
sed -i "s/^wal_level = .*/wal_level = 'logical'/" "$D/postgresql.auto.conf"
grep -q "^wal_level = 'logical'" "$D/postgresql.auto.conf" || echo "wal_level = 'logical'" >> "$D/postgresql.auto.conf"
umask 077
{ printf "primary_conninfo = 'host=10.100.0.2 port=5432 user=replicator password=%s application_name=%s'\n" "$PW" "$SLOT"
  echo "primary_slot_name = '$SLOT'"; } >> "$D/postgresql.auto.conf"
cat >> "$D/postgresql.conf" <<'CONF'

# --- website DB target on contabo-a (machine-management intake 78768c42, 2026-12-08) ---
# Same tuning as pg-shared's /etc/postgresql/postgresql.conf on contabo-b (Coolify custom-postgres.conf).
shared_buffers = 1GB
effective_cache_size = 16GB
work_mem = 16MB
maintenance_work_mem = 256MB
checkpoint_timeout = 15min
max_wal_size = 2GB
checkpoint_completion_target = 0.9
log_checkpoints = on
hot_standby = on
hot_standby_feedback = off
CONF
touch "$D/standby.signal"
chown -R 999:999 "$D"
docker run -d --name "$NAME" --restart unless-stopped \
  --label machine-management.intake=78768c42 --label machine-management.role=website-db-target \
  --network coolify --network-alias "$NAME" -p "127.0.0.1:${PORT}:5432" \
  --shm-size 1g --cpus 6 --memory 8g -v "$D":/var/lib/postgresql/data postgres:16.15
for _ in $(seq 1 60); do docker exec -u postgres "$NAME" pg_isready -q -U pgadmin -d postgres && break; sleep 2; done
docker exec -u postgres "$NAME" psql -XAtq -U pgadmin -d postgres -c \
  "select 'in_recovery='||pg_is_in_recovery()||' wal_level='||current_setting('wal_level')||' receiver='||coalesce((select status from pg_stat_wal_receiver),'none')||' replay='||pg_last_wal_replay_lsn()"
