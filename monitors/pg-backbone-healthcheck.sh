#!/usr/bin/env bash
# Independent checks on each end, using the shared Relay alert transport.
set -euo pipefail
umask 077
action=${1:?expected source-health or archive-health}
case "$action" in
  source-health) state_default=/var/lib/pg-backbone-healthcheck ;;
  archive-health) state_default="$HOME/.local/state/pg-backbone-backup" ;;
  *) exit 2 ;;
esac
state=${PG_BACKBONE_HEALTH_STATE:-$state_default}
program=${PG_BACKBONE_BACKUP_PROGRAM:-/usr/local/sbin/pg-backbone-backup}
mkdir -p "$state"
exec 9>"$state/health.lock"
flock -n 9 || exit 0

status_file="$state/$action.status"
now=$(date +%s)
previous=0
[[ ! -f "$status_file" ]] || read -r previous < "$status_file"
if result=$(timeout 45 "$program" "$action" 2>&1); then
  status=OK
else
  status=FAIL
fi
printf '%s check=pg-backbone-%s %s\n' "$status" "$action" "$result"

if [[ "${DRY_RUN:-0}" == 1 ]]; then
  [[ "$status" == OK ]]
  exit
fi
if [[ "$status" == FAIL ]] && (( now - previous >= 14400 )); then
  # shellcheck source=/dev/null
  source "${RELAY_ALERT_LIB:-/usr/local/sbin/relay-alert-lib.sh}"
  if relay_send_alert dev@dtcdev.click "[pg-backbone-backup] FAIL $action on $(hostname -s)" "$result"; then
    printf '%s\n' "$now" > "$status_file"
  else
    printf 'WARN Relay delivery failed\n' >&2
  fi
elif [[ "$status" == OK ]] && (( previous > 0 )); then
  # shellcheck source=/dev/null
  source "${RELAY_ALERT_LIB:-/usr/local/sbin/relay-alert-lib.sh}"
  if relay_send_alert dev@dtcdev.click "[pg-backbone-backup] RECOVERED $action on $(hostname -s)" "$result"; then
    printf '0\n' > "$status_file"
  fi
fi
[[ "$status" == OK ]]
