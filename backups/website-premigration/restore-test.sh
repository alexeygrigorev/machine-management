#!/usr/bin/env bash
# Test-restore a website snapshot backup into a scratch Postgres 16 container and
# compare per-table row counts with the counts taken inside the dump's snapshot.
# Run as root on contabo-a after copying the .dump/.globals.sql/.counts.txt files
# into $D. Usage: restore-test.sh <BASE>   (BASE = file name without extension)
# The scratch container has no network and is stopped (not removed) at the end.
set -euo pipefail
BASE="${1:?usage: restore-test.sh <backup base name>}"
D="${BACKUP_DIR:-/var/backups/website-premigration-78768c42}"
N="${SCRATCH_NAME:-pg-restore-test-78768c42}"
chmod 600 "$D/$BASE".*
mkdir -p "/srv/$N"
docker run -d --name "$N" --network none --cpus 2 --memory 4g \
  -e POSTGRES_HOST_AUTH_METHOD=trust -v "/srv/$N:/var/lib/postgresql/data" postgres:16.15 >/dev/null
for _ in $(seq 1 60); do docker exec "$N" pg_isready -q && break; sleep 1; done
sleep 2; docker exec "$N" pg_isready
echo "restore_start=$(date -u +%FT%TZ)"
docker exec -i -u postgres "$N" psql -XAtq < "$D/$BASE.globals.sql" > "/tmp/$N.globals.log" 2>&1 || true
{ grep ERROR "/tmp/$N.globals.log" | grep -v 'already exists' | sed 's/PASSWORD.*//'; } || true
docker exec -u postgres "$N" createdb -O pgadmin website
docker exec -i -u postgres "$N" pg_restore -d website --exit-on-error < "$D/$BASE.dump"
echo "restore_done=$(date -u +%FT%TZ)"
docker exec -i -u postgres "$N" psql -XAtq -d website > "/tmp/$N.counts.txt" <<'SQL'
SELECT format('SELECT %L||''|''||count(*) FROM public.%I', c.relname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p') ORDER BY c.relname \gexec
SELECT 'seq|'||sequencename||'|'||coalesce(last_value::text,'null') FROM pg_sequences WHERE schemaname='public' ORDER BY sequencename;
SQL
grep -v '^snapshot' "$D/$BASE.counts.txt" > "/tmp/$N.src.txt"
if diff <(grep -v '^seq|' "/tmp/$N.src.txt") <(grep -v '^seq|' "/tmp/$N.counts.txt"); then echo "TABLE_COUNTS_IDENTICAL"; else echo "TABLE_COUNTS_DIFFER"; exit 1; fi
# sequences are not transactional: the source value may be ahead by in-flight inserts
diff <(grep '^seq|' "/tmp/$N.src.txt") <(grep '^seq|' "/tmp/$N.counts.txt") || true
docker stop "$N" >/dev/null && echo "scratch_stopped=$N"
