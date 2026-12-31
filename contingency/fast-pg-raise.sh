#!/usr/bin/env bash
# fast-pg-raise.sh — scripted fastest raise of replacement Postgres from
# latest off-host dumps (storagebox and/or S3 copies).
#
# Design goals (t1037u experiment):
# - Pinned image only (no :latest): postgres:16.15-alpine
# - Loopback bind only (never public prod): 127.0.0.1:<PORT>
# - Single replacement instance hosting all logical DBs (fewer initdb waits)
# - Parallel pg_restore: DBs concurrently, -j jobs each
# - Warm image path: `docker pull` done before T0; timed separately
#
# Usage:
#   PORT=55437 ./contingency/fast-pg-raise.sh
#
# Env overrides:
#   CONTAINER   (default pg-fast-raise-t1037u)
#   PORT        (default 55437, empty for a socket-only drill)
#   IMAGE       (default postgres:16.15-alpine)
#   PGUSER      (default drill_admin)
#   PGPW_FILE   (default $HOME/tmp/secrets/pg-fast-raise-t1037u.pw; generated if missing)
#   DUMPS_DIR   (default $HOME/tmp/pg-fast-raise-t1037u/dumps; storagebox copies staged here)
#   JOBS        (default 4, passed as pg_restore -j)
#   DBS         (default "aisl website biz_metrics dataqna boulder_plan solo_ai_berlin opsworkbox relay relay_dev umami")
#   SEQUENTIAL  (default 0; when 1, restore DBs one by one and record per-DB
#                wall seconds in $LOGDIR/per-db-times.txt — the weekly
#                stored-backup drill needs per-DB timings)
#   PGDATA_DIR  (optional host path bind-mounted to /var/lib/postgresql/data
#                instead of named volume ${CONTAINER}-data, e.g. when the
#                stage filesystem has more free space than Docker's data-root)
#   DROP_AFTER_CENSUS (default 0; when 1 with SEQUENTIAL=1, record per-DB
#                size/user-table/key-table census right after each DB
#                restores and DROP DATABASE immediately so peak disk usage is
#                bounded by the single largest DB instead of the sum of all DBs)
#
# Dumps expected in DUMPS_DIR as: <db>.dump  (e.g. aisl.dump, website.dump, ...)
# Exit codes: 0 all restores exit 0; non-zero otherwise.
set -euo pipefail

CONTAINER="${CONTAINER:-pg-fast-raise-t1037u}"
PORT="${PORT-55437}"
IMAGE="${IMAGE:-postgres:16.15-alpine}"
PGUSER="${PGUSER:-drill_admin}"
PGPW_FILE="${PGPW_FILE:-$HOME/tmp/secrets/pg-fast-raise-t1037u.pw}"
DUMPS_DIR="${DUMPS_DIR:-$HOME/tmp/pg-fast-raise-t1037u/dumps}"
JOBS="${JOBS:-4}"
DBS="${DBS:-aisl website biz_metrics dataqna boulder_plan solo_ai_berlin opsworkbox relay relay_dev umami}"
SEQUENTIAL="${SEQUENTIAL:-0}"
PGDATA_DIR="${PGDATA_DIR:-}"
DROP_AFTER_CENSUS="${DROP_AFTER_CENSUS:-0}"

log() { printf '[fast-pg-raise %s] %s\n' "$(date -u +%FT%TZ)" "$*"; }

if [ ! -f "$PGPW_FILE" ]; then
  # NOTE: `head -c` closes the pipe early → tr dies with SIGPIPE (141);
  # `|| true` keeps `set -euo pipefail` from killing the raise here.
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32 >"$PGPW_FILE" || true
  chmod 600 "$PGPW_FILE"
  log "generated PG password at $PGPW_FILE"
fi
PGPASSWORD="$(cat "$PGPW_FILE")"
export PGPASSWORD

for db in $DBS; do
  if [ ! -f "$DUMPS_DIR/$db.dump" ]; then
    echo "missing dump: $DUMPS_DIR/$db.dump" >&2
    exit 2
  fi
done

log "image=$IMAGE (must be pre-pulled for warm RTO)"
docker pull "$IMAGE" >/dev/null
log "image ready: $(docker images --no-trunc "$IMAGE" --format '{{.Digest}}' 2>/dev/null || true)"

if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  log "removing previous container/volume $CONTAINER"
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker volume rm "${CONTAINER}-data" >/dev/null 2>&1 || true
fi

# Container hygiene (AGENTS.md): --rm plus agent.session label when AGENT_SESSION_ID is set.
LABEL_ARGS=()
if [[ -n "${AGENT_SESSION_ID:-}" ]]; then
  LABEL_ARGS+=(--label "agent.session=${AGENT_SESSION_ID}")
fi

DUMPS_DIR_ABS="$(cd "$DUMPS_DIR" && pwd)"
if [[ -n "$PGDATA_DIR" ]]; then
  mkdir -p "$PGDATA_DIR"
  PGDATA_DIR_ABS="$(cd "$PGDATA_DIR" && pwd)"
  if [[ -n "$(ls -A "$PGDATA_DIR_ABS" 2>/dev/null || true)" ]]; then
    rm -rf "$PGDATA_DIR_ABS"/* "$PGDATA_DIR_ABS"/.[!.]* 2>/dev/null || \
      docker run --rm "${LABEL_ARGS[@]}" --network none -v "$PGDATA_DIR_ABS:/pgdata" "$IMAGE" \
        sh -c 'rm -rf /pgdata/* /pgdata/.[!.]*' >/dev/null 2>&1 || true
  fi
  DATA_MOUNT=(-v "$PGDATA_DIR_ABS:/var/lib/postgresql/data")
  log "using host PGDATA_DIR=$PGDATA_DIR_ABS"
else
  DATA_MOUNT=(-v "${CONTAINER}-data:/var/lib/postgresql/data")
fi

if [[ -n "$PORT" ]]; then
  NETWORK_ARGS=(-p "127.0.0.1:$PORT:5432")
  log "starting $CONTAINER on 127.0.0.1:$PORT"
else
  NETWORK_ARGS=(--network none)
  log "starting $CONTAINER with a local socket only"
fi
PG_FLAGS=(
  -c wal_level=minimal
  -c max_wal_senders=0
  -c max_wal_size=256MB
  -c min_wal_size=64MB
  -c checkpoint_timeout=30s
  -c maintenance_work_mem=256MB
)
if [[ "$DROP_AFTER_CENSUS" == "1" ]]; then
  PG_FLAGS+=(-c fsync=off -c full_page_writes=off)
fi
docker run -d --rm "${LABEL_ARGS[@]}" --name "$CONTAINER" --restart=no \
  --shm-size=512m \
  -e POSTGRES_USER="$PGUSER" \
  -e POSTGRES_PASSWORD="$PGPASSWORD" \
  -e POSTGRES_DB=postgres \
  "${DATA_MOUNT[@]}" \
  -v "$DUMPS_DIR_ABS:/dumps:ro" \
  "${NETWORK_ARGS[@]}" \
  "$IMAGE" "${PG_FLAGS[@]}" >/dev/null

log "waiting for pg_isready"
for i in $(seq 1 60); do
  if docker exec "$CONTAINER" pg_isready -U "$PGUSER" -d postgres >/dev/null 2>&1; then
    break
  fi
  sleep 1
  if [ "$i" = 60 ]; then echo "pg never became ready" >&2; exit 3; fi
done
log "postgres ready"

key_tables_for_db() {
  local target="$1" line
  while IFS= read -r line; do
    [[ "${line%%:*}" == "$target" ]] && { echo "${line#*:}"; return 0; }
  done <<<"${KEY_TABLES_SPEC:-}"
}

LOGDIR="${LOGDIR:-$HOME/tmp/pg-fast-raise-t1037u/logs}"
mkdir -p "$LOGDIR"
# A dump holds row policies but not the roles they name, and pg_restore fails on
# a policy for a missing role. Create those roles as placeholders without login.
create_policy_roles() {
  local db="$1" role
  while read -r role; do
    [[ "$role" =~ ^[a-z_][a-z0-9_]*$ ]] || continue
    docker exec "$CONTAINER" psql -X -U "$PGUSER" -d postgres -c "CREATE ROLE ${role} NOLOGIN" >/dev/null 2>&1 || true
  done < <(docker exec "$CONTAINER" pg_restore --schema-only -f - "/dumps/$db.dump" 2>/dev/null \
    | sed -nE 's/^CREATE POLICY .* TO ([a-z0-9_, ]+)( USING| WITH CHECK|;).*$/\1/p' | tr -d ' ' | tr ',' '\n' | sort -u)
}

fail=0
if [[ "$SEQUENTIAL" == "1" ]]; then
  log "restoring $DBS sequentially from bind-mounted /dumps (pg_restore -j $JOBS each, drop_after_census=$DROP_AFTER_CENSUS)"
  : >"$LOGDIR/per-db-times.txt"
  if [[ "$DROP_AFTER_CENSUS" == "1" ]]; then
    : >"$LOGDIR/per-db-sizes.txt"
    : >"$LOGDIR/per-db-tables.txt"
    : >"$LOGDIR/per-db-counts.env"
  fi
  for db in $DBS; do
    docker exec "$CONTAINER" createdb -U "$PGUSER" "$db" 2>/dev/null || true
    create_policy_roles "$db"
    t0="$(date +%s)"
    if docker exec "$CONTAINER" \
      pg_restore --no-owner --no-acl -U "$PGUSER" -d "$db" -j "$JOBS" -v "/dumps/$db.dump" \
      >"$LOGDIR/$db.out" 2>"$LOGDIR/$db.err"; then
      t1="$(date +%s)"
      echo "$db $((t1 - t0))" >>"$LOGDIR/per-db-times.txt"
      log "restore OK: $db ($((t1 - t0))s)"
    else
      log "restore FAILED($?): $db — tail:"
      tail -n 20 "$LOGDIR/$db.err" || true
      fail=1
    fi
    if [[ "$DROP_AFTER_CENSUS" == "1" ]]; then
      bytes="$(docker exec "$CONTAINER" psql -U "$PGUSER" -d "$db" -tAc "SELECT pg_database_size(current_database());" 2>/dev/null | tr -d '[:space:]' || true)"
      [[ "$bytes" =~ ^[0-9]+$ ]] && echo "$db $bytes" >>"$LOGDIR/per-db-sizes.txt" || true
      tables="$(docker exec "$CONTAINER" psql -U "$PGUSER" -d "$db" -tAc "SELECT count(*) FROM pg_tables WHERE schemaname <> 'information_schema' AND schemaname !~ '^pg_';" 2>/dev/null | tr -d '[:space:]' || true)"
      echo "$db ${tables:-unavailable}" >>"$LOGDIR/per-db-tables.txt"
      for table in $(key_tables_for_db "$db"); do
        quoted="\"${table//\"/\"\"}\""
        rc="$(docker exec "$CONTAINER" psql -U "$PGUSER" -d "$db" -tAc "SELECT count(*) FROM ${quoted/./\".\"};" 2>/dev/null | tr -d '[:space:]' || true)"
        echo "$db.$table=${rc:-unavailable}" >>"$LOGDIR/per-db-counts.env"
      done
      log "census recorded for $db (tables=${tables:-unavailable}, size=${bytes:-0}B); dropping $db to bound peak disk"
      docker exec "$CONTAINER" psql -U "$PGUSER" -d postgres -c "DROP DATABASE IF EXISTS \"${db}\";" >/dev/null 2>&1 || true
      docker exec "$CONTAINER" psql -U "$PGUSER" -d postgres -c "CHECKPOINT;" >/dev/null 2>&1 || true
    fi
  done
else
  for db in $DBS; do
    docker exec "$CONTAINER" createdb -U "$PGUSER" "$db" 2>/dev/null || true
    create_policy_roles "$db"
  done
  log "databases created + /dumps mounted: $DBS"
  log "restoring $DBS in parallel (pg_restore -j $JOBS each)"
  pids=""
  for db in $DBS; do
    docker exec "$CONTAINER" \
      pg_restore --no-owner --no-acl -U "$PGUSER" -d "$db" -j "$JOBS" -v "/dumps/$db.dump" \
      >"$LOGDIR/$db.out" 2>"$LOGDIR/$db.err" &
    pids="$pids $!:$db"
  done

  for entry in $pids; do
    pid="${entry%%:*}"; db="${entry##*:}"
    if wait "$pid"; then
      log "restore OK: $db"
    else
      log "restore FAILED($?): $db — tail:"
      tail -n 20 "$LOGDIR/$db.err" || true
      fail=1
    fi
  done
fi

if [[ "$DROP_AFTER_CENSUS" != "1" ]]; then
  log "verify:"
  in_clause="$(printf "'%s'," $DBS | sed 's/,$//')"
  docker exec "$CONTAINER" psql -U "$PGUSER" -d postgres -c \
    "SELECT datname, pg_size_pretty(pg_database_size(datname)) FROM pg_database WHERE datname IN (${in_clause}) ORDER BY 1;"
  for db in $DBS; do
    n="$(docker exec "$CONTAINER" psql -U "$PGUSER" -d "$db" -tAc "SELECT count(*) FROM pg_tables WHERE schemaname <> 'information_schema' AND schemaname !~ '^pg_';" 2>/dev/null || echo '?')"
    log "user tables in $db: $n"
  done
fi

exit "$fail"
