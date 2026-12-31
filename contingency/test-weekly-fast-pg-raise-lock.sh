#!/usr/bin/env bash
# Regression test: weekly-fast-pg-raise single lock owner (fix 2026-10-27).
#
# Background: cron used to wrap the script in `/usr/bin/flock -n` on the
# SAME file the script itself locks (`flock -n 9`). The inner lock always
# failed, so every cron run logged "another weekly raise is running" and
# exited 0 without doing anything (silent no-op since 2026-10-22).
#
# What this tests (all with mocked ssh/scp/docker + stubbed raise/push):
#   0. Mechanism: nested `flock -n` on the same file always fails (root cause).
#   1. Running the exact command from weekly-fast-pg-raise.cron actually
#      executes the raise (stub marker) and finishes with `done result=pass`.
#   2. A genuinely concurrent second run is skipped: distinct SKIP log line,
#      no raise execution, non-zero exit (75) — never mistaken for success.
#   3. Static: repo cron has no outer flock (script is the single lock owner).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRON_FILE="$REPO_ROOT/contingency/weekly-fast-pg-raise.cron"
SCRIPT="$REPO_ROOT/contingency/weekly-fast-pg-raise.sh"

pass=0; fail=0
ok()   { pass=$((pass+1)); printf 'ok %s\n' "$*"; }
bad()  { fail=$((fail+1)); printf 'FAIL %s\n' "$*"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/weekly-raise-lock-test.XXXXXX")"
HOLDER_PID=""
cleanup() { kill "$HOLDER_PID" 2>/dev/null || true; rm -rf "$T"; }
trap cleanup EXIT

FAKEHOME="$T/home"; mkdir -p "$FAKEHOME"
SHIM="$T/bin"; mkdir -p "$SHIM"

# --- shims ---
cat >"$SHIM/ssh" <<'EOF'
#!/usr/bin/env bash
# Fake Contabo ssh: only emulates what weekly-fast-pg-raise.sh needs.
if [[ "$*" == *"docker ps"* ]]; then
  printf 'fake-pg-shared\nfake-pg-relay\n'
  exit 0
fi
if [[ "$*" == *"fake-pg-shared"* && "$*" == *"-d 'dataqna'"* ]]; then
  sql=$(cat)
  case "$sql" in
    *'FROM "dataqna"."items";'|*'FROM "dataqna"."writer";') echo 42 ;;
  esac
  exit 0
fi
# live read-only counts are "unavailable" in the fixture (empty output, rc 0):
# the drill warns but still passes — tested explicitly below.
exit 0
EOF
cat >"$SHIM/docker" <<'EOF'
#!/usr/bin/env bash
# Fake docker: pull/teardown succeed; `ps` reports nothing (sizes skipped);
# `exec ... psql` returns plausible census values so the full post-restore
# sanity path runs; anything else succeeds silently.
if [[ "${1:-}" == "pull" ]]; then exit 0; fi
if [[ "${1:-}" == "ps" ]]; then exit 1; fi
if [[ "${1:-}" == "exec" ]]; then
  if [[ "$*" == *"pg_tables"* ]]; then echo 5; exit 0; fi
  if [[ "$*" == *"pg_database_size"* ]]; then echo 12345; exit 0; fi
  if [[ "$*" == *"count("* ]]; then echo 42; exit 0; fi
  exit 0
fi
exit 0
EOF
chmod +x "$SHIM"/ssh "$SHIM"/docker

# --- fake Storagebox mirror: one fresh dump per active DB + stale dropped cmp ---
MIRROR="$T/mirror"
STAMP_FIX="$(TZ=Europe/Berlin date '+%Y%m%dT%H%M%z')"
stage_dump() { # $1 = stack, $2 = db, $3 = optional stamp
  local d="$MIRROR/$1/$2" stamp="${3:-$STAMP_FIX}"
  mkdir -p "$d"
  printf 'fake-dump %s %s\n' "$1" "$2" | gzip -c >"$d/$2-$1-${stamp}.dump.gz"
}
stage_dump pg-shared cmp "20261214T0230+0100"
stage_dump pg-shared aisl
# website: the live DB is pg-website on contabo-c (HHMMSS stamp, date subdirs).
# A fresh dump of the copy left in pg-shared must NOT satisfy the drill.
stage_dump pg-shared website; stage_dump pg-shared biz_metrics
stage_dump pg-shared dataqna; stage_dump pg-shared boulder_plan; stage_dump pg-shared solo_ai_berlin; stage_dump pg-shared opsworkbox
mkdir -p "$MIRROR/pg-website/website/2026/12/24"
WEBSITE_FIX="website-pg-website-$(TZ=Europe/Berlin date '+%Y%m%dT%H%M%S%z').dump.gz"
printf 'fake-dump pg-website website\n' | gzip -c >"$MIRROR/pg-website/website/2026/12/24/$WEBSITE_FIX"
stage_dump pg-relay relay; stage_dump pg-relay relay_dev
stage_dump pg-umami umami

RAISE_STUB="$T/raise-stub.sh"
cat >"$RAISE_STUB" <<'EOF'
#!/usr/bin/env bash
[[ ${PORT-unset} == '' ]] || { echo "STUB: weekly drill must not publish a port" >&2; exit 2; }
ls "$DUMPS_DIR"/*.dump >/dev/null || { echo "STUB: dumps missing" >&2; exit 2; }
printf 'raise-stub ran container=%s dumps=%s\n' "$CONTAINER" "$DUMPS_DIR" >"$STUB_DIR/raise-stub-ran"
echo "STUB RAISE ok"
EOF
PUSH_STUB="$T/push-stub.sh"
cat >"$PUSH_STUB" <<'EOF'
#!/usr/bin/env bash
printf 'RESULT=%s RTO=%s\n' "${RESULT:-?}" "${RTO_SECONDS:-?}" >"$STUB_DIR/push-stub-ran"
echo "STUB PUSH ok"
EOF
chmod +x "$RAISE_STUB" "$PUSH_STUB"

# --- extract installed cron command line ---
CRON_LINE="$(grep -v -e '^#' -e '^[[:space:]]*$' "$CRON_FILE" | grep -v '^SHELL=' | grep -v '^PATH=' | grep -v '^CRON_TZ=' | tail -n 1)"
CMD="$(echo "$CRON_LINE" | awk '{for(i=7;i<=NF;i++) printf "%s ", $i; print ""}')"
LOGFILE="$(echo "$CMD" | sed -n 's/.*>> *\([^ ]*\).*/\1/p')"
RUN="$(echo "$CMD" | sed 's/ *>>.*//; s/ *2>&1.*//')"

# --- test 3 (static): single lock owner (only non-comment lines count) ---
if grep -v '^#' "$CRON_FILE" | grep -q 'flock'; then
  bad "repo cron still contains flock (double-lock risk)"
else
  ok "repo cron has no outer flock (script is single lock owner)"
fi
if [[ "$LOGFILE" == "/home/alexey/.local/state/dr-fast-pg-raise/weekly.log" ]]; then
  ok "cron still appends to canonical weekly.log"
else
  bad "unexpected cron log target: $LOGFILE"
fi
if [[ "$CMD" == "mkdir -p /home/alexey/.local/state/dr-fast-pg-raise && "* ]]; then
  ok "cron creates its log dir before redirecting (missing dir = silent no-run)"
else
  bad "cron does not mkdir -p its log dir"
fi
if [[ "$RUN" == *"weekly-fast-pg-raise.sh"* ]]; then
  ok "cron invokes weekly-fast-pg-raise.sh: $RUN"
else
  bad "cannot find script invocation in cron line: $CRON_LINE"
fi
if [[ "$CRON_LINE" == *"30 5 * * 0"* ]]; then
  ok "cron runs Sundays 05:30 (after the 04:30 Storagebox mirror)"
else
  bad "unexpected cron schedule: $CRON_LINE"
fi
# The cron line points at the stable installed copy (install-weekly-fast-pg-raise.sh,
# 68147e6c); for the test we run the identical command with the script path
# swapped to this checkout.
RUN_UNDER_TEST="${RUN//\/usr\/local\/lib\/dr-fast-pg-raise\/contingency\/weekly-fast-pg-raise.sh/$SCRIPT}"
if [[ "$RUN_UNDER_TEST" != "$RUN" ]]; then
  ok "test swaps production script path for checkout under test"
else
  bad "could not map cron script path to checkout under test"
fi
ACQ="$(grep -c 'flock -n 9' "$SCRIPT" || true)"
[[ "$ACQ" == "1" ]] && ok "script acquires the lock exactly once" || bad "script lock acquisitions: $ACQ"
grep -q 'exit 75' "$SCRIPT" && ok "contended path exits non-zero (75)" || bad "no non-zero contended exit"

# --- test 0: root-cause mechanism ---
MECH_LOCK="$T/mech.lock"
if /usr/bin/flock -n "$MECH_LOCK" bash -c 'exec 9>"'"$MECH_LOCK"'"; flock -n 9'; then
  bad "nested flock on same file unexpectedly succeeded"
else
  ok "nested flock -n on same file always fails (root cause reproduced)"
fi

run_cron_cmd() { # $1 = output file; rest of RUN via bash -c
  local out="$1"
  # The installed cron uses Alexey's absolute home path. Redirect that path
  # into this test's temporary home so the fixture works on hosted runners.
  local runtime_cmd
  runtime_cmd="$(printf '%s' "$RUN_UNDER_TEST" | sed "s|/home/alexey/.local/state/dr-fast-pg-raise|$FAKEHOME/.local/state/dr-fast-pg-raise|g")"
  env -i PATH="$SHIM:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    HOME="$FAKEHOME" LOCK="$T/weekly.lock" STUB_DIR="$T" MIRROR_ROOT="$MIRROR" \
    RAISE_SH="$RAISE_STUB" PUSH_SH="$PUSH_STUB" DATAMAILER_BIN=/bin/true \
    bash -c "$runtime_cmd" >"$out" 2>&1
}

# --- test 1: cron command actually executes the raise ---
rm -f "$T/raise-stub-ran" 2>/dev/null || true
set +e
run_cron_cmd "$T/run1.log"
RC1=$?
set -e
[[ "$RC1" == "0" ]] && ok "uncontended cron run exits 0" || bad "uncontended exit=$RC1 (log: $(tail -3 "$T/run1.log" | tr '\n' '|'))"
[[ -f "$T/raise-stub-ran" ]] && ok "raise executed via cron command ($(cat "$T/raise-stub-ran"))" || bad "raise stub never ran"
grep -q 'RESULT=pass' "$T/push-stub-ran" 2>/dev/null && ok "metrics push called with RESULT=pass" || bad "push stub missing/not pass"
grep -q 'done result=pass' "$T/run1.log" && ok "log ends with done result=pass" || bad "no success line in run log"
grep -q 'SKIP' "$T/run1.log" && bad "uncontended run logged SKIP" || ok "no SKIP in successful run"
for _db in aisl website biz_metrics dataqna boulder_plan solo_ai_berlin opsworkbox relay relay_dev umami; do
  grep -q "DB ${_db}:" "$T/run1.log" && ok "drill reported on ${_db}" || bad "no drill line for ${_db}"
done
grep -q "DB cmp:" "$T/run1.log" && bad "drill unexpectedly checked dropped cmp DB" || ok "dropped cmp DB is ignored despite stale mirror artifact"
[[ -f "$FAKEHOME/tmp/pg-fast-raise-weekly/drill-report.txt" ]] && ok "drill report written" || bad "drill report missing"
compgen -G "$FAKEHOME/tmp/pg-fast-raise-weekly/dumps/*.dump" >/dev/null && bad "staged .dump files leaked after TEARDOWN=1" || ok "staged .dump files cleaned up on teardown"
grep -q "DB website: backup age=0h file=${WEBSITE_FIX} " "$T/run1.log" && ok "website is restored from the pg-website dump (HHMMSS stamp parsed)" || bad "website not taken from pg-website: $(grep 'DB website' "$T/run1.log" | head -2)"
grep -q 'live=unavailable' "$T/run1.log" && ok "unavailable live counts degrade to warnings, not failure" || bad "expected unavailable-live-count warnings"
grep -q 'DB dataqna: backup age=0h file=dataqna-pg-shared-' "$T/run1.log" \
  && ok "DataQnA uses the pg-shared mirror" || bad "DataQnA mirror path was not selected"
for _table in items writer; do
  grep -Fq "census dataqna.dataqna.${_table} restored=42 live=42" "$T/run1.log" \
    && ok "qualified DataQnA ${_table} has a live count" || bad "DataQnA ${_table} live count missing"
done

# --- test 1b: DROP_AFTER_CENSUS=1 pre-drop census handoff ---
CENSUS_STUB="$T/raise-census-stub.sh"
cat >"$CENSUS_STUB" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${DROP_AFTER_CENSUS:-0}" == "1" ]] || { echo "expected DROP_AFTER_CENSUS=1" >&2; exit 2; }
: >"$LOGDIR/per-db-sizes.txt"
: >"$LOGDIR/per-db-tables.txt"
: >"$LOGDIR/per-db-counts.env"
for db in $DBS; do
  echo "$db 98765" >>"$LOGDIR/per-db-sizes.txt"
  echo "$db 7" >>"$LOGDIR/per-db-tables.txt"
done
while IFS= read -r line; do
  [[ -n "$line" ]] || continue
  db="${line%%:*}"; tables="${line#*:}"
  for tbl in $tables; do
    echo "$db.$tbl=123" >>"$LOGDIR/per-db-counts.env"
  done
done <<<"${KEY_TABLES_SPEC:-}"
echo 'dataqna.dataqnaXitems=900' >>"$LOGDIR/per-db-counts.env"
EOF
chmod +x "$CENSUS_STUB"
printf 'dataqna.dataqna.items=130\ndataqna.dataqnaXitems=900\n' >>"$FAKEHOME/.local/state/dr-fast-pg-raise/rowcounts.env"
env -i PATH="$SHIM:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
  HOME="$FAKEHOME" LOCK="$T/weekly.lock" STUB_DIR="$T" MIRROR_ROOT="$MIRROR" \
  RAISE_SH="$CENSUS_STUB" PUSH_SH="$PUSH_STUB" DATAMAILER_BIN=/bin/true \
  bash -c "$(printf '%s' "$RUN_UNDER_TEST" | sed "s|/home/alexey/.local/state/dr-fast-pg-raise|$FAKEHOME/.local/state/dr-fast-pg-raise|g")" >"$T/run1b.log" 2>&1
grep -q 'DB relay: user tables=7 size=98765B' "$T/run1b.log" \
  && ok "pre-drop census sizes and user table counts consumed" \
  || bad "pre-drop census sizes/tables not consumed (log: $(tail -10 "$T/run1b.log" | tr '\n' '|'))"
grep -q 'census relay.email_events restored=123' "$T/run1b.log" \
  && ok "pre-drop census row counts consumed" \
  || bad "pre-drop census row counts not consumed"
grep -Fq 'census dataqna.dataqna.items restored=123 live=42 prev=130' "$T/run1b.log" \
  && ok "qualified keys are literal in current and previous count files" \
  || bad "qualified count lookup matched a different key"

# --- test 2: genuinely concurrent second run is skipped ---
rm -f "$T/raise-stub-ran" "$T/push-stub-ran"
# Hold the same $LOCK the script uses.
/usr/bin/flock -n "$T/weekly.lock" sleep 60 &
HOLDER_PID=$!
sleep 0.5
set +e
run_cron_cmd "$T/run2.log"
RC2=$?
set -e
[[ "$RC2" != "0" ]] && ok "contended run exits non-zero ($RC2), not success" || bad "contended run exited 0 (looks like success)"
[[ ! -f "$T/raise-stub-ran" ]] && ok "contended run did not execute the raise" || bad "raise ran despite contention"
grep -q 'SKIP: another weekly raise is running (lock contended' "$T/run2.log" \
  && ok "contended run left SKIP log line" \
  || bad "no SKIP line (got: $(cat "$T/run2.log" | tr '\n' '|'))"
grep -q 'done result=' "$T/run2.log" && bad "contended run logged a result line" || ok "no success-like result line on skip"
kill "$HOLDER_PID" 2>/dev/null || true; HOLDER_PID=""
wait 2>/dev/null || true

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == "0" ]]
