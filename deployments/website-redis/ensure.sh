#!/bin/bash
# Make website-redis on contabo-a match website-redis.env.
#
#   ensure.sh check     print drift (default; read-only)
#   ensure.sh live      raise the container limit (docker update) and
#                       maxmemory (CONFIG SET) in place: no restart, no cache
#                       loss, but `docker restart` would bring back the old
#                       command line
#   ensure.sh recreate  replace the container so its command line carries the
#                       new values, keeping the cached keys: start
#                       <name>-next, REPLICAOF the old one, wait for the sync,
#                       REPLICAOF NO ONE, swap names, stop the old one (kept
#                       as <name>-old for rollback).  Clients use the
#                       fail-open cache backend and reconnect by name.  Run
#                       in the quiet hours (01:00-05:00 UTC).
#
# Run on contabo-a as a user with `sudo -n docker`.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=website-redis.env
source "${here}/website-redis.env"
mode="${1:-check}"
D=(sudo -n docker)
name="${REDIS_CONTAINER}"

redis_args=(redis-server --save "" --appendonly no --maxmemory "${REDIS_MAXMEMORY}"
  --maxmemory-policy "${REDIS_MAXMEMORY_POLICY}" --loglevel warning)

cli() { "${D[@]}" exec "$1" redis-cli "${@:2}"; }

check() {
  local cmd mem live
  cmd="$("${D[@]}" inspect "${name}" --format '{{json .Config.Cmd}}')"
  mem="$("${D[@]}" inspect "${name}" --format '{{.HostConfig.Memory}}')"
  live="$(cli "${name}" config get maxmemory | tail -n1)"
  echo "command: ${cmd}"
  echo "container memory limit bytes: ${mem}"
  echo "live maxmemory bytes: ${live}"
  if [[ "${cmd}" == *"\"--maxmemory\",\"${REDIS_MAXMEMORY}\""* ]]; then
    echo "command line: matches ${REDIS_MAXMEMORY}"
  else
    echo "command line: DRIFT (restart would not keep ${REDIS_MAXMEMORY}); run: ensure.sh recreate"
  fi
}

live() {
  "${D[@]}" update --memory "${REDIS_MEM_LIMIT}" --memory-swap "${REDIS_MEM_SWAP_LIMIT}" "${name}"
  cli "${name}" config set maxmemory "${REDIS_MAXMEMORY}"
  cli "${name}" config set maxmemory-policy "${REDIS_MAXMEMORY_POLICY}"
}

recreate() {
  local next="${name}-next" old="${name}-old" image
  if "${D[@]}" inspect "${old}" >/dev/null 2>&1; then
    echo "${old} exists; remove it first (docker rm ${old})" >&2
    exit 1
  fi
  # Same image the running container uses, so the swap changes nothing else.
  image="$("${D[@]}" inspect "${name}" --format '{{.Image}}' 2>/dev/null || echo "${REDIS_IMAGE}")"
  "${D[@]}" run -d --name "${next}" --network "${REDIS_NETWORK}" --restart unless-stopped \
    --memory "${REDIS_MEM_LIMIT}" --memory-swap "${REDIS_MEM_SWAP_LIMIT}" "${image}" "${redis_args[@]}"
  sleep 2
  cli "${next}" replicaof "${name}" 6379
  for _ in $(seq 1 90); do
    info="$(cli "${next}" info replication | tr -d '\r')"
    if grep -q '^master_link_status:up' <<<"${info}" && grep -q '^master_sync_in_progress:0' <<<"${info}"; then
      break
    fi
    sleep 2
  done
  grep -q '^master_link_status:up' <<<"${info}" || { echo "replica did not sync; ${name} untouched, remove ${next}" >&2; exit 1; }
  cli "${next}" replicaof no one
  "${D[@]}" rename "${name}" "${old}"
  "${D[@]}" rename "${next}" "${name}"
  "${D[@]}" stop -t 5 "${old}"
  cli "${name}" info keyspace
}

case "${mode}" in
  check) check ;;
  live) live; check ;;
  recreate) recreate; check ;;
  *) echo "usage: $0 [check|live|recreate]" >&2; exit 2 ;;
esac
