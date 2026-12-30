#!/usr/bin/env bash
# Offline unit tests for gha-runner-monitor.sh and gha-runner-cleanup.sh.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MON_DIR="$(cd "$HERE/.." && pwd)"
MON_SCRIPT="${MON_DIR}/gha-runner-monitor.sh"
CLEANUP_SCRIPT="${MON_DIR}/gha-runner-cleanup.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    echo "PASS: ${label}"
    PASS=$((PASS + 1))
  else
    echo "FAIL: ${label} (got='${got}', want='${want}')" >&2
    FAIL=$((FAIL + 1))
  fi
}

assert_contains() {
  local label="$1" hay="$2" needle="$3"
  if grep -qF -- "$needle" <<< "$hay"; then
    echo "PASS: ${label}"
    PASS=$((PASS + 1))
  else
    echo "FAIL: ${label} (expected substring '${needle}')" >&2
    FAIL=$((FAIL + 1))
  fi
}

# ---- syntax checks ----
bash -n "$MON_SCRIPT"
bash -n "$CLEANUP_SCRIPT"
bash -n "${MON_DIR}/install-gha-runner-monitor.sh"
bash -n "${MON_DIR}/install-gha-runner-hardening.sh"
echo "PASS: syntax checks"
PASS=$((PASS + 1))

# Regression guard (2026-12-30 rc=124 incident): the SSH wall-clock timeout
# default must stay at 30s; 15s was too tight under Hetzner CPU pressure.
if grep -q 'SSH_TIMEOUT="${SSH_TIMEOUT:-30}"' "$MON_SCRIPT"; then
  echo "PASS: SSH_TIMEOUT default is 30s"
  PASS=$((PASS + 1))
else
  echo "FAIL: SSH_TIMEOUT default is not 30s" >&2
  FAIL=$((FAIL + 1))
fi

# ---- build stub binaries for monitor tests ----
STUB_BIN="${TMP}/bin"
mkdir -p "$STUB_BIN"

cat > "${STUB_BIN}/relay" <<'STUB'
#!/usr/bin/env bash
# Record every sent mail into STUB_MAIL_LOG
to="" subj=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --to) to="$2"; shift 2 ;;
    --subject) subj="$2"; shift 2 ;;
    *) shift ;;
  esac
done
body="$(cat)"
printf 'TO=%s|SUBJECT=%s|BODY=%s\n' "$to" "$subj" "$(echo "$body" | tr '\n' ' ')" >> "${STUB_MAIL_LOG}"
exit "${STUB_RELAY_RC:-0}"
STUB
chmod +x "${STUB_BIN}/relay"

cat > "${STUB_BIN}/df" <<'STUB'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/sda1 100000 50000 50000 ${STUB_DISK_PCT:-40}% /"
STUB
chmod +x "${STUB_BIN}/df"

cat > "${STUB_BIN}/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  list-unit-files)
    echo "actions.runner.Org-repo.hetzner-r1.service enabled enabled"
    ;;
  show)
    echo "Id=${@: -1}"
    echo "ActiveState=${STUB_UNIT_ACTIVE:-active}"
    echo "SubState=${STUB_UNIT_SUB:-running}"
    echo "UnitFileState=enabled"
    ;;
  start)
    echo "STARTED $2" >> "${STUB_RECOVER_LOG}"
    exit 0
    ;;
esac
STUB
chmod +x "${STUB_BIN}/systemctl"

cat > "${STUB_BIN}/sudo" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == "-n" ]] && shift
exec "$@"
STUB
chmod +x "${STUB_BIN}/sudo"

cat > "${STUB_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
# $1=api ... last arg=endpoint (monitor passes -i / -H If-None-Match)
set -- "$1" "${@: -1}"
if [[ "${STUB_GH_FAIL:-0}" == "1" ]]; then
  echo "HTTP 401 Unauthorized" >&2
  exit 1
fi
case "$2" in
  *"/actions/runners"*)
    printf '{"runners":[{"name":"hetzner-r1","status":"%s","busy":false}]}\n' "${STUB_RUNNER_STATUS:-online}"
    ;;
  *"/actions/runs?status=queued"*)
    if [[ -n "${STUB_QUEUED_CREATED:-}" ]]; then
      if [[ -n "${STUB_QUEUED_WF:-}" ]]; then
        printf '{"workflow_runs":[{"id":999,"name":"CI","status":"queued","workflow_id":%s,"head_branch":"main","event":"push","created_at":"%s","html_url":"https://github.com/Org/repo/actions/runs/999"}]}\n' "$STUB_QUEUED_WF" "$STUB_QUEUED_CREATED"
      else
        printf '{"workflow_runs":[{"id":999,"name":"CI","status":"queued","created_at":"%s","html_url":"https://github.com/Org/repo/actions/runs/999"}]}\n' "$STUB_QUEUED_CREATED"
      fi
    else
      echo '{"workflow_runs":[]}'
    fi
    ;;
  *"/actions/runs/999/jobs"*)
    [[ "${STUB_JOBS_FAIL:-0}" == "1" ]] && { echo "HTTP 502" >&2; exit 1; }
    if [[ "${STUB_JOBS_COUNT:-0}" == "0" ]]; then
      echo '{"total_count":0,"jobs":[]}'
    else
      echo '{"total_count":1,"jobs":[{"id":5,"status":"queued","labels":["self-hosted"]}]}'
    fi
    ;;
  *"/actions/workflows/"*"/runs?branch=main&event=push&status=completed"*)
    # STUB_NEWER_CREATED: created_at of the latest completed run of that workflow
    printf '{"workflow_runs":[{"id":1001,"status":"completed","conclusion":"success","workflow_id":%s,"head_branch":"main","event":"push","created_at":"%s"}]}\n' "${STUB_QUEUED_WF:-0}" "${STUB_NEWER_CREATED:-2026-11-23T10:00:00Z}"
    ;;
esac
STUB
chmod +x "${STUB_BIN}/gh"

INV="${TMP}/inventory.tsv"
printf 'hetzner\thetzner-r1\tOrg/repo\n' > "$INV"

run_mon() {
  local state_dir="$1"
  shift
  env \
    PATH="${STUB_BIN}:/usr/bin:/bin" \
    GH_CHECK_INTERVAL_SEC="${GH_CHECK_INTERVAL_SEC:-0}" \
    DATAMAILER_BIN="${STUB_BIN}/relay" \
    RELAY_MONITOR_CONFIG="/dev/null" \
    RELAY_ALERT_LIB="${MON_DIR}/relay-alert-lib.sh" \
    STATE_DIR="$state_dir" \
    LOCK_FILE="${state_dir}/lock" \
    RUNNER_HOSTS="hetzner" \
    RUNNER_INVENTORY_FILE="$INV" \
    GH_BIN="${STUB_BIN}/gh" \
    SYSTEMCTL_BIN="${STUB_BIN}/systemctl" \
    DF_BIN="${STUB_BIN}/df" \
    MONITOR_NOW="1795435200" \
    "$@" \
    bash "$MON_SCRIPT"
}

# ---- Test 1: All green ----
S1="${TMP}/s1"; mkdir -p "$S1"
MAIL1="${TMP}/mail1.log"; : > "$MAIL1"
REC1="${TMP}/rec1.log"; : > "$REC1"
rc=0
out="$(STUB_MAIL_LOG="$MAIL1" STUB_RECOVER_LOG="$REC1" run_mon "$S1" 2>&1)" || rc=$?
assert_eq "all-green exit 0" "$rc" "0"
assert_contains "all-green logs ALL_OK" "$out" "ALL_OK"
assert_eq "all-green sends 0 mails" "$(wc -l < "$MAIL1" | tr -d ' ')" "0"

# ---- Test 2: Stopped systemd runner -> FAIL alert + auto-recovery + dedup + RECOVERED ----
S2="${TMP}/s2"; mkdir -p "$S2"
MAIL2="${TMP}/mail2.log"; : > "$MAIL2"
REC2="${TMP}/rec2.log"; : > "$REC2"
rc=0
out="$(STUB_MAIL_LOG="$MAIL2" STUB_RECOVER_LOG="$REC2" STUB_UNIT_ACTIVE=inactive STUB_UNIT_SUB=dead \
  ALERT_TO="alexey@datatalks.club,orin@dtcdev.click,dev@dtcdev.click" \
  run_mon "$S2" 2>&1)" || rc=$?
assert_eq "stopped runner exits 1" "$rc" "1"
assert_eq "stopped runner sends 1 FAIL mail" "$(wc -l < "$MAIL2" | tr -d ' ')" "1"
assert_contains "mail routed only to dev@dtcdev.click" "$(cat "$MAIL2")" "TO=dev@dtcdev.click|SUBJECT=[gha-runner-monitor] FAIL (runner-systemd-hetzner)"
assert_contains "auto-recovery ran systemctl start" "$(cat "$REC2")" "STARTED actions.runner.Org-repo.hetzner-r1.service"

# Second run within ALERT_REPEAT_MIN -> deduped (still 1 mail)
rc=0
STUB_MAIL_LOG="$MAIL2" STUB_RECOVER_LOG="$REC2" STUB_UNIT_ACTIVE=inactive STUB_UNIT_SUB=dead \
  run_mon "$S2" >/dev/null 2>&1 || rc=$?
assert_eq "dedup run still exits 1" "$rc" "1"
assert_eq "dedup prevents second FAIL mail" "$(wc -l < "$MAIL2" | tr -d ' ')" "1"

# Recovery run -> sends RECOVERED notice (2 mails total)
rc=0
STUB_MAIL_LOG="$MAIL2" STUB_RECOVER_LOG="$REC2" STUB_UNIT_ACTIVE=active STUB_UNIT_SUB=running \
  run_mon "$S2" >/dev/null 2>&1 || rc=$?
assert_eq "recovered run exits 0" "$rc" "0"
assert_eq "recovery sends 1 RECOVERED mail" "$(wc -l < "$MAIL2" | tr -d ' ')" "2"
assert_contains "RECOVERED subject present" "$(tail -n1 "$MAIL2")" "SUBJECT=[gha-runner-monitor] RECOVERED (runner-systemd-hetzner)"

# ---- Test 3: Disk > 85% fails, == 85% passes ----
S3="${TMP}/s3"; mkdir -p "$S3"
MAIL3="${TMP}/mail3.log"; : > "$MAIL3"
REC3="${TMP}/rec3.log"; : > "$REC3"
rc=0
STUB_MAIL_LOG="$MAIL3" STUB_RECOVER_LOG="$REC3" STUB_DISK_PCT=85 run_mon "$S3" >/dev/null 2>&1 || rc=$?
assert_eq "disk 85% passes" "$rc" "0"
rc=0
STUB_MAIL_LOG="$MAIL3" STUB_RECOVER_LOG="$REC3" STUB_DISK_PCT=86 run_mon "$S3" >/dev/null 2>&1 || rc=$?
assert_eq "disk 86% fails" "$rc" "1"
assert_contains "disk 86% alerts" "$(cat "$MAIL3")" "FAIL (runner-disk-hetzner)"

# ---- Test 3b: disk hysteresis (no RECOVERED until <= 80%) ----
rc=0
: > "$MAIL3"
STUB_MAIL_LOG="$MAIL3" STUB_RECOVER_LOG="$REC3" STUB_DISK_PCT=83 run_mon "$S3" >/dev/null 2>&1 || rc=$?
assert_eq "disk 83% after FAIL holds (exit 0)" "$rc" "0"
assert_eq "disk 83% after FAIL sends nothing" "$(grep -c 'runner-disk-hetzner' "$MAIL3" || true)" "0"
assert_contains "disk 83% keeps FAIL state" "$(cat "$S3/runner-disk-hetzner.state")" "STATUS=FAIL"
STUB_MAIL_LOG="$MAIL3" STUB_RECOVER_LOG="$REC3" STUB_DISK_PCT=79 run_mon "$S3" >/dev/null 2>&1 || true
assert_contains "disk 79% recovers" "$(cat "$MAIL3")" "RECOVERED (runner-disk-hetzner)"

# ---- Test 3c: GitHub API cadence + ETag reuse ----
S3C="${TMP}/s3c"; mkdir -p "$S3C"
MAIL3C="${TMP}/mail3c.log"; : > "$MAIL3C"
out="$(STUB_MAIL_LOG="$MAIL3C" STUB_RECOVER_LOG="$REC3" GH_CHECK_INTERVAL_SEC=600 run_mon "$S3C" 2>&1 || true)"
assert_contains "first run checks GitHub" "$out" "OK check=runner-gh-api"
out="$(STUB_MAIL_LOG="$MAIL3C" STUB_RECOVER_LOG="$REC3" GH_CHECK_INTERVAL_SEC=600 run_mon "$S3C" 2>&1 || true)"
assert_contains "second run within interval skips GitHub" "$out" "SKIP check=runner-gh-api"
cat > "${TMP}/gh-etag" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${STUB_GH_ARGS_LOG}"
if [[ "$*" == *"If-None-Match"* ]]; then
  printf 'HTTP/2.0 304 Not Modified\nEtag: W/"x"\n\n'
  exit 1
fi
case "${@: -1}" in
  *"/actions/runners"*) printf 'HTTP/2.0 200 OK\nEtag: W/"x"\n\n{"runners":[{"name":"hetzner-r1","status":"online","busy":false}]}\n' ;;
  *) printf 'HTTP/2.0 200 OK\nEtag: W/"x"\n\n{"workflow_runs":[]}\n' ;;
esac
STUB
chmod +x "${TMP}/gh-etag"
S3E="${TMP}/s3e"; mkdir -p "$S3E"; : > "${TMP}/gh-args.log"
STUB_GH_ARGS_LOG="${TMP}/gh-args.log" STUB_MAIL_LOG="$MAIL3C" STUB_RECOVER_LOG="$REC3" run_mon "$S3E" GH_BIN="${TMP}/gh-etag" >/dev/null 2>&1 || true
out="$(STUB_GH_ARGS_LOG="${TMP}/gh-args.log" STUB_MAIL_LOG="$MAIL3C" STUB_RECOVER_LOG="$REC3" run_mon "$S3E" GH_BIN="${TMP}/gh-etag" 2>&1 || true)"
assert_contains "304 reuses cached runners body" "$out" "OK check=runner-github-status"
assert_eq "second run sent conditional requests" "$(grep -c 'If-None-Match: W/"x"' "${TMP}/gh-args.log")" "2"

# ---- Test 4: GitHub API offline runner + queue wait > 15 min ----
# MONITOR_NOW=1795435200 -> 2026-11-23T12:00:00Z; 20 min earlier is 2026-11-23T11:40:00Z
S4="${TMP}/s4"; mkdir -p "$S4"
MAIL4="${TMP}/mail4.log"; : > "$MAIL4"
REC4="${TMP}/rec4.log"; : > "$REC4"
rc=0
STUB_MAIL_LOG="$MAIL4" STUB_RECOVER_LOG="$REC4" \
  STUB_RUNNER_STATUS=offline \
  STUB_QUEUED_CREATED="2026-11-23T11:40:00Z" \
  run_mon "$S4" >/dev/null 2>&1 || rc=$?
assert_eq "offline+queued>15m fails" "$rc" "1"
assert_contains "offline runner alerted" "$(cat "$MAIL4")" "FAIL (runner-github-status)"
assert_contains "queue wait >15m alerted" "$(cat "$MAIL4")" "FAIL (runner-queue-wait)"

# ---- Test 4b: jobless queued run superseded by a newer completed run -> no alert ----
S4B="${TMP}/s4b"; mkdir -p "$S4B"
MAIL4B="${TMP}/mail4b.log"; : > "$MAIL4B"
rc=0
out="$(STUB_MAIL_LOG="$MAIL4B" STUB_RECOVER_LOG="$REC4" STUB_QUEUED_WF=77 STUB_JOBS_COUNT=0 \
  STUB_QUEUED_CREATED="2026-11-23T06:00:00Z" STUB_NEWER_CREATED="2026-11-23T08:00:00Z" \
  run_mon "$S4B" 2>&1)" || rc=$?
assert_eq "superseded jobless run exits 0" "$rc" "0"
assert_eq "superseded jobless run sends no mail" "$(wc -l < "$MAIL4B" | tr -d ' ')" "0"
assert_contains "superseded jobless run logged" "$out" "ignoring superseded jobless queued record: Org/repo: run #999"
assert_contains "superseded names newer run" "$out" "superseded by completed run #1001"
assert_contains "queue OK reports ignored count" "$out" "ignored 1 superseded jobless records"

# Previously alerting queue-wait state recovers once the stale record is classified
S4R="${TMP}/s4r"; mkdir -p "$S4R"
MAIL4R="${TMP}/mail4r.log"; : > "$MAIL4R"
STUB_MAIL_LOG="$MAIL4R" STUB_RECOVER_LOG="$REC4" STUB_QUEUED_CREATED="2026-11-23T06:00:00Z" run_mon "$S4R" >/dev/null 2>&1 || true
STUB_MAIL_LOG="$MAIL4R" STUB_RECOVER_LOG="$REC4" STUB_QUEUED_WF=77 STUB_QUEUED_CREATED="2026-11-23T06:00:00Z" \
  STUB_NEWER_CREATED="2026-11-23T08:00:00Z" run_mon "$S4R" >/dev/null 2>&1 || true
STUB_MAIL_LOG="$MAIL4R" STUB_RECOVER_LOG="$REC4" STUB_QUEUED_WF=77 STUB_QUEUED_CREATED="2026-11-23T06:00:00Z" \
  STUB_NEWER_CREATED="2026-11-23T08:00:00Z" run_mon "$S4R" >/dev/null 2>&1 || true
assert_eq "stale queue-wait: 1 FAIL + 1 RECOVERED, no repeats" "$(wc -l < "$MAIL4R" | tr -d ' ')" "2"
assert_contains "stale queue-wait recovers" "$(tail -n1 "$MAIL4R")" "RECOVERED (runner-queue-wait)"

# ---- Test 4c: jobless current-head run (no newer completed run) still alerts ----
S4C="${TMP}/s4c"; mkdir -p "$S4C"
MAIL4C="${TMP}/mail4c.log"; : > "$MAIL4C"
rc=0
STUB_MAIL_LOG="$MAIL4C" STUB_RECOVER_LOG="$REC4" STUB_QUEUED_WF=77 STUB_JOBS_COUNT=0 \
  STUB_QUEUED_CREATED="2026-11-23T11:40:00Z" STUB_NEWER_CREATED="2026-11-23T10:00:00Z" \
  run_mon "$S4C" >/dev/null 2>&1 || rc=$?
assert_eq "current-head jobless run fails" "$rc" "1"
assert_contains "current-head jobless run alerted" "$(cat "$MAIL4C")" "FAIL (runner-queue-wait)"

# ---- Test 4d: run with an actually queued job still alerts even if a newer run completed ----
S4D="${TMP}/s4d"; mkdir -p "$S4D"
MAIL4D="${TMP}/mail4d.log"; : > "$MAIL4D"
rc=0
STUB_MAIL_LOG="$MAIL4D" STUB_RECOVER_LOG="$REC4" STUB_QUEUED_WF=77 STUB_JOBS_COUNT=1 \
  STUB_QUEUED_CREATED="2026-11-23T06:00:00Z" STUB_NEWER_CREATED="2026-11-23T08:00:00Z" \
  run_mon "$S4D" >/dev/null 2>&1 || rc=$?
assert_eq "queued-job run fails" "$rc" "1"
assert_contains "queued-job run alerted" "$(cat "$MAIL4D")" "FAIL (runner-queue-wait)"

# ---- Test 4e: jobs lookup error keeps the run as a real alert ----
S4E="${TMP}/s4e"; mkdir -p "$S4E"
MAIL4E="${TMP}/mail4e.log"; : > "$MAIL4E"
rc=0
STUB_MAIL_LOG="$MAIL4E" STUB_RECOVER_LOG="$REC4" STUB_QUEUED_WF=77 STUB_JOBS_FAIL=1 \
  STUB_QUEUED_CREATED="2026-11-23T06:00:00Z" STUB_NEWER_CREATED="2026-11-23T08:00:00Z" \
  run_mon "$S4E" >/dev/null 2>&1 || rc=$?
assert_eq "jobs lookup error fails" "$rc" "1"
assert_contains "jobs lookup error alerts queue wait" "$(cat "$MAIL4E")" "FAIL (runner-queue-wait)"

# ---- Test 5: GitHub API error fails loudly ----
S5="${TMP}/s5"; mkdir -p "$S5"
MAIL5="${TMP}/mail5.log"; : > "$MAIL5"
REC5="${TMP}/rec5.log"; : > "$REC5"
rc=0
STUB_MAIL_LOG="$MAIL5" STUB_RECOVER_LOG="$REC5" STUB_GH_FAIL=1 run_mon "$S5" >/dev/null 2>&1 || rc=$?
assert_eq "gh API failure exits 1" "$rc" "1"
assert_contains "gh API failure alerts loudly" "$(cat "$MAIL5")" "FAIL (runner-gh-api)"

# ---- Test 5b: contabo-ci ci-runner@ template instances (intake 96fdca46) ----
# Loaded instances come from list-units; a stopped+GC'd but enabled slot is
# found via its .wants/ link and must FAIL + auto-start, never be skipped.
cat > "${STUB_BIN}/systemctl-ci" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  list-unit-files)
    [[ "$*" == *"ci-runner@"* ]] && echo "ci-runner@.service indirect enabled"
    ;;
  list-units)
    if [[ "$*" == *"ci-runner@"* ]]; then
      echo "ci-runner@hub-1.service loaded active running ci-runner@hub-1.service"
      echo "ci-runner@lms-1.service loaded active running ci-runner@lms-1.service"
    fi
    ;;
  show)
    [[ -z "${STUB_SHOW_LOG:-}" ]] || printf '%s\n' "$*" >> "$STUB_SHOW_LOG"
    shift 3  # show, -p, and the property list
    [[ "$1" != -- ]] || shift
    for unit in "$@"; do
      printf 'Id=%s\n' "$unit"
      if [[ "$unit" == "${STUB_DEAD_UNIT:-none}" ]]; then
        printf 'ActiveState=inactive\nSubState=dead\nUnitFileState=enabled\n\n'
      else
        printf 'ActiveState=active\nSubState=running\nUnitFileState=enabled\n\n'
      fi
    done
    exit "${STUB_SHOW_RC:-0}"
    ;;
  start) echo "STARTED $2" >> "${STUB_RECOVER_LOG}" ;;
esac
STUB
chmod +x "${STUB_BIN}/systemctl-ci"
SDIR="${TMP}/systemd"; mkdir -p "${SDIR}/multi-user.target.wants"
for slot in hub-1 lms-1 dk-1; do : > "${SDIR}/multi-user.target.wants/ci-runner@${slot}.service"; done
S5B="${TMP}/s5b"; mkdir -p "$S5B"
MAIL5B="${TMP}/mail5b.log"; : > "$MAIL5B"
REC5B="${TMP}/rec5b.log"; : > "$REC5B"
SHOW5B="${TMP}/show5b.log"; : > "$SHOW5B"
rc=0
out="$(STUB_MAIL_LOG="$MAIL5B" STUB_RECOVER_LOG="$REC5B" STUB_SHOW_LOG="$SHOW5B" STUB_DEAD_UNIT=ci-runner@dk-1.service \
  run_mon "$S5B" SYSTEMCTL_BIN="${STUB_BIN}/systemctl-ci" RUNNER_SYSTEMD_DIR="$SDIR" 2>&1)" || rc=$?
assert_eq "dead ci-runner slot exits 1" "$rc" "1"
assert_eq "all three runner slots probed with one systemctl show" "$(wc -l < "$SHOW5B" | tr -d ' ')" "1"
assert_contains "dead ci-runner slot found via .wants" "$out" "1/3 runner units unhealthy on hetzner"
assert_contains "dead ci-runner slot alert names unit" "$(cat "$MAIL5B")" "ci-runner@dk-1.service (active=inactive"
assert_contains "dead ci-runner slot auto-started" "$(cat "$REC5B")" "STARTED ci-runner@dk-1.service"
assert_eq "template unit itself is not counted" "$(grep -c 'ci-runner@\.service' "$MAIL5B" || true)" "0"
rc=0
out="$(STUB_MAIL_LOG="$MAIL5B" STUB_RECOVER_LOG="$REC5B" \
  run_mon "$S5B" SYSTEMCTL_BIN="${STUB_BIN}/systemctl-ci" RUNNER_SYSTEMD_DIR="$SDIR" 2>&1)" || rc=$?
assert_eq "all ci-runner slots green exits 0" "$rc" "0"
assert_contains "all 3 ci-runner slots counted" "$out" "all 3 runner services active/running on hetzner"

rc=0
out="$(STUB_MAIL_LOG="$MAIL5B" STUB_RECOVER_LOG="$REC5B" STUB_SHOW_RC=1 \
  run_mon "$S5B" SYSTEMCTL_BIN="${STUB_BIN}/systemctl-ci" RUNNER_SYSTEMD_DIR="$SDIR" 2>&1)" || rc=$?
assert_eq "failed batch exits 1 even when it printed unit properties" "$rc" "1"
assert_contains "failed batch alerts for the host probe" "$out" "FAIL check=runner-host-hetzner"

# ---- Test 5c: per-host SSH targets (contabo-ci moved; contabo-obs = old box) ----
cat > "${STUB_BIN}/ssh-rec" <<'STUB'
#!/usr/bin/env bash
# Record the SSH target (the arg before the remote command), run it locally.
args=("$@"); n=${#args[@]}
echo "${args[$((n-2))]}" >> "${STUB_SSH_LOG}"
bash -c "${args[$((n-1))]}" </dev/null
STUB
chmod +x "${STUB_BIN}/ssh-rec"
S5C="${TMP}/s5c"; mkdir -p "$S5C"
SSHLOG="${TMP}/ssh5c.log"; : > "$SSHLOG"
rc=0
STUB_SSH_LOG="$SSHLOG" STUB_MAIL_LOG="${TMP}/mail5c.log" STUB_RECOVER_LOG="${TMP}/rec5c.log" \
  run_mon "$S5C" RUNNER_HOSTS="contabo-ci contabo-obs" SSH_BIN="${STUB_BIN}/ssh-rec" \
  SYSTEMCTL_BIN="${STUB_BIN}/systemctl-ci" RUNNER_SYSTEMD_DIR="$SDIR" >/dev/null 2>&1 || rc=$?
assert_eq "multi-host run exits 0" "$rc" "0"
assert_contains "contabo-ci uses its own SSH alias" "$(cat "$SSHLOG")" "contabo-ci"
assert_contains "contabo-obs uses the old CI box address" "$(cat "$SSHLOG")" "alexey@62.171.137.73"
: > "$SSHLOG"
STUB_SSH_LOG="$SSHLOG" STUB_MAIL_LOG="${TMP}/mail5c.log" STUB_RECOVER_LOG="${TMP}/rec5c.log" \
  run_mon "$S5C" RUNNER_HOSTS="contabo-ci" RUNNER_CONTABO_HOST="legacy@10.0.0.9" SSH_BIN="${STUB_BIN}/ssh-rec" \
  SYSTEMCTL_BIN="${STUB_BIN}/systemctl-ci" RUNNER_SYSTEMD_DIR="$SDIR" >/dev/null 2>&1 || true
assert_eq "legacy RUNNER_CONTABO_HOST still overrides contabo-ci" "$(sort -u "$SSHLOG")" "legacy@10.0.0.9"

# ---- Test 5d: ssh rc=255 (sshd MaxStartups drop) is retried with backoff ----
cat > "${STUB_BIN}/ssh-flaky" <<'STUB'
#!/usr/bin/env bash
# Exit 255 for the first STUB_FLAKY_FAILS calls, then run the command locally.
args=("$@"); n=${#args[@]}
c=$(cat "${STUB_FLAKY_COUNT}" 2>/dev/null || echo 0)
echo $((c + 1)) > "${STUB_FLAKY_COUNT}"
if [[ "$c" -lt "${STUB_FLAKY_FAILS}" ]]; then
  echo "Connection closed by 62.171.137.73 port 22" >&2
  exit 255
fi
bash -c "${args[$((n-1))]}" </dev/null
STUB
chmod +x "${STUB_BIN}/ssh-flaky"
S5D="${TMP}/s5d"; mkdir -p "$S5D"
echo 0 > "${TMP}/flaky5d.count"
rc=0
STUB_FLAKY_COUNT="${TMP}/flaky5d.count" STUB_FLAKY_FAILS=2 STUB_MAIL_LOG="${TMP}/mail5d.log"   STUB_RECOVER_LOG="${TMP}/rec5d.log"   run_mon "$S5D" RUNNER_HOSTS="contabo-obs" SSH_BIN="${STUB_BIN}/ssh-flaky" SSH_RETRY_BASE_SEC=0   SYSTEMCTL_BIN="${STUB_BIN}/systemctl-ci" RUNNER_SYSTEMD_DIR="$SDIR" >/dev/null 2>&1 || rc=$?
assert_eq "transient ssh 255 is retried: no FAIL, exit 0" "$rc" "0"
assert_eq "no reachability alert mailed" "$(touch "${TMP}/mail5d.log"; grep -c "runner-host-contabo-obs" "${TMP}/mail5d.log" || true)" "0"
echo 0 > "${TMP}/flaky5d.count"
rc=0
STUB_FLAKY_COUNT="${TMP}/flaky5d.count" STUB_FLAKY_FAILS=99 STUB_MAIL_LOG="${TMP}/mail5d2.log"   STUB_RECOVER_LOG="${TMP}/rec5d.log"   run_mon "${TMP}/s5d2" RUNNER_HOSTS="contabo-obs" SSH_BIN="${STUB_BIN}/ssh-flaky" SSH_RETRY_BASE_SEC=0 SSH_ATTEMPTS=3   SYSTEMCTL_BIN="${STUB_BIN}/systemctl-ci" RUNNER_SYSTEMD_DIR="$SDIR" >/dev/null 2>&1 || rc=$?
assert_eq "persistent ssh 255 still fails" "$([[ $rc -ne 0 ]] && echo yes || echo no)" "yes"
assert_eq "persistent failure stops after SSH_ATTEMPTS tries" "$(head -c 1 "${TMP}/flaky5d.count")" "3"

# ---- Test 6: Cleanup script cleans idle stale files, skips busy runner ----
RBASE="${TMP}/runners"
mkdir -p "${RBASE}/idle-1/_work/_temp" "${RBASE}/idle-1/_diag" "${RBASE}/busy-1/_work/_temp"
touch -d "10 days ago" "${RBASE}/idle-1/_work/_temp/stale.tmp"
touch -d "10 days ago" "${RBASE}/idle-1/_diag/old.log"
touch -d "10 days ago" "${RBASE}/busy-1/_work/_temp/active.tmp"

# Dry run preserves everything
RUNNER_BASE_DIR="$RBASE" SKIP_SYSTEMD_HARDEN=1 DISK_USED_PCT_OVERRIDE=50 BUSY_RUNNERS_OVERRIDE="busy-1" \
  bash "$CLEANUP_SCRIPT" --dry-run >/dev/null
assert_eq "dry-run keeps idle stale tmp" "$(test -f "${RBASE}/idle-1/_work/_temp/stale.tmp" && echo yes || echo no)" "yes"

# Real run cleans idle, preserves busy
RUNNER_BASE_DIR="$RBASE" SKIP_SYSTEMD_HARDEN=1 DISK_USED_PCT_OVERRIDE=50 BUSY_RUNNERS_OVERRIDE="busy-1" \
  bash "$CLEANUP_SCRIPT" >/dev/null
assert_eq "cleanup removes idle stale tmp" "$(test -f "${RBASE}/idle-1/_work/_temp/stale.tmp" && echo yes || echo no)" "no"
assert_eq "cleanup removes old _diag log" "$(test -f "${RBASE}/idle-1/_diag/old.log" && echo yes || echo no)" "no"
assert_eq "cleanup preserves busy runner _work/_temp" "$(test -f "${RBASE}/busy-1/_work/_temp/active.tmp" && echo yes || echo no)" "yes"

# ---- rootless docker prune + prejob guard ----
DSTUB="${TMP}/dbin"; mkdir -p "$DSTUB"
cat > "${DSTUB}/docker" <<'STUB'
#!/usr/bin/env bash
echo "DOCKER_HOST=${DOCKER_HOST} $*" >> "${STUB_DOCKER_LOG}"
if [[ "$1" == "images" ]]; then
  echo "sha256:old1|ghcr.io/datatalksclub/website:old|2020-01-01 10:00:00 +0000 UTC"
  echo "sha256:new1|ghcr.io/datatalksclub/website:new|$(date -u '+%Y-%m-%d %H:%M:%S') +0000 UTC"
  echo "sha256:py1|python:3.12|2020-01-01 10:00:00 +0000 UTC"
fi
exit 0
STUB
cat > "${DSTUB}/runuser" <<'STUB'
#!/usr/bin/env bash
# runuser -u USER -- cmd...
shift 3
exec "$@"
STUB
chmod +x "${DSTUB}/docker" "${DSTUB}/runuser"
DLOG="${TMP}/docker.log"; : > "$DLOG"
ME="$(id -un)"
PATH="${DSTUB}:$PATH" STUB_DOCKER_LOG="$DLOG" RUNNER_BASE_DIR="$RBASE" SKIP_SYSTEMD_HARDEN=1 DISK_USED_PCT_OVERRIDE=50 \
  ROOTLESS_DOCKER_USERS="$ME" ROOTLESS_SOCKET_OVERRIDE=1 RUNUSER_BIN="${DSTUB}/runuser" BUSY_RUNNERS_OVERRIDE="busy-1" \
  bash "$CLEANUP_SCRIPT" >/dev/null 2>&1
dl="$(cat "$DLOG")"
assert_contains "cleanup prunes rootless builder cache with age floor" "$dl" "unix:///run/user/$(id -u)/docker.sock builder prune -af --filter until=2h"
assert_contains "cleanup removes old own image tag" "$dl" "rmi ghcr.io/datatalksclub/website:old"
assert_eq "cleanup keeps fresh own image tag" "$(grep -c 'rmi ghcr.io/datatalksclub/website:new' "$DLOG" || true)" "0"
assert_eq "cleanup keeps third-party image below prune pct" "$(grep -c 'rmi python' "$DLOG" || true)" "0"
: > "$DLOG"
PATH="${DSTUB}:$PATH" STUB_DOCKER_LOG="$DLOG" DISK_AVAIL_KB_OVERRIDE=$((40 * 1048576)) ROOTLESS_SOCKET_OVERRIDE=1 \
  PREJOB_LOCK="${TMP}/pj.lock" bash "$CLEANUP_SCRIPT" --prejob >/dev/null 2>&1; rc=$?
assert_eq "prejob guard exits 0 with room" "$rc" "0"
assert_eq "prejob guard does nothing with room" "$(wc -l < "$DLOG" | tr -d ' ')" "0"
PATH="${DSTUB}:$PATH" STUB_DOCKER_LOG="$DLOG" DISK_AVAIL_KB_OVERRIDE=$((5 * 1048576)) DISK_USED_PCT_OVERRIDE=93 ROOTLESS_SOCKET_OVERRIDE=1 \
  PREJOB_LOCK="${TMP}/pj.lock" bash "$CLEANUP_SCRIPT" --prejob >/dev/null 2>&1; rc=$?
assert_eq "prejob guard exits 0 when low" "$rc" "0"
assert_contains "prejob guard prunes when low" "$(cat "$DLOG")" "builder prune -af --filter until=2h"

echo "SUMMARY: PASS=${PASS} FAIL=${FAIL}"
[[ "$FAIL" -eq 0 ]]
