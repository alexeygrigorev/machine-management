#!/bin/bash
set -euo pipefail
umask 077
set -a
source /etc/coolify-pg-dump.env
set +a
test "$S3_BUCKET" = dtc-coolify-backups-387546586013
test "$S3_PREFIX" = coolify/postgres
root=/var/backups/website-primary
install -d -m 0750 -g alexey "$root"
exec 9>"/run/lock/website-pg-$1.lock"
flock -n 9 || exit 1
export TZ=Europe/Berlin
stamp=$(date +%Y%m%dT%H%M%S%z)
day=$(date +%Y/%m/%d)
key="$S3_PREFIX/pg-website/$1/$day"
dest="$root/$key"
mkdir -p "$dest"
work=$(mktemp -d "$root/.stage.XXXXXX")
trap 'find "$work" -depth -delete' EXIT
# Keep WAL shipping at one minute without starting a process inside PostgreSQL.
pg_pid=$(curl -fsS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/containers/pg-website/json |
    jq -er 'select(.State.Running and .State.Pid > 1) | .State.Pid') || exit 2
[[ $(PGCONNECT_TIMEOUT=5 psql -w -h "/proc/$pg_pid/root/run/postgresql" -p 5432 -U pgadmin -XAt -d website -c 'select pg_is_in_recovery()') = f ]] || exit 2
publish_backup() {
  local src="$1" file size url
  file=$(basename "$src")
  size=$(stat -c %s "$src")
  url="s3://$S3_BUCKET/$key/$file"
  test "$size" -gt 0
  aws s3 cp --only-show-errors "$src" "$url"
  test "$(aws s3api head-object --bucket "$S3_BUCKET" --key "$key/$file" --query ContentLength --output text)" = "$size"
  chgrp alexey "$src"
  chmod 0640 "$src"
  mv "$src" "$dest/$file"
  echo "$(date -Is) verified $url $size"
}
case "$1" in
website)
  f="$work/website-pg-website-$stamp.dump.gz"
  docker exec pg-website pg_dump -U pgadmin -d website -Fc | gzip -1 > "$f"
  test "$(stat -c %s "$f")" -gt 1024
  gzip -t "$f"
  publish_backup "$f"
  ;;
base)
  stage="/tmp/website-base-$stamp"
  docker exec -u postgres pg-website sh -ec 'mkdir -m 700 "$1"; pg_basebackup -U pgadmin -D "$1" -Ft -z -X stream -c fast' sh "$stage" || { docker exec -u postgres pg-website find "$stage" -depth -delete; exit 1; }
  trap 'docker exec -u postgres pg-website find "$stage" -depth -delete; find "$work" -depth -delete' EXIT
  for part in pg_wal.tar.gz base.tar.gz backup_manifest; do
    f="$work/pg-website-$stamp-$part"
    docker exec -u postgres pg-website cat "$stage/$part" > "$f"
    if [[ "$part" = *.gz ]]; then gzip -t "$f"; else gzip "$f"; f="$f.gz"; fi
    publish_backup "$f"
  done
  ;;
wal)
  for segment in /srv/pg-website/wal_spool/*; do
    test -f "$segment" || continue
    name=$(basename "$segment")
    [[ "$name" =~ ^[0-9A-F]{24}$|^[0-9A-F]{8}\.history$|^[0-9A-F]{24}\.[0-9A-F]{8}\.backup$|^[0-9A-F]{24}\.partial$ ]] || exit 3
    gzip -1 -n -c "$segment" > "$work/$name.gz"
    publish_backup "$work/$name.gz"
    unlink "$segment"
  done
  ;;
*) exit 4;;
esac
find "$root/$S3_PREFIX/pg-website" -type d -exec chgrp alexey {} + -exec chmod 0750 {} +
chgrp alexey "$root/coolify" "$root/coolify/postgres"
chmod 0750 "$root/coolify" "$root/coolify/postgres"
# Bound local staging after remote verification. Storagebox retains 30 days.
find "$root/$S3_PREFIX/pg-website/$1" -type f -mtime +3 -delete
