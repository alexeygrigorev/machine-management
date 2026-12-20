#!/usr/bin/env bash
# Offline integration test for the direct 503 digest and metrics-gap page.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/monitors/contabo-503-digest.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/mail"
cat > "$TMP/bin/ssh" <<'STUB'
#!/usr/bin/env bash
# Validate the remote payload structure (2026-12-12: the API=/curl glue bug):
# the API assignment and the curl command must arrive on separate lines,
# otherwise the remote `bash -s` (set -u) fails before querying.
input="$(cat)"
printf '%s' "$input" > "$TEST_MAIL_DIR/stdin-last.txt"
printf '%s\n' "$*" >> "$TEST_MAIL_DIR/ssh-args.txt"
if [[ -n "${TEST_SSH_DROP_COUNT_FILE:-}" && -f "$TEST_SSH_DROP_COUNT_FILE" ]]; then
  rem="$(cat "$TEST_SSH_DROP_COUNT_FILE")"
  if (( rem > 0 )); then
    printf '%s\n' "$((rem - 1))" > "$TEST_SSH_DROP_COUNT_FILE"
    echo "Connection closed by 62.171.137.73 port 22" >&2
    exit 255
  fi
fi
if ! grep -q '^API=' <<<"$input" || ! grep -q '^curl ' <<<"$input"; then
  echo "stub ssh: malformed remote payload (API=/curl must be separate lines)" >&2
  exit 99
fi
if grep -q 'traefik_router_requests_total' <<<"$input"; then
  cat "$TEST_RANGE_JSON"
else
  cat "$TEST_UP_JSON"
fi
STUB
cat > "$TMP/bin/msmtp" <<'STUB'
#!/usr/bin/env bash
message="$(cat)"
printf '%s\n---\n' "$message" >> "$TEST_MAIL_DIR/messages.txt"
printf '%s\n' "$*" >> "$TEST_MAIL_DIR/args.txt"
STUB
chmod +x "$TMP/bin/ssh" "$TMP/bin/msmtp"

cat > "$TMP/up.json" <<'JSON'
{"status":"success","data":{"resultType":"vector","result":[
  {"metric":{"host":"contabo-b"},"value":[1700000000,"1"]},
  {"metric":{"host":"contabo-ci-2"},"value":[1700000000,"1"]}
]}}
JSON
cat > "$TMP/range.json" <<'JSON'
{"status":"success","data":{"resultType":"matrix","result":[
  {"metric":{"host":"contabo-b","router":"relay@docker"},"values":[[1700000000,"3"]]}
]}}
JSON
export TEST_UP_JSON="$TMP/up.json" TEST_RANGE_JSON="$TMP/range.json" TEST_MAIL_DIR="$TMP/mail"

OUT="$(CONTABO_DEADMAN_ENV_FILE=/nonexistent STATE_DIR="$TMP/state" LOCK_FILE="$TMP/state.lock" \
  PATH="$TMP/bin:/usr/bin:/bin" bash "$SCRIPT" --dry-run)"
[[ "$OUT" == *"relay@docker"* && "$OUT" == *"60s"* ]]
[[ ! -e "$TMP/mail/messages.txt" ]]
grep -q -- ' contabo-obs bash -s$' "$TMP/mail/ssh-args.txt"

CONTABO_DEADMAN_ENV_FILE=/nonexistent STATE_DIR="$TMP/state" LOCK_FILE="$TMP/state.lock" \
  PATH="$TMP/bin:/usr/bin:/bin" bash "$SCRIPT" --send >/dev/null
[[ "$(grep -c '^Subject: \[contabo-deadman\] daily short 503 digest$' "$TMP/mail/messages.txt")" == 1 ]]
grep -q '^To: dev@dtcdev.click$' "$TMP/mail/messages.txt"
grep -q -- '-a alerts -f alerts@dtcdev.click -- dev@dtcdev.click' "$TMP/mail/args.txt"

cat > "$TMP/up-gap.json" <<'JSON'
{"status":"success","data":{"resultType":"vector","result":[
  {"metric":{"host":"contabo-b"},"value":[1700000000,"1"]}
]}}
JSON
export TEST_UP_JSON="$TMP/up-gap.json"
set +e
OUT="$(CONTABO_DEADMAN_ENV_FILE=/nonexistent STATE_DIR="$TMP/state" LOCK_FILE="$TMP/state.lock" \
  PATH="$TMP/bin:/usr/bin:/bin" bash "$SCRIPT" --send 2>&1)"
RC=$?
set -e
[[ "$RC" -ne 0 && "$OUT" == *"monitoring gap sent through direct mail"* ]]
[[ "$(grep -c '^Subject: \[contabo-deadman\] \[monitoring-gap\] F4 metrics monitoring gap$' "$TMP/mail/messages.txt")" == 1 ]]

# A successful scrape-target query is not enough to clear a gap if the range
# query fails later in the same run.
cat > "$TMP/range-error.json" <<'JSON'
{"status":"error","error":"store unavailable"}
JSON
export TEST_RANGE_JSON="$TMP/range-error.json"
printf 'STATUS=FAIL\nLAST_ALERT=0\n' > "$TMP/state/503-metrics-gap.state"
: > "$TMP/mail/messages.txt"
set +e
OUT="$(CONTABO_DEADMAN_ENV_FILE=/nonexistent STATE_DIR="$TMP/state" LOCK_FILE="$TMP/state.lock" \
  PATH="$TMP/bin:/usr/bin:/bin" bash "$SCRIPT" --send 2>&1)"
RC=$?
set -e
[[ "$RC" -ne 0 && "$(grep -c '^Subject: \[contabo-deadman\] \[monitoring-gap\] F4 metrics monitoring gap$' "$TMP/mail/messages.txt")" == 1 ]]
! grep -q '^Subject: \[contabo-deadman\] \[monitoring-gap\] F4 metrics monitoring recovered$' "$TMP/mail/messages.txt"

# Silent on clean days: an empty 24h matrix sends no digest mail at all.
cat > "$TMP/range-clean.json" <<'JSON'
{"status":"success","data":{"resultType":"matrix","result":[]}}
JSON
export TEST_UP_JSON="$TMP/up.json" TEST_RANGE_JSON="$TMP/range-clean.json"
: > "$TMP/mail/messages.txt"
rm -f "$TMP/state/503-digest-last-sent-date" "$TMP/state/503-metrics-gap.state"
OUT="$(CONTABO_DEADMAN_ENV_FILE=/nonexistent STATE_DIR="$TMP/state" LOCK_FILE="$TMP/state.lock" \
  PATH="$TMP/bin:/usr/bin:/bin" bash "$SCRIPT" --send 2>&1)"
[[ "$OUT" == *"no sub-2m windows"* && "$OUT" == *"staying silent"* ]]
[[ ! -s "$TMP/mail/messages.txt" ]]

# TRAEFIK_HOSTS override + transient ssh rc=255 drop (MaxStartups on contabo-obs)
# must retry cleanly without polluting stdout JSON.
cat > "$TMP/up-custom.json" <<'JSON'
{"status":"success","data":{"resultType":"vector","result":[
  {"metric":{"host":"proxy-1"},"value":[1700000000,"1"]},
  {"metric":{"host":"proxy-2"},"value":[1700000000,"1"]}
]}}
JSON
printf '2\n' > "$TMP/ssh-drops"
OUT="$(CONTABO_DEADMAN_ENV_FILE=/nonexistent STATE_DIR="$TMP/state" LOCK_FILE="$TMP/state.lock" \
  TRAEFIK_HOSTS="proxy-1 proxy-2" TEST_UP_JSON="$TMP/up-custom.json" TEST_RANGE_JSON="$TMP/range.json" \
  TEST_SSH_DROP_COUNT_FILE="$TMP/ssh-drops" VM_SSH_RETRY_BASE_SEC=0 \
  PATH="$TMP/bin:/usr/bin:/bin" bash "$SCRIPT" --dry-run)"
[[ "$OUT" == *"relay@docker"* && "$(cat "$TMP/ssh-drops")" == "0" ]]

printf 'PASS: daily short-503 digest and independent metrics-gap page use direct mail\n'
