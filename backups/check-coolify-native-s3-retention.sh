#!/usr/bin/env bash
# Guard: Coolify native S3 cleanup must stay disabled (lifecycle owns expiry).
#
# Context (Hub intake 2a0450ad): the `coolify-s3-backup-writer` IAM user has no
# `s3:DeleteObject` by design (aws-infra `main/coolify-backups`, README
# 2026-11-10). Coolify's `CleanupInstanceStuffsJob -> removeOldBackups ->
# deleteOldBackupsFromS3 -> deleteBackupsS3` (`bootstrap/helpers/databases.php`)
# therefore throws `RuntimeException: One or more S3 backup files could not be
# deleted.` on every retention run (thousands of `laravel.log` lines, still
# firing 2026-12-12) while backup *creation* stays healthy (`status=success`,
# `s3_uploaded=true`).
#
# Repair: native S3 thresholds must be triple-zero
# (`database_backup_retention_amount_s3=0`, `days_s3=0`, `max_storage_s3=0`) on
# every ENABLED schedule with `save_s3=true`, so `deleteOldBackupsFromS3()`
# early-returns and bucket lifecycle (`backups/s3-lifecycle.example.json`,
# `data/coolify/backups/` 30d) owns expiry. Local retention stays > 0 (host
# `rm` path, unaffected by IAM).
#
# This script is READ-ONLY: it never mutates Coolify, S3, or IAM. Run from an
# operator box with `contabo-a` SSH access:
#   ./backups/check-coolify-native-s3-retention.sh
# Exit: 0 = lifecycle-owned (OK), 1 = native S3 delete still armed (MISMATCH),
#       2 = infra/query failure.
set -euo pipefail

SSH_HOST="${COOLIFY_DB_SSH_HOST:-contabo-a}"
CP_DB_CONTAINER="${CP_DB_CONTAINER:-coolify-db}"

# is_zero: numeric zero in integer or decimal form (psql prints numeric as 0.0000000).
is_zero() { [[ "$1" =~ ^0+(\.0+)?$ ]]; }

# check_rows: read pipe-separated schedule rows from stdin, exit 1 on mismatch.
# Columns: id|uuid|enabled|save_s3|databases|amount_s3|days_s3|max_s3|amount_local
check_rows() {
  local mismatch=0 checked=0 line id uuid enabled save_s3 dbs a_s3 d_s3 m_s3 a_local
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    IFS='|' read -r id uuid enabled save_s3 dbs a_s3 d_s3 m_s3 a_local <<<"$line"
    if [[ "$enabled" != "t" || "$save_s3" != "t" ]]; then
      continue
    fi
    checked=$((checked + 1))
    if ! is_zero "$a_s3" || ! is_zero "$d_s3" || ! is_zero "$m_s3"; then
      echo "MISMATCH id=${id} uuid=${uuid} dbs=${dbs}: native S3 delete armed (amount_s3=${a_s3} days_s3=${d_s3} max_s3=${m_s3}) — want 0/0/0, lifecycle owns expiry"
      mismatch=1
    else
      echo "OK id=${id} uuid=${uuid} dbs=${dbs}: native S3 cleanup disabled (0/0/0), local_keep=${a_local}"
    fi
  done
  if [[ "$checked" -eq 0 ]]; then
    echo "WARN: no enabled save_s3 schedules found" >&2
  fi
  return "$mismatch"
}

ROWS=""
if [[ "${1:-}" == "--stdin" ]]; then
  # Test hook: read fixture rows from stdin.
  if check_rows; then
    echo "GUARD_OK: native S3 cleanup disabled on all enabled save_s3 schedules"
    exit 0
  else
    echo "GUARD_MISMATCH: at least one schedule still arms native S3 delete" >&2
    exit 1
  fi
fi

if ! ROWS="$(ssh -o BatchMode=yes -o ConnectTimeout=15 "$SSH_HOST" \
  "sudo docker exec ${CP_DB_CONTAINER} psql -U coolify -d coolify -XAt -F'|' \
   -c \"select id, uuid, enabled, save_s3, databases_to_backup, \
   database_backup_retention_amount_s3, database_backup_retention_days_s3, \
   database_backup_retention_max_storage_s3, \
   database_backup_retention_amount_locally \
   from scheduled_database_backups order by id\"" 2>/dev/null)"; then
  echo "ERROR: could not query scheduled_database_backups via ${SSH_HOST}" >&2
  exit 2
fi
if [[ -z "$ROWS" ]]; then
  echo "ERROR: empty result from scheduled_database_backups via ${SSH_HOST}" >&2
  exit 2
fi

if printf '%s\n' "$ROWS" | check_rows; then
  echo "GUARD_OK: native S3 cleanup disabled on all enabled save_s3 schedules"
  exit 0
else
  echo "GUARD_MISMATCH: at least one schedule still arms native S3 delete" >&2
  exit 1
fi
