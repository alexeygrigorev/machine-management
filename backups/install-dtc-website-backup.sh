#!/usr/bin/env bash
# Install the live website DB backup job on its node (contabo-c).
#
# Run from an OPERATOR box (Hetzner):  ./backups/install-dtc-website-backup.sh contabo-c
#
# Copies backups/dtc-website-backup.sh to /usr/local/sbin/dtc-website-backup
# (root 0700) and backups/dtc-website-backup.cron to
# /etc/cron.d/dtc-website-backup (0644), then proves both installed files are
# byte-identical to the repo files (sha256). The previous script is kept once
# per day as /usr/local/sbin/dtc-website-backup.bak-<YYYYMMDD>.
#
# Never touches /etc/coolify-pg-dump.env (S3 credentials, root 600); it must
# already exist on the node. Safe while the per-minute WAL run is active:
# install(1) replaces the file by rename, a running copy keeps its old inode.
set -euo pipefail

HOST="${1:-}"
if [[ -z "$HOST" ]]; then
  echo "usage: $0 <ssh-host>   (e.g. contabo-c)" >&2
  exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10)

bash -n "${HERE}/dtc-website-backup.sh"

echo "== copy script + cron to ${HOST} =="
scp -q "${HERE}/dtc-website-backup.sh" "${HOST}:/tmp/dtc-website-backup.new"
scp -q "${HERE}/dtc-website-backup.cron" "${HOST}:/tmp/dtc-website-backup.cron.new"
"${SSH[@]}" "$HOST" 'sudo bash -s' <<'EOF'
set -euo pipefail
[[ -r /etc/coolify-pg-dump.env ]] || { echo "ERROR: /etc/coolify-pg-dump.env missing (S3 credentials)" >&2; exit 1; }
bak="/usr/local/sbin/dtc-website-backup.bak-$(date +%Y%m%d)"
if [[ -e /usr/local/sbin/dtc-website-backup && ! -e "$bak" ]]; then
  cp -a /usr/local/sbin/dtc-website-backup "$bak"
  echo "kept previous script as $bak"
fi
install -o root -g root -m 0700 /tmp/dtc-website-backup.new /usr/local/sbin/dtc-website-backup
install -o root -g root -m 0644 /tmp/dtc-website-backup.cron.new /etc/cron.d/dtc-website-backup
unlink /tmp/dtc-website-backup.new
unlink /tmp/dtc-website-backup.cron.new
install -d -m 0755 /var/lib/coolify-wal-shipper
bash -n /usr/local/sbin/dtc-website-backup && echo SYNTAX_OK
EOF

echo "== verify installed files are identical to the repo =="
want_script="$(sha256sum < "${HERE}/dtc-website-backup.sh")"
want_cron="$(sha256sum < "${HERE}/dtc-website-backup.cron")"
got_script="$("${SSH[@]}" "$HOST" 'sudo cat /usr/local/sbin/dtc-website-backup' | sha256sum)"
got_cron="$("${SSH[@]}" "$HOST" 'sudo cat /etc/cron.d/dtc-website-backup' | sha256sum)"
echo "script repo=${want_script%% *} host=${got_script%% *}"
echo "cron   repo=${want_cron%% *} host=${got_cron%% *}"
if [[ "$want_script" != "$got_script" || "$want_cron" != "$got_cron" ]]; then
  echo "ERROR: installed files differ from the repo" >&2
  exit 1
fi
echo "IDENTICAL"
echo
echo "Healthcheck on ${HOST} (/etc/coolify-healthcheck.env): WAL_STACKS=\"pg-website\","
echo "PG_WEBSITE_CONTAINER=pg-website, PGUSER_WEBSITE=pgadmin; see monitors/README.md."
