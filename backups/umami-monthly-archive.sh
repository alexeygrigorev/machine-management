#!/usr/bin/env bash
# Monthly indefinite archive of the Umami analytics database.
#
# The daily umami dump (coolify-pg-dump.sh on contabo-a, 30-day retention like
# the other DBs) is a rolling window. This job keeps ONE snapshot per month —
# taken on the 1st, kept INDEFINITELY — in a separate prefix that no retention
# rule touches:
#   Storagebox: ~/storagebox/backups/s3/coolify/postgres-archive/pg-umami/umami/YYYY/MM/<file>
#   S3:         s3://<bucket>/coolify/postgres-archive/pg-umami/umami/YYYY/MM/<file>
#
# Retention safety (all three must hold; the drill checks them):
#   1) S3 lifecycle (s3-lifecycle.example.json) has NO rule for
#      coolify/postgres-archive/ — the 30d rule covers only coolify/postgres/.
#   2) prune-storagebox.sh excludes */postgres-archive/* everywhere.
#   3) coolify-pg-dump.sh in-script S3 prune (default OFF) only iterates the
#      daily stacks, never the archive prefix.
#
# Runs on the Hetzner operator box (has the Storagebox mount + S3 write keys).
# Cron: umami-monthly-archive.cron (`0 5 1 * *` Europe/Berlin — after the
# daily 04:30 mirror, so the 1st-of-month dump is already mirrored).
# Idempotent: re-running in the same month is a no-op (EXISTS).
#
# Secrets: S3 write creds come from S3_WRITER_ENV (default
# ~/.secrets/coolify-s3-backup-writer-2026-10-22.env). If that file is absent
# the S3 leg is skipped with a WARN and only the Storagebox copy is kept —
# note this in the log; add an S3 rule exception never.
set -euo pipefail

STORAGEBOX_ROOT="${STORAGEBOX_ROOT:-$HOME/storagebox/backups}"
MIRROR_PREFIX="${MIRROR_PREFIX:-coolify/postgres/pg-umami/umami}"
ARCHIVE_PREFIX="${ARCHIVE_PREFIX:-coolify/postgres-archive/pg-umami/umami}"
S3_BUCKET="${S3_BUCKET:-dtc-coolify-backups-387546586013}"
S3_WRITER_ENV="${S3_WRITER_ENV:-$HOME/.secrets/coolify-s3-backup-writer-2026-10-22.env}"
MONTH="${MONTH:-$(TZ=Europe/Berlin date '+%Y/%m')}"
ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"
DRY_RUN="${DRY_RUN:-0}"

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

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
fail() {
  local msg="$*"
  log "ERROR: $msg"
  if [[ "$DRY_RUN" == "1" ]]; then log "DRY_RUN: would alert to=${ALERT_TO} subject=[umami-monthly-archive] FAIL"; return 1; fi
  if declare -F relay_send_alert >/dev/null 2>&1; then
    relay_send_alert "$ALERT_TO" "[umami-monthly-archive] FAIL ${MONTH}" \
      "Umami monthly archive failed on $(hostname) at $(date -u '+%Y-%m-%dT%H:%M:%SZ'). Error: ${msg}. Log: ~/.local/state/storagebox-sync/umami-monthly-archive.log" \
      || log "WARN: Relay delivery failed"
  else
    log "WARN: relay_send_alert unavailable"
  fi
  return 1
}

MIRROR_DIR="$STORAGEBOX_ROOT/s3/$MIRROR_PREFIX"
[[ -d "$MIRROR_DIR" ]] || { fail "no mirrored umami dumps yet: $MIRROR_DIR"; exit 1; }

latest="$(find "$MIRROR_DIR" -type f -name 'umami-pg-umami-*.dump.gz' | sort | tail -n 1 || true)"
[[ -n "$latest" ]] || { fail "no umami dump file found under $MIRROR_DIR"; exit 1; }
gzip -t "$latest" || { fail "mirror copy fails gzip -t: $latest"; exit 1; }

base="$(basename "$latest")"
dest_dir="$STORAGEBOX_ROOT/s3/$ARCHIVE_PREFIX/$MONTH"
dest="$dest_dir/$base"
if [[ -f "$dest" ]] && cmp -s "$latest" "$dest"; then
  log "EXISTS month=${MONTH} file=${base} (already archived, no-op)"
  exit 0
fi

mkdir -p "$dest_dir"
if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY_RUN would archive ${latest} -> ${dest} + s3://${S3_BUCKET}/${ARCHIVE_PREFIX}/${MONTH}/${base}"
  exit 0
fi
install -m 600 "$latest" "$dest" || { fail "install failed: $dest"; exit 1; }
log "archived locally month=${MONTH} file=${base} size=$(stat -c%s "$dest")B"

s3key="${ARCHIVE_PREFIX}/${MONTH}/${base}"
if [[ -f "$S3_WRITER_ENV" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$S3_WRITER_ENV"
  set +a
  if aws s3 cp "$dest" "s3://${S3_BUCKET}/${s3key}" --only-show-errors; then
    log "archived S3 month=${MONTH} s3=s3://${S3_BUCKET}/${s3key}"
  else
    fail "S3 upload failed: s3://${S3_BUCKET}/${s3key}"
    exit 1
  fi
else
  log "WARN: no S3 writer env ($S3_WRITER_ENV) — Storagebox copy only, S3 leg skipped"
fi

log "ALL_DONE month=${MONTH} file=${base}"
