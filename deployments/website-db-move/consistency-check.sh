#!/usr/bin/env bash
# Operator host (ssh to contabo-a and contabo-b). Compares the website DB on the A standby with pg-shared on B:
# per-table row counts, order-independent full-row hashes of every table, and sequences, read on both
# sides at the same moment. Costs ~15 s of one CPU on B for the website DB; run outside peak hours.
#   TARGET=pg-website DB=website ./consistency-check.sh
# Read-only. Sequences on a standby read up to 32 higher (WAL pre-logging); that is expected.
# Long reads on the standby can be cancelled by recovery conflicts (hot_standby_feedback=off); rerun.
set -euo pipefail
TARGET="${TARGET:-pg-website}"; DB="${DB:-website}"; B_CONTAINER="${B_CONTAINER:-ekm57uezdngrrscn0aqzidr8}"
out="${OUT:-$(mktemp -d)}"
asql() { ssh -o BatchMode=yes contabo-a "sudo docker exec -i -u postgres $TARGET psql -XAtq -U pgadmin -d $DB -v ON_ERROR_STOP=1"; }
bsql() { ssh -o BatchMode=yes contabo-b "sudo docker exec -i -u postgres $B_CONTAINER psql -XAtq -U pgadmin -d $DB -v ON_ERROR_STOP=1"; }
LSN="select 'lsn|'||case when pg_is_in_recovery() then pg_last_wal_replay_lsn() else pg_current_wal_lsn() end;"
COUNTS="$LSN
SELECT format('SELECT %L||''|''||count(*) FROM public.%I', c.relname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p') ORDER BY c.relname \gexec
SELECT 'seq|'||sequencename||'|'||coalesce(last_value::text,'null') FROM pg_sequences WHERE schemaname='public' ORDER BY sequencename;"
HASH="$LSN
SELECT format('SELECT %L||''|''||count(*)||''|''||coalesce(sum((''x''||substr(md5(t::text),1,15))::bit(60)::bigint),0) FROM public.%I t', c.relname, c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p') ORDER BY c.relname \gexec"
for kind in COUNTS HASH; do
  sql="${!kind}"
  asql <<<"$sql" > "$out/$kind.a" & bsql <<<"$sql" > "$out/$kind.b" & wait
  echo "== $kind: A $(head -1 "$out/$kind.a") B $(head -1 "$out/$kind.b") lines A=$(wc -l < "$out/$kind.a") B=$(wc -l < "$out/$kind.b")"
  diff <(grep -v '^lsn\|^seq' "$out/$kind.a") <(grep -v '^lsn\|^seq' "$out/$kind.b") && echo "$kind tables IDENTICAL" || echo "$kind tables DIFFER (rerun; live writes between the two reads)"
done
echo "sequence differences (A minus B):"
join -t'|' <(grep '^seq' "$out/COUNTS.a" | cut -d'|' -f2,3 | sort) <(grep '^seq' "$out/COUNTS.b" | cut -d'|' -f2,3 | sort) \
  | awk -F'|' '$2!=$3 {print "  "$1": "$2-$3}'
echo "outputs in $out"
