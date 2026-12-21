#!/usr/bin/env bash
# Disk & resilience guard for self-hosted GitHub Actions runner hosts
# (contabo-ci and Hetzner RMTHZ).
#
# What it does:
#   1. Ensures every actions.runner.*.service unit on this host has the
#      20-resilience.conf systemd drop-in (Restart=always, RestartSec=10,
#      StartLimitIntervalSec=0, MemoryHigh/MemoryMax, OOMScoreAdjust=200)
#      and is enabled to survive reboot.
#   2. Cleans stale _work/_temp/* and _work/* directories for IDLE runners
#      (never touching a runner with an active Runner.Worker process) and
#      rotates old _diag/*.log files.
#   2b. Gives every runner its own uv cache: appends
#      UV_CACHE_DIR=<UV_CACHE_BASE>/<runner dir name> to the runner's .env when
#      missing (the listener reads it on its next restart). A shared ~/.cache/uv
#      let one job's `uv cache prune` delete another job's `uv run --with`
#      environment (DataTalksClub/dataops-knowledge `No module named 'yaml'`,
#      9 Dec 2026). At AGGRESSIVE_DISK_PCT it runs `uv cache prune` on idle
#      runners' caches.
#   3. When Docker is present and root disk usage exceeds DOCKER_PRUNE_PCT
#      (default 70%), prunes unused Docker objects older than 24h.
#   4. Every run (hourly timer) prunes the ROOTLESS Docker store of each user
#      in ROOTLESS_DOCKER_USERS (default gha-runner): BuildKit cache, stopped
#      containers, our own pushed images (OWN_IMAGE_PREFIXES, by tag or by
#      digest-only ref) and unreferenced anonymous volumes older than
#      DOCKER_PRUNE_UNTIL (default 2h), plus all unused images older than
#      24h when disk >= DOCKER_PRUNE_PCT. The root `docker` CLI talks to
#      /var/run/docker.sock and never sees ~gha-runner/.local/share/docker,
#      which is why contabo-ci filled up on 2026-12-07 (b5b1d794, t4319u).
#
# Pre-job guard: invoked as gha-runner-prejob-guard.sh (symlink) or with
# --prejob from the runner job-started hook (ci-slot-acquire.sh). It only
# reads df; when free space on / is below PREJOB_MIN_FREE_GB (default 15) it
# prunes the caller's rootless Docker store (same 2h age floor) under a lock.
# It never fails the job.
#
# Usage:
#   gha-runner-cleanup.sh [--dry-run] [--prejob]
set -euo pipefail

DRY_RUN=0
PREJOB=0
case "$(basename "$0")" in
  gha-runner-prejob-guard*) PREJOB=1 ;;
esac
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --prejob) PREJOB=1 ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/home/gha-runner/runners}"
CLEANUP_WORK_DAYS="${CLEANUP_WORK_DAYS:-7}"
CLEANUP_TEMP_DAYS="${CLEANUP_TEMP_DAYS:-1}"
CLEANUP_DIAG_DAYS="${CLEANUP_DIAG_DAYS:-7}"
AGGRESSIVE_DISK_PCT="${AGGRESSIVE_DISK_PCT:-75}"
DOCKER_PRUNE_PCT="${DOCKER_PRUNE_PCT:-70}"
SKIP_SYSTEMD_HARDEN="${SKIP_SYSTEMD_HARDEN:-0}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
ROOTLESS_DOCKER_USERS="${ROOTLESS_DOCKER_USERS:-gha-runner}"
DOCKER_PRUNE_UNTIL="${DOCKER_PRUNE_UNTIL:-2h}"
OWN_IMAGE_PREFIXES="${OWN_IMAGE_PREFIXES:-ghcr.io/datatalksclub/ ghcr.io/alexeygrigorev/ ghcr.io/ai-shipping-labs/}"
PREJOB_MIN_FREE_GB="${PREJOB_MIN_FREE_GB:-15}"
PREJOB_LOCK="${PREJOB_LOCK:-/tmp/gha-runner-prejob-guard.lock}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
RUNUSER_BIN="${RUNUSER_BIN:-runuser}"
PRUNE_TIMEOUT_SEC="${PRUNE_TIMEOUT_SEC:-600}"
UV_CACHE_BASE="${UV_CACHE_BASE:-/home/gha-runner/.cache/uv-runners}"
UV_BIN="${UV_BIN:-uv}"

log() { printf '%s [gha-runner-cleanup] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

root_disk_used_pct() {
  if [[ -n "${DISK_USED_PCT_OVERRIDE:-}" ]]; then
    echo "$DISK_USED_PCT_OVERRIDE"
    return
  fi
  df -P / | awk 'NR==2 {gsub(/%/, "", $5); print $5}'
}

root_disk_avail_kb() {
  if [[ -n "${DISK_AVAIL_KB_OVERRIDE:-}" ]]; then
    echo "$DISK_AVAIL_KB_OVERRIDE"
    return
  fi
  df -Pk / | awk 'NR==2 {print $4}'
}

# Run a docker command against <user>'s rootless daemon.
# $1=user $2=uid, rest = docker args.
rootless_docker() {
  local user="$1" uid="$2"
  shift 2
  local sock="unix:///run/user/${uid}/docker.sock"
  if [[ "$(id -u)" == "$uid" ]]; then
    env XDG_RUNTIME_DIR="/run/user/${uid}" DOCKER_HOST="$sock" \
      timeout "$PRUNE_TIMEOUT_SEC" "$DOCKER_BIN" "$@"
  else
    "$RUNUSER_BIN" -u "$user" -- env XDG_RUNTIME_DIR="/run/user/${uid}" DOCKER_HOST="$sock" \
      timeout "$PRUNE_TIMEOUT_SEC" "$DOCKER_BIN" "$@"
  fi
}

until_to_seconds() {
  local v="$1"
  case "$v" in
    *h) echo $(( ${v%h} * 3600 )) ;;
    *m) echo $(( ${v%m} * 60 )) ;;
    *s) echo "${v%s}" ;;
    *) echo "$v" ;;
  esac
}

# Print the first of the given image refs (one per line / space separated)
# that starts with one of OWN_IMAGE_PREFIXES; nothing when none match.
own_image_ref() {
  local r prefix
  for r in $1; do
    [[ "$r" == *"<none>"* ]] && continue
    for prefix in $OWN_IMAGE_PREFIXES; do
      if [[ "${r,,}" == "${prefix,,}"* ]]; then
        printf '%s\n' "$r"
        return 0
      fi
    done
  done
}

# Prune one user's rootless docker store. Never touches anything newer than
# DOCKER_PRUNE_UNTIL, so a running job's fresh layers/images stay intact.
# $1=user $2=disk_used_pct
prune_rootless_docker_for() {
  local user="$1" used_pct="$2" uid
  uid="$(id -u "$user" 2>/dev/null)" || { log "SKIP rootless docker prune: no user ${user}"; return 0; }
  if [[ -z "${ROOTLESS_SOCKET_OVERRIDE:-}" && ! -S "/run/user/${uid}/docker.sock" ]]; then
    log "SKIP rootless docker prune for ${user}: no daemon socket /run/user/${uid}/docker.sock"
    return 0
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY-RUN: would prune rootless docker for ${user} (builder/containers/own image tags older than ${DOCKER_PRUNE_UNTIL})"
    return 0
  fi
  local before after cutoff now
  before="$(root_disk_avail_kb)"
  rootless_docker "$user" "$uid" builder prune -af --filter "until=${DOCKER_PRUNE_UNTIL}" >/dev/null 2>&1 \
    || log "WARN: rootless builder prune failed for ${user}"
  rootless_docker "$user" "$uid" container prune -f --filter "until=${DOCKER_PRUNE_UNTIL}" >/dev/null 2>&1 \
    || log "WARN: rootless container prune failed for ${user}"
  # Our own release images are already pushed to the registry; drop local
  # copies older than the age floor. Images in use by a container are refused
  # by rmi. Digest-pinned pulls/builds (e.g. ghcr.io/datatalksclub/relay@sha256:..)
  # list as <none>:<none> yet are NOT dangling, so neither the tag match nor
  # `image prune` ever removed them: resolve their RepoTags/RepoDigests by ID
  # (contabo-obs reached 86% on 2026-12-21 with ~4.2 GB of these, t2059u).
  now="$(date +%s)"
  cutoff=$(( now - $(until_to_seconds "$DOCKER_PRUNE_UNTIL") ))
  local id ref created created_s removed=0
  while IFS='|' read -r id ref created; do
    [[ -n "$id" ]] || continue
    if [[ -z "$ref" || "$ref" == *"<none>"* ]]; then
      ref="$(own_image_ref "$(rootless_docker "$user" "$uid" image inspect \
        -f '{{range .RepoTags}}{{println .}}{{end}}{{range .RepoDigests}}{{println .}}{{end}}' "$id" 2>/dev/null || true)")"
    else
      ref="$(own_image_ref "$ref")"
    fi
    [[ -n "$ref" ]] || continue
    created_s="$(date -d "${created% [A-Z]*}" +%s 2>/dev/null || echo "$now")"
    if [[ "$created_s" -lt "$cutoff" ]]; then
      rootless_docker "$user" "$uid" rmi "$ref" >/dev/null 2>&1 && removed=$((removed + 1)) || true
    fi
  done < <(rootless_docker "$user" "$uid" images --format '{{.ID}}|{{.Repository}}:{{.Tag}}|{{.CreatedAt}}' 2>/dev/null || true)
  # Anonymous volumes left behind by `docker compose down` / `docker run`
  # without --rm are never reused and `volume prune` was never run: 59 of them
  # (3.2 GB, oldest 2026-12-11) sat on contabo-obs. Remove unreferenced
  # anonymous volumes older than the age floor; named volumes are kept.
  local vol vcreated vremoved=0
  while read -r vol; do
    [[ -n "$vol" ]] || continue
    vcreated="$(rootless_docker "$user" "$uid" volume inspect -f '{{.CreatedAt}}' "$vol" 2>/dev/null || true)"
    created_s="$(date -d "$vcreated" +%s 2>/dev/null || echo "$now")"
    if [[ "$created_s" -lt "$cutoff" ]]; then
      rootless_docker "$user" "$uid" volume rm "$vol" >/dev/null 2>&1 && vremoved=$((vremoved + 1)) || true
    fi
  done < <(rootless_docker "$user" "$uid" volume ls -q --filter dangling=true \
             --filter label=com.docker.volume.anonymous 2>/dev/null || true)
  rootless_docker "$user" "$uid" image prune -f --filter "until=${DOCKER_PRUNE_UNTIL}" >/dev/null 2>&1 || true
  if [[ "$used_pct" =~ ^[0-9]+$ && "$used_pct" -ge "$DOCKER_PRUNE_PCT" ]]; then
    rootless_docker "$user" "$uid" image prune -af --filter "until=24h" >/dev/null 2>&1 || true
  fi
  after="$(root_disk_avail_kb)"
  log "PRUNED rootless docker for ${user}: removed ${removed} own images, ${vremoved} anonymous volumes, freed $(( (after - before) / 1024 )) MiB (avail $(( after / 1048576 )) GiB)"
}

prune_rootless_docker() {
  command -v "$DOCKER_BIN" >/dev/null 2>&1 || return 0
  local used_pct user
  used_pct="$(root_disk_used_pct)"
  for user in $ROOTLESS_DOCKER_USERS; do
    prune_rootless_docker_for "$user" "$used_pct"
  done
}

# Job-started hook: cheap when there is room, prunes only when / is low.
prejob_guard() {
  local avail_kb min_kb me
  avail_kb="$(root_disk_avail_kb)"
  min_kb=$(( PREJOB_MIN_FREE_GB * 1048576 ))
  if [[ "$avail_kb" -ge "$min_kb" ]]; then
    return 0
  fi
  me="$(id -un)"
  log "prejob guard: only $(( avail_kb / 1048576 )) GiB free on / (< ${PREJOB_MIN_FREE_GB} GiB); pruning rootless docker for ${me}"
  (
    flock -n 9 || { log "prejob guard: another prune is running; continuing"; exit 0; }
    ROOTLESS_DOCKER_USERS="$me" prune_rootless_docker
  ) 9>"$PREJOB_LOCK" || true
  avail_kb="$(root_disk_avail_kb)"
  if [[ "$avail_kb" -lt $(( 3 * 1048576 )) ]]; then
    echo "::warning::runner host has only $(( avail_kb / 1048576 )) GiB free on / after prune"
  fi
  return 0
}

detect_memory_limits() {
  if [[ -n "${RUNNER_MEMORY_HIGH:-}" && -n "${RUNNER_MEMORY_MAX:-}" ]]; then
    echo "${RUNNER_MEMORY_HIGH} ${RUNNER_MEMORY_MAX}"
    return
  fi
  local mem_kb=0
  if [[ -r /proc/meminfo ]]; then
    mem_kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo)"
  fi
  # <= 8 GiB RAM (e.g., contabo-ci 3.8 GiB + 4 GiB swap): cap per-runner at 2.5G/3.25G
  # > 8 GiB RAM (e.g., Hetzner 62 GiB): cap per-runner at 8G/12G
  if [[ "${mem_kb:-0}" -le 8388608 ]]; then
    echo "2560M 3328M"
  else
    echo "8G 12G"
  fi
}

ensure_systemd_resilience() {
  [[ "$SKIP_SYSTEMD_HARDEN" == "1" ]] && return 0
  command -v systemctl >/dev/null 2>&1 || return 0

  local mem_high mem_max
  read -r mem_high mem_max <<< "$(detect_memory_limits)"

  local desired
  desired="$(cat <<EOF
# Managed by gha-runner-cleanup / install-gha-runner-hardening (machine-management)
[Unit]
StartLimitIntervalSec=0

[Service]
Restart=always
RestartSec=10
MemoryHigh=${mem_high}
MemoryMax=${mem_max}
OOMScoreAdjust=200
EOF
)"

  local changed=0 unit dropin_dir dropin_file
  shopt -s nullglob
  for unit_path in "${SYSTEMD_DIR}"/actions.runner.*.service; do
    unit="$(basename "$unit_path")"
    dropin_dir="${SYSTEMD_DIR}/${unit}.d"
    dropin_file="${dropin_dir}/20-resilience.conf"
    if [[ ! -f "$dropin_file" ]] || [[ "$(cat "$dropin_file")" != "$desired" ]]; then
      if [[ "$DRY_RUN" == "1" ]]; then
        log "DRY-RUN: would write ${dropin_file}"
      else
        mkdir -p "$dropin_dir"
        printf '%s\n' "$desired" > "$dropin_file"
        chmod 0644 "$dropin_file"
        log "UPDATED drop-in ${dropin_file}"
      fi
      changed=1
    fi
    if ! systemctl is-enabled --quiet "$unit" 2>/dev/null; then
      if [[ "$DRY_RUN" == "1" ]]; then
        log "DRY-RUN: would enable ${unit}"
      else
        systemctl enable "$unit" >/dev/null 2>&1 || log "WARN: failed to enable ${unit}"
        log "ENABLED ${unit}"
      fi
      changed=1
    fi
  done
  shopt -u nullglob

  if [[ "$changed" -eq 1 && "$DRY_RUN" == "0" ]]; then
    systemctl daemon-reload
    log "Reloaded systemd daemon after updating runner drop-ins"
  fi
}

runner_is_busy() {
  local rdir="$1"
  if [[ -n "${BUSY_RUNNERS_OVERRIDE:-}" ]]; then
    local name
    name="$(basename "$rdir")"
    [[ ",${BUSY_RUNNERS_OVERRIDE}," == *",${name},"* ]]
    return
  fi
  pgrep -f "${rdir}/bin/Runner\.Worker" >/dev/null 2>&1
}

# Give a runner its own uv cache. Idempotent; never rewrites an existing value.
# $1=runner dir
ensure_runner_uv_cache() {
  local rdir="$1" env_file="$1/.env" cache owner
  [[ -f "${rdir}/.runner" || -f "$env_file" ]] || return 0
  if [[ -f "$env_file" ]] && grep -q '^UV_CACHE_DIR=' "$env_file"; then
    return 0
  fi
  cache="${UV_CACHE_BASE}/$(basename "$rdir")"
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY-RUN: would set UV_CACHE_DIR=${cache} in ${env_file}"
    return 0
  fi
  owner="$(stat -c '%U:%G' "$rdir")"
  mkdir -p "$cache"
  chown "$owner" "$UV_CACHE_BASE" "$cache" 2>/dev/null || true
  if [[ -s "$env_file" && -n "$(tail -c1 "$env_file")" ]]; then
    printf '\n' >> "$env_file"
  fi
  printf 'UV_CACHE_DIR=%s\n' "$cache" >> "$env_file"
  chown "$owner" "$env_file" 2>/dev/null || true
  log "SET UV_CACHE_DIR=${cache} in ${env_file} (takes effect on the next listener restart)"
}

# Prune an idle runner's own uv cache (only entries no environment uses).
# $1=runner dir
prune_runner_uv_cache() {
  local rdir="$1" env_file="$1/.env" cache owner
  [[ -f "$env_file" ]] || return 0
  cache="$(sed -n 's/^UV_CACHE_DIR=//p' "$env_file" | tail -n1)"
  [[ -n "$cache" && -d "$cache" ]] || return 0
  command -v "$UV_BIN" >/dev/null 2>&1 || { log "SKIP uv cache prune for ${cache}: no ${UV_BIN}"; return 0; }
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY-RUN: would run uv cache prune on ${cache}"
    return 0
  fi
  owner="$(stat -c '%U' "$rdir")"
  if [[ "$(id -un)" == "$owner" ]]; then
    UV_CACHE_DIR="$cache" timeout "$PRUNE_TIMEOUT_SEC" "$UV_BIN" cache prune >/dev/null 2>&1 \
      || log "WARN: uv cache prune failed for ${cache}"
  else
    "$RUNUSER_BIN" -u "$owner" -- env UV_CACHE_DIR="$cache" timeout "$PRUNE_TIMEOUT_SEC" "$UV_BIN" cache prune >/dev/null 2>&1 \
      || log "WARN: uv cache prune failed for ${cache}"
  fi
  log "PRUNED uv cache ${cache}"
}

clean_dir_entries() {
  local target="$1" age_flag="$2" age_val="$3" label="$4"
  [[ -d "$target" ]] || return 0
  local count
  count="$(find "$target" -mindepth 1 -maxdepth 1 "$age_flag" "$age_val" 2>/dev/null | wc -l | tr -d ' ')"
  [[ "${count:-0}" -gt 0 ]] || return 0
  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY-RUN: would remove ${count} entries from ${target} (${label})"
  else
    find "$target" -mindepth 1 -maxdepth 1 "$age_flag" "$age_val" -exec rm -rf -- {} + 2>/dev/null || true
    log "CLEANED ${count} entries from ${target} (${label})"
  fi
}

cleanup_runners() {
  local used_pct
  used_pct="$(root_disk_used_pct)"
  log "Starting runner cleanup (root disk used=${used_pct}%, dry_run=${DRY_RUN})"

  if [[ ! -d "$RUNNER_BASE_DIR" ]]; then
    log "WARN: runner base dir ${RUNNER_BASE_DIR} does not exist; skipping workdir cleanup"
    return 0
  fi

  local aggressive=0
  if [[ "$used_pct" =~ ^[0-9]+$ && "$used_pct" -ge "$AGGRESSIVE_DISK_PCT" ]]; then
    aggressive=1
    log "Disk usage ${used_pct}% >= ${AGGRESSIVE_DISK_PCT}%: using aggressive cleanup thresholds"
  fi

  local rdir rname
  shopt -s nullglob
  for rdir in "${RUNNER_BASE_DIR}"/*; do
    [[ -d "$rdir" ]] || continue
    rname="$(basename "$rdir")"

    # _diag logs are safe to prune even while a runner is busy
    if [[ -d "${rdir}/_diag" ]]; then
      local diag_count
      diag_count="$(find "${rdir}/_diag" -type f -name '*.log' -mtime +"${CLEANUP_DIAG_DAYS}" 2>/dev/null | wc -l | tr -d ' ')"
      if [[ "${diag_count:-0}" -gt 0 ]]; then
        if [[ "$DRY_RUN" == "1" ]]; then
          log "DRY-RUN: would remove ${diag_count} old _diag logs in ${rname}"
        else
          find "${rdir}/_diag" -type f -name '*.log' -mtime +"${CLEANUP_DIAG_DAYS}" -delete 2>/dev/null || true
          log "CLEANED ${diag_count} old _diag logs in ${rname}"
        fi
      fi
    fi

    ensure_runner_uv_cache "$rdir"

    # Never touch _work while a job is actively executing in this runner
    if runner_is_busy "$rdir"; then
      log "SKIP _work cleanup for busy runner ${rname}"
      continue
    fi

    if [[ "$aggressive" -eq 1 ]]; then
      prune_runner_uv_cache "$rdir"
      clean_dir_entries "${rdir}/_work/_temp" "-mmin" "+60" "temp>60m"
      # Prune stale repo checkouts / caches in _work (excluding _tool and _temp)
      if [[ -d "${rdir}/_work" ]]; then
        local w_entry
        for w_entry in "${rdir}/_work"/*; do
          [[ -e "$w_entry" ]] || continue
          case "$(basename "$w_entry")" in
            _tool|_temp|_actions) continue ;;
          esac
          if find "$w_entry" -maxdepth 0 -mtime +1 2>/dev/null | grep -q .; then
            if [[ "$DRY_RUN" == "1" ]]; then
              log "DRY-RUN: would remove stale workdir ${w_entry}"
            else
              rm -rf -- "$w_entry"
              log "CLEANED stale workdir ${w_entry}"
            fi
          fi
        done
      fi
    else
      clean_dir_entries "${rdir}/_work/_temp" "-mtime" "+${CLEANUP_TEMP_DAYS}" "temp>${CLEANUP_TEMP_DAYS}d"
      if [[ -d "${rdir}/_work" ]]; then
        local w_entry
        for w_entry in "${rdir}/_work"/*; do
          [[ -e "$w_entry" ]] || continue
          case "$(basename "$w_entry")" in
            _tool|_temp|_actions) continue ;;
          esac
          if find "$w_entry" -maxdepth 0 -mtime +"${CLEANUP_WORK_DAYS}" 2>/dev/null | grep -q .; then
            if [[ "$DRY_RUN" == "1" ]]; then
              log "DRY-RUN: would remove stale workdir ${w_entry}"
            else
              rm -rf -- "$w_entry"
              log "CLEANED stale workdir ${w_entry}"
            fi
          fi
        done
      fi
    fi
  done
  shopt -u nullglob

  if command -v docker >/dev/null 2>&1 && [[ "$used_pct" =~ ^[0-9]+$ && "$used_pct" -ge "$DOCKER_PRUNE_PCT" ]]; then
    if [[ "$DRY_RUN" == "1" ]]; then
      log "DRY-RUN: would run docker system prune -af --filter until=24h (disk=${used_pct}%)"
    else
      log "Running docker system prune -af --filter until=24h (disk=${used_pct}%)"
      docker system prune -af --filter "until=24h" >/dev/null 2>&1 || log "WARN: docker system prune failed"
    fi
  fi

  local after_pct
  after_pct="$(root_disk_used_pct)"
  log "Finished runner cleanup (root disk used=${after_pct}%)"
}

if [[ "$PREJOB" == "1" ]]; then
  prejob_guard || true
  exit 0
fi

ensure_systemd_resilience
cleanup_runners
prune_rootless_docker
