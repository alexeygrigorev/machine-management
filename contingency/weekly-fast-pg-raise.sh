#!/usr/bin/env bash
# Weekly STORED-backup restore drill (Hetzner operator box).
#
# Sundays 05:30 Europe/Berlin (see weekly-fast-pg-raise.cron — after the
# 04:30 Storagebox mirror, so this morning's dumps are already mirrored).
#
# Flow:
#   1) Locate the LATEST daily dump of every database in the Storagebox S3
#      mirror (storagebox-backup-sync output; S3 leg is authoritative but
#      never downloaded here). Fall back to S3 direct read ONLY when a DB
#      has no mirror file and S3 is readable with existing access.
#   2) Reject any backup older than MAX_BACKUP_AGE_H (default 26 h — the
#      daily-dump RPO) — stale artifact, not a passing drill.
#   3) Restore all dumps into a throwaway Postgres (local socket, no port),
#      ONE DB AT A TIME, recording per-DB wall seconds + total RTO.
#   4) Per-DB sanity: non-system tables present, pg_database_size,
#      and count(*) of key tables compared BOTH with the previous drill
#      (state file) AND with a live read-only count on Contabo (dumps/reads
#      only — never restore into prod). Warn on >= DROP_WARN_PCT drop,
#      FAIL + alert on >= DROP_ALERT_PCT.
#   5) Push VictoriaMetrics metrics (RTO, per-DB seconds/sizes/ages, ok flag).
#   6) Alert via the existing Relay path on restore failure, stale backup,
#      or alert-level row-count drop (the 8-day dead-man stays as backstop).
#   7) Tear down the throwaway container/volume (default TEARDOWN=1).
#
# Does NOT flip prod. Does NOT touch RDS. Read-only towards production
# databases (pg_dump artifacts + SELECT count(*) only).
#
# Locking: THIS script is the single lock owner ($LOCK, default
# /tmp/weekly-fast-pg-raise.lock). Do not wrap it in an outer `flock`
# (see weekly-fast-pg-raise.cron). Exit 75 + SKIP log line = lock contended.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RAISE_SH="${RAISE_SH:-$REPO_ROOT/contingency/fast-pg-raise.sh}"
PUSH_SH="${PUSH_SH:-$REPO_ROOT/contingency/push-dr-raise-metrics.sh}"
_RELAY_LIB=""
for _cand in "$REPO_ROOT/monitors/relay-alert-lib.sh" /usr/local/sbin/relay-alert-lib.sh; do
  if [[ -r "$_cand" ]]; then _RELAY_LIB="$_cand"; break; fi
done
if [[ -n "$_RELAY_LIB" ]]; then
  # shellcheck disable=SC1090
  source "$_RELAY_LIB"
fi

STAMP="$(TZ=Europe/Berlin date '+%Y%m%dT%H%M%z')"
STAGE="${STAGE:-$HOME/tmp/pg-fast-raise-weekly}"
DUMPS="$STAGE/dumps"
LOGDIR="$STAGE/logs"
mkdir -p "$DUMPS" "$LOGDIR" "$STAGE"
rm -f "$DUMPS"/*.dump 2>/dev/null || true

CONTAINER="${CONTAINER:-pg-fast-raise-weekly}"
PORT="${PORT:-}"
JOBS="${JOBS:-4}"
# cmp was dropped from pg-shared on 2026-12-14 after its final archive
# (cmp-final-20261214T070408Z.dump.gz; backups/README.md, intake e0a31656).
DBS="${DBS:-aisl website biz_metrics dataqna boulder_plan solo_ai_berlin opsworkbox relay relay_dev umami}"
TEARDOWN="${TEARDOWN:-1}"
MIRROR_ROOT="${MIRROR_ROOT:-$HOME/storagebox/backups/s3/coolify/postgres}"
S3_FALLBACK="${S3_FALLBACK:-1}"
S3_BUCKET="${S3_BUCKET:-dtc-coolify-backups-387546586013}"
S3_PREFIX="${S3_PREFIX:-coolify/postgres}"
MAX_BACKUP_AGE_H="${MAX_BACKUP_AGE_H:-26}"
DROP_WARN_PCT="${DROP_WARN_PCT:-20}"
DROP_ALERT_PCT="${DROP_ALERT_PCT:-50}"
ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"
STATE_DIR="${STATE_DIR:-$HOME/.local/state/dr-fast-pg-raise}"
CONTABO_B="${CONTABO_B:-alexey@169.58.124.141}"
CONTABO_OBS="${CONTABO_OBS:-alexey@62.171.137.73}"
# Live DTC website DB: primary pg-website on contabo-c since 2026-12-16. Until
# 2026-12-24 this drill restored and compared the copy left in pg-shared on
# contabo-b, so it passed on data nobody writes to.
CONTABO_C="${CONTABO_C:-alexey@161.97.85.10}"
PG_WEBSITE_C="${PG_WEBSITE_C:-pg-website}"
PGUSER_WEBSITE="${PGUSER_WEBSITE:-pgadmin}"
UMAMI_HOST="${UMAMI_HOST:-$CONTABO_OBS}"
SSH_ID="${SSH_ID:-$HOME/.ssh/id_contabo}"
PGUSER_SHARED="${PGUSER_SHARED:-pgadmin}"
PGUSER_RELAY="${PGUSER_RELAY:-pgadmin}"
PGUSER_UMAMI="${PGUSER_UMAMI:-}"   # empty = discover POSTGRES_USER from the container env (read-only inspect)
UMAMI_CONTAINER="${UMAMI_CONTAINER:-}"   # empty = discover umami-postgresql container (fallback: coolify.resourceName)
UMAMI_RESOURCE="${UMAMI_RESOURCE:-umami-analytics}"
COUNT_TIMEOUT="${COUNT_TIMEOUT:-280s}"

log() { printf '[weekly-fast-pg-raise %s] %s\n' "$(TZ=Europe/Berlin date -Iseconds)" "$*"; }

# Single lock owner: the script itself holds $LOCK for the whole run.
LOCK="${LOCK:-/tmp/weekly-fast-pg-raise.lock}"
exec 9>"$LOCK"
if ! flock -n 9; then
  log "SKIP: another weekly raise is running (lock contended on $LOCK)"
  exit 75
fi

stack_of() {
  case "$1" in
    cmp|aisl|biz_metrics|dataqna|boulder_plan|solo_ai_berlin|opsworkbox) echo "pg-shared" ;;
    website) echo "pg-website" ;;
    relay|relay_dev) echo "pg-relay" ;;
    umami) echo "pg-umami" ;;
    *) echo "unknown" ;;
  esac
}
host_of() {
  case "$1" in
    umami) echo "$UMAMI_HOST" ;;
    website) echo "$CONTABO_C" ;;
    *) echo "$CONTABO_B" ;;
  esac
}
key_tables_of() {
  local db="$1" var="KEY_TABLES_${db^^}"
  if [[ -n "${!var:-}" ]]; then echo "${!var}"; return; fi
  case "$db" in
    cmp) echo "courses_answer courses_criteriaresponse" ;;
    aisl) echo "email_app_emaillog analytics_useractivity" ;;
    website) echo "courses_cmphistoryclaim courses_answer" ;;
    biz_metrics) echo "metric_daily" ;;
    dataqna) echo "dataqna.items dataqna.writer" ;;
    boulder_plan) echo "boulder.migration boulder.items" ;;
    solo_ai_berlin) echo "solo_v1.imported_snapshot solo_v1.applications" ;;
    opsworkbox) echo "app.items app.journal" ;;
    relay) echo "email_events contacts" ;;
    relay_dev) echo "email_events" ;;
    umami) echo "website_event session" ;;
    *) echo "" ;;
  esac
}

ssh_host() { # $1 = user@host, rest = command (read-only queries only)
  local dest="$1"; shift
  ssh -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o BatchMode=yes \
    -i "$SSH_ID" "$dest" "$@"
}

ALERTS=()
alert() {
  local subject="$1" body="$2"
  ALERTS+=("$subject")
  log "ALERT: $subject"
  if declare -F relay_send_alert >/dev/null 2>&1; then
    relay_send_alert "$ALERT_TO" "[weekly-fast-pg-raise] $subject" "$body" \
      || log "WARN: Relay delivery failed for: $subject"
  else
    log "WARN: relay_send_alert unavailable — alert not sent: $subject"
  fi
}

TEARDOWN_DONE=0
teardown_resources() {
  [[ "$TEARDOWN_DONE" == "1" ]] && return 0
  TEARDOWN_DONE=1
  if [[ "$TEARDOWN" == "1" ]]; then
    log "teardown ${CONTAINER}"
    if [[ -n "${PGDATA_DIR:-}" && -d "$PGDATA_DIR" ]]; then
      docker exec "$CONTAINER" sh -c 'rm -rf /var/lib/postgresql/data/* /var/lib/postgresql/data/.[!.]*' >/dev/null 2>&1 || true
    fi
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker volume rm "${CONTAINER}-data" >/dev/null 2>&1 || true
    if [[ -n "${PGDATA_DIR:-}" && -d "$PGDATA_DIR" ]]; then
      rm -rf "$PGDATA_DIR" >/dev/null 2>&1 || {
        docker run --rm ${AGENT_SESSION_ID:+--label "agent.session=${AGENT_SESSION_ID}"} --network none \
          -v "$PGDATA_DIR:/pgdata" "${IMAGE:-postgres:16.15-alpine}" \
          sh -c 'rm -rf /pgdata/* /pgdata/.[!.]*' >/dev/null 2>&1 || true
        rm -rf "$PGDATA_DIR" >/dev/null 2>&1 || true
      }
    fi
    rm -f "$DUMPS"/*.dump 2>/dev/null || true
  fi
}
trap teardown_resources EXIT

RESULT=fail
RC=1
RTO=0
declare -A DB_AGE DB_SIZE DB_TABLES RESTORED_COUNT LIVE_COUNT
REPORT="$STAGE/drill-report.txt"
: >"$REPORT"
report() { printf '%s\n' "$*" | tee -a "$REPORT"; }

log "start stamp=${STAMP} container=${CONTAINER} port=${PORT:-unpublished} dbs=${DBS}"

# ---- 1-2) locate latest stored dumps, check freshness ----
NOW="$(date +%s)"
MAX_AGE_S=$((MAX_BACKUP_AGE_H * 3600))
locate_ok=1
for db in $DBS; do
  stack="$(stack_of "$db")"
  latest="$(find "$MIRROR_ROOT/$stack/$db" -type f -name "${db}-${stack}-*.dump.gz" 2>/dev/null | sort | tail -n 1 || true)"
  if [[ -z "$latest" && "$S3_FALLBACK" == "1" ]] && command -v aws >/dev/null 2>&1; then
    log "no mirror file for ${db}, trying S3 fallback (read-only)"
    s3key="$(aws s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/${stack}/${db}/" --recursive 2>/dev/null \
      | grep -E '\.dump\.gz$' | sort -k1,2 | tail -n 1 | awk '{print $4}' || true)"
    if [[ -n "$s3key" ]]; then
      latest="$STAGE/s3-fallback-$(basename "$s3key")"
      aws s3 cp "s3://${S3_BUCKET}/${s3key}" "$latest" --only-show-errors 2>/dev/null || latest=""
      [[ -n "$latest" ]] && log "S3 fallback ok: ${db} <- ${s3key}"
    fi
  fi
  if [[ -z "$latest" ]]; then
    report "DB ${db}: NO BACKUP FOUND (mirror + S3) -> FAIL"
    alert "no backup for ${db}" "No stored dump found for ${db} in the Storagebox mirror (${MIRROR_ROOT}/${stack}/${db}/) or S3. Drill cannot pass."
    locate_ok=0
    continue
  fi
  gzip -t "$latest" 2>/dev/null || {
    report "DB ${db}: CORRUPT gzip (${latest}) -> FAIL"
    alert "corrupt backup for ${db}" "Stored dump fails gzip -t: ${latest}."
    locate_ok=0
    continue
  }
  base="$(basename "$latest")"
  # STAMP is HHMM (coolify-pg-dump.sh) or HHMMSS (dtc-website-backup on contabo-c).
  if [[ "$base" =~ -([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})?([+-][0-9]{4})\.dump\.gz$ ]]; then
    dump_epoch="$(date -d "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]} ${BASH_REMATCH[7]}" +%s)"
  else
    dump_epoch="$(stat -c %Y "$latest")"
  fi
  age_s=$((NOW - dump_epoch))
  age_h=$((age_s / 3600))
  DB_AGE["$db"]="$age_s"
  if (( age_s > MAX_AGE_S )); then
    report "DB ${db}: STALE backup age=${age_h}h (>${MAX_BACKUP_AGE_H}h) file=${base} -> FAIL"
    alert "stale backup for ${db}" "Latest stored dump is ${age_h}h old (limit ${MAX_BACKUP_AGE_H}h): ${base}."
    locate_ok=0
    continue
  fi
  report "DB ${db}: backup age=${age_h}h file=${base} size=$(stat -c%s "$latest")B"
  gunzip -c "$latest" > "$DUMPS/$db.dump" || {
    report "DB ${db}: gunzip failed -> FAIL"
    locate_ok=0
    continue
  }
done

: >"$STAGE/db-ages.txt"
for db in $DBS; do
  [[ -n "${DB_AGE[$db]:-}" ]] && echo "$db ${DB_AGE[$db]}" >>"$STAGE/db-ages.txt"
done

if [[ "$locate_ok" != "1" ]]; then
  log "backup location/freshness checks failed — skipping raise"
  RESULT=fail RC=1 RTO=0
  : >"$STAGE/db-sizes.txt"
  RESULT="$RESULT" RTO_SECONDS="$RTO" DB_AGES_FILE="$STAGE/db-ages.txt" \
    DB_SIZES_FILE="$STAGE/db-sizes.txt" bash "$PUSH_SH" || log "WARN: metric push failed"
  report "RESULT=fail (backup availability/freshness)"
  teardown_resources
  log "done result=${RESULT} rto=${RTO}s"
  exit 1
fi

# ---- live read-only counts (before the raise; prod untouched) ----
PG_SHARED_C=""; PG_RELAY_C=""; UMAMI_C="$UMAMI_CONTAINER"
if [[ " $DBS " == *" cmp "* || " $DBS " == *" aisl "* || " $DBS " == *" biz_metrics "* || " $DBS " == *" dataqna "* || " $DBS " == *" boulder_plan "* || " $DBS " == *" solo_ai_berlin "* || " $DBS " == *" opsworkbox "* ]]; then
  mapfile -t _pgb < <(ssh_host "$CONTABO_B" 'sudo -n docker ps --filter label=coolify.resourceName=pg-shared --format "{{.Names}}"' || true)
  PG_SHARED_C="${_pgb[0]:-}"
fi
if [[ " $DBS " == *" relay "* || " $DBS " == *" relay_dev "* ]]; then
  mapfile -t _pgr < <(ssh_host "$CONTABO_B" 'sudo -n docker ps --filter label=coolify.resourceName=pg-relay --format "{{.Names}}"' || true)
  PG_RELAY_C="${_pgr[0]:-}"
fi
if [[ " $DBS " == *" umami "* && -z "$UMAMI_C" ]]; then
  # Umami moved to contabo-obs (compose service umami-postgresql-1) on 2026-12-16;
  # fall back to Coolify label discovery if not found by compose name.
  mapfile -t _pgu < <(ssh_host "$UMAMI_HOST" "sudo -n docker ps --filter name=umami-postgresql --format '{{.Names}}'" || true)
  if [[ "${#_pgu[@]}" -eq 0 ]]; then
    mapfile -t _pgu < <(ssh_host "$UMAMI_HOST" "sudo -n docker ps --filter label=coolify.resourceName=${UMAMI_RESOURCE} --format '{{.Names}}'" || true)
  fi
  for _nm in ${_pgu[@]+"${_pgu[@]}"}; do
    if [[ "$_nm" == *postgres* || "$_nm" == pg-* ]]; then UMAMI_C="$_nm"; break; fi
  done
  [[ -n "$UMAMI_C" ]] || log "WARN: umami postgres container not found on ${UMAMI_HOST}"
fi
table_count_sql() {
  local table="$1" quoted
  # A qualified key is two SQL identifiers, while a bare key keeps the search path.
  quoted="\"${table//\"/\"\"}\""
  printf 'SELECT count(*) FROM %s;\n' "${quoted/./\".\"}"
}

live_count() { # $1=db $2=table -> prints count or empty
  local db="$1" table="$2" dest container pguser
  dest="$(host_of "$db")"
  case "$(stack_of "$db")" in
    pg-shared) container="$PG_SHARED_C"; pguser="$PGUSER_SHARED" ;;
    pg-website) container="$PG_WEBSITE_C"; pguser="$PGUSER_WEBSITE" ;;
    pg-relay) container="$PG_RELAY_C"; pguser="$PGUSER_RELAY" ;;
    pg-umami) container="$UMAMI_C"; pguser="$PGUSER_UMAMI" ;;
  esac
  [[ -n "$container" ]] || { echo ""; return; }
  if [[ -z "$pguser" ]]; then
    # read-only: Coolify bakes the role into the container env (POSTGRES_USER)
    pguser="$(ssh_host "$dest" "sudo -n docker inspect '$container' --format '{{range .Config.Env}}{{println .}}{{end}}'" 2>/dev/null | sed -n 's/^POSTGRES_USER=//p' | head -1 | tr -d '[:space:]' || true)"
  fi
  # NOTE: -q is load-bearing. Without it psql echoes the `SET` command tag,
  # so the output is `SET250992` and the numeric check below never matches
  # (every live count degrades to "unavailable") — seen 2026-12-11.
  local q
  q="$(table_count_sql "$table")"
  if [[ -n "$pguser" ]]; then
    printf "SET statement_timeout='%s';\n%s\n" "$COUNT_TIMEOUT" "$q" |
      ssh_host "$dest" "sudo -n docker exec -i '$container' psql -XqAt -v ON_ERROR_STOP=1 -U '$pguser' -d '$db'" 2>/dev/null |
      tr -d '[:space:]' || true
  else
    printf "SET statement_timeout='%s';\n%s\n" "$COUNT_TIMEOUT" "$q" |
      ssh_host "$dest" "sudo -n docker exec -i '$container' psql -XqAt -v ON_ERROR_STOP=1 -d '$db'" 2>/dev/null |
      tr -d '[:space:]' || true
  fi
}
for db in $DBS; do
  for table in $(key_tables_of "$db"); do
    c="$(live_count "$db" "$table")"
    [[ "$c" =~ ^[0-9]+$ ]] && LIVE_COUNT["$db.$table"]="$c" || LIVE_COUNT["$db.$table"]=""
    log "live ${db}.${table}=${LIVE_COUNT[$db.$table]:-unavailable}"
  done
done

# ---- 3) timed sequential restore ----
docker pull "${IMAGE:-postgres:16.15-alpine}" >/dev/null
rm -f "$LOGDIR/per-db-sizes.txt" "$LOGDIR/per-db-tables.txt" "$LOGDIR/per-db-counts.env"
if [[ -z "${PGDATA_DIR:-}" ]]; then
  _stage_free="$( { df -PB1 "$STAGE" 2>/dev/null || true; } | awk 'NR==2 {print $4}' )"
  _docker_probe="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
  [[ -n "${_docker_probe:-}" ]] || _docker_probe="/var/lib/docker"
  while [[ ! -r "$_docker_probe" && "$_docker_probe" != "/" ]]; do
    _docker_probe="$(dirname "$_docker_probe")"
  done
  _docker_free="$( { df -PB1 "$_docker_probe" 2>/dev/null || true; } | awk 'NR==2 {print $4}' )"
  if [[ "${_stage_free:-0}" =~ ^[0-9]+$ && "${_docker_free:-0}" =~ ^[0-9]+$ ]] && (( _stage_free > _docker_free )); then
    PGDATA_DIR="$STAGE/pgdata"
  fi
fi
KEY_TABLES_SPEC=""
for db in $DBS; do
  KEY_TABLES_SPEC+="${db}:$(key_tables_of "$db")"$'\n'
done
export CONTAINER PORT JOBS DBS SEQUENTIAL=1 DROP_AFTER_CENSUS="${DROP_AFTER_CENSUS:-1}"
export PGDATA_DIR="${PGDATA_DIR:-}" KEY_TABLES_SPEC
export DUMPS_DIR="$DUMPS"
export LOGDIR
export PGPW_FILE="${PGPW_FILE:-$HOME/tmp/secrets/pg-fast-raise-weekly.pw}"
mkdir -p "$(dirname "$PGPW_FILE")"

log "timed raise T0 (sequential, per-DB times recorded)"
T0="$(date +%s)"
set +e
/usr/bin/time -o "$STAGE/official-time.txt" -v \
  bash "$RAISE_SH" >"$STAGE/official-raise.log" 2>&1
RC=$?
set -e
T1="$(date +%s)"
RTO=$((T1 - T0))
printf '%s\n' "$T0" >"$STAGE/T0_epoch"
printf '%s\n' "$T1" >"$STAGE/T1_epoch"
TZ=Europe/Berlin date -d "@$T0" -Iseconds >"$STAGE/OFFICIAL_T0"
TZ=Europe/Berlin date -d "@$T1" -Iseconds >"$STAGE/OFFICIAL_T1"
log "timed raise T1 rto=${RTO}s rc=${RC}"

# ---- sizes ----
SIZES_FILE="$STAGE/db-sizes.txt"
: >"$SIZES_FILE"
if [[ -f "$LOGDIR/per-db-sizes.txt" ]]; then
  while read -r db bytes _; do
    [[ -n "${db:-}" ]] || continue
    [[ "${bytes:-}" =~ ^[0-9]+$ ]] && echo "$db $bytes" >>"$SIZES_FILE" || true
    DB_SIZE["$db"]="${bytes:-0}"
  done <"$LOGDIR/per-db-sizes.txt"
elif docker ps --format '{{.Names}}' | grep -qx "$CONTAINER"; then
  for db in $DBS; do
    bytes="$(docker exec "$CONTAINER" psql -U "${PGUSER:-drill_admin}" -d "$db" -tAc "SELECT pg_database_size(current_database());" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ "$bytes" =~ ^[0-9]+$ ]] && echo "$db $bytes" >>"$SIZES_FILE" || true
    DB_SIZE["$db"]="${bytes:-0}"
  done
fi

# ---- 4) per-DB sanity: schema + row counts ----
mkdir -p "$STATE_DIR"
PREV_FILE="$STATE_DIR/rowcounts.env"
touch "$PREV_FILE"
count_lookup() {
  awk -F= -v key="$1" '$1 == key { count = $2 } END { print count }' "$2"
}
NEW_COUNTS="$STAGE/rowcounts.new.env"
: >"$NEW_COUNTS"
sanity_fail=0
for db in $DBS; do
  if [[ -f "$LOGDIR/per-db-tables.txt" ]]; then
    tables="$(awk -v d="$db" '$1 == d { print $2; exit }' "$LOGDIR/per-db-tables.txt")"
  else
    tables="$(docker exec "$CONTAINER" psql -U "${PGUSER:-drill_admin}" -d "$db" -tAc "SELECT count(*) FROM pg_tables WHERE schemaname <> 'information_schema' AND schemaname !~ '^pg_';" 2>/dev/null | tr -d '[:space:]' || true)"
  fi
  DB_TABLES["$db"]="${tables:-?}"
  if ! [[ "${tables:-}" =~ ^[0-9]+$ ]] || (( tables == 0 )); then
    report "DB ${db}: schema check FAILED (user tables: ${tables:-unavailable}) -> FAIL"
    alert "schema check failed for ${db}" "Restored ${db} has no user tables (got: ${tables:-unavailable})."
    sanity_fail=1
    continue
  fi
  report "DB ${db}: user tables=${tables} size=${DB_SIZE[$db]:-?}B"
  for table in $(key_tables_of "$db"); do
    if [[ -f "$LOGDIR/per-db-counts.env" ]]; then
      rc="$(count_lookup "$db.$table" "$LOGDIR/per-db-counts.env")"
    else
      rc="$(docker exec "$CONTAINER" psql -U "${PGUSER:-drill_admin}" -d "$db" -tAc "$(table_count_sql "$table")" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if ! [[ "$rc" =~ ^[0-9]+$ ]]; then
      report "  table ${table}: MISSING in restored DB -> FAIL"
      alert "table ${table} missing in restored ${db}" "Restored ${db} has no countable table ${table}."
      sanity_fail=1
      continue
    fi
    RESTORED_COUNT["$db.$table"]="$rc"
    echo "$db.$table=$rc" >>"$NEW_COUNTS"
    live="${LIVE_COUNT[$db.$table]:-}"
    verdict="OK"
    if [[ "$live" =~ ^[0-9]+$ ]]; then
      if (( live > 0 )); then
        drop_pct=$(( (live - rc) * 100 / live ))
        if (( drop_pct < 0 )); then drop_pct=0; fi
        if (( drop_pct >= DROP_ALERT_PCT )); then
          verdict="FAIL"
          report "  table ${table}: restored=${rc} live=${live} DROP ${drop_pct}% (>=${DROP_ALERT_PCT}%) -> FAIL"
          alert "row-count drop ${db}.${table}" "Restored ${rc} vs live ${live} rows (drop ${drop_pct}%, alert at ${DROP_ALERT_PCT}%). Backup may be incomplete or prod lost data."
          sanity_fail=1
        elif (( drop_pct >= DROP_WARN_PCT )); then
          verdict="WARN"
          report "  table ${table}: restored=${rc} live=${live} drop ${drop_pct}% (>=${DROP_WARN_PCT}% warn)"
        else
          report "  table ${table}: restored=${rc} live=${live} (diff ok)"
        fi
      else
        report "  table ${table}: restored=${rc} live=0 (empty on prod, ok)"
      fi
    else
      verdict="WARN"
      report "  table ${table}: restored=${rc} live=unavailable (no comparison)"
    fi
    prev="$(count_lookup "$db.$table" "$PREV_FILE")"
    if [[ "$prev" =~ ^[0-9]+$ ]] && (( prev > 0 )) && [[ "$rc" =~ ^[0-9]+$ ]]; then
      prev_drop=$(( (prev - rc) * 100 / prev ))
      if (( prev_drop < 0 )); then prev_drop=0; fi
      if (( prev_drop >= DROP_ALERT_PCT )); then
        report "  table ${table}: vs previous drill ${prev} -> ${rc} DROP ${prev_drop}% -> FAIL"
        alert "row-count drop vs previous drill ${db}.${table}" "Now ${rc} vs ${prev} last drill (drop ${prev_drop}%)."
        sanity_fail=1
      elif (( prev_drop >= DROP_WARN_PCT )); then
        report "  table ${table}: vs previous drill ${prev} -> ${rc} drop ${prev_drop}% (warn)"
      fi
    fi
    log "census ${db}.${table} restored=${rc} live=${live:-?} prev=${prev:-?} ${verdict}"
  done
done

if [[ "$RC" -eq 0 && "$sanity_fail" -eq 0 ]]; then
  RESULT=pass
  cp "$NEW_COUNTS" "$PREV_FILE"
  chmod 600 "$PREV_FILE"
else
  RESULT=fail
  [[ "$RC" -ne 0 ]] && alert "restore failed (rc=${RC})" "Throwaway Postgres restore exited ${RC}. See $STAGE/official-raise.log. RTO ${RTO}s."
fi

# ---- 5) metrics ----
TIMES_FILE="$LOGDIR/per-db-times.txt"
[[ -f "$TIMES_FILE" ]] || : >"$TIMES_FILE"
DB_SIZES_FILE="$SIZES_FILE" RESULT="$RESULT" RTO_SECONDS="$RTO" \
  DB_TIMES_FILE="$TIMES_FILE" DB_AGES_FILE="$STAGE/db-ages.txt" \
  bash "$PUSH_SH" || log "WARN: metric push failed (raise rc=${RC})"

report "RESULT=${RESULT} rto=${RTO}s rc=${RC}"
if [[ -f "$TIMES_FILE" ]]; then
  while read -r db secs _; do
    [[ -n "$db" ]] && report "  restore ${db}: ${secs}s"
  done < "$TIMES_FILE"
fi
teardown_resources

# literal path (no $) so the rm guard never trips; unique per-run stage
# dirs are not used — fixed STAGE is overwritten each run instead.
if [[ "$STAGE" == /home/alexey/tmp/pg-fast-raise-weekly ]]; then
  find /home/alexey/tmp -maxdepth 1 -type d -name 'pg-fast-raise-weekly*' -mtime +14 -exec rm -rf {} + 2>/dev/null || true
fi

log "done result=${RESULT} rto=${RTO}s"
if [[ "$RESULT" == "pass" ]]; then exit 0; else exit 1; fi
