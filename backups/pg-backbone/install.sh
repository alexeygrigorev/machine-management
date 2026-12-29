#!/usr/bin/env bash
# Run from RMTHZ. Prepare binaries first, then enable jobs after seeding.
set -euo pipefail
here=$(dirname "$(realpath "$0")")
monitor="$here/../../monitors/pg-backbone-healthcheck.sh"
mode=${1:?usage: install.sh prepare|enable CONTAINER}
container=${2:?expected Coolify container name}
[[ "$container" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]
case "$mode" in
  prepare)
    ssh -oBatchMode=yes contabo-b sudo -n docker inspect -f '{{.State.Running}}' "$container" | grep -qx true
    mountpoint -q /home/alexey/storagebox
    sudo -n install -m 0755 "$here/backup.py" /usr/local/sbin/pg-backbone-backup
    sudo -n install -m 0755 "$monitor" /usr/local/sbin/pg-backbone-healthcheck
    ssh -oBatchMode=yes contabo-b sudo -n install -d -m 0700 /var/backups/pg-backbone
    ssh -oBatchMode=yes contabo-b sudo -n install -m 0755 /dev/stdin /usr/local/sbin/pg-backbone-backup < "$here/backup.py"
    ssh -oBatchMode=yes contabo-b sudo -n install -m 0755 /dev/stdin /usr/local/sbin/pg-backbone-healthcheck < "$monitor"
    printf '{"root":"/var/backups/pg-backbone","container":"%s","user":"pgadmin","reserve_gib":12}\n' "$container" |
      ssh -oBatchMode=yes contabo-b sudo -n install -m 0600 /dev/stdin /etc/pg-backbone-backup.json
    install -d -m 0700 /home/alexey/storagebox/backups/pg-backbone
    ;;
  enable)
    # Both sides must already be green, so the first cron run can page safely.
    ssh -oBatchMode=yes contabo-b sudo -n env DRY_RUN=1 /usr/local/sbin/pg-backbone-healthcheck source-health
    DRY_RUN=1 /usr/local/sbin/pg-backbone-healthcheck archive-health
    ssh -oBatchMode=yes contabo-b sudo -n install -m 0644 /dev/stdin /etc/cron.d/pg-backbone-backup < "$here/source.cron"
    sudo -n install -m 0644 "$here/archive.cron" /etc/cron.d/pg-backbone-backup
    ;;
  *) exit 2 ;;
esac
