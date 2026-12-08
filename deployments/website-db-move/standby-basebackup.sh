#!/usr/bin/env bash
# contabo-a, as root. Base backup of pg-shared (contabo-b, via WireGuard 10.100.0.2:5432)
# into a NEW data dir through an existing physical slot. Read-only for contabo-b.
#   NAME=pg-website SLOT=website_a_target RATE=20M ./standby-basebackup.sh
# Create the slot first on contabo-b (SQL only, no restart):
#   SELECT pg_create_physical_replication_slot('<SLOT>', true);
# The replicator password is read from the existing standby config; never printed.
set -euo pipefail
NAME="${NAME:-pg-website}"; SLOT="${SLOT:-website_a_target}"; RATE="${RATE:-20M}"
D="/srv/${NAME}"
[[ "$SLOT" =~ ^[a-z0-9_]+$ && "$NAME" =~ ^[a-z0-9-]+$ ]] || { echo "bad NAME/SLOT"; exit 2; }
[[ -e "$D" ]] && { echo "refusing: $D exists"; exit 1; }
PW=$(grep -oP "primary_conninfo = '.*?password=\K[^ ']+" /srv/pg-standby-shared/postgresql.auto.conf)
[[ -n "$PW" ]] || { echo "no replicator password in /srv/pg-standby-shared/postgresql.auto.conf"; exit 1; }
mkdir -m 700 "$D"; chown 999:999 "$D"
echo "start=$(date -u +%FT%TZ) name=$NAME slot=$SLOT rate=$RATE"
# --checkpoint=spread: no forced checkpoint (no IO burst) on contabo-b; may wait up to ~14 min.
docker run --rm --name "${NAME}-basebackup" --network coolify -u 999:999 -e PGPASSWORD="$PW" \
  -v "$D":/var/lib/postgresql/data postgres:16.15 \
  pg_basebackup -h 10.100.0.2 -p 5432 -U replicator -D /var/lib/postgresql/data \
  -X stream -S "$SLOT" --max-rate="$RATE" --checkpoint=spread -P -v --label="${SLOT}" 2>&1 \
  | tr '\r' '\n' | awk 'NR%20==1 || !/kB/'
rc=${PIPESTATUS[0]}
echo "rc=$rc end=$(date -u +%FT%TZ)"; du -sh "$D"
[[ "$rc" -eq 0 ]] || exit "$rc"
docker run --rm --network none -u 999:999 -v "$D":/d:ro postgres:16.15 pg_verifybackup /d
