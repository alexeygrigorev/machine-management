#!/usr/bin/env bash
# Daily off-Contabo Storagebox mirror of Contabo backups + edge TLS + prune.
#
# Runs ON the Hetzner operator box (has the Storagebox mount at
# ~/storagebox). Cron: /etc/cron.d/storagebox-backup-sync (`30 4 * * *`
# Europe/Berlin — after the contabo 02:30 pg dumps and the 03:30
# control-plane bundles).
#
# t1852u (S3 egress cut): this mirror used to download each day's new files
# back from s3://dtc-coolify-backups-387546586013 — 0.2-2 GB/day of billed
# S3 DataTransfer-Out. It now rsyncs the same content directly from the
# Contabo origin boxes over SSH. Contabo's upload jobs keep feeding the S3
# leg unchanged, so both backup legs still exist with zero S3 egress from
# the mirror. Sources, mapped into the same tree the S3 keys used:
#   contabo-b:/var/backups/coolify-postgres/*.dump.gz        (daily dumps)
#   contabo-obs:/data/umami/*T*Z.dump (+ .verified)          (daily umami dump)
#     -> coolify/postgres/<stack>/<db>/<YYYY>/<MM>/<DD>/<file>
#   contabo-b:/var/backups/coolify-postgres-base/*.tar.gz    (weekly basebackup)
#     -> coolify/postgres/<stack>/base/<file>
#   contabo-b:/var/backups/coolify-wal-outbox/coolify/postgres/
#     (nested; fed per-minute by coolify-wal-shipper.sh's outbox copy)
#     -> coolify/postgres/            (direct rsync)
#   contabo-c:/var/backups/website-primary/coolify/postgres/pg-website/
#     (nested; LIVE website DB: daily dump, weekly basebackup, per-minute WAL,
#     written by /usr/local/sbin/dtc-website-backup on contabo-c)
#     -> coolify/postgres/pg-website/ (direct rsync, dump age-checked)
#   contabo-ci-2:/var/backups/coolify-cp/  (control plane: coolify-db dump)
#   contabo-{a,b}:/var/backups/coolify-cp/ (retired nodes: host bundles)
#     -> coolify/control-plane/<host-id>/<YYYY>/<MM>/<DD>/<file>
#
# Steps (each logged; exit 0 only if ALL succeed):
#   1) dumps from contabo-b (pg-shared/pg-relay) + contabo-obs (pg-umami),
#      basebackup + WAL outbox from contabo-b (WAL age-checked), and the
#      pg-website tree from contabo-c (fails without a website dump <36h old)
#   2) control-plane dumps/bundles from contabo-ci-2, contabo-a and contabo-b
#   3) prune the 3-day WAL outbox on contabo-b (S3 leg retains 30d)
#   4) edge/acme-backup.sh  (fetch + GPG-encrypt Traefik acme.json, both hosts)
#   5) prune-storagebox.sh --apply (legacy areas + mirror + edge-tls, 30d)
#
# Non-destructive by design: nothing is ever deleted from S3 or Contabo
# backups here; the outbox prune only drops already-mirrored segments older
# than 3 days. Freshness marker: $STORAGEBOX_ROOT/s3/.last-sync (UTC).
#
# Secrets: NEVER in git. No AWS credentials are used any more (the S3 leg is
# fed by the Contabo upload jobs; storagebox-mirror-reader remains on the
# box only as a break-glass read credential). The acme GPG passphrase lives
# in ~/.secrets/ (see edge/acme-backup.sh).
set -euo pipefail

STORAGEBOX_ROOT="${STORAGEBOX_ROOT:-$HOME/storagebox/backups}"
STAGING_ROOT="${STAGING_ROOT:-$HOME/.local/state/storagebox-sync}"
CP_HOST="${CP_HOST:-contabo-ci-2}"   # live Coolify control plane (coolify-db)
CP_A_HOST="${CP_A_HOST:-contabo-a}"
CP_B_HOST="${CP_B_HOST:-contabo-b}"
DUMP_UMAMI_HOST="${DUMP_UMAMI_HOST:-contabo-obs}"   # pg-umami origin (umami-archive on contabo-obs)
DUMP_UMAMI_DIR="${DUMP_UMAMI_DIR:-/data/umami}"
DUMP_UMAMI_RSYNC_PATH="${DUMP_UMAMI_RSYNC_PATH:-sudo -n rsync}"
DUMP_B_HOST="${DUMP_B_HOST:-contabo-b}"   # primary pg_dump origin (pg-shared + pg-relay)
# Live DTC website DB: primary pg-website on contabo-c (moved off contabo-b
# pg-shared 2026-12-14, off contabo-a 2026-12-16). Already in S3-key layout.
DUMP_WEBSITE_HOST="${DUMP_WEBSITE_HOST:-contabo-c}"
DUMP_WEBSITE_DIR="${DUMP_WEBSITE_DIR:-/var/backups/website-primary/coolify/postgres/pg-website}"
WEBSITE_DUMP_MAX_AGE_MIN="${WEBSITE_DUMP_MAX_AGE_MIN:-2160}"   # 36h, same bound as the healthcheck
CP_HOST_ID="${CP_HOST_ID:-contabo-ci-2}"
CP_A_HOST_ID="${CP_A_HOST_ID:-contabo-a-163}"
CP_B_HOST_ID="${CP_B_HOST_ID:-contabo-b-141}"
OUTBOX_KEEP_DAYS="${OUTBOX_KEEP_DAYS:-3}"
ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"
DRY_RUN="${DRY_RUN:-0}"
ACME_BACKUP_BIN="${ACME_BACKUP_BIN:-/usr/local/sbin/acme-backup.sh}"
PRUNE_STORAGEBOX_BIN="${PRUNE_STORAGEBOX_BIN:-/usr/local/sbin/prune-storagebox.sh}"

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_RELAY_LIB="${RELAY_ALERT_LIB:-}"
if [[ -z "$_RELAY_LIB" ]]; then
  if [[ -r "${_SCRIPT_DIR}/relay-alert-lib.sh" ]]; then
    _RELAY_LIB="${_SCRIPT_DIR}/relay-alert-lib.sh"
  elif [[ -r "${_SCRIPT_DIR}/../monitors/relay-alert-lib.sh" ]]; then
    _RELAY_LIB="${_SCRIPT_DIR}/../monitors/relay-alert-lib.sh"
  fi
fi
if [[ -n "$_RELAY_LIB" && -r "$_RELAY_LIB" ]]; then
  # shellcheck disable=SC1090
  source "$_RELAY_LIB"
fi

ERRORS=()
WARNINGS=()
warn() { log "WARN: $*"; WARNINGS+=("$*"); }
FAILED=0

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
err() { log "ERROR: $*"; ERRORS+=("$*"); FAILED=1; }

send_failure_alert() {
  local summary="$1"
  local subject="[storagebox-sync] FAIL ${summary}"
  local details="" e
  for e in "${ERRORS[@]}"; do
    details="${details}- ${e}"$'\n'
  done
  local body
  body="Storagebox mirror failed on $(hostname) at $(date -u '+%Y-%m-%dT%H:%M:%SZ').
Summary: ${summary}
Log: ~/.local/state/storagebox-sync/storagebox-backup-sync.log
${details:+Errors:
${details}}"
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY_RUN would-alert subject='${subject}' to=${ALERT_TO}"
    return 0
  fi
  if declare -F relay_send_alert >/dev/null 2>&1; then
    if relay_send_alert "$ALERT_TO" "$subject" "$body"; then
      log "ALERT subject='${subject}' via=relay to=${ALERT_TO}"
    else
      log "WARN: Relay delivery failed"
    fi
  else
    log "WARN: relay_send_alert unavailable (relay-alert-lib.sh not loaded)"
  fi
}

fail() {
  local msg="$*"
  log "ERROR: $msg"
  send_failure_alert "$msg"
  exit 1
}

[[ -d "$STORAGEBOX_ROOT" ]] || fail "missing Storagebox mount: $STORAGEBOX_ROOT"
command -v rsync >/dev/null 2>&1 || fail "rsync missing on operator box"
mkdir -p "$STAGING_ROOT"

rsync_into() {
  # $1 = rsync source (host:/path/), $2 = dest dir under $STORAGEBOX_ROOT/s3/, $3 = label
  local src="$1" dest="$STORAGEBOX_ROOT/s3/$2" label="$3"
  mkdir -p "$dest"
  log "rsync start ${src} -> ${dest}"
  if rsync -a --timeout=900 "$src" "$dest/"; then
    log "rsync ok ${label} ($(find "${dest%/}/" -type f | wc -l) local files)"
  else
    err "rsync failed for ${label}"
  fi
}

# Map flat Contabo filenames into the S3-key-like tree, skipping identical
# copies already on the Storagebox (re-runs and overlap days are no-ops).
map_flat() { # $1 = staging dir, $2 = mode (dump|base|cp), $3 = cp host id
  local stage="$1" mode="$2" host_id="${3:-}" f base dest_dir datepart
  while IFS= read -r -d '' f; do
    base="$(basename "$f")"
    case "$mode" in
      dump)
        if [[ "$base" =~ ^(.+)-(pg-(shared|relay|umami))-([0-9]{4})([0-9]{2})([0-9]{2})T[0-9]{4,6}[+-][0-9]{4}\.dump(\.gz)?$ ]]; then
          dest_dir="coolify/postgres/${BASH_REMATCH[2]}/${BASH_REMATCH[1]}/${BASH_REMATCH[4]}/${BASH_REMATCH[5]}/${BASH_REMATCH[6]}"
        elif [[ "$base" =~ ^website-premig-[0-9]{8}T[0-9]{6}Z\.dump(\.gz)?$ ]]; then
          # one-off pre-migration snapshot, outside the daily dump naming; not mirrored
          log "skip one-off snapshot: $base"; continue
        else
          err "unmatched dump filename: $base"; continue
        fi
        ;;
      base)
        if [[ "$base" =~ ^(pg-(shared|relay))-(base|pg_wal)-([0-9]{4})([0-9]{2})([0-9]{2})T[0-9]{4,6}[+-][0-9]{4}\.tar\.gz$ ]]; then
          dest_dir="coolify/postgres/${BASH_REMATCH[1]}/base/${BASH_REMATCH[4]}/${BASH_REMATCH[5]}/${BASH_REMATCH[6]}"
        else
          err "unmatched basebackup filename: $base"; continue
        fi
        ;;
      cp)
        case "$base" in
          *.dump.gz|*.tar.gz.gpg|*.json)
            datepart="$(grep -oE '^[0-9]{8}' <<<"${base##*-${host_id}-}" || true)"
            if [[ -z "$datepart" ]]; then
              err "unmatched control-plane filename: $base"; continue
            fi
            dest_dir="coolify/control-plane/${host_id}/${datepart:0:4}/${datepart:4:2}/${datepart:6:2}"
            ;;
          *) continue ;;  # local logs etc. were never part of the S3 set
        esac
        ;;
    esac
    mkdir -p "$STORAGEBOX_ROOT/s3/$dest_dir"
    if ! cmp -s "$f" "$STORAGEBOX_ROOT/s3/$dest_dir/$base"; then
      install -m 600 "$f" "$STORAGEBOX_ROOT/s3/$dest_dir/$base" \
        || err "install failed: $base"
    fi
  done < <(find "${stage%/}/" -type f -print0)
}

# Map verified umami-archive dumps (YYYYMMDDTHHMMSSZ.dump + .verified from
# contabo-obs:/data/umami) into the Storagebox S3-key-like tree as gzipped
# umami-pg-umami-YYYYMMDDTHHMM+0000.dump.gz. Unverified or non-dated dumps
# (e.g. initial.dump/final.dump) are ignored.
map_umami() { # $1 = staging dir
  local stage="$1" f base dest_dir target_base target tmp_gz
  while IFS= read -r -d '' f; do
    base="$(basename "$f")"
    [[ "$base" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z\.dump$ ]] || continue
    [[ -f "${f%.dump}.verified" ]] || { log "skip unverified umami dump: $base"; continue; }
    [[ -s "$f" ]] || { err "empty umami dump: $base"; continue; }
    dest_dir="coolify/postgres/pg-umami/umami/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
    target_base="umami-pg-umami-${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}T${BASH_REMATCH[4]}${BASH_REMATCH[5]}+0000.dump.gz"
    mkdir -p "$STORAGEBOX_ROOT/s3/$dest_dir"
    target="$STORAGEBOX_ROOT/s3/$dest_dir/$target_base"
    if [[ ! -s "$target" ]]; then
      tmp_gz="${stage%/}/.${target_base}.tmp.$$"
      if gzip -n -c "$f" > "$tmp_gz" && install -m 600 "$tmp_gz" "$target"; then
        rm -f "$tmp_gz"
      else
        rm -f "$tmp_gz"
        err "gzip/install failed: $base"
      fi
    fi
  done < <(find "${stage%/}/" -type f -name '*.dump' -print0)
}

log "mirror start (contabo-direct, t1852u)"

# Flat staging areas (persistent so daily rsyncs are delta-efficient); files
# older than 8 days are pruned after mapping. The basebackup set is ~550 MB
# and only grows weekly, so re-pulling it fresh every day would be wasteful.
stage_dir() { local d="$STAGING_ROOT/$1"; mkdir -p "$d"; printf '%s' "$d"; }

# 1a) daily pg dumps (flat on the data nodes) -> staging -> nested tree.
# contabo-b holds pg-shared + pg-relay; contabo-obs holds pg-umami (migrated
# off contabo-a/contabo-ci on 2026-12-16, dumped by umami-archive).
DUMPS_STAGE="$(stage_dir dumps)"
# Per-origin counts (the staging dir is shared, so a plain file count would
# report the cumulative total on the second line).
count_staged() { find "${DUMPS_STAGE%/}/" -type f -regextype posix-extended -regex "$1" | wc -l; }
if rsync -a --timeout=900 --include='*.dump.gz' --exclude='*' \
    "${DUMP_B_HOST}:/var/backups/coolify-postgres/" "$DUMPS_STAGE/"; then
  log "rsync ok dumps (${DUMP_B_HOST}: $(count_staged '.*-pg-(shared|relay)-[^/]*') staged)"
else
  err "rsync failed for dumps (${DUMP_B_HOST})"
fi
map_flat "$DUMPS_STAGE" dump

UMAMI_STAGE="$(stage_dir umami)"
if rsync -a --no-o --no-g --chmod=Fu=rw,Fgo= --timeout=900 \
    --rsync-path="$DUMP_UMAMI_RSYNC_PATH" \
    --include='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump' \
    --include='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.verified' \
    --exclude='*' \
    "${DUMP_UMAMI_HOST}:${DUMP_UMAMI_DIR%/}/" "$UMAMI_STAGE/"; then
  log "rsync ok dumps (${DUMP_UMAMI_HOST}: $(find "${UMAMI_STAGE%/}/" -type f -name '*.dump' | wc -l) staged)"
else
  # Only a confirmed-missing dir (remote `test -d` exit 1) is a WARN; an
  # unreachable host (ssh exit 255) or any other failure is an ERROR,
  # otherwise a contabo-obs outage would silently stop umami backups.
  rc=0
  ssh -o BatchMode=yes "$DUMP_UMAMI_HOST" "sudo -n test -d '${DUMP_UMAMI_DIR}'" 2>/dev/null || rc=$?
  if [[ "$rc" -eq 1 ]]; then
    log "WARN: no dump dir yet on ${DUMP_UMAMI_HOST} (${DUMP_UMAMI_DIR} missing?)"
  else
    err "rsync failed for dumps (${DUMP_UMAMI_HOST}; dir check rc=${rc})"
  fi
fi
map_umami "$UMAMI_STAGE"

# 1b) weekly pg_basebackup tarballs (flat) -> staging -> <stack>/base/<date>/
BASE_STAGE="$(stage_dir base)"
if rsync -a --timeout=900 --include='*.tar.gz' --exclude='*' \
    "${CP_B_HOST}:/var/backups/coolify-postgres-base/" "$BASE_STAGE/"; then
  log "rsync ok basebackup ($(find "${BASE_STAGE%/}/" -type f | wc -l) staged)"
else
  err "rsync failed for basebackup (contabo-b)"
fi
map_flat "$BASE_STAGE" base

# 1c) WAL outbox (already nested, fed by the per-minute shipper outbox copy)
rsync_into "${CP_B_HOST}:/var/backups/coolify-wal-outbox/coolify/postgres/" \
  "coolify/postgres" "wal-outbox"
# Freshness check: warn when the newest mirrored WAL segment is >36h old
# (S3 leg stays authoritative; the shipper-side healthcheck pages first).
newest_wal="$(find "$STORAGEBOX_ROOT/s3/coolify/postgres" -path '*/wal/*' -type f -name '*.gz' -printf '%T@\n' 2>/dev/null | sort -rn | head -1 || true)"
if [[ -z "$newest_wal" ]]; then
  log "WARN: no WAL segments mirrored yet (outbox empty?)"
elif (( $(printf '%.0f' "$newest_wal") < $(date -d '36 hours ago' +%s) )); then
  log "WARN: newest mirrored WAL segment is older than 36h — check the shipper outbox on contabo-b"
fi

# 1d) LIVE website DB (pg-website on contabo-c): dumps + basebackups + WAL,
# already nested as coolify/postgres/pg-website/<website|base|wal>/Y/M/D/.
# The origin keeps 3 days locally, so a mirror outage of up to 2 days catches
# up by itself. Dot-dirs (.stage.* = a dump still being written) are skipped.
# rc 24 (a file expired on the origin mid-transfer) is a warning only.
WEBSITE_DEST="$STORAGEBOX_ROOT/s3/coolify/postgres/pg-website"
mkdir -p "$WEBSITE_DEST"
log "rsync start ${DUMP_WEBSITE_HOST}:${DUMP_WEBSITE_DIR%/}/ -> ${WEBSITE_DEST}"
web_rc=0
rsync -rt --timeout=900 --chmod=D700,F600 --exclude='.*' \
    "${DUMP_WEBSITE_HOST}:${DUMP_WEBSITE_DIR%/}/" "$WEBSITE_DEST/" || web_rc=$?
if [[ "$web_rc" -eq 0 ]]; then
  log "rsync ok pg-website (${DUMP_WEBSITE_HOST}: $(find "$WEBSITE_DEST/" -type f -name '*.dump.gz' | wc -l) dumps on Storagebox)"
elif [[ "$web_rc" -eq 24 ]]; then
  warn "rsync partial for pg-website (${DUMP_WEBSITE_HOST}, rc=24: files vanished on the origin)"
else
  err "rsync failed for pg-website (${DUMP_WEBSITE_HOST}, rc=${web_rc})"
fi
# A successful pull is not enough: a stopped dump job (or a moved primary, as
# with the old contabo-a mirror that stayed green on an empty source from
# 2026-12-16 to 2026-12-24) leaves old files behind. Require a fresh dump.
newest_web_dump="$(find "$WEBSITE_DEST/website/" -type f -name 'website-pg-website-*.dump.gz' \
  -size +1k -mmin "-${WEBSITE_DUMP_MAX_AGE_MIN}" 2>/dev/null | sort | tail -1 || true)"
if [[ -n "$newest_web_dump" ]]; then
  log "pg-website newest dump: ${newest_web_dump#"$STORAGEBOX_ROOT"/s3/} ($(stat -c%s "$newest_web_dump") bytes)"
else
  err "no website dump younger than $((WEBSITE_DUMP_MAX_AGE_MIN / 60))h from ${DUMP_WEBSITE_HOST} (pg-website)"
fi

# 2) control-plane files (flat on each host) -> staging -> nested tree
# The live control plane keeps its dump dir root-only (the host also runs CI
# runners), so that one source is read through sudo.
for spec in "${CP_HOST}:${CP_HOST_ID}:sudo -n rsync" \
            "${CP_A_HOST}:${CP_A_HOST_ID}:rsync" "${CP_B_HOST}:${CP_B_HOST_ID}:rsync"; do
  IFS=: read -r host host_id remote_rsync <<<"$spec"
  CP_STAGE="$(stage_dir "cp-$host_id")"
  cp_rc=0
  rsync -a --timeout=900 --rsync-path="$remote_rsync" \
      --include='*.dump.gz' --include='*.tar.gz.gpg' --include='*.json' \
      --exclude='*' "${host}:/var/backups/coolify-cp/" "$CP_STAGE/" || cp_rc=$?
  cp_staged="$(find "${CP_STAGE%/}/" -type f | wc -l)"
  if [[ "$cp_rc" -eq 0 ]]; then
    log "rsync ok control-plane ${host_id} (${cp_staged} staged)"
  elif [[ "$cp_rc" -eq 23 || "$cp_rc" -eq 24 ]] && [[ "$cp_staged" -gt 0 ]]; then
    # Partial transfer (unreadable/vanished files): the readable files are staged
    # and mapped below. Do not fail the whole mirror / stale the marker for it.
    warn "rsync partial for control-plane ${host_id} (rc=${cp_rc}, ${cp_staged} staged); some remote files unreadable"
  else
    err "rsync failed for control-plane ${host_id} (rc=${cp_rc})"
  fi
  map_flat "$CP_STAGE" cp "$host_id"
  # A successful pull is not enough for the live control plane: a stopped dump
  # job leaves old files behind, so require a coolify-db dump younger than 36h.
  if [[ "$host_id" == "$CP_HOST_ID" ]] \
      && [[ -z "$(find "${CP_STAGE%/}/" -type f -name "coolify-db-${host_id}-*.dump.gz" -size +1k -mmin -2160)" ]]; then
    err "no coolify-db dump younger than 36h from ${host_id}"
  fi
done

# Bound the staging areas (the real retention lives on Storagebox + S3).
find "$STAGING_ROOT/dumps/" "$STAGING_ROOT/umami/" "$STAGING_ROOT/base/" "$STAGING_ROOT"/cp-*/ \
  -type f -mtime +8 -delete 2>/dev/null || true

# 3) prune the WAL outbox on contabo-b (root-owned; keep a 3-day tail so a
# down mirror can catch up ~2 days; S3 retains 30 days per bucket lifecycle)
log "contabo outbox prune start (keep ${OUTBOX_KEEP_DAYS}d)"
if ssh -o BatchMode=yes "$CP_B_HOST" \
    "sudo -n find /var/backups/coolify-wal-outbox -type f -mtime +${OUTBOX_KEEP_DAYS} -delete \
     && sudo -n find /var/backups/coolify-wal-outbox -mindepth 1 -type d -empty -delete"; then
  log "contabo outbox prune ok"
else
  err "contabo outbox prune failed"
fi

log "edge-tls start (edge/acme-backup.sh)"
if [[ -x "$ACME_BACKUP_BIN" ]]; then
  "$ACME_BACKUP_BIN" || err "acme-backup.sh failed"
else
  err "acme-backup.sh not found at $ACME_BACKUP_BIN"
fi

log "prune start (keep 30d, apply)"
if [[ -x "$PRUNE_STORAGEBOX_BIN" ]]; then
  STORAGEBOX_ROOT="$STORAGEBOX_ROOT" "$PRUNE_STORAGEBOX_BIN" --apply --keep-days 30 \
    || err "prune failed"
else
  err "prune-storagebox.sh not found at $PRUNE_STORAGEBOX_BIN"
fi

if [[ "$FAILED" -ne 0 ]]; then
  fail "one or more mirror steps failed"
fi

# PII restriction (non-destructive): mirror + edge copies land with the
# download umask — tighten the whole off-host backup tree to 600 files /
# 700 dirs every run so a umask change or tool default can never leave
# dumps world-readable. Owner-only on a single-user box; git checkouts
# under worktrees/ keep working for the owner.
chmod 700 "$STORAGEBOX_ROOT" 2>/dev/null || true
find "$STORAGEBOX_ROOT" -type d -exec chmod 700 {} + 2>/dev/null || true
find "$STORAGEBOX_ROOT" -type f -exec chmod 600 {} + 2>/dev/null || true

date -u '+%Y-%m-%dT%H:%M:%SZ' > "$STORAGEBOX_ROOT/s3/.last-sync"
[[ "${#WARNINGS[@]}" -eq 0 ]] && log "ALL_DONE contabo-direct mirror + edge-tls + prune" || log "ALL_DONE contabo-direct mirror + edge-tls + prune (${#WARNINGS[@]} warning(s))"
