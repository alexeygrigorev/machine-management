#!/usr/bin/env bash
# Snapshot-consistent backup of the website DB on contabo-b (run as root).
# pg_dump -Fc with an exported snapshot, exact per-table row counts in the same
# snapshot, pg_dumpall --globals-only, pg_restore --list, and an upload to the
# coolify-pg-dump S3 layout using /etc/coolify-pg-dump.env (nothing is printed).
# Output stays outside /var/backups/coolify-postgres so rds-export and the local prune ignore it.
set -euo pipefail
umask 077
C=ekm57uezdngrrscn0aqzidr8
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
D=/var/backups/website-premigration-78768c42
mkdir -p "$D"; chmod 750 "$D"; chgrp alexey "$D"
BASE="website-pg-shared-premigration-$STAMP"
echo "start=$(date -u +%FT%TZ)"
FIFO=$(mktemp -u /tmp/p1fifo.XXXX); mkfifo -m 600 "$FIFO"
docker exec -i -u postgres "$C" psql -XAtq -v ON_ERROR_STOP=1 -d website < "$FIFO" > "$D/$BASE.counts.txt" 2> "$D/$BASE.psql.err" &
PSQL_PID=$!
exec 3> "$FIFO"
cat >&3 <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT pg_export_snapshot() AS snap, pg_current_wal_lsn() AS lsn, now() AS ts \gset
\echo snapshot|:snap
\echo snapshot_lsn|:lsn
\echo snapshot_ts|:ts
SQL
for _ in $(seq 1 100); do grep -q '^snapshot|' "$D/$BASE.counts.txt" 2>/dev/null && break; sleep 0.2; done
SNAP=$(grep '^snapshot|' "$D/$BASE.counts.txt" | cut -d'|' -f2)
[[ -n "$SNAP" ]] || { echo "no snapshot"; exit 1; }
echo "snapshot=$SNAP"
docker exec "$C" pg_dump -U pgadmin -Fc --snapshot="$SNAP" -d website > "$D/$BASE.dump"
cat >&3 <<'SQL'
SELECT format('SELECT %L||''|''||count(*) FROM public.%I', c.relname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p') ORDER BY c.relname \gexec
SELECT 'seq|'||sequencename||'|'||coalesce(last_value::text,'null') FROM pg_sequences WHERE schemaname='public' ORDER BY sequencename;
COMMIT;
SQL
exec 3>&-
wait "$PSQL_PID"
echo "dump_done=$(date -u +%FT%TZ)"
docker exec -u postgres "$C" pg_dumpall -U pgadmin --globals-only > "$D/$BASE.globals.sql"
gzip -c "$D/$BASE.dump" > "$D/$BASE.dump.gz"
docker exec -i "$C" pg_restore --list < "$D/$BASE.dump" > "$D/$BASE.list.txt"
chgrp alexey "$D/$BASE".*; chmod 640 "$D/$BASE".dump "$D/$BASE".dump.gz "$D/$BASE".list.txt "$D/$BASE".counts.txt   # globals stay 600 root
# off-host copy: same bucket/prefix layout as coolify-pg-dump.sh (S3 creds from its root-only env file; nothing printed)
( set -a; source /etc/coolify-pg-dump.env; set +a
  DAY=$(TZ=Europe/Berlin date +%Y/%m/%d)
  for f in "$BASE.dump.gz" "$BASE.globals.sql"; do
    key="${S3_PREFIX:-coolify/postgres}/pg-shared/website/$DAY/$f"
    if [[ -n "${S3_ENDPOINT_URL:-}" ]]; then aws s3 cp "$D/$f" "s3://$S3_BUCKET/$key" --endpoint-url "$S3_ENDPOINT_URL" --only-show-errors
    else aws s3 cp "$D/$f" "s3://$S3_BUCKET/$key" --only-show-errors; fi
    echo "s3_uploaded=s3://$S3_BUCKET/$key"
    aws s3 ls "s3://$S3_BUCKET/$key" | awk '{print "s3_size="$3}'
  done )
cd "$D"; ls -l "$BASE".*; sha256sum "$BASE".dump "$BASE".dump.gz "$BASE".globals.sql
echo "toc_entries=$(grep -vc '^;' "$BASE.list.txt") tabledata=$(grep -c 'TABLE DATA' "$BASE.list.txt")"
echo "count_lines=$(grep -c . "$BASE.counts.txt")"; head -2 "$BASE.counts.txt"
echo "end=$(date -u +%FT%TZ) base=$D/$BASE"
