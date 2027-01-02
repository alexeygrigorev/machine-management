#!/usr/bin/env bash
# Permanent continuous healthcheck for Coolify Contabo Postgres + services.
#
# Runs ON the data node (contabo-b) and/or the primary (contabo-a) as a
# frequent cron job (see coolify-healthcheck.cron: every 5 min Europe/Berlin).
# This is the CONTINUOUS check — unlike the daily pg_dump job in backups/,
# this runs every few minutes and alerts on failure.
#
# What it checks:
#   1. Postgres pg-shared: pg_isready + SELECT 1 (docker exec into the
#      Coolify Postgres container, or TCP via PGHOST/PGPORT + password).
#   2. Postgres pg-relay:  same, against the separate Relay instance.
#   3. HTTP/app endpoints:  configurable list (Coolify UI, Relay, CMP, AISHL,
#      website) — curl must return 2xx/3xx within the timeout.
#   4. Content markers (CONTENT_CHECKS): 2xx/3xx plus a verbatim body marker.
#   5. AISHL django_q (CHECK_AISL_Q=1, data host only): recurring task
#      failures + worker progress. Dumps/WAL freshness, disk, and residual
#      Created-container detection. WAL freshness is idle-tolerant: a stale
#      shipper timestamp is verified against pg_stat_archiver + spool before
#      paging, so an idle DB is not a FAIL while a real archiving/shipper
#      stop still pages (a3348a3e/t1862u).
#   6. Website production worker (CHECK_WEBSITE_WORKER=1, contabo-a only):
#      out-of-process Docker watch for the singleton
#      coolify.resourceName=website-production-worker. Detects absent /
#      stopped / exited / created / unhealthy containers via `docker ps -a`
#      + `docker inspect` (read-only, never restarts). Alert-only: recovery
#      stays a supported Coolify redeploy / fenced rollout, never a blind
#      `docker start`. 2026-12-14 the worker ran unhealthy 12:36-13:17 CET
#      with a stale jobs_worker heartbeat and no page; this check pages it.
#   7. Website database target (WEBSITE_DB_PRIMARY=pg-website, website host
#      only): every container's saved DATABASE_URL / PgBouncer upstream for
#      the production website database, and a running pooler's live config,
#      must be the live primary, and that primary must not be in recovery.
#      2026-12-15 a pooler recreated from a stale .env sent production
#      writes to the retired database for 7 minutes.
#
# Alerting: on failure, sends email to ALERT_TO (default dev@dtcdev.click).
# Relay checks use direct SES SMTP; other checks use Relay's `alerts` sender,
# then direct SES as an independent same-run fallback. Undelivered FAILs persist
# and are sent with a LATE marker if the check recovers before retry succeeds.
# Dedupe/rate-limit: an alert fires once
# per failing check, then repeats at most every ALERT_REPEAT_MIN minutes
# while still failing; a RECOVERED notice goes out on transition back to OK.
# No alert spam for a single ongoing outage.
#
# Secrets: NEVER in git. All credentials/URLs come from an env file
# (/etc/coolify-healthcheck.env, root-only 600). See env.example.
#
# Exit code: 0 if every check passed, 1 if any check failed.
set -euo pipefail

ENV_FILE="${COOLIFY_HEALTHCHECK_ENV_FILE:-/etc/coolify-healthcheck.env}"
if [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
fi
# shellcheck disable=SC1090
source "${RELAY_ALERT_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/relay-alert-lib.sh}"

# Spec (t4280u GAP-07): DRILL=1 forces drill routing for the whole run — every
# alert goes ops-only (never Alexey) with a [DRILL] subject prefix instead of
# [OUTAGE]. Canonical flag; maps onto the DRILL_MODE/TEST_MODE gates below.
if [[ "${DRILL:-0}" == "1" ]]; then DRILL_MODE=1; fi

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

# Reserved test hosts must never become live monitor targets, even when public
# checks are skipped on this node. Validate before probes, state or mail writes.
validate_target_hosts() {
  local setting entry url authority host
  for setting in APP_URLS CONTENT_CHECKS; do
    for entry in ${!setting:-}; do
      url="${entry#*=}"; url="${url%%::*}"
      authority="${url#*://}"; authority="${authority%%[/?#]*}"
      authority="${authority##*@}"
      host="${authority%%:*}"; host="${host,,}"; host="${host%.}"
      case "$host" in
        example.test|*.example.test)
          log "ERROR: reserved example.test host in ${setting}; use a real health URL"
          return 1
          ;;
      esac
    done
  done
}
validate_target_hosts || exit 2

# ---- config (overridable via env file) ----
STATE_DIR="${STATE_DIR:-/var/lib/coolify-healthcheck}"
LOCK_FILE="${LOCK_FILE:-/var/lock/coolify-healthcheck.lock}"
LOG_FILE="${LOG_FILE:-/var/log/coolify-healthcheck.log}"

# --- backup freshness / disk (t1146u–t1153u; Contabo .dump.gz path, not parquet) ---
DUMP_DIR="${DUMP_DIR:-/var/backups/coolify-postgres}"
# website is NOT in the contabo-b default: its live primary is pg-website on
# contabo-c since 2026-12-16. The copy left in pg-shared on contabo-b has no
# clients, and its nightly dump kept dump-website green for 8 days while the
# live dump had no freshness check at all. contabo-c checks the live dump:
#   SKIP_BACKUP_CHECKS=0 EXPECT_DBS=website WEBSITE_BACKUP_S3=1 WAL_STACKS=pg-website
EXPECT_DBS="${EXPECT_DBS:-aisl relay}"
# DUMP_NESTED=1: dumps live in date subdirectories (<DUMP_DIR>/YYYY/MM/DD/, the
# layout dtc-website-backup writes on contabo-c). Entries whose name starts
# with a dot (staging of a dump still being written) are never counted.
# 0 (default): flat <DUMP_DIR>/<db>-*.dump.gz as written by coolify-pg-dump.sh.
DUMP_NESTED="${DUMP_NESTED:-0}"
WEBSITE_BACKUP_S3="${WEBSITE_BACKUP_S3:-0}"
WEBSITE_BACKUP_PROBE="${WEBSITE_BACKUP_PROBE:-/usr/local/sbin/website-backup-s3}"
# Databases that were dropped on purpose and must no longer be expected, even
# when an older env file still lists them in EXPECT_DBS. A retired DB is never
# evaluated; its old dump-<db> FAIL closes through the normal mark_ok path
# (one RECOVERED after INCIDENT_GREEN_SEC) instead of being pruned silently.
# cmp: Course Management Platform retired 2026-12-12; final archive
# coolify/postgres-archive/pg-shared/cmp/2026/12/cmp-final-20261214T070408Z.dump.gz,
# then the cmp DB was dropped from pg-shared (2026-12-14 ~07:05Z, intake e0a31656).
RETIRED_DUMP_DBS="${RETIRED_DUMP_DBS-cmp}"   # explicit empty = none retired
# Nightly dump at 02:30 Berlin → stale if newest artifact older than ~36h
DUMP_STALE_SECONDS="${DUMP_STALE_SECONDS:-129600}"
WAL_STATE_DIR="${WAL_SHIPPER_STATE_DIR:-/var/lib/coolify-wal-shipper}"
# Explicit empty (WAL_STACKS=) = no shipper marker on this host, run no WAL
# check. contabo-c sets WAL_STACKS=pg-website: backups/dtc-website-backup.sh
# writes last-success-pg-website after each verified upload.
WAL_STACKS="${WAL_STACKS-pg-shared}"
# archive_timeout=300 + shipper */1min → alert if last success > 20 min
WAL_STALE_SECONDS="${WAL_STALE_SECONDS:-1200}"
# Idle-tolerant verification (a3348a3e/t1862u, 2026-10-28T02:55Z false page):
# before paging a stale last-success, verify the live archiver (see
# wal_idle_verdict). 1 = verify (default), 0 = page on age alone (old behavior).
WAL_IDLE_VERIFY="${WAL_IDLE_VERIFY:-1}"
# The shipper publishes last-success by truncate+write; a concurrent read can
# land in the sub-ms window and see an empty file (the 02:55Z page: GNU
# date -d '' = today 00:00Z -> age exactly since midnight, plus empty `last=`).
# One bounded re-read before failing; the repo shipper also publishes
# atomically (mktemp+mv) since 91e25fd.
WAL_IDLE_REREAD_WAIT_SEC="${WAL_IDLE_REREAD_WAIT_SEC:-0.5}"
DISK_WARN_PERCENT="${DISK_WARN_PERCENT:-85}"
DISK_WARN_RECOVER_PERCENT="${DISK_WARN_RECOVER_PERCENT:-83}"
DISK_MAX_PERCENT="${DISK_MAX_PERCENT:-92}"
DISK_RECOVER_PERCENT="${DISK_RECOVER_PERCENT:-90}"
DISK_FAIL_CONSECUTIVE="${DISK_FAIL_CONSECUTIVE:-2}"
# Dumps and WAL markers belong to contabo-b (vmd210005). Select the data
# host by identity, never by path existence: losing both directories there
# must still alert. Explicit SKIP_BACKUP_CHECKS=0 enables missing-path drills
# and data hosts with another hostname; =1 disables local backup checks.
BACKUP_HOSTNAME="${BACKUP_HOSTNAME:-vmd210005}"
SKIP_BACKUP_CHECKS_AUTO=0
if [[ -z "${SKIP_BACKUP_CHECKS:-}" ]]; then
  if [[ "$(hostname -s)" == "$BACKUP_HOSTNAME" || "$(hostname -s)" == contabo-b ]]; then
    SKIP_BACKUP_CHECKS=0
  else
    SKIP_BACKUP_CHECKS=1
    SKIP_BACKUP_CHECKS_AUTO=1
  fi
else
  SKIP_BACKUP_CHECKS="${SKIP_BACKUP_CHECKS:-0}"
fi
SKIP_DISK_CHECK="${SKIP_DISK_CHECK:-0}"

# --- website production worker (a58be1a5, 2026-12-14) ---
# Out-of-process Docker watch for the singleton website worker on contabo-a.
# Opt-in: set CHECK_WEBSITE_WORKER=1 only on the host that runs the worker
# (contabo-a). Everywhere else the check SKIPs, so contabo-b never pages for
# a container it should not have. Alert-only: this check never runs
# `docker start/restart/rm/exec` — recovery stays a supported Coolify
# redeploy / fenced rollout after the dev@ page.
CHECK_WEBSITE_WORKER="${CHECK_WEBSITE_WORKER:-0}"
# Dapier's Compose services. Set CHECK_DAPIER=1 only on the host that runs them.
CHECK_DAPIER="${CHECK_DAPIER:-0}"
DAPIER_PROJECT="${DAPIER_PROJECT:-dapier}"
DAPIER_SERVICES="${DAPIER_SERVICES:-dapier-api dapier-worker dapier-dropbox dapier-worker-calls dapier-render-worker dapier-render-box dapier-scheduler dapier-jobs dapier-alarms dapier-bridge-events dapier-bridge-render dapier-bridge-dropbox}"
# A deploy recreates containers, so a failure must last into the next 5-minute run.
DAPIER_CONFIRM_SEC="${DAPIER_CONFIRM_SEC:-240}"
# The services' certificates for AWS. A daily job on Hetzner renews them 45 days before they
# end, so fewer than 30 days means that it has failed for two weeks. Empty: no check.
DAPIER_CERTIFICATES="${DAPIER_CERTIFICATES-/opt/dapier-host/secrets/*/aws.crt}"
DAPIER_CERTIFICATE_DAYS="${DAPIER_CERTIFICATE_DAYS:-30}"
WEBSITE_WORKER_LABEL="${WEBSITE_WORKER_LABEL:-website-production-worker}"
WEBSITE_WORKER_CONTAINER="${WEBSITE_WORKER_CONTAINER:-}"
# A `starting` health during a fresh recreate is a deploy, not an outage.
WEBSITE_WORKER_START_GRACE_SEC="${WEBSITE_WORKER_START_GRACE_SEC:-180}"

PG_SHARED_CONTAINER="${PG_SHARED_CONTAINER:-}"
# Coolify standalone-postgresql creates only the POSTGRES_USER role (pgadmin) —
# there is NO `postgres` role (2026-10-22 pg-relay alert: FATAL: role "postgres" does not exist).
PGUSER_SHARED="${PGUSER_SHARED:-pgadmin}"
PG_SHARED_DB="${PG_SHARED_DB:-postgres}"   # db used for SELECT 1 on pg-shared
PGHOST_SHARED="${PGHOST_SHARED:-127.0.0.1}"
PGPORT_SHARED="${PGPORT_SHARED:-5433}"
PGPASSWORD_SHARED="${PGPASSWORD_SHARED:-}"

PG_RELAY_CONTAINER="${PG_RELAY_CONTAINER:-}"
PGUSER_RELAY="${PGUSER_RELAY:-pgadmin}"
PG_RELAY_DB="${PG_RELAY_DB:-relay}"        # db used for SELECT 1 on pg-relay (NOT postgres)
PGHOST_RELAY="${PGHOST_RELAY:-127.0.0.1}"
PGPORT_RELAY="${PGPORT_RELAY:-5434}"
PGPASSWORD_RELAY="${PGPASSWORD_RELAY:-}"

# Coolify gives Postgres containers random uuid names (e.g. mqimefrti7ratmaliirnikov)
# that change on redeploy. When PG_*_CONTAINER is empty, resolve via the stable
# Coolify label (coolify.resourceName=pg-shared|pg-relay) on the local docker.
resolve_pg_container() {
  # $1=current value $2=coolify.resourceName
  local cur="$1" label="$2" found=""
  if [[ -z "$cur" ]] && command -v docker >/dev/null 2>&1; then
    found="$(docker ps --filter "label=coolify.resourceName=${label}" --format '{{.Names}}' 2>/dev/null | head -n 1)"
    if [[ -n "$found" ]]; then
      echo "$found"
      return 0
    fi
  fi
  echo "$cur"
}
PG_SHARED_CONTAINER="$(resolve_pg_container "$PG_SHARED_CONTAINER" "pg-shared")"
PG_RELAY_CONTAINER="$(resolve_pg_container "$PG_RELAY_CONTAINER" "pg-relay")"

# Space-separated name=url pairs, e.g.:
#   APP_URLS="coolify_ui=http://169.58.119.163:8000/ relay=https://relay.datatalks.club/health/"
# NOTE: these are STATUS-ONLY checks (2xx/3xx). They catch TCP/DNS outages
# but NOT wrong-content incidents (proxy default page, error page with 200).
# Pair every user-facing surface with a CONTENT_CHECKS entry below.
HTTP_TIMEOUT="${HTTP_TIMEOUT:-15}"
# Connect phase includes DNS. Contabo systemd-resolved occasionally stalls >5s
# (t1228u: FAIL http-relay "Resolving timed out after 5001 milliseconds" then
# RECOVERED next cron). Retry transient curl 28 / resolve-timeout only — never
# soft-pass real HTTP 4xx/5xx.
HTTP_CONNECT_TIMEOUT="${HTTP_CONNECT_TIMEOUT:-10}"
HTTP_RETRIES="${HTTP_RETRIES:-2}"
HTTP_RETRY_SLEEP_SEC="${HTTP_RETRY_SLEEP_SEC:-1}"
# curl 35 (SSL connect error / Recv failure: Connection reset by peer) and 56
# (recv failure) are retried exactly ONCE after a short sleep before FAIL.
# A second 35/56 still FAILs and alerts as usual.
HTTP_RESET_RETRY_SLEEP_SEC="${HTTP_RESET_RETRY_SLEEP_SEC:-5}"

# Space-separated name=url::marker triples for CONTENT-marker checks.
# The URL must return 2xx/3xx AND its body must contain the marker.
# Matching: body is lowercased + all whitespace stripped, then fixed-string
# (grep -F) matched — so write markers LOWERCASE with NO whitespace.
# Split is on the FIRST '=' (name|rest) then the FIRST '::' (url|marker):
# names/URLs must not contain '::' (no IPv6 literals), markers must not
# contain spaces or '::'. Example:
#   CONTENT_CHECKS='website_ready=https://datatalks.club/health/ready::"status":"ready"'
CONTENT_CHECKS="${CONTENT_CHECKS:-}"

ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"
ALERT_OPS_TO="${ALERT_OPS_TO:-dev@dtcdev.click}"
ALERT_FROM="${ALERT_FROM:-alerts@dtcdev.click}"
ALERT_FROM_NAME="${ALERT_FROM_NAME:-DTC Alerts}"
ALERT_MSMTP_ACCOUNT="${ALERT_MSMTP_ACCOUNT:-alerts}"
ALERT_REPEAT_MIN="${ALERT_REPEAT_MIN:-60}"
DIGEST_SCRIPT="${DIGEST_SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ops-daily-digest.sh}"
# One incident per service (t2813u/t2814u): grouping, hysteresis, dev = no mail.
# shellcheck source=incident-gate.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/incident-gate.sh"

strip_personal_recipients() {
  local raw="${1// /,}" tok
  local -a kept=()
  IFS=',' read -r -a parts <<< "$raw"
  for tok in "${parts[@]}"; do
    [[ -n "$tok" ]] || continue
    case "${tok,,}" in
      alexey@*|*alexey.s.grigoriev@*|orin@*) continue ;;
      *) kept+=("$tok") ;;
    esac
  done
  if [[ "${#kept[@]}" -eq 0 ]]; then
    echo "${ALERT_OPS_TO:-dev@dtcdev.click}"
  else
    local IFS=','
    echo "${kept[*]}"
  fi
}

enqueue_digest() {
  local chk="$1" lvl="$2" msg="$3"
  if [[ -x "$DIGEST_SCRIPT" ]]; then
    DIGEST_STATE_DIR="${DIGEST_STATE_DIR:-$STATE_DIR/digest}" \
      "$DIGEST_SCRIPT" --enqueue "coolify-healthcheck" "$chk" "$lvl" "$msg" 2>/dev/null || true
  fi
}

is_website_backup_alert() {
  [[ "$WEBSITE_BACKUP_S3" == 1 && ( "$1" == dump-website || "$1" == svc-dump-website ) ]]
}

direct_ses_send() {
  # $1=recipient CSV $2=subject $3=body. Never logs message contents.
  local to_csv="${1// /,}" subject="$2" body="$3"
  local to_header envelope_from from_header sendmail_bin
  local -a to_args=() msmtp_args=() sendmail_args=()
  DIRECT_SES_TRANSPORT=""
  IFS=',' read -r -a to_args <<< "$to_csv"
  to_header="${to_csv//,/, }"
  local from_pat='<([^>]+)>'
  if [[ "$ALERT_FROM" =~ $from_pat ]]; then
    envelope_from="${BASH_REMATCH[1]}"
    from_header="$ALERT_FROM"
  elif [[ -n "${ALERT_FROM_NAME:-}" ]]; then
    envelope_from="$ALERT_FROM"
    from_header="${ALERT_FROM_NAME} <${ALERT_FROM}>"
  else
    envelope_from="$ALERT_FROM"
    from_header="$ALERT_FROM"
  fi
  [[ -n "${ALERT_MSMTP_ACCOUNT:-}" ]] && msmtp_args+=("-a" "$ALERT_MSMTP_ACCOUNT")
  [[ -n "$envelope_from" ]] && msmtp_args+=("-f" "$envelope_from")
  if command -v msmtp >/dev/null 2>&1; then
    if relay_build_html_mime "$from_header" "$to_header" "$subject" "$body" \
      | msmtp "${msmtp_args[@]}" -- "${to_args[@]}" 2>/dev/null; then
      DIRECT_SES_TRANSPORT=msmtp
      return 0
    fi
  elif command -v sendmail >/dev/null 2>&1; then
    sendmail_args=(-t)
    sendmail_bin="$(command -v sendmail)"
    if [[ "$(readlink -f "$sendmail_bin" 2>/dev/null || echo "$sendmail_bin")" == *msmtp* ]]; then
      [[ -n "${ALERT_MSMTP_ACCOUNT:-}" ]] && sendmail_args+=("-a" "$ALERT_MSMTP_ACCOUNT")
    fi
    [[ -n "$envelope_from" ]] && sendmail_args+=("-f" "$envelope_from")
    if relay_build_html_mime "$from_header" "$to_header" "$subject" "$body" \
      | sendmail "${sendmail_args[@]}" 2>/dev/null; then
      DIRECT_SES_TRANSPORT=sendmail
      return 0
    fi
  fi
  return 1
}

queue_pending_alert() {
  # Durable fallback for a FAIL that both Relay and SES could not deliver.
  local name="$1" recipients="$2" subject="$3" body="$4"
  local destination="${STATE_DIR}/${name}.pending" temporary
  temporary="$(mktemp "${destination}.XXXXXX")" || return 1
  {
    printf '%s\n' "$recipients"
    printf '%s\n' "$subject"
    printf '%s\n' "$body"
  } > "$temporary"
  chmod 600 "$temporary"
  mv -f -- "$temporary" "$destination"
}

retry_pending_alert() {
  # $1=check-name $2=late flag. A recovered check's retained FAIL is sent
  # with an explicit LATE marker so operators can distinguish it from current.
  local name="$1" late="${2:-0}"
  local pending="${STATE_DIR}/${name}.pending" recipients subject body
  [[ -f "$pending" ]] || return 0
  IFS= read -r recipients < "$pending" || return 1
  subject="$(sed -n '2p' "$pending")"
  body="$(tail -n +3 "$pending")"
  if [[ "$late" == 1 && "$subject" != *'] RECOVERED '* ]]; then
    subject="${subject} [LATE]"
    body="LATE delivery: the check recovered before transport succeeded.

${body}"
  fi
  local ALERT_FROM="$ALERT_FROM"
  if is_website_backup_alert "$name"; then
    recipients=dev@dtcdev.click
    ALERT_FROM=alerts@dtcdev.click
  fi
  if direct_ses_send "$recipients" "$subject" "$body"; then
    rm -f -- "$pending"
    if [[ "$subject" == *'] RECOVERED '* ]]; then
      printf 'STATUS=OK\nLAST_ALERT=0\nFAIL_SINCE=0\n' > "${STATE_DIR}/${name}.state"
    else
      printf 'STATUS=FAIL\nLAST_ALERT=%s\nFAIL_SINCE=%s\n' "$NOW" "$NOW" > "${STATE_DIR}/${name}.state"
    fi
    log "ALERT check=${name} subject='${subject}' via=ses-${DIRECT_SES_TRANSPORT} to=${recipients}"
    return 0
  fi
  log "WARN: retained alert delivery failed for ${name}; pending message kept"
  return 1
}
# When 1, skip APP_URLS + CONTENT_CHECKS that hit public hostnames (dedupe:
# only one Contabo node should page for the same public URL). Keep local
# checks (127.0.0.1 / 10.100.0.x). Set on contabo-a; leave 0 on contabo-b.
SKIP_PUBLIC_HTTP_CHECKS="${SKIP_PUBLIC_HTTP_CHECKS:-0}"

# --- latency probes (f5d8e22b: TTFB + total per URL into VictoriaMetrics) ---
# Space-separated name=url::service triples. Probe list covers AC2:
# AISHL home + one content page, Relay /health,
# website home + /events/past, plus the 3 AWS-hosted services for AC1
# (hub/ops/dapier never pass through the Contabo Traefik proxies, so probes
# are their only per-service latency source). Hub/ops/dapier targets are
# health endpoints (cheap and meaningful; the old bare "/" pages returned 200
# while saying nothing about API health). Service label groups PromQL p95
# per service (aisl, relay, website, hub, ops, dapier). TTFB/total
# recorded even on HTTP 4xx/5xx (status label preserves the code); curl
# transport failures record -1. Health endpoint checks remain separate.
LATENCY_PROBES="${LATENCY_PROBES-aisl_home=https://aishippinglabs.com/::aisl aisl_content=https://aishippinglabs.com/blog/what-does-an-ai-engineer-do::aisl relay_health=https://relay.datatalks.club/health/::relay website_home=https://datatalks.club/::website website_events_past=https://datatalks.club/events/past::website hub_home=https://hub.dtcdev.click/health::hub ops_home=https://ops.dtcdev.click/api/health::ops dapier_home=https://dapier.dtcdev.click/health::dapier}"
LATENCY_PUSH_ENABLED="${LATENCY_PUSH_ENABLED:-1}"
# Contabo hosts reach VM over WireGuard; Hetzner deadman overrides via SSH.
LATENCY_PUSH_URL="${LATENCY_PUSH_URL:-http://10.100.0.1:8429/api/v1/import/prometheus}"
LATENCY_PUSH_TIMEOUT="${LATENCY_PUSH_TIMEOUT:-10}"
# Slowness alert (AC3 probe leg): TTFB > 3s sustained >=10min -> mail ONLY to
# LATENCY_ALERT_TO (default dev@dtcdev.click) from alerts@dtcdev.click, with
# RECOVERED, max 1 repeat/hour, hysteresis (fire 3.0s, recover 2.5s).
LATENCY_TTFB_WARN_SEC="${LATENCY_TTFB_WARN_SEC:-3}"
LATENCY_TTFB_RECOVER_SEC="${LATENCY_TTFB_RECOVER_SEC:-2.5}"
LATENCY_SUSTAIN_SEC="${LATENCY_SUSTAIN_SEC:-600}"
LATENCY_ALERT_TO="${LATENCY_ALERT_TO:-dev@dtcdev.click}"

# Infra alerts go ONLY to dev@dtcdev.click (intake 19fefe6f). Remove personal
# (alexey@*, alexey.s.grigoriev@*) and orin@* recipients from every configured
# recipient list once, up front, so no env override or alert level can page a
# personal inbox. Lists without such addresses are left byte-identical.
dev_only_recipients() {
  local raw="${1// /,}" tok
  local -a kept=()
  IFS=',' read -r -a parts <<< "$raw"
  for tok in "${parts[@]}"; do
    [[ -n "$tok" ]] || continue
    case "${tok,,}" in
      alexey@*|*alexey.s.grigoriev@*|orin@*) continue ;;
      *) kept+=("$tok") ;;
    esac
  done
  if [[ "${#kept[@]}" -eq 0 ]]; then
    echo "dev@dtcdev.click"
  else
    local IFS=','
    echo "${kept[*]}"
  fi
}
for _dev_only_var in ALERT_TO ALERT_OPS_TO LATENCY_ALERT_TO; do
  if [[ "${!_dev_only_var:-}" =~ ([Aa][Ll][Ee][Xx][Ee][Yy]@|[Aa][Ll][Ee][Xx][Ee][Yy]\.[Ss]\.[Gg][Rr][Ii][Gg][Oo][Rr][Ii][Ee][Vv]@|[Oo][Rr][Ii][Nn]@) ]]; then
    printf -v "$_dev_only_var" '%s' "$(dev_only_recipients "${!_dev_only_var}")"
  fi
done
unset _dev_only_var
LATENCY_STATE_SUFFIX="${LATENCY_STATE_SUFFIX:-latency}"

command -v curl >/dev/null 2>&1 || { log "ERROR: missing required binary: curl"; exit 1; }
command -v flock >/dev/null 2>&1 || { log "ERROR: missing required binary: flock"; exit 1; }

umask 077
mkdir -p "$STATE_DIR"
exec 9>"$LOCK_FILE"
flock -n 9 || { log "WARN: another healthcheck run is in progress (lock: $LOCK_FILE); skipping"; exit 0; }

FAILED=0
NOW="$(date +%s)"

send_alert() {
  # $1=check-name $2=subject-suffix $3=body
  local name="$1" subject="$2" body="$3"
  local website_backup=0 ALERT_FROM="$ALERT_FROM"
  if is_website_backup_alert "$name"; then
    website_backup=1
    ALERT_FROM=alerts@dtcdev.click
  fi
  SEND_ALERT_DELIVERED=0
  local state_file="${STATE_DIR}/${name}.state"
  retry_pending_alert "$name" 0 || true
  local last_alert=0 last_status=""
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_alert="${LAST_ALERT:-0}"; last_status="${STATUS:-}"
    FAIL_SINCE="${FAIL_SINCE:-0}"
  fi
  local is_recovery=0
  [[ "$subject" == RECOVERED* ]] && is_recovery=1
  # gated=1: prod FAIL decided by incident-gate.sh (it alone rate-limits, so a
  # new failure reason is never swallowed by the per-check repeat timer);
  # gated=2: dev/staging; gated=0: recovery/WARN/drill/latency/misconfig.
  local gated=0
  if [[ "$is_recovery" -eq 0 && "$subject" != WARN* && "${DRILL_MODE:-0}" != "1" && "${TEST_MODE:-0}" != "1" \
        && "$name" != *DRILL* && "$name" != *TEST* && "$name" != latency-* && "$name" != misconfig-* ]]; then
    gated=1
    [[ "$(incident_class "$name")" == dev ]] && gated=2
  fi
  if [[ "$is_recovery" -eq 0 && "$last_status" == "FAIL" && "$gated" -ne 1 && "$name" != misconfig-* ]]; then
    local elapsed_min=$(( (NOW - last_alert) / 60 ))
    if [[ "$elapsed_min" -lt "$ALERT_REPEAT_MIN" ]]; then
      SEND_ALERT_DELIVERED=1
      return 0  # still failing, recently alerted — dedupe
    fi
  fi
  if [[ "$gated" -ne 0 ]]; then
    if [[ "$gated" -eq 2 ]]; then
      incident_dev_note "$name" "$subject" "$body"
      printf 'STATUS=FAIL\nLAST_ALERT=%s\nFAIL_SINCE=%s\n' "$NOW" "${FAIL_SINCE:-$NOW}" > "$state_file"
      SEND_ALERT_DELIVERED=1
      return 0
    fi
    local svc verdict
    svc="$(incident_service "$name")"
    if [[ "$website_backup" == 1 || "$name" == dapier-events || "$name" == dapier-certificates ]]; then
      verdict="$(incident_fail "$svc" "$name" "$body" once)"
    else
      verdict="$(incident_fail "$svc" "$name" "$body")"
    fi
    if [[ "$verdict" == escalate* ]]; then
      local note="${verdict#escalate }"
      log "ESCALATE check=${name}: service incident '${svc}' ${note}"
      subject="ESCALATION still failing"
      body="ESCALATION: service '${svc}' ${note}.
The incident's FAIL mail went out earlier; this is not a new incident. Escalations are sent when the failure reason changes or the incident is older than $(( INCIDENT_ESCALATE_AFTER_SEC / 60 )) min, at most every $(( INCIDENT_ESCALATE_EVERY_SEC / 60 )) min. One RECOVERED follows after 5 min green.
${body}"
    elif [[ "$verdict" != send ]]; then
      log "HOLD check=${name}: part of service incident '${svc}' reason=$(incident_reason_sig "$body")"
      local fs="${FAIL_SINCE:-0}"; [[ "$last_status" == "FAIL" && "$fs" -gt 0 ]] || fs="$NOW"
      printf 'STATUS=FAIL\nLAST_ALERT=0\nFAIL_SINCE=%s\n' "$fs" > "$state_file"
      SEND_ALERT_DELIVERED=1
      return 0
    elif [[ "$website_backup" == 0 ]]; then
      body="Incident: service '${svc}' (first failing check: ${name}). Sibling checks of this service fail into the same incident without extra mail; a changed failure reason or an incident older than $(( INCIDENT_ESCALATE_AFTER_SEC / 60 )) min sends one ESCALATION (at most hourly); one RECOVERED follows after 5 min green.
${body}"
    fi
  fi
  local full_subject="[coolify-healthcheck] ${subject} (${name})"
  # Routing policy (t4280u): prod user-facing FAIL/ESCALATION (http-*/content-*
  # app probes) pages wake the Developer, so they carry [OUTAGE]; drill runs
  # stay ops-only with [DRILL]. Infra checks (pg/dump/wal/disk) and WARN/
  # RECOVERED keep their plain ops subjects.
  if [[ "$subject" == FAIL* || "$subject" == ESCALATION* ]]; then
    if [[ "${DRILL_MODE:-0}" == "1" ]]; then
      full_subject="[DRILL] ${full_subject}"
    elif [[ "$gated" == 1 && ( "$name" == http-* || "$name" == content-* ) ]]; then
      full_subject="[OUTAGE] ${full_subject}"
    fi
  fi
  local sent="no"
  # Policy (t1885u / 3bf25bda AC2 & AC4):
  # 1. RECOVERED, WARN, dev-surface checks (*_dev), and drills/tests NEVER email alexey@.
  # 2. Unconfigured wrong-host invocations (e.g. bare run on RMTHZ where /etc/coolify-healthcheck.env
  #    is absent and real /usr/bin/msmtp is on PATH) strip alexey@ so wrong-host runs cannot page alexey@.
  local effective_to="$ALERT_TO"
  local msmtp_resolved
  msmtp_resolved="$(command -v msmtp 2>/dev/null || true)"
  local datamailer_resolved
  datamailer_resolved="$(command -v datamailer 2>/dev/null || true)"
  if [[ "$website_backup" == 1 ]]; then
    effective_to=dev@dtcdev.click
  elif [[ "$is_recovery" -eq 1 || "$subject" == WARN* || "$name" == *_dev || "$name" == *-dev || "$name" == *DRILL* || "$name" == *TEST* || "${DRILL_MODE:-0}" == "1" || "${TEST_MODE:-0}" == "1" ]]; then
    enqueue_digest "$name" "$subject" "$body"
    effective_to="$(strip_personal_recipients "$ALERT_TO")"
  elif [[ ! -f "$ENV_FILE" && ( "$msmtp_resolved" == "/usr/bin/msmtp" || "$datamailer_resolved" == "/usr/local/bin/datamailer" ) && "${COOLIFY_HEALTHCHECK_ALLOW_UNCONFIGURED_PROD_MAIL:-0}" != "1" ]]; then
    log "WARN check=${name}: unconfigured host (${ENV_FILE} absent, real mail transport) — stripping personal recipients"
    effective_to="$(strip_personal_recipients "$ALERT_TO")"
  fi
  local to_csv="${effective_to// /,}"
  if [[ "$website_backup" == 1 ]]; then
    if direct_ses_send "$to_csv" "$full_subject" "$body"; then
      sent="ses-${DIRECT_SES_TRANSPORT}"
    fi
  elif [[ "${name,,}" == *relay* ]]; then
    # Relay self-checks must stay independent of Relay for outage paging.
    if direct_ses_send "$to_csv" "$full_subject" "$body"; then
      sent="ses-${DIRECT_SES_TRANSPORT}"
    else
      log "WARN: no MTA (sendmail/msmtp) for Relay self-monitor ${name}"
    fi
  elif relay_send_alert "$to_csv" "$full_subject" "$body"; then
    sent="relay"
  else
    log "WARN: Relay delivery failed for ${name}"
    if direct_ses_send "$to_csv" "$full_subject" "$body"; then
      sent="ses-${DIRECT_SES_TRANSPORT}"
    else
      log "WARN: direct SES fallback failed for ${name}"
    fi
  fi
  log "ALERT check=${name} subject='${full_subject}' via=${sent} to=${to_csv}"
  if [[ "$sent" == "no" ]]; then
    log "FAIL check=mail-${name}: delivery failed; retaining state for retry"
    if [[ "$is_recovery" -eq 0 || "$website_backup" == 1 ]]; then
      queue_pending_alert "$name" "$to_csv" "$full_subject" "$body" || \
        log "ERROR: failed to retain undelivered alert for ${name}"
    fi
    FAILED=1
    return 0
  fi
  rm -f -- "${STATE_DIR}/${name}.pending"
  SEND_ALERT_DELIVERED=1
  if [[ "$is_recovery" -eq 1 ]]; then
    printf 'STATUS=OK\nLAST_ALERT=0\nFAIL_SINCE=0\n' > "$state_file"
  else
    local fail_since="${FAIL_SINCE:-$NOW}"
    if [[ "${last_status:-}" != "FAIL" || -z "${FAIL_SINCE:-}" || "${FAIL_SINCE:-0}" -eq 0 ]]; then
      fail_since="$NOW"
    fi
    printf 'STATUS=FAIL\nLAST_ALERT=%s\nFAIL_SINCE=%s\n' "$NOW" "$fail_since" > "$state_file"
  fi
}

mark_ok() {
  # $1=check-name. Per-check state goes OK at once; the single RECOVERED mail
  # for the service incident goes out only after INCIDENT_GREEN_SEC (5 min) of
  # continuous green across every check of that service (incident-gate.sh).
  local name="$1"
  local state_file="${STATE_DIR}/${name}.state"
  if ! retry_pending_alert "$name" 1; then
    FAILED=1
    is_website_backup_alert "$name" && return 0
  fi
  local last_status="" fail_since=0
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_status="${STATUS:-}"
    fail_since="${FAIL_SINCE:-0}"
  fi
  local svc verdict="none"
  svc="$(incident_service "$name")"
  if [[ "$(incident_class "$name")" == dev ]]; then
    [[ "$last_status" == "FAIL" ]] && incident_dev_note "$name" RECOVERED "Check '${name}' is green again."
  else
    # Called every run, not only on FAIL->OK: the green clock must keep ticking.
    verdict="$(incident_green "$svc" "$name")"
  fi
  printf 'STATUS=OK\nLAST_ALERT=0\nFAIL_SINCE=0\n' > "$state_file"
  if [[ "$verdict" == recover ]]; then
    local since dur=0
    since="$(incident_open_since "$svc")"
    [[ "$since" =~ ^[0-9]+$ && "$since" -gt 0 ]] && dur=$(( NOW - since ))
    send_alert "svc-${svc}" "RECOVERED" "Service '${svc}' incident closed at $(date -u '+%Y-%m-%dT%H:%M:%SZ'): all checks green for $(( INCIDENT_GREEN_SEC / 60 )) min (incident lasted ${dur}s)."
  elif [[ "$verdict" == hold ]]; then
    log "OK check=${name}: green, service '${svc}' incident held open until ${INCIDENT_GREEN_SEC}s of continuous green"
  fi
}

is_public_url() {
  # $1=url — true (return 0) when the URL host is not loopback/WG-private.
  local url="$1" host
  host="$(printf '%s' "$url" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##' | sed -E 's#[:/].*##')"
  case "$host" in
    127.0.0.1|localhost|::1) return 1 ;;
    10.100.0.*|10.0.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 1 ;;
    *) return 0 ;;
  esac
}

check_postgres() {
  # $1=stack $2=container $3=user $4=db $5=host $6=port $7=password
  local stack="$1" container="$2" user="$3" db="$4" host="$5" port="$6" password="$7"
  local name="pg-${stack}" out rc
  if [[ -n "$container" ]]; then
    if ! command -v docker >/dev/null 2>&1; then
      log "FAIL check=${name}: docker not found but PG container configured"
      send_alert "$name" "FAIL" "docker binary missing on $(hostname); cannot pg_isready container ${container}."
      FAILED=1; return
    fi
    out="$(docker exec "$container" pg_isready -U "$user" -d "$db" 2>&1)" && rc=0 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
      log "FAIL check=${name}: pg_isready via ${container}: ${out}"
      send_alert "$name" "FAIL" "pg_isready failed for ${stack} via container ${container}: ${out}"
      FAILED=1; return
    fi
    out="$(docker exec "$container" psql -U "$user" -d "$db" -tAc 'SELECT 1' 2>&1)" && rc=0 || rc=$?
    if [[ "$rc" -ne 0 || "$(echo "$out" | tr -d '[:space:]')" != "1" ]]; then
      log "FAIL check=${name}: SELECT 1 via ${container}: rc=${rc} out='${out}'"
      if [[ "$out" == *'role "'*'" does not exist'* ]]; then
        log "HINT check=${name}: Coolify Postgres has no 'postgres' role — set PGUSER_${stack^^} to the Coolify POSTGRES_USER (usually pgadmin) in ${ENV_FILE}"
      fi
      send_alert "$name" "FAIL" "SELECT 1 failed for ${stack} via container ${container} (rc=${rc}): ${out}"
      FAILED=1; return
    fi
  else
    if ! command -v pg_isready >/dev/null 2>&1; then
      log "FAIL check=${name}: pg_isready not found and no container configured (need postgresql-client)"
      send_alert "$name" "FAIL" "pg_isready missing on $(hostname) and no ${stack} container configured; cannot check TCP ${host}:${port}."
      FAILED=1; return
    fi
    out="$(PGPASSWORD="$password" pg_isready -h "$host" -p "$port" -d "$db" 2>&1)" && rc=0 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
      log "FAIL check=${name}: pg_isready ${host}:${port}: ${out}"
      send_alert "$name" "FAIL" "pg_isready failed for ${stack} at ${host}:${port}: ${out}"
      FAILED=1; return
    fi
    if ! command -v psql >/dev/null 2>&1; then
      log "OK check=${name}: pg_isready ${host}:${port} ok (psql absent, SELECT 1 skipped)"
      mark_ok "$name"; return
    fi
    out="$(PGPASSWORD="$password" PGHOST="$host" PGPORT="$port" PGUSER="$user" psql -d "$db" -tAc 'SELECT 1' 2>&1)" && rc=0 || rc=$?
    if [[ "$rc" -ne 0 || "$(echo "$out" | tr -d '[:space:]')" != "1" ]]; then
      log "FAIL check=${name}: SELECT 1 ${host}:${port}/${db}: rc=${rc} out='${out}'"
      if [[ "$out" == *'role "'*'" does not exist'* ]]; then
        log "HINT check=${name}: Coolify Postgres has no 'postgres' role — set PGUSER_${stack^^} to the Coolify POSTGRES_USER (usually pgadmin) in ${ENV_FILE}"
      fi
      send_alert "$name" "FAIL" "SELECT 1 failed for ${stack} at ${host}:${port}/${db} (rc=${rc}): ${out}"
      FAILED=1; return
    fi
  fi
  log "OK check=${name}"
  mark_ok "$name"
}


# Curl with bounded retries for transient DNS/connect timeouts (curl rc 28).
# Prints http_code on stdout when successful; on final failure prints curl stderr
# (and possibly a trailing http_code of 000) and returns curl's rc.
curl_http_code() {
  # $1=url  $2=extra curl args for body sink, e.g. empty or "-o /tmp/x"
  # Uses global HTTP_* knobs. Echoes code to stdout; returns curl rc.
  local url="$1"; shift
  local attempt=1 max=$((HTTP_RETRIES + 1)) code rc err reset_retried=0
  while true; do
    err="$(mktemp)"
    code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout "$HTTP_CONNECT_TIMEOUT" --max-time "$HTTP_TIMEOUT" "$@" "$url" 2>"$err")" && rc=0 || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      rm -f "$err"
      printf '%s\n' "$code"
      return 0
    fi
    # Transient: resolve/connect timeout (28). Retry up to HTTP_RETRIES times.
    if [[ "$rc" -eq 28 && "$attempt" -lt "$max" ]]; then
      log "WARN check=http-retry: attempt=${attempt}/${max} url=${url} rc=28 detail=$(tr -d '\n' <"$err"); sleeping ${HTTP_RETRY_SLEEP_SEC}s" >&2
      rm -f "$err"
      sleep "$HTTP_RETRY_SLEEP_SEC"
      attempt=$((attempt + 1))
      continue
    fi
    # Transient: TLS/recv reset (35/56). Retry exactly once.
    if [[ ( "$rc" -eq 35 || "$rc" -eq 56 ) && "$reset_retried" -eq 0 ]]; then
      log "WARN check=http-retry: url=${url} rc=${rc} detail=$(tr -d '\n' <"$err"); one reset retry after ${HTTP_RESET_RETRY_SLEEP_SEC}s" >&2
      rm -f "$err"
      reset_retried=1
      sleep "$HTTP_RESET_RETRY_SLEEP_SEC"
      continue
    fi
    # Final failure: surface curl stderr + code (often 000)
    if [[ -s "$err" ]]; then
      printf '%s %s\n' "$(tr -d '\n' <"$err")" "${code:-000}"
    else
      printf '%s\n' "${code:-000}"
    fi
    rm -f "$err"
    return "$rc"
  done
}

# report_misconfig <check> <url> <curl-rc> <detail>: the probe target does not
# resolve (dd66c01a). Class monitor-misconfig: one mail per episode, and the
# check is taken OUT of any service incident (mark_ok) so it can neither open
# nor hold one — a retired hostname must never mask a real outage again.
report_misconfig() {
  local name="$1" url="$2" rc="$3" detail="$4" host svc verdict since
  host="$(_probe_url_host "$url")"
  svc="$(incident_service "$name")"
  log "MISCONFIG check=${name}: ${url} host '${host}' does not resolve (curl rc=${rc}: ${detail}); class=monitor-misconfig, service incident '${svc}' not opened"
  mark_ok "$name"
  verdict="$(monitor_misconfig "$name")"
  if [[ "$verdict" == send ]]; then
    since="$(monitor_misconfig_since "$name")"
    send_alert "misconfig-${name}" "MONITOR-MISCONFIG" "Monitor misconfiguration on $(hostname): probe '${name}' cannot resolve '${host}' (${url}; curl rc=${rc}: ${detail}) since $(date -u -d "@${since}" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "${since}").
This probe is NOT watching service '${svc}' until its target is fixed (retired alias? typo? env file drift?). It does not open or hold the '${svc}' service incident, so real failures from other probes still page.
If '${host}' is supposed to exist, this can also be a real DNS outage: check 'dig ${host}'.
Sent once per episode (class monitor-misconfig); no hourly repeats."
  fi
  FAILED=1
}

check_http() {
  # $1=name $2=url
  local name="http-${1}" url="$2" code rc
  code="$(curl_http_code "$url")" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]] && probe_resolution_failure "$rc" "$url"; then
    report_misconfig "$name" "$url" "$rc" "$code"
    return
  fi
  monitor_misconfig_clear "$name"
  if [[ "$rc" -ne 0 ]]; then
    log "FAIL check=${name}: curl ${url}: ${code}"
    send_alert "$name" "FAIL" "HTTP check failed for '${1}' (${url}): ${code}"
    FAILED=1; return
  fi
  if [[ ! "$code" =~ ^[23] ]]; then
    log "FAIL check=${name}: ${url} returned HTTP ${code}"
    send_alert "$name" "FAIL" "HTTP check for '${1}' (${url}) returned status ${code} (want 2xx/3xx)."
    FAILED=1; return
  fi
  log "OK check=${name}: ${url} -> ${code}"
  mark_ok "$name"
}

check_content() {
  # $1=name $2=url $3=marker (lowercase, no whitespace — see CONTENT_CHECKS)
  local name="content-${1}" url="$2" marker="$3" code rc body_file
  body_file="$(mktemp)" || { log "FAIL check=${name}: mktemp failed"; FAILED=1; return; }
  # Same transient DNS retry as check_http (t1228u).
  local attempt=1 max=$((HTTP_RETRIES + 1)) err reset_retried=0
  while true; do
    err="$(mktemp)"
    code="$(curl -sS -o "$body_file" -w '%{http_code}' --connect-timeout "$HTTP_CONNECT_TIMEOUT" --max-time "$HTTP_TIMEOUT" "$url" 2>"$err")" && rc=0 || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      rm -f "$err"
      break
    fi
    if [[ "$rc" -eq 28 && "$attempt" -lt "$max" ]]; then
      log "WARN check=content-retry: attempt=${attempt}/${max} url=${url} rc=28 detail=$(tr -d '
' <"$err"); sleeping ${HTTP_RETRY_SLEEP_SEC}s"
      rm -f "$err"
      sleep "$HTTP_RETRY_SLEEP_SEC"
      attempt=$((attempt + 1))
      continue
    fi
    if [[ ( "$rc" -eq 35 || "$rc" -eq 56 ) && "$reset_retried" -eq 0 ]]; then
      log "WARN check=content-retry: url=${url} rc=${rc} detail=$(tr -d '\n' <"$err"); one reset retry after ${HTTP_RESET_RETRY_SLEEP_SEC}s"
      rm -f "$err"
      reset_retried=1
      sleep "$HTTP_RESET_RETRY_SLEEP_SEC"
      continue
    fi
    detail="$(tr -d '
' <"$err") ${code:-000}"
    rm -f "$err"
    if probe_resolution_failure "$rc" "$url"; then
      rm -f "$body_file"
      report_misconfig "$name" "$url" "$rc" "$detail"
      return
    fi
    monitor_misconfig_clear "$name"
    log "FAIL check=${name}: curl ${url}: rc=${rc} detail='${detail}'"
    send_alert "$name" "FAIL" "Content check failed for '${1}' (${url}): curl rc=${rc}: ${detail}"
    FAILED=1; rm -f "$body_file"; return
  done
  monitor_misconfig_clear "$name"
  if [[ ! "$code" =~ ^[23] ]]; then
    log "FAIL check=${name}: ${url} returned HTTP ${code} (want 2xx/3xx; marker not evaluated)"
    send_alert "$name" "FAIL" "Content check for '${1}' (${url}) returned status ${code}; marker '${marker}' not evaluated."
    FAILED=1; rm -f "$body_file"; return
  fi
  if tr '[:upper:]' '[:lower:]' < "$body_file" | tr -d '[:space:]' | grep -Fq -- "$marker"; then
    log "OK check=${name}: ${url} -> ${code} marker='${marker}'"
    mark_ok "$name"
  else
    log "FAIL check=${name}: ${url} -> ${code} but marker '${marker}' absent"
    send_alert "$name" "FAIL" "Content check for '${1}' (${url}) returned HTTP ${code} but the body lacks marker '${marker}' — the app may be serving wrong content (proxy default page, error page with 200, or empty body)."
    FAILED=1
  fi
  rm -f "$body_file"
}

# Latency probes (f5d8e22b AC2+AC3): TTFB + total per URL into VictoriaMetrics.
# Metrics (Prometheus exposition, pushed to LATENCY_PUSH_URL):
#   probe_ttfb_seconds{probe,service,url_host,status,host}
#   probe_total_seconds{probe,service,url_host,status,host}
# url_host is the URL authority only (no query string / PII). status is the
# HTTP code or "000" on transport failure (values -1).
LATENCY_METRICS_FILE=""
trap '[[ -z "${LATENCY_METRICS_FILE:-}" ]] || rm -f -- "$LATENCY_METRICS_FILE"' EXIT
latency_metrics_init() {
  LATENCY_METRICS_FILE="$(mktemp)" || return 1
}
latency_metrics_emit() {
  # $1=probe $2=service $3=url_host $4=status $5=ttfb $6=total
  local probe="$1" service="$2" uhost="$3" status="$4" ttfb="$5" total="$6"
  local hname
  hname="$(hostname)"
  {
    printf 'probe_ttfb_seconds{probe="%s",service="%s",url_host="%s",status="%s",host="%s"} %s\n' \
      "$probe" "$service" "$uhost" "$status" "$hname" "$ttfb"
    printf 'probe_total_seconds{probe="%s",service="%s",url_host="%s",status="%s",host="%s"} %s\n' \
      "$probe" "$service" "$uhost" "$status" "$hname" "$total"
  } >> "$LATENCY_METRICS_FILE"
}
latency_metrics_push() {
  [[ "${LATENCY_PUSH_ENABLED:-1}" == "1" ]] || return 0
  [[ -s "${LATENCY_METRICS_FILE:-}" ]] || return 0
  [[ -n "${LATENCY_PUSH_URL:-}" ]] || { log "WARN latency-push: LATENCY_PUSH_URL empty, skipping"; return 0; }
  if curl -fsS --max-time "$LATENCY_PUSH_TIMEOUT" --data-binary "@$LATENCY_METRICS_FILE" \
      "$LATENCY_PUSH_URL" -o /dev/null 2>/dev/null; then
    log "OK latency-push: pushed $(grep -c '^probe_' "$LATENCY_METRICS_FILE") series to VM"
  else
    log "WARN latency-push: push to VM failed (metrics kept in log only)"
  fi
  rm -f "$LATENCY_METRICS_FILE"
  LATENCY_METRICS_FILE=""
}
send_latency_alert() {
  # $1=probe $2=subject-suffix $3=body — always to LATENCY_ALERT_TO only.
  local probe="$1" subject="$2" body="$3"
  local name="latency-${probe}-${LATENCY_STATE_SUFFIX}"
  local state_file="${STATE_DIR}/${name}.state"
  local STATUS="" LAST_ALERT=0 FIRST_EXCEED=0 FAIL_SINCE=0
  local last_alert=0 last_status="" first_exceed=0
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_alert="${LAST_ALERT:-0}"; last_status="${STATUS:-}"; first_exceed="${FIRST_EXCEED:-0}"
  fi
  local is_recovery=0
  [[ "$subject" == RECOVERED* ]] && is_recovery=1
  if [[ "$is_recovery" -eq 0 && "$last_status" == "FAIL" ]]; then
    local elapsed_min=$(( (NOW - last_alert) / 60 ))
    if [[ "$elapsed_min" -lt 60 ]]; then
      printf 'STATUS=FAIL\nLAST_ALERT=%s\nFIRST_EXCEED=%s\n' "$last_alert" "$first_exceed" > "$state_file"
      return 0
    fi
  fi
  local saved_to="$ALERT_TO"
  ALERT_TO="$LATENCY_ALERT_TO"
  send_alert "$name" "$subject" "$body"
  ALERT_TO="$saved_to"
  [[ "${SEND_ALERT_DELIVERED:-0}" == "1" ]] || return 0
  # send_alert wrote state under latency name with FAIL_SINCE; preserve FIRST_EXCEED.
  if [[ -f "$state_file" ]]; then
    if [[ "$is_recovery" -eq 1 ]]; then
      printf 'STATUS=OK\nLAST_ALERT=0\nFIRST_EXCEED=0\n' > "$state_file"
    else
      local cur_alert=0
      # shellcheck disable=SC1090
      source "$state_file" || true
      cur_alert="${LAST_ALERT:-$NOW}"
      printf 'STATUS=FAIL\nLAST_ALERT=%s\nFIRST_EXCEED=%s\n' "$cur_alert" "${first_exceed:-$NOW}" > "$state_file"
    fi
  fi
}
probe_latency() {
  # $1=probe $2=url $3=service — measures TTFB/total, emits metrics, alerts on sustained slowness.
  local probe="$1" url="$2" service="$3"
  local uhost status ttfb total rc out
  uhost="$(printf '%s' "$url" | sed -E 's#^[a-zA-Z][a-zA-Z0-9+.-]*://##' | sed -E 's#[:/].*##')"
  out="$(curl -sS -L -o /dev/null -w '%{http_code} %{time_starttransfer} %{time_total}' \
    --connect-timeout "$HTTP_CONNECT_TIMEOUT" --max-time "$HTTP_TIMEOUT" "$url" 2>&1)" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    status="000"; ttfb="-1"; total="-1"
    log "WARN latency probe=${probe} service=${service} url_host=${uhost}: curl rc=${rc} detail='$(echo "$out" | head -c 160)'"
  else
    status="$(echo "$out" | awk '{print $1}')"
    ttfb="$(echo "$out" | awk '{print $2}')"
    total="$(echo "$out" | awk '{print $3}')"
    [[ "$ttfb" =~ ^[0-9.]+$ ]] || ttfb="-1"
    [[ "$total" =~ ^[0-9.]+$ ]] || total="-1"
    [[ "$status" =~ ^[0-9]{3}$ ]] || status="000"
    log "OK latency probe=${probe} service=${service} url_host=${uhost} status=${status} ttfb=${ttfb}s total=${total}s"
  fi
  if [[ -n "${LATENCY_METRICS_FILE:-}" ]]; then
    latency_metrics_emit "$probe" "$service" "$uhost" "$status" "$ttfb" "$total"
  fi
  # Slowness leg (AC3): TTFB > warn sustained >= SUSTAIN_SEC -> FAIL (dev@ only).
  # Hysteresis: recover only when TTFB < recover threshold (transport fail = no recover).
  local state_file="${STATE_DIR}/latency-${probe}-${LATENCY_STATE_SUFFIX}.state"
  local STATUS="" LAST_ALERT=0 FIRST_EXCEED=0 FAIL_SINCE=0
  local last_status="" first_exceed=0
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    last_status="${STATUS:-}"; first_exceed="${FIRST_EXCEED:-0}"
  fi
  local is_slow=0 is_recovered=0
  if [[ "$ttfb" != "-1" ]] && awk "BEGIN{exit !( $ttfb > $LATENCY_TTFB_WARN_SEC )}"; then
    is_slow=1
  fi
  if [[ "$ttfb" != "-1" ]] && awk "BEGIN{exit !( $ttfb < $LATENCY_TTFB_RECOVER_SEC )}"; then
    is_recovered=1
  fi
  if [[ "$is_slow" -eq 1 ]]; then
    [[ "$first_exceed" -gt 0 ]] || first_exceed="$NOW"
    printf 'STATUS=%s\nLAST_ALERT=%s\nFIRST_EXCEED=%s\n' \
      "${last_status:-PENDING}" "${LAST_ALERT:-0}" "$first_exceed" > "$state_file"
    local sustained=$(( NOW - first_exceed ))
    if [[ "$sustained" -ge "$LATENCY_SUSTAIN_SEC" ]]; then
      log "FAIL latency probe=${probe}: TTFB ${ttfb}s > ${LATENCY_TTFB_WARN_SEC}s sustained ${sustained}s"
      send_latency_alert "$probe" "FAIL" "Slowness: probe '${probe}' (${service} ${uhost}) TTFB ${ttfb}s > ${LATENCY_TTFB_WARN_SEC}s sustained ${sustained}s (threshold ${LATENCY_SUSTAIN_SEC}s). Total ${total}s status ${status}."
      FAILED=1
    else
      log "WARN latency probe=${probe}: TTFB ${ttfb}s above threshold, sustained ${sustained}s (< ${LATENCY_SUSTAIN_SEC}s) — no page yet"
    fi
  else
    if [[ "$last_status" == "FAIL" && "$is_recovered" -eq 1 ]]; then
      log "OK latency probe=${probe}: TTFB ${ttfb}s recovered (< ${LATENCY_TTFB_RECOVER_SEC}s)"
      send_latency_alert "$probe" "RECOVERED" "Slowness recovered: probe '${probe}' (${service} ${uhost}) TTFB ${ttfb}s < ${LATENCY_TTFB_RECOVER_SEC}s."
    elif [[ "$last_status" == "FAIL" ]]; then
      FAILED=1
      log "WARN latency probe=${probe}: TTFB ${ttfb}s below fire threshold but above recover (${LATENCY_TTFB_RECOVER_SEC}s) — holding FAIL (hysteresis)"
    else
      printf 'STATUS=OK\nLAST_ALERT=0\nFIRST_EXCEED=0\n' > "$state_file"
    fi
  fi
}

check_disk() {
  local name="disk-root" used_pct
  local state_file="${STATE_DIR}/${name}.state"
  local prev_status="" prev_streak=0
  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
    prev_status="${STATUS:-}"
    prev_streak="${DISK_STREAK:-0}"
  fi
  used_pct="$(df -BP / | awk 'NR==2{gsub(/%/,"",$5); print $5}')"
  if [[ -z "$used_pct" || ! "$used_pct" =~ ^[0-9]+$ ]]; then
    log "FAIL check=${name}: could not parse df"
    send_alert "$name" "FAIL" "Unable to parse root filesystem usage on $(hostname)."
    FAILED=1; return
  fi
  # Hysteresis + sustained breach (t1885u AC3):
  # - PAGE (FAIL) when used_pct >= DISK_MAX_PERCENT (92%, i.e. <=8% free) sustained across
  #   DISK_FAIL_CONSECUTIVE runs, staying in FAIL until <= DISK_RECOVER_PERCENT (90%).
  # - DIGEST (WARN) when used_pct >= DISK_WARN_PERCENT (85%), staying in WARN until
  #   <= DISK_WARN_RECOVER_PERCENT (83%). Never pages alexey@.
  local crit_thr="$DISK_MAX_PERCENT"
  local warn_thr="$DISK_WARN_PERCENT"
  if [[ "$prev_status" == "FAIL" ]]; then
    crit_thr=$(( DISK_RECOVER_PERCENT + 1 ))
    warn_thr=$(( DISK_WARN_RECOVER_PERCENT + 1 ))
  fi
  if [[ "$used_pct" -ge "$crit_thr" ]]; then
    local streak=$(( prev_streak + 1 ))
    if [[ "$streak" -lt "$DISK_FAIL_CONSECUTIVE" ]]; then
      log "WARN check=${name}: / at ${used_pct}% (>=${crit_thr}%) streak=${streak}/${DISK_FAIL_CONSECUTIVE} — holding PAGE until sustained breach"
      enqueue_digest "$name" "PENDING_CRIT" "Root filesystem on $(hostname) is ${used_pct}% full (streak ${streak}/${DISK_FAIL_CONSECUTIVE})."
      printf 'STATUS=%s\nLAST_ALERT=%s\nFAIL_SINCE=%s\nDISK_STREAK=%s\n' \
        "${prev_status:-PENDING}" "${LAST_ALERT:-0}" "${FAIL_SINCE:-0}" "$streak" > "$state_file"
      return
    fi
    log "FAIL check=${name}: / at ${used_pct}% (crit threshold ${DISK_MAX_PERCENT}%, streak=${streak})"
    send_alert "$name" "FAIL" "Root filesystem on $(hostname) is ${used_pct}% full (crit threshold ${DISK_MAX_PERCENT}%, recover <=${DISK_RECOVER_PERCENT}%). Contabo-b dumps/WAL must stay off-host; free space or prune."
    echo "DISK_STREAK=${streak}" >> "$state_file"
    FAILED=1; return
  elif [[ "$used_pct" -ge "$warn_thr" ]]; then
    log "WARN check=${name}: / at ${used_pct}% (warn threshold ${DISK_WARN_PERCENT}%, crit ${DISK_MAX_PERCENT}%) — digest only"
    enqueue_digest "$name" "WARN" "Root filesystem on $(hostname) is ${used_pct}% full (warn ${DISK_WARN_PERCENT}%, crit ${DISK_MAX_PERCENT}%)."
    printf 'STATUS=OK\nLAST_ALERT=%s\nFAIL_SINCE=0\nDISK_STREAK=0\n' "${LAST_ALERT:-0}" > "$state_file"
    return
  fi
  log "OK check=${name}: / at ${used_pct}% (<${DISK_WARN_PERCENT}%)"
  mark_ok "$name"
}

dump_db_retired() {
  # $1=db -> 0 when listed in RETIRED_DUMP_DBS
  [[ " ${RETIRED_DUMP_DBS:-} " == *" $1 "* ]]
}

check_website_backup_s3() {
  local name=dump-website streak_file="$STATE_DIR/dump-website.unknown"
  local payload status streak=0 reason key size mtime age
  retry_pending_alert "svc-${name}" 0 || FAILED=1
  if payload="$("$WEBSITE_BACKUP_PROBE" --dump-only)" &&
      status="$(jq -er '.dump.state' <<< "$payload")"; then
    case "$status" in
      confirmed)
        if ! read -r mtime size key < <(jq -er '
          .dump | select((.timestamp | type) == "number" and (.bytes | type) == "number"
                         and .bytes > 0 and (.key | type) == "string")
          | [(.timestamp | floor), .bytes, .key] | @tsv
        ' <<< "$payload"); then
          status=unknown
        fi
        ;;
      missing|unknown) ;;
      *) status=unknown ;;
    esac
  else
    status=unknown
  fi

  if [[ "$status" == unknown ]]; then
    [[ ! -f "$streak_file" ]] || read -r streak < "$streak_file" || streak=0
    streak=$(( streak < 2 ? streak + 1 : 2 ))
    printf '%s\n' "$streak" > "$streak_file"
    reason="$(jq -r '.dump.reason // "probe unavailable"' <<< "$payload" 2>/dev/null || true)"
    reason="Cannot determine pg-website daily dump state in S3 (${reason:-probe unavailable}, consecutive unknown reads: ${streak})."
    # An inconclusive read cannot count toward continuous green for an open incident.
    if [[ "$streak" == 1 ]] && ! ( _incident_load "$name"; [[ "$I_OPEN" == 1 ]] ); then
      log "WARN check=${name}: ${reason}"
      return 0
    fi
  else
    printf '0\n' > "$streak_file"
    if [[ "$status" == missing ]]; then
      reason="No nonempty pg-website daily dump in s3://dtc-coolify-backups-387546586013/coolify/postgres/pg-website/website/."
    else
      age=$(( NOW - mtime ))
      if [[ "$age" -le 93600 ]]; then
        log "OK check=${name}: S3 confirmed age=${age}s size=${size}B key=${key}"
        mark_ok "$name"
        return 0
      fi
      reason="pg-website daily dump is stale in S3: age=${age}s > 93600s (26h), key=${key}."
    fi
  fi
  log "FAIL check=${name}: ${reason}"
  send_alert "$name" FAIL "$reason"
  FAILED=1
}

check_dump_freshness() {
  local db f mtime age name
  local now; now="$(date +%s)"
  for db in $RETIRED_DUMP_DBS; do
    name="dump-${db}"
    # Only a check with history needs closing; a never-seen retired DB is silent.
    [[ -f "${STATE_DIR}/${name}.state" ]] || continue
    log "RETIRED check=${name}: db=${db} is retired (RETIRED_DUMP_DBS); no nightly dump is expected"
    mark_ok "$name"
  done
  for db in $EXPECT_DBS; do
    dump_db_retired "$db" && continue
    name="dump-${db}"
    if [[ "$db" == website && "$WEBSITE_BACKUP_S3" == 1 ]]; then
      check_website_backup_s3
      continue
    fi
    if [[ "${DUMP_NESTED:-0}" == "1" ]]; then
      f="$(find "$DUMP_DIR" -mindepth 1 -name '.*' -prune -o -type f -name "${db}-*.dump.gz" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2- || true)"
    else
      f="$(ls -1t "$DUMP_DIR"/${db}-*.dump.gz 2>/dev/null | head -1 || true)"
    fi
    if [[ -z "$f" || ! -f "$f" ]]; then
      log "FAIL check=${name}: no local .dump.gz under ${DUMP_DIR}"
      send_alert "$name" "FAIL" "No nightly pg_dump artifact for db=${db} under ${DUMP_DIR} on $(hostname). Contabo path is .dump.gz→S3 (not parquet)."
      FAILED=1; continue
    fi
    mtime="$(stat -c%Y "$f")"
    age=$(( now - mtime ))
    if [[ "$age" -gt "$DUMP_STALE_SECONDS" ]]; then
      log "FAIL check=${name}: age=${age}s > ${DUMP_STALE_SECONDS}s file=$(basename "$f")"
      send_alert "$name" "FAIL" "Dump for db=${db} is stale: $(basename "$f") age ${age}s (threshold ${DUMP_STALE_SECONDS}s) size=$(stat -c%s "$f")B on $(hostname)."
      FAILED=1; continue
    fi
    log "OK check=${name}: $(basename "$f") age=${age}s size=$(stat -c%s "$f")B"
    mark_ok "$name"
  done
}

# ---- WAL idle verification (a3348a3e/t1862u: 2026-10-28T02:55Z false page) ----
# A stale shipper last-success alone does not prove an archiving failure: an
# idle database switches no segments, so the timestamp legitimately ages past
# WAL_STALE_SECONDS with nothing wrong. Before paging, verify the live stack.
# Needs the local container (data host); anything unverifiable stays a FAIL —
# fail-closed, so a real stop still pages within ~WAL_STALE_SECONDS + cron
# period. Verdict is idle (no page) only when ALL hold:
#   - current WAL is within one segment of last_archived_wal (the segment
#     being written is never "pending"; >=2 behind = archive_command stalled),
#   - pg_stat_archiver failed_count is not above the previous verified run,
#   - the PGDATA spool holds no unshipped segment (shipper->S3 leg has
#     nothing queued — the DB cannot see this leg, so we check it directly).
wal_archiver_snapshot() {
  # $1=stack -> prints "last_archived_wal|since_last_arc_s|failed|archived|current_walfile"
  # on stdout; rc!=0 when the stack DB is unreachable or output is malformed.
  # Stack names look like pg-shared; the PG_* env vars use the bare suffix
  # (PG_SHARED_*, PG_RELAY_*), so strip the pg- prefix before uppercasing.
  local stack="$1" ind prefix u db ctr host port pass out rc
  prefix="${stack#pg-}"; prefix="${prefix^^}"
  ind="PGUSER_${prefix}";       u="${!ind:-pgadmin}"
  ind="PG_${prefix}_DB";        db="${!ind:-postgres}"
  ind="PG_${prefix}_CONTAINER"; ctr="${!ind:-}"
  ind="PGHOST_${prefix}";       host="${!ind:-127.0.0.1}"
  ind="PGPORT_${prefix}";       port="${!ind:-5432}"
  ind="PGPASSWORD_${prefix}";   pass="${!ind:-}"
  local sql="SELECT COALESCE(last_archived_wal,'-'),COALESCE(EXTRACT(EPOCH FROM (now()-last_archived_time))::bigint,-1),failed_count,archived_count,pg_walfile_name(pg_current_wal_lsn()) FROM pg_stat_archiver;"
  if [[ -n "$ctr" ]]; then
    out="$(timeout 20 docker exec -e PGOPTIONS='-c statement_timeout=10000 -c default_transaction_read_only=on' "$ctr" psql -X -U "$u" -d "$db" -tAc "$sql" 2>/dev/null)" && rc=0 || rc=$?
  else
    out="$(PGPASSWORD="$pass" PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=10000 -c default_transaction_read_only=on' timeout 20 psql -X -h "$host" -p "$port" -U "$u" -d "$db" -tAc "$sql" 2>/dev/null)" && rc=0 || rc=$?
  fi
  [[ "$rc" -eq 0 ]] || return "$rc"
  out="$(printf '%s' "$out" | tr -d '[:space:]')"
  [[ "$out" =~ ^(-|[0-9A-F]{24})\|-?[0-9]+\|[0-9]+\|[0-9]+\|[0-9A-F]{24}$ ]] || return 1
  printf '%s\n' "$out"
}

wal_spool_pending() {
  # $1=container -> prints count of unshipped spool segment files; rc!=0 when
  # unknown (no container/docker or unreadable PGDATA mount). Same mount
  # resolution as backups/coolify-wal-shipper.sh spool_for().
  local ctr="$1" mnt n
  if [[ -z "$ctr" ]] || ! command -v docker >/dev/null 2>&1; then
    return 1
  fi
  mnt="$(docker inspect "$ctr" --format '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Source}}{{end}}{{end}}' 2>/dev/null || true)"
  [[ -n "$mnt" ]] || return 1
  n="$(find "$mnt/wal_spool" -maxdepth 1 -type f ! -name '.*' 2>/dev/null | wc -l)" || return 1
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$n"
}

wal_idle_verdict() {
  # $1=stack -> prints "idle <detail>" (stale age is expected, do not page) or
  # "fail <reason>" (page; reason doubles as the alert-text enrichment).
  local stack="$1" snap arc_wal since_arc failed archived cur_wal ctr spool prev=0
  local ind_container baseline="${STATE_DIR}/wal-archiver-failed-${stack}"  # NOT *.state: prune_stale_checks must never remove it
  if ! snap="$(wal_archiver_snapshot "$stack")"; then
    echo "fail archiver verification unavailable (pg_stat_archiver query failed) — failing closed"
    return 0
  fi
  IFS='|' read -r arc_wal since_arc failed archived cur_wal <<< "$snap"
  if [[ -f "$baseline" ]]; then
    prev="$(tr -d '[:space:]' < "$baseline")"
    [[ "$prev" =~ ^[0-9]+$ ]] || prev=0
  fi
  printf '%s\n' "$failed" > "$baseline"
  if [[ "$arc_wal" == "-" ]]; then
    echo "fail pg_stat_archiver has never archived a segment (failed_count=${failed}, current=${cur_wal})"
    return 0
  fi
  # Segment ids are fixed-width hex; the timeline prefix (chars 1-8) is equal
  # on a single primary, so compare the 64-bit segment counter only.
  local dist=$(( 16#${cur_wal:8} - 16#${arc_wal:8} ))
  if (( dist < 0 )); then
    echo "fail current WAL ${cur_wal} is behind last archived ${arc_wal} — archiver state inconsistent"
    return 0
  fi
  if (( dist >= 2 )); then
    echo "fail unarchived backlog: current segment ${cur_wal} vs last archived ${arc_wal} (${dist} segments), failed_count=${failed} — archive_command stalled"
    return 0
  fi
  if (( failed > prev )); then
    echo "fail pg_stat_archiver failed_count rose ${prev}->${failed} (last_archived ${arc_wal} ${since_arc}s ago, current ${cur_wal})"
    return 0
  fi
  ind_container="PG_${stack#pg-}_CONTAINER"; ind_container="${ind_container^^}"; ctr="${!ind_container:-}"
  if ! spool="$(wal_spool_pending "$ctr")"; then
    echo "fail spool state unknown (docker/PGDATA mount unavailable) — cannot rule out unshipped segments"
    return 0
  fi
  if (( spool > 0 )); then
    echo "fail spool holds ${spool} unshipped segment(s) — shipper/S3 leg stuck (last_archived ${arc_wal}, current ${cur_wal})"
    return 0
  fi
  echo "idle last_archived=${arc_wal} ${since_arc}s ago, failed_count=${failed} (flat vs ${prev}), archived_count=${archived}, spool empty, current=${cur_wal}"
}

check_wal_freshness() {
  local stack sf ts_raw ts age name verdict detail
  local now; now="$(date +%s)"
  for stack in $WAL_STACKS; do
    name="wal-${stack}"
    sf="${WAL_STATE_DIR}/last-success-${stack}"
    if [[ ! -f "$sf" ]]; then
      log "FAIL check=${name}: missing ${sf}"
      send_alert "$name" "FAIL" "WAL shipper last-success missing for stack=${stack} (${sf}) on $(hostname)."
      FAILED=1; continue
    fi
    ts_raw="$(tr -d '[:space:]' < "$sf")"
    if [[ ! "$ts_raw" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
      # Sub-ms truncate→write race with the shipper (2026-10-28T02:55Z false
      # page). One bounded re-read; still invalid -> fail closed below.
      sleep "$WAL_IDLE_REREAD_WAIT_SEC"
      ts_raw="$(tr -d '[:space:]' < "$sf")"
    fi
    # Reject empty/relative dates before GNU date can interpret them as midnight.
    if [[ ! "$ts_raw" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
      log "FAIL check=${name}: invalid last-success timestamp"
      send_alert "$name" "FAIL" "WAL shipper last-success invalid for stack=${stack}: expected a UTC timestamp."
      FAILED=1; continue
    fi
    ts="$(date -u -d "$ts_raw" +%s 2>/dev/null || echo 0)"
    if [[ "$ts" -le 0 ]]; then
      log "FAIL check=${name}: unparseable timestamp '${ts_raw}'"
      send_alert "$name" "FAIL" "WAL shipper last-success unparseable for stack=${stack}: '${ts_raw}'"
      FAILED=1; continue
    fi
    age=$(( now - ts ))
    if [[ "$age" -gt "$WAL_STALE_SECONDS" ]]; then
      verdict=""
      [[ "${WAL_IDLE_VERIFY:-1}" == "1" ]] && verdict="$(wal_idle_verdict "$stack")"
      detail="${verdict#fail }"
      if [[ "$verdict" == idle* ]]; then
        log "OK check=${name}: age=${age}s > ${WAL_STALE_SECONDS}s but archiver idle — no page (last=${ts_raw}; ${verdict#idle })"
        mark_ok "$name"; continue
      fi
      log "FAIL check=${name}: age=${age}s > ${WAL_STALE_SECONDS}s last=${ts_raw}; ${detail}"
      send_alert "$name" "FAIL" "WAL archive stale for stack=${stack}: last success ${ts_raw} (age ${age}s, threshold ${WAL_STALE_SECONDS}s); ${detail} on $(hostname)."
      FAILED=1; continue
    fi
    log "OK check=${name}: last=${ts_raw} age=${age}s"
    mark_ok "$name"
  done
}

# Callback delivery can fail while HTTP and Postgres health remain green.
# Enable on the Relay data host; use the existing label discovery / TCP config.
check_cmp_callbacks() {
  local name="cmp-callbacks" out rc pending recent sql
  sql="SELECT count(*) FILTER (WHERE status='pending' AND created_at < now() - interval '30 minutes'), count(*) FILTER (WHERE status='failed' AND last_attempt_at >= now() - interval '24 hours') FROM cmp_callbacks WHERE status IN ('pending','failed')"
  if [[ -n "$PG_RELAY_CONTAINER" ]]; then
    out="$(timeout 20 docker exec -e PGOPTIONS='-c statement_timeout=10000 -c default_transaction_read_only=on' "$PG_RELAY_CONTAINER" psql -X -v ON_ERROR_STOP=1 -U "$PGUSER_RELAY" -d "$PG_RELAY_DB" -tAc "$sql" 2>/dev/null)" && rc=0 || rc=$?
  else
    out="$(PGPASSWORD="$PGPASSWORD_RELAY" PGCONNECT_TIMEOUT=5 PGOPTIONS='-c statement_timeout=10000 -c default_transaction_read_only=on' timeout 20 psql -X -v ON_ERROR_STOP=1 -h "$PGHOST_RELAY" -p "$PGPORT_RELAY" -U "$PGUSER_RELAY" -d "$PG_RELAY_DB" -tAc "$sql" 2>/dev/null)" && rc=0 || rc=$?
  fi
  if [[ "$rc" -ne 0 || ! "$out" =~ ^[0-9]+\|[0-9]+$ ]]; then
    log "FAIL check=${name}: callback count query failed or returned invalid counts (rc=${rc})"
    send_alert "$name" "FAIL" "Cannot verify Relay callback delivery: count query failed or returned invalid counts (rc=${rc})."
    FAILED=1; return
  fi
  IFS='|' read -r pending recent <<< "$out"
  if [[ "$pending" -gt 0 || "$recent" -gt 0 ]]; then
    log "FAIL check=${name}: pending_older_30m=${pending} failed_last_24h=${recent}"
    send_alert "$name" "FAIL" "Relay to CMP delivery stalled: pending_older_30m=${pending} failed_last_24h=${recent}. Check CMP webhook configuration and Relay callback worker."
    FAILED=1; return
  fi
  log "OK check=${name}: pending_older_30m=0 failed_last_24h=0"
  mark_ok "$name"
}

# AISHL django_q failure + worker progress (t1143u: the
# content.tasks.peer_reviews.form_self_paced_review_batches query fails
# roughly every 15m; the sibling AISHL worker owns the SQL fix — this check
# only pages while failures recur, and auto-recovers when fixed).
# Enable ONLY on the host with the local pg-shared container (contabo-b):
#   CHECK_AISL_Q=1
# Read-only SQL (statement_timeout + default_transaction_read_only), same
# pattern as check_cmp_callbacks; no passwords in git (node env only).
check_aisl_q() {
  local name="aisl-q" out rc fail24 prog_age now
  AISL_Q_FAIL_MAX_24H="${AISL_Q_FAIL_MAX_24H:-10}"
  AISL_Q_PROGRESS_MAX_AGE_SEC="${AISL_Q_PROGRESS_MAX_AGE_SEC:-3600}"
  if [[ -z "$PG_SHARED_CONTAINER" ]]; then
    log "FAIL check=${name}: CHECK_AISL_Q=1 but no local pg-shared container (enable only on contabo-b)"
    send_alert "$name" "FAIL" "CHECK_AISL_Q=1 on $(hostname) but no local pg-shared container resolved — move this flag to the PG data host."
    FAILED=1; return
  fi
  if ! command -v docker >/dev/null 2>&1 || ! command -v timeout >/dev/null 2>&1; then
    log "FAIL check=${name}: need docker + timeout binaries"
    send_alert "$name" "FAIL" "docker/timeout missing on $(hostname); cannot probe aisl django_q."
    FAILED=1; return
  fi
  out="$(timeout 20 docker exec -e PGOPTIONS='-c statement_timeout=10000 -c default_transaction_read_only=on' "$PG_SHARED_CONTAINER" psql -X -v ON_ERROR_STOP=1 -U "$PGUSER_SHARED" -d aisl -tAc "SELECT count(*) FROM django_q_task WHERE success=false AND stopped > now() - interval '24 hours';" 2>/dev/null)" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 || ! "$out" =~ ^[0-9]+$ ]]; then
    log "FAIL check=${name}: django_q failure-count query failed (rc=${rc})"
    send_alert "$name" "FAIL" "Cannot verify AISHL task failures: django_q_task count query failed (rc=${rc})."
    FAILED=1; return
  fi
  fail24="$(echo "$out" | tr -d '[:space:]')"
  out="$(timeout 20 docker exec -e PGOPTIONS='-c statement_timeout=10000 -c default_transaction_read_only=on' "$PG_SHARED_CONTAINER" psql -X -v ON_ERROR_STOP=1 -U "$PGUSER_SHARED" -d aisl -tAc "SELECT COALESCE(EXTRACT(EPOCH FROM (now() - max(stopped)))::int, -1) FROM django_q_task WHERE success=true;" 2>/dev/null)" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 || ! "$out" =~ ^-?[0-9]+$ ]]; then
    log "FAIL check=${name}: django_q progress query failed (rc=${rc})"
    send_alert "$name" "FAIL" "Cannot verify AISHL worker progress: django_q_task progress query failed (rc=${rc})."
    FAILED=1; return
  fi
  prog_age="$(echo "$out" | tr -d '[:space:]')"
  if [[ "$fail24" -gt "$AISL_Q_FAIL_MAX_24H" ]]; then
    log "FAIL check=${name}: failed_last_24h=${fail24} (> ${AISL_Q_FAIL_MAX_24H}) success_age=${prog_age}s"
    send_alert "$name" "FAIL" "AISHL django_q_task failures recurring: failed_last_24h=${fail24} (threshold ${AISL_Q_FAIL_MAX_24H}). Known suspect: content.tasks.peer_reviews.form_self_paced_review_batches (FOR UPDATE on outer-join nullable side) — owned by the AISHL app worker, not monitoring."
    FAILED=1; return
  fi
  if [[ "$prog_age" -lt 0 || "$prog_age" -gt "$AISL_Q_PROGRESS_MAX_AGE_SEC" ]]; then
    log "FAIL check=${name}: no successful task for ${prog_age}s (> ${AISL_Q_PROGRESS_MAX_AGE_SEC}s) failed_last_24h=${fail24}"
    send_alert "$name" "FAIL" "AISHL worker shows no successful django_q_task for ${prog_age}s (threshold ${AISL_Q_PROGRESS_MAX_AGE_SEC}s) — qcluster may be down."
    FAILED=1; return
  fi
  log "OK check=${name}: failed_last_24h=${fail24} success_age=${prog_age}s"
  mark_ok "$name"
}

# Residual Created-container detection (t1143u: a stale Created relay-dev web
# container sat on contabo-b for 20h unnoticed; cmp-created-watchdog
# self-heals only on contabo-a). FAILs on any Created container older than
# CREATED_GRACE_SEC — fresh deploys pass through Created briefly, residuals
# do not. Removal stays a manual `docker rm` after inspection.
check_created_containers() {
  local name="docker-created" ids
  if [[ "${SKIP_CREATED_CHECK:-0}" == "1" ]]; then
    log "SKIP check=${name} (SKIP_CREATED_CHECK=1)"
    return
  fi
  CREATED_GRACE_SEC="${CREATED_GRACE_SEC:-1800}"
  if ! command -v docker >/dev/null 2>&1; then
    log "WARN check=${name}: docker not found — skipping"
    return
  fi
  # shellcheck disable=SC2086
  ids="$(docker ps -a --filter status=created --format '{{.ID}}' 2>/dev/null || true)"
  local stale="" id created epoch age now details image
  now="$(date +%s)"
  # shellcheck disable=SC2086
  for id in $ids; do
    image="$(docker inspect -f '{{.Config.Image}}' "$id" 2>/dev/null || true)"
    case "$image" in
      *ghcr.io/datatalksclub/course-management-platform:*) continue ;;
    esac
    created="$(docker inspect -f '{{.Created}}' "$id" 2>/dev/null || true)"
    epoch="$(date -d "$created" +%s 2>/dev/null || echo 0)"
    age=$(( now - epoch ))
    if [[ "$epoch" -le 0 || "$age" -gt "$CREATED_GRACE_SEC" ]]; then
      # Only ownership labels are emitted: arbitrary labels may hold secrets.
      details="$(docker inspect -f 'name={{.Name}} image={{.Config.Image}} agent.session={{index .Config.Labels "agent.session"}} coolify.app={{index .Config.Labels "coolify.applicationId"}} coolify.resourceName={{index .Config.Labels "coolify.resourceName"}} coolify.managed={{index .Config.Labels "coolify.managed"}}' "$id" 2>/dev/null || echo 'metadata-unavailable')"
      details="${details//$'\n'/ }"
      if [[ "$epoch" -le 0 ]]; then
        stale="$stale ${id}(age-unknown ${details})"
      else
        stale="$stale ${id}(${age}s ${details})"
      fi
    fi
  done
  if [[ -n "${stale// /}" ]]; then
    log "FAIL check=${name}: stale Created container(s):${stale} (grace ${CREATED_GRACE_SEC}s)"
    send_alert "$name" "FAIL" "Stale Created container(s) on $(hostname):${stale} — containers were created but never started; use ownership labels to attribute them. Inspect, then 'docker rm' the leftover or 'docker start' it."
    FAILED=1; return
  fi
  log "OK check=${name}: no stale Created containers"
  mark_ok "$name"
}

# Website production worker (a58be1a5, 2026-12-14): out-of-process Docker watch.
# The worker's own in-app schedule check cannot observe a fully stuck worker,
# and Docker `unless-stopped` does not restart an unhealthy container. This
# independent host check pages dev@ when the singleton is absent / stopped /
# exited / created / dead / paused / restarting / unhealthy, or when its
# Docker healthcheck is absent and the worker heartbeat is stale. Read-only host
# inspection (never start/restart/rm/exec). Recovery stays a supported Coolify
# redeploy / fenced rollout after the page.
# Opt in only on the local default Docker context. Keep the full inspect
# response (including environment variables) inside the pipe, never in logs.
worker_snapshot() {
  local id="$1" row
  if [[ "${WEBSITE_WORKER_LOCAL_API:-0}" == 1 && -z "${DOCKER_CONTEXT:-}${DOCKER_HOST:-}" &&
        "$id" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] && command -v jq >/dev/null &&
     row="$(curl -q -fs --noproxy '*' --unix-socket /var/run/docker.sock --max-time 3 \
       "http://localhost/v1.44/containers/$id/json" 2>/dev/null |
       jq -er -s '
         select(length == 1) | .[0] |
         [.Name, .State.Status, (if .State.Health == null then "none" else .State.Health.Status end),
          (.State.Health.FailingStreak // 0), .State.StartedAt, .Config.Image, .State.Pid] |
         select(all(.[]; (type == "string" or type == "number") and
                         (tostring | test("^[^|[:cntrl:]]+$")))) | join("|")' 2>/dev/null)"; then
    printf '%s\n' "$row"
    return
  fi
  # One consistent snapshot even when the API is unavailable or incompatible.
  docker inspect -f '{{.Name}}|{{.State.Status}}|{{with .State.Health}}{{.Status}}|{{.FailingStreak}}{{else}}none|0{{end}}|{{.State.StartedAt}}|{{.Config.Image}}|{{.State.Pid}}' "$id" 2>/dev/null
}

check_website_worker() {
  local name="website-worker"
  if [[ "${CHECK_WEBSITE_WORKER:-0}" != "1" ]]; then
    log "SKIP check=${name} (CHECK_WEBSITE_WORKER!=1; enable only on the worker host)"
    return
  fi
  if ! command -v docker >/dev/null 2>&1; then
    log "FAIL check=${name}: docker not found on $(hostname)"
    send_alert "$name" "FAIL" "Cannot verify website production worker on $(hostname): docker binary missing."
    FAILED=1; return
  fi
  local label="${WEBSITE_WORKER_LABEL:-website-production-worker}"
  local ids="" id
  if [[ -n "${WEBSITE_WORKER_CONTAINER:-}" ]]; then
    if docker inspect "$WEBSITE_WORKER_CONTAINER" >/dev/null 2>&1; then
      ids="$WEBSITE_WORKER_CONTAINER"
    else
      ids=""
    fi
  else
    ids="$(docker ps -a --filter "label=coolify.resourceName=${label}" --format '{{.ID}}' 2>/dev/null || true)"
  fi
  if [[ -z "${ids// /}" ]]; then
    log "FAIL check=${name}: absent (no container with label coolify.resourceName=${label})"
    send_alert "$name" "FAIL" "Website production worker absent on $(hostname): no container with label coolify.resourceName=${label}. Expected singleton worker (e.g. worker-k7iwuoavkuajhiyhrvpgovr2). Recover via supported Coolify redeploy / fenced rollout; this monitor never restarts it."
    FAILED=1; return
  fi
  local now healthy_found=0 starting_grace_found=0 summary="" cname cstatus chealth cfail cstarted cimage age
  now="$(date +%s)"
  # shellcheck disable=SC2086
  for id in $ids; do
    local snapshot worker_pid
    if ! snapshot="$(worker_snapshot "$id")"; then
      snapshot="$id|unknown|unknown|0||unknown|"
    fi
    IFS='|' read -r cname cstatus chealth cfail cstarted cimage worker_pid <<< "$snapshot"
    cname="${cname#/}"
    # Sanitize: image may contain a digest; keep it short, strip newlines.
    cimage="$(printf '%s' "$cimage" | tr -d '\n' | cut -c1-120)"
    age=-1
    if [[ -n "$cstarted" ]]; then
      age=$(( now - $(date -d "$cstarted" +%s 2>/dev/null || echo "$now") ))
    fi
    # An external heartbeat may replace Docker health, never override a failed check.
    if [[ "$cstatus" == running && "$chealth" == none ]]; then
      local heartbeat
      if [[ "$worker_pid" =~ ^[1-9][0-9]+$ ]]; then
        heartbeat="$(stat -c %Y "/proc/$worker_pid/root/tmp/jobs-worker.heartbeat" 2>/dev/null || true)"
        if [[ "$heartbeat" =~ ^[0-9]+$ ]] && (( age >= 0 && heartbeat >= now - age && heartbeat <= $(date +%s) && now - heartbeat <= 90 )); then
          chealth=healthy
        fi
      fi
    fi
    # Ownership-only detail: never emit env, mounts, or full inspect.
    summary="${summary} ${cname}(status=${cstatus} health=${chealth} failing=${cfail} age=${age}s image=${cimage})"
    if [[ "$cstatus" == "running" && "$chealth" == "healthy" ]]; then
      healthy_found=1
    elif [[ "$cstatus" == "running" && "$chealth" == "starting" && "$age" -ge 0 && "$age" -lt "${WEBSITE_WORKER_START_GRACE_SEC:-180}" ]]; then
      starting_grace_found=1
    fi
  done
  summary="$(printf '%s' "$summary" | tr -s ' ' | cut -c1-800)"
  if [[ "$healthy_found" == "1" ]]; then
    log "OK check=${name}:${summary}"
    mark_ok "$name"; return
  fi
  if [[ "$starting_grace_found" == "1" ]]; then
    log "OK check=${name}: starting within grace (${WEBSITE_WORKER_START_GRACE_SEC}s):${summary}"
    mark_ok "$name"; return
  fi
  log "FAIL check=${name}:${summary}"
  send_alert "$name" "FAIL" "Website production worker not healthy on $(hostname):${summary}. The singleton worker is absent, stopped, or unhealthy (stale jobs_worker heartbeat). This monitor only pages; recover via supported Coolify redeploy / fenced rollout, never a blind docker restart."
  FAILED=1; return
}

# ---- Dapier (CHECK_DAPIER=1) ----
# Dapier delivers the mail for dev@, so its own alarms cannot be delivered while it is
# stopped. These checks run outside it. The mail they send has the same problem, so the
# last line, DAPIER_STATUS, is read by the off-host dead-man, which tells the on-call
# inbox directly (contabo-deadman.sh, DEADMAN_DAPIER_HOST).
# Read-only: docker ps, inspect, and `alarms --once`, which mails nothing.
DAPIER_BROKEN=""

dapier_result() {
  # $1=check $2=problem, empty when green
  local name="$1" problem="$2" first=0 marker="${STATE_DIR}/${1}.first-fail"
  if [[ -z "$problem" ]]; then
    rm -f -- "$marker"
    log "OK check=${name}"
    mark_ok "$name"; return
  fi
  [[ ! -f "$marker" ]] || read -r first < "$marker" || true
  [[ "$first" =~ ^[1-9][0-9]*$ ]] || { first="$NOW"; printf '%s\n' "$first" > "$marker"; }
  if (( NOW - first < DAPIER_CONFIRM_SEC )); then
    log "WARN check=${name}: ${problem} (pages if it lasts ${DAPIER_CONFIRM_SEC}s)"
    return
  fi
  log "FAIL check=${name}: ${problem}"
  [[ "$name" == dapier-events || "$name" == dapier-certificates ]] || DAPIER_BROKEN="${DAPIER_BROKEN:+$DAPIER_BROKEN }${name}"
  send_alert "$name" "FAIL" "${problem}
Host $(hostname). This monitor changes nothing. Dapier delivers mail for dev@, so this mail can be late."
  FAILED=1
}

dapier_containers() { # $1=service -> "id" lines, running or not
  docker ps -a --filter "label=com.docker.compose.project=${DAPIER_PROJECT}" \
    --filter "label=com.docker.compose.service=$1" --filter "label=com.docker.compose.oneoff=False" \
    --format '{{.ID}}' 2>/dev/null
}

check_dapier() {
  [[ "$CHECK_DAPIER" == 1 ]] || return 0
  local service id ids status health bad="" alarms_id="" good
  for service in $DAPIER_SERVICES; do
    if ! ids="$(dapier_containers "$service")"; then bad="docker does not answer"; break; fi
    good=0 status=absent health=none
    for id in $ids; do
      IFS='|' read -r status health < <(docker inspect -f \
        '{{.State.Status}}|{{with .State.Health}}{{.Status}}{{else}}none{{end}}' "$id" 2>/dev/null) || true
      if [[ "$status" == running && "$health" != unhealthy ]]; then
        good=1
        [[ "$service" != dapier-alarms ]] || alarms_id="$id"
      fi
    done
    [[ "$good" == 1 ]] || bad="${bad:+$bad, }${service} (${status:-unknown}, health ${health:-none})"
  done
  dapier_result dapier-services "${bad:+Dapier services not running: ${bad}.}"

  # Exit code 0: nothing is wrong. 1 with "name: reason" lines: active alarms.
  local out="" rc=0 line lasting="" events=""
  if [[ -z "$alarms_id" ]]; then
    lasting="Dapier alarm check cannot run: no dapier-alarms container."
  else
    out="$(timeout 40 docker exec "$alarms_id" python -m src.dapier.postgres.alarms --once 2>/dev/null)" || rc=$?
    if [[ "$rc" == 1 ]]; then
      while IFS= read -r line; do
        [[ "$line" =~ ^[A-Za-z0-9-]+:\  ]] || continue
        line="$(printf '%s' "$line" | tr -d '[:cntrl:]' | cut -c1-300)"
        case "${line%%:*}" in
          # Dapier mails each of these itself, once per event. This is the second line.
          *-dead-letters|*-worker-errors|failed-jobs|email-refused|telegram-webhook)
            events="${events:+$events }${line}" ;;
          *) lasting="${lasting:+$lasting }${line}" ;;
        esac
      done <<< "$out"
      [[ -n "$lasting$events" ]] || lasting="Dapier alarm check failed: exit code 1 without a reason."
    elif [[ "$rc" != 0 ]]; then
      lasting="Dapier alarm check failed: exit code ${rc} (2: database, 124: timeout)."
    fi
    [[ -z "$lasting" || "$lasting" == "Dapier alarm check"* ]] || lasting="Dapier alarms active: ${lasting}"
  fi
  dapier_result dapier-alarms "$lasting"
  # An unreadable check says nothing about events. Keep their state.
  [[ -z "$alarms_id" || "$rc" -gt 1 ]] || dapier_result dapier-events "${events:+Dapier events: ${events}}"

  local file ending="" found=0
  # shellcheck disable=SC2086  # A pattern.
  for file in $DAPIER_CERTIFICATES; do
    [[ -f "$file" ]] || continue
    found=1
    openssl x509 -in "$file" -noout -checkend $(( DAPIER_CERTIFICATE_DAYS * 86400 )) >/dev/null 2>&1 ||
      ending="${ending:+$ending, }$(basename "$(dirname "$file")")"
  done
  if [[ -n "$DAPIER_CERTIFICATES" ]]; then
    [[ "$found" == 1 ]] || ending="none found"
    dapier_result dapier-certificates "${ending:+Dapier certificates for AWS end within ${DAPIER_CERTIFICATE_DAYS} days: ${ending}. Without them Dapier loses S3, SES and its queues. Run dapier-renew-certificates.sh on Hetzner, its log is ~/.local/state/dapier-certificates.log.}"
  fi
  log "DAPIER_STATUS ${DAPIER_BROKEN:-OK}"
}

# ---- website database target guard (fix-website-stale-pooler, 2026-12-24) ----
# 2026-12-15 18:58 UTC the production PgBouncer was recreated from a stale
# on-disk Coolify .env (PGB_UPSTREAM_HOST=10.100.0.2, the retired primary on
# contabo-b) and production wrote to the old database for 7 minutes. This
# check pages when anything on this host that serves the production website
# database is saved or running with a target other than the live primary.
# Opt-in on the host that runs the website (contabo-c):
#   WEBSITE_DB_PRIMARY=pg-website       # host name production must reach
# Optional: WEBSITE_DB_PRIMARY_PORT (5432), WEBSITE_DB_NAME (website),
# WEBSITE_DB_POOLER (website-pgbouncer-prod, listens on 6432),
# WEBSITE_DB_PRIMARY_CONTAINER (default: WEBSITE_DB_PRIMARY), WEBSITE_DB_PGUSER.
# It reads, for every container (running or stopped, since a stopped one is
# one `docker start` away):
#   - DATABASE_URL / READ_DATABASE_URL naming the website database: the host
#     must be the primary or the pooler;
#   - a pooler (PGB_DB_NAME = the website database): PGB_UPSTREAM_HOST/PORT
#     and PGB_READ_HOST/PORT must be the primary, and for a running pooler
#     every live `SHOW DATABASES` row of that database too (the config a
#     RELOAD or a hand edit left behind);
# and that the primary container is not in recovery. Credentials never leave
# the awk filter: only host:port and database name are kept.
# A deploy can remove a container between `docker ps` and `docker inspect`,
# which then exits 1 (false page on 2027-01-02). Take the whole snapshot again
# rather than keep the survivors: the replacement container must be checked
# too. A daemon that does not answer fails `docker ps` or every attempt.
website_db_target_records() {
  local ids records attempt
  for attempt in 1 2 3; do
    [[ "$attempt" -eq 1 ]] || sleep 1
    ids="$(docker ps -aq 2>/dev/null)" || return 1
    [[ -n "${ids//[[:space:]]/}" ]] || return 0
    if records="$(website_db_inspect_records "$ids")"; then
      printf '%s\n' "$records"
      return 0
    fi
  done
  return 1
}

website_db_inspect_records() { # container ids, whitespace separated
  # shellcheck disable=SC2086
  docker inspect -f '@@c {{.Name}} {{.State.Status}}{{"\n"}}{{range .Config.Env}}{{println .}}{{end}}' $1 2>/dev/null |
    awk '
      function clean(v) { return (v ~ /^[A-Za-z0-9._:-]+$/) ? v : "?" }
      function flush() {
        if (pdb != "") {
          print name "|" st "|PGB_UPSTREAM|" clean(uh ":" (up == "" ? "5432" : up)) "|" clean(pdb)
          if (rh != "" || rp != "") print name "|" st "|PGB_READ|" clean(rh ":" (rp == "" ? "5432" : rp)) "|" clean(pdb)
        }
        pdb = ""; uh = ""; up = ""; rh = ""; rp = ""
      }
      /^@@c / { flush(); name = $2; sub(/^\//, "", name); name = clean(name); st = clean($3); next }
      /^(READ_)?DATABASE_URL=postgres(ql)?:\/\// {
        key = $0; sub(/=.*/, "", key)
        v = $0; sub(/^[A-Z_]+=[a-z]+:\/\//, "", v); sub(/^.*@/, "", v); sub(/[?#].*$/, "", v)
        n = index(v, "/"); hp = n ? substr(v, 1, n - 1) : v; db = n ? substr(v, n + 1) : ""
        if (hp !~ /:[0-9]+$/) hp = hp ":5432"
        print name "|" st "|" key "|" clean(hp) "|" clean(db)
        next
      }
      /^PGB_DB_NAME=/ { pdb = substr($0, 13); next }
      /^PGB_UPSTREAM_HOST=/ { uh = substr($0, 19); next }
      /^PGB_UPSTREAM_PORT=/ { up = substr($0, 19); next }
      /^PGB_READ_HOST=/ { rh = substr($0, 15); next }
      /^PGB_READ_PORT=/ { rp = substr($0, 15); next }
      END { flush() }'
}

check_website_db_target() {
  local name="website-db-target"
  local primary="${WEBSITE_DB_PRIMARY:-}"
  if [[ -z "$primary" ]]; then
    log "SKIP check=${name} (WEBSITE_DB_PRIMARY unset; enable only on the website host)"
    return
  fi
  local port="${WEBSITE_DB_PRIMARY_PORT:-5432}" db="${WEBSITE_DB_NAME:-website}"
  local pooler="${WEBSITE_DB_POOLER:-website-pgbouncer-prod}"
  local pcontainer="${WEBSITE_DB_PRIMARY_CONTAINER:-$primary}"
  local want="${primary}:${port}" records
  if ! command -v docker >/dev/null 2>&1 || ! records="$(website_db_target_records)"; then
    log "FAIL check=${name}: cannot list containers on $(hostname)"
    send_alert "$name" "FAIL" "Cannot verify the website database target on $(hostname): docker is missing or not answering."
    FAILED=1; return
  fi
  local bad="" consumers=0 poolers="" cname cstatus key target cdb
  while IFS='|' read -r cname cstatus key target cdb; do
    [[ -n "$cname" ]] || continue
    case "$key" in
      DATABASE_URL|READ_DATABASE_URL)
        [[ "$cdb" == "$db" || "$cdb" == "${db}_session" || "$cdb" == "${db}_replica" ]] || continue
        [[ "$cstatus" == "running" ]] && consumers=$((consumers + 1))
        [[ "$target" == "$want" || "$target" == "${pooler}:6432" ]] ||
          bad="${bad} ${cname}(${cstatus}):${key}->${target}/${cdb};"
        ;;
      PGB_UPSTREAM|PGB_READ)
        [[ "$cdb" == "$db" ]] || continue
        [[ "$target" == "$want" ]] || bad="${bad} ${cname}(${cstatus}):${key}->${target};"
        [[ "$key" == "PGB_UPSTREAM" && "$cstatus" == "running" ]] && poolers="${poolers} ${cname}"
        ;;
    esac
  done <<< "$records"
  local pc out rc row rname rhost rport rdb
  for pc in $poolers; do
    out="$(docker exec "$pc" psql -h /tmp -p 6432 -U pgb_stats -d pgbouncer -XAt -F'|' -c 'SHOW DATABASES' 2>&1)" && rc=0 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
      bad="${bad} ${pc}:live config unreadable (rc=${rc});"
      continue
    fi
    while IFS='|' read -r rname rhost rport rdb _; do
      [[ "$rdb" == "$db" ]] || continue
      [[ "${rhost}:${rport}" == "$want" ]] || bad="${bad} ${pc}:live ${rname}->${rhost}:${rport};"
    done <<< "$out"
  done
  out="$(docker exec "$pcontainer" psql -U "${WEBSITE_DB_PGUSER:-${PGUSER_SHARED:-pgadmin}}" -d postgres -XtAc 'SELECT pg_is_in_recovery()' 2>&1)" && rc=0 || rc=$?
  out="$(printf '%s' "$out" | tr -d '[:space:]' | cut -c1-120)"
  if [[ "$rc" -ne 0 ]]; then
    bad="${bad} primary ${pcontainer} did not answer (rc=${rc}): ${out};"
  elif [[ "$out" != "f" ]]; then
    bad="${bad} ${pcontainer} is in recovery (a standby, not the primary);"
  fi
  if [[ "$consumers" -eq 0 ]]; then
    bad="${bad} no running container has a DATABASE_URL for '${db}' (wrong host for this check, or the website is down);"
  fi
  if [[ -n "$bad" ]]; then
    bad="$(printf '%s' "$bad" | tr -s ' ' | cut -c1-900)"
    log "FAIL check=${name}: expected ${want}:${bad}"
    send_alert "$name" "FAIL" "Website database target on $(hostname) is not the live primary ${want}:${bad} On 2026-12-15 a pooler recreated with a stale target wrote production data to the retired database. Stop the listed container from serving, correct its saved definition (Coolify env, compose/env file), then recreate. Runbook: machine-management monitors/README.md, 'Website database target'."
    FAILED=1; return
  fi
  log "OK check=${name}: ${consumers} running consumer(s) and$( [[ -n "$poolers" ]] && echo "${poolers}" || echo " no running pooler" ) target ${want}; ${pcontainer} is primary"
  mark_ok "$name"
}

# ---- run ----
# Set SKIP_PG_SHARED=1 / SKIP_PG_RELAY=1 on hosts that cannot reach Postgres
# (e.g. contabo-a when PG is docker-only on contabo-b).
if [[ "${SKIP_PG_SHARED:-0}" == "1" ]]; then
  log "SKIP check=pg-shared (SKIP_PG_SHARED=1)"
else
  check_postgres "shared" "$PG_SHARED_CONTAINER" "$PGUSER_SHARED" "$PG_SHARED_DB" \
    "$PGHOST_SHARED" "$PGPORT_SHARED" "$PGPASSWORD_SHARED"
fi

if [[ "${SKIP_PG_RELAY:-0}" == "1" ]]; then
  log "SKIP check=pg-relay (SKIP_PG_RELAY=1)"
else
  check_postgres "relay" "$PG_RELAY_CONTAINER" "$PGUSER_RELAY" "$PG_RELAY_DB" \
    "$PGHOST_RELAY" "$PGPORT_RELAY" "$PGPASSWORD_RELAY"
fi

if [[ "${CHECK_CMP_CALLBACKS:-0}" == "1" ]]; then
  check_cmp_callbacks
fi

# AISHL django_q failure/progress — enable only on the PG data host.
if [[ "${CHECK_AISL_Q:-0}" == "1" ]]; then
  check_aisl_q
fi

if [[ -n "${APP_URLS:-}" ]]; then
  # shellcheck disable=SC2086
  for pair in $APP_URLS; do
    app="${pair%%=*}"; url="${pair#*=}"
    [[ -n "$app" && -n "$url" && "$url" != "$pair" ]] || { log "WARN: skipping malformed APP_URLS entry: ${pair}"; continue; }
    if [[ "$SKIP_PUBLIC_HTTP_CHECKS" == "1" ]] && is_public_url "$url"; then
      log "SKIP check=http-${app}: public URL (SKIP_PUBLIC_HTTP_CHECKS=1; contabo-b owns public pages)"
      continue
    fi
    check_http "$app" "$url"
  done
else
  log "WARN: APP_URLS is empty — no HTTP checks configured (fill /etc/coolify-healthcheck.env)"
fi

if [[ -n "${CONTENT_CHECKS:-}" ]]; then
  # shellcheck disable=SC2086
  for entry in $CONTENT_CHECKS; do
    app="${entry%%=*}"; rest="${entry#*=}"
    url="${rest%%::*}"; marker="${rest#*::}"
    if [[ -z "$app" || -z "$url" || -z "$marker" || "$url" == "$rest" || "$marker" == "$rest" ]]; then
      log "WARN: skipping malformed CONTENT_CHECKS entry: ${entry} (want name=url::marker)"
      continue
    fi
    if [[ "$SKIP_PUBLIC_HTTP_CHECKS" == "1" ]] && is_public_url "$url"; then
      log "SKIP check=content-${app}: public URL (SKIP_PUBLIC_HTTP_CHECKS=1; contabo-b owns public pages)"
      continue
    fi
    check_content "$app" "$url" "$marker"
  done
else
  log "WARN: CONTENT_CHECKS is empty — no content-marker checks configured (status-only APP_URLS miss wrong-content incidents)"
fi

# Latency probes (AC2): always run (even when SKIP_PUBLIC_HTTP_CHECKS=1 the
# probes still record metrics; slowness pages come only from contabo-b to
# avoid dual pages — contabo-a sets LATENCY_ALERT_ONLY_METRICS=1).
latency_metrics_init || log "WARN latency: mktemp failed, metrics in log only"
if [[ -n "${LATENCY_PROBES:-}" ]]; then
  # shellcheck disable=SC2086
  for entry in $LATENCY_PROBES; do
    probe="${entry%%=*}"; rest="${entry#*=}"
    url="${rest%%::*}"; service="${rest#*::}"
    if [[ -z "$probe" || -z "$url" || -z "$service" || "$url" == "$rest" || "$service" == "$rest" ]]; then
      log "WARN: skipping malformed LATENCY_PROBES entry: ${entry} (want name=url::service)"
      continue
    fi
    if [[ "${LATENCY_ALERT_ONLY_METRICS:-0}" == "1" ]]; then
      # Metrics-only mode (contabo-a): record TTFB/total, skip slowness paging.
      _saved_sustain="$LATENCY_SUSTAIN_SEC"
      LATENCY_SUSTAIN_SEC=999999999
      probe_latency "$probe" "$url" "$service"
      LATENCY_SUSTAIN_SEC="$_saved_sustain"
    else
      probe_latency "$probe" "$url" "$service"
    fi
  done
else
  log "WARN: LATENCY_PROBES is empty — no TTFB/total metrics recorded"
fi
latency_metrics_push

if [[ "${SKIP_DISK_CHECK:-0}" == "1" ]]; then
  log "SKIP check=disk-root (SKIP_DISK_CHECK=1)"
else
  check_disk
fi

# Residual Created-container detection runs on every node with docker
# (self-heal stays with cmp-created-watchdog on contabo-a only).
check_created_containers

# Website production worker: independent out-of-process Docker watch.
# Enable only on the worker host (contabo-a: CHECK_WEBSITE_WORKER=1).
check_website_worker

# Dapier services, queues and clock jobs: enable only on the Dapier host.
check_dapier

# Website database target guard: enable only on the website host
# (contabo-c: WEBSITE_DB_PRIMARY=pg-website).
check_website_db_target

if [[ "${SKIP_BACKUP_CHECKS:-0}" == "1" ]]; then
  if [[ "${SKIP_BACKUP_CHECKS_AUTO:-0}" == "1" ]]; then
    log "SKIP backup dump/WAL freshness (host=$(hostname -s); data host is ${BACKUP_HOSTNAME}/contabo-b)"
  else
    log "SKIP backup dump/WAL freshness (SKIP_BACKUP_CHECKS=1)"
  fi
  # Close old wrong-host incidents without claiming that a local artifact
  # became healthy. Failed delivery retains FAIL so the next run retries.
  for backup_check in ${EXPECT_DBS}; do
    backup_state="${STATE_DIR}/dump-${backup_check}.state"
    if [[ -f "$backup_state" ]] && grep -qx 'STATUS=FAIL' "$backup_state"; then
      send_alert "dump-${backup_check}" "RECOVERED" "Local backup check retired on $(hostname): dumps are monitored on ${BACKUP_HOSTNAME}/contabo-b. No local backup paths were evaluated."
    fi
  done
  for backup_check in ${WAL_STACKS}; do
    backup_state="${STATE_DIR}/wal-${backup_check}.state"
    if [[ -f "$backup_state" ]] && grep -qx 'STATUS=FAIL' "$backup_state"; then
      send_alert "wal-${backup_check}" "RECOVERED" "Local WAL check retired on $(hostname): WAL freshness is monitored on ${BACKUP_HOSTNAME}/contabo-b. No local WAL paths were evaluated."
    fi
  done
else
  check_dump_freshness
  check_wal_freshness
fi

# ---- physical standby / replication slot checks (78768c42, 2026-12-08) ----
# STANDBY_CHECKS="name=container[:max_gap_bytes[:max_silence_s]]" on the standby's
# host (contabo-a: website=pg-website). FAIL when the instance is no longer in
# recovery (expected only after a planned promotion: drop the entry at cutover),
# the WAL receiver is not streaming, received-but-not-replayed WAL exceeds
# max_gap_bytes (default 256 MiB) or nothing arrived from the primary for
# max_silence_s (default 180 s; the sender keepalive is 30 s).
check_pg_standby() {
  # $1=name $2=container $3=max_gap_bytes $4=max_silence_s
  local name="pgstandby-$1" container="$2" max_gap="${3:-268435456}" max_silence="${4:-180}" out rc
  local q="SELECT pg_is_in_recovery(), coalesce((SELECT status FROM pg_stat_wal_receiver),'none'), coalesce(pg_wal_lsn_diff(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn()),0)::bigint, coalesce(extract(epoch FROM now()-(SELECT last_msg_receipt_time FROM pg_stat_wal_receiver))::bigint,-1)"
  out="$(docker exec "$container" psql -U "${PGUSER_STANDBY:-pgadmin}" -d postgres -XtA -F'|' -c "$q" 2>&1)" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    log "FAIL check=${name}: query via ${container}: rc=${rc} out='${out}'"
    send_alert "$name" "FAIL" "Standby ${container} on $(hostname) did not answer (rc=${rc}): ${out}"
    FAILED=1; return
  fi
  local recovery status gap silence
  IFS='|' read -r recovery status gap silence <<<"$(echo "$out" | tr -d '[:space:]')"
  local why=""
  [[ "$recovery" == "t" ]] || why="not in recovery (promoted?); remove it from STANDBY_CHECKS only after a planned cutover"
  [[ -z "$why" && "$status" != "streaming" ]] && why="WAL receiver status '${status}' (not streaming)"
  [[ -z "$why" && ! "$gap" =~ ^[0-9]+$ ]] && why="unparsable replay gap '${gap}'"
  [[ -z "$why" && "$gap" -gt "$max_gap" ]] && why="replay gap ${gap} bytes > ${max_gap}"
  [[ -z "$why" && ( ! "$silence" =~ ^[0-9]+$ || "$silence" -gt "$max_silence" ) ]] && why="no message from the primary for ${silence}s (> ${max_silence}s)"
  if [[ -n "$why" ]]; then
    log "FAIL check=${name}: ${why}"
    send_alert "$name" "FAIL" "Standby ${container} on $(hostname): ${why}."
    FAILED=1; return
  fi
  log "OK check=${name}: streaming, replay gap ${gap} B, last msg ${silence}s ago"
  mark_ok "$name"
}

# SLOT_CHECKS="slot[:max_retained_bytes]" on the primary's host (contabo-b:
# website_a_target). Container: SLOT_CHECK_CONTAINER (default PG_SHARED_CONTAINER).
# FAIL when the slot is missing, inactive, lost/unreserved, or retains more WAL
# than max_retained_bytes (default 1 GiB; max_slot_wal_keep_size is 2 GB).
check_pg_slot() {
  # $1=slot $2=max_retained_bytes
  local slot="$1" max_ret="${2:-1073741824}" name="pgslot-$1" out rc
  local container="${SLOT_CHECK_CONTAINER:-${PG_SHARED_CONTAINER:-}}"
  if [[ ! "$slot" =~ ^[a-z0-9_]+$ || -z "$container" ]]; then
    log "FAIL check=${name}: bad slot name or no SLOT_CHECK_CONTAINER/PG_SHARED_CONTAINER"
    send_alert "$name" "FAIL" "Slot check misconfigured on $(hostname): slot='${slot}' container='${container}'."
    FAILED=1; return
  fi
  local q="SELECT active, coalesce(wal_status,'-'), coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn),-1)::bigint FROM pg_replication_slots WHERE slot_name='${slot}'"
  out="$(docker exec "$container" psql -U "${PGUSER_SHARED:-pgadmin}" -d postgres -XtA -F'|' -c "$q" 2>&1)" && rc=0 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    log "FAIL check=${name}: query via ${container}: rc=${rc} out='${out}'"
    send_alert "$name" "FAIL" "Slot query for ${slot} via ${container} failed (rc=${rc}): ${out}"
    FAILED=1; return
  fi
  local active wal_status retained why=""
  IFS='|' read -r active wal_status retained <<<"$(echo "$out" | tr -d '[:space:]')"
  [[ -n "$active" ]] || why="slot missing"
  [[ -z "$why" && "$active" != "t" ]] && why="slot inactive (standby disconnected)"
  [[ -z "$why" && ( "$wal_status" == "lost" || "$wal_status" == "unreserved" ) ]] && why="wal_status ${wal_status}"
  [[ -z "$why" && ! "$retained" =~ ^[0-9]+$ ]] && why="unparsable retained bytes '${retained}'"
  [[ -z "$why" && "$retained" -gt "$max_ret" ]] && why="retains ${retained} bytes of WAL > ${max_ret}"
  if [[ -n "$why" ]]; then
    log "FAIL check=${name}: ${why}"
    send_alert "$name" "FAIL" "Replication slot ${slot} on $(hostname): ${why}."
    FAILED=1; return
  fi
  log "OK check=${name}: active, wal_status ${wal_status}, retained ${retained} B"
  mark_ok "$name"
}

prune_stale_checks() {
  # Prune state files for checks that are no longer configured (t1342u).
  [[ -d "$STATE_DIR" ]] || return 0
  local -A valid_checks=()
  valid_checks["pg-shared"]=1
  valid_checks["pg-relay"]=1
  valid_checks["docker-created"]=1
  valid_checks["disk-root"]=1
  valid_checks["aisl-q"]=1
  valid_checks["cmp-callbacks"]=1
  valid_checks["website-worker"]=1
  valid_checks["website-db-target"]=1
  if [[ "$CHECK_DAPIER" == 1 ]]; then
    valid_checks["dapier-services"]=1 valid_checks["dapier-alarms"]=1 valid_checks["dapier-events"]=1
    valid_checks["dapier-certificates"]=1
  fi
  local sc
  for sc in ${STANDBY_CHECKS:-}; do valid_checks["pgstandby-${sc%%=*}"]=1; done
  for sc in ${SLOT_CHECKS:-}; do valid_checks["pgslot-${sc%%:*}"]=1; done

  local pair app entry db stack probe rest
  if [[ -n "${APP_URLS:-}" ]]; then
    for pair in $APP_URLS; do
      app="${pair%%=*}"
      [[ -n "$app" ]] && valid_checks["http-${app}"]=1
    done
  fi
  if [[ -n "${CONTENT_CHECKS:-}" ]]; then
    for entry in $CONTENT_CHECKS; do
      app="${entry%%=*}"
      [[ -n "$app" ]] && valid_checks["content-${app}"]=1
    done
  fi
  if [[ -n "${LATENCY_PROBES:-}" ]]; then
    for entry in $LATENCY_PROBES; do
      probe="${entry%%=*}"
      [[ -n "$probe" ]] && valid_checks["latency-${probe}-${LATENCY_STATE_SUFFIX}"]=1
    done
  fi
  if [[ -n "${EXPECT_DBS:-}" ]]; then
    for db in $EXPECT_DBS; do
      [[ -n "$db" ]] && valid_checks["dump-${db}"]=1
    done
  fi
  # Retired dump checks keep their state so the RECOVERED close is not lost
  # to pruning before INCIDENT_GREEN_SEC of green has elapsed.
  for db in ${RETIRED_DUMP_DBS:-}; do
    [[ -n "$db" ]] && valid_checks["dump-${db}"]=1
  done
  if [[ -n "${WAL_STACKS:-}" ]]; then
    for stack in $WAL_STACKS; do
      [[ -n "$stack" ]] && valid_checks["wal-${stack}"]=1
    done
  fi

  local f cname
  for f in "$STATE_DIR"/*.state; do
    [[ -f "$f" ]] || continue
    cname="$(basename "$f" .state)"
    if [[ -z "${valid_checks[$cname]:-}" ]]; then
      log "PRUNE check=${cname}: check no longer in config — removed stale state"
      rm -f "$f"
    fi
  done
}

for standby_entry in ${STANDBY_CHECKS:-}; do
  standby_spec="${standby_entry#*=}"
  IFS=':' read -r standby_container standby_gap standby_silence <<<"$standby_spec"
  check_pg_standby "${standby_entry%%=*}" "$standby_container" "$standby_gap" "$standby_silence"
done
for slot_entry in ${SLOT_CHECKS:-}; do
  check_pg_slot "${slot_entry%%:*}" "$( [[ "$slot_entry" == *:* ]] && echo "${slot_entry#*:}" )"
done

prune_stale_checks

if [[ "$FAILED" -ne 0 ]]; then
  log "CHECKS_FAILED"
  exit 1
fi
log "ALL_OK"
