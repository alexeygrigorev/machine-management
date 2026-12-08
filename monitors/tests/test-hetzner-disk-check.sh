#!/usr/bin/env bash
# Regression tests for monitors/hetzner-disk-check.sh (t1493u, intake 57cf5788).
# Runs the real script with stub df/Relay CLI (no root, no network, no mail).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO/monitors/hetzner-disk-check.sh"

PASS=0
FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }

# ---- T1: syntax ----
if bash -n "$SCRIPT" \
  && bash -n "$REPO/monitors/install-hetzner-disk-check.sh" \
  && bash -n "$REPO/monitors/install-node-exporter.sh"; then
  pass "T1 bash -n (disk check + installers)"
else
  fail "T1 bash -n"
fi

# ---- T2: safe defaults in repo ----
check_grep() {
  if grep -qF "$2" "$1"; then pass "$3"; else fail "$3 (missing: $2)"; fi
}
check_grep "$SCRIPT" 'ALERT_TO="${ALERT_TO:-dev@dtcdev.click}"' "T2a prod recipients default"
check_grep "$SCRIPT" 'ALERT_OPS_TO="${ALERT_OPS_TO:-dev@dtcdev.click}"' "T2b ops-only drill recipient default"
check_grep "$SCRIPT" 'ALERT_REPEAT_MIN="${ALERT_REPEAT_MIN:-240}"' "T2c 4h dedupe default"
check_grep "$SCRIPT" 'DISK_WARN_FREE_PCT="${DISK_WARN_FREE_PCT:-15}"' "T2d warn<15 default"
check_grep "$SCRIPT" 'DISK_CRIT_FREE_PCT="${DISK_CRIT_FREE_PCT:-8}"' "T2e crit<8 default"
check_grep "$SCRIPT" 'INODE_WARN_FREE_PCT="${INODE_WARN_FREE_PCT:-10}"' "T2f inode warn default"
check_grep "$SCRIPT" 'INODE_CRIT_FREE_PCT="${INODE_CRIT_FREE_PCT:-5}"' "T2g inode crit default"
check_grep "$SCRIPT" 'fills within' "T2h fill-within-24h logic present"
check_grep "$SCRIPT" 'storagebox' "T2i storagebox report-only present"
check_grep "$SCRIPT" 'DISK_DRILL' "T2j drill mode present"
check_grep "$REPO/monitors/hetzner-disk-check.cron" '/usr/local/sbin/hetzner-disk-check.sh' "T2k cron points at stable path"
check_grep "$REPO/monitors/install-node-exporter.sh" '127.0.0.1:9100' "T2l node_exporter loopback-only"
check_grep "$SCRIPT" 'FILL_CONFIRM_WINDOW_H="${FILL_CONFIRM_WINDOW_H:-1}"' "T2m recent-window confirmation default"
check_grep "$SCRIPT" 'step-robust' "T2n step-robust gate present"
check_grep "$SCRIPT" 'DISK_NOW' "T2o DISK_NOW replay override present"
check_grep "$SCRIPT" 'SAMPLE_RETENTION=2500' "T2p disk samples retain over seven days"

# ---- stub bin ----
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/stubbin" "$TMP/state"
MAILBOX="$TMP/mailbox"; : > "$MAILBOX"
LAST_OUT="$TMP/last_out"; LAST_RC="$TMP/last_rc"

cat > "$TMP/stubbin/df" <<'EOF'
#!/usr/bin/env bash
VALS="${STUB_VALS:-/dev/null}"
list_all() {
  echo "Filesystem Type 1B-blocks Used Available Use% Mounted on"
  while IFS='|' read -r m fst size avail ino ifree src; do
    [[ -z "$m" ]] && continue
    used=$(( size - avail ))
    usepct=0; [[ "$size" -gt 0 ]] && usepct=$(( used * 100 / size ))
    echo "$src $fst $size $used $avail ${usepct}% $m"
  done < "$VALS"
}
one_b() {
  local m="$1"
  echo "Filesystem Type 1B-blocks Used Available Use% Mounted on"
  while IFS='|' read -r mm fst size avail ino ifree src; do
    [[ "$mm" == "$m" ]] || continue
    used=$(( size - avail ))
    usepct=0; [[ "$size" -gt 0 ]] && usepct=$(( used * 100 / size ))
    echo "$src $fst $size $used $avail ${usepct}% $mm"
    return 0
  done < "$VALS"
  return 1
}
one_i() {
  local m="$1"
  echo "Filesystem Inodes IUsed IFree IUse% Mounted on"
  while IFS='|' read -r mm fst size avail ino ifree src; do
    [[ "$mm" == "$m" ]] || continue
    iused=$(( ino - ifree ))
    ipct=0; [[ "$ino" -gt 0 ]] && ipct=$(( iused * 100 / ino ))
    echo "$src $ino $iused $ifree ${ipct}% $mm"
    return 0
  done < "$VALS"
  return 1
}
args="$*"
mp="${*: -1}"
if [[ "$args" == *"-iP"* ]]; then one_i "$mp"; exit $?
elif [[ "$args" == *"-PT"* && "$args" == *"-B1"* ]]; then
  case "$mp" in /*) one_b "$mp"; exit $?;; *) list_all; exit 0;; esac
elif [[ "$args" == *"-PT"* ]]; then list_all; exit 0
elif [[ "$args" == *"-B1"* ]]; then one_b "$mp"; exit $?
fi
echo "stub df: unsupported args: $*" >&2; exit 99
EOF
cat > "$TMP/stubbin/datamailer" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${DATAMAILER_CONFIG:-}" == "$RELAY_CONFIG_EXPECTED" ]]
[[ -z "${DATAMAILER_API_KEY:-}" && -z "${DATAMAILER_URL:-}" ]]
OUT="${MSMTP_OUT:-/dev/null}"
{
  echo "ARGS: $*"
  cat
  echo "---END---"
} >> "$OUT"
exit 0
EOF
chmod +x "$TMP/stubbin/df" "$TMP/stubbin/datamailer"
export DATAMAILER_BIN="$TMP/stubbin/datamailer"
export RELAY_MONITOR_CONFIG="$TMP/relay.toml"
export RELAY_CONFIG_EXPECTED="$TMP/relay.toml"
cat > "$TMP/stubbin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SYSTEMCTL_OUT:-/dev/null}"
exit 0
EOF
chmod +x "$TMP/stubbin/systemctl"

write_vals() { printf '%s\n' "$@" > "$TMP/vals"; }
GB=$((1073741824))

# run_iso <state-name> <envfile> : runs script, writes $LAST_OUT/$LAST_RC
# run_iso_at <state-name> <envfile> : same, but DISK_NOW comes from the env
# file (fixture replay); record_sample appends only when due, same as prod.
run_iso() {
  local st="$1" envf="$2"
  mkdir -p "$st/samples"
  set +e
  STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$envf" \
    STATE_DIR="$st" SAMPLE_DIR="$st/samples" \
    LOCK_FILE="$TMP/lock-$RANDOM" MSMTP_OUT="$MAILBOX" \
    SYSTEMCTL_OUT="$TMP/systemctl.log" \
    PATH="$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$LAST_OUT" 2>&1
  echo -n "$?" > "$LAST_RC"
  set -e
}
mkstate() { mktemp -d -p "$TMP/state"; }
mkenv() { # $1=outfile, rest=VAR lines via stdin heredoc already written by caller
  printf '%s\n' "RECOVER_NOTIFY_MIN_SEC=0" >> "$1"
}

# ---- T3: healthy mounts -> ALL_OK, one log line per mount with %free + inode ----
write_vals \
  "/|ext4|$((436*GB))|$((218*GB))|29097984|20604622|/dev/nvme0n1p3" \
  "/boot|ext3|$((1*GB))|$((750*1024*1024))|65536|64931|/dev/nvme0n1p2" \
  "/data|ext4|$((469*GB))|$((171*GB))|31260672|26582009|/dev/nvme1n1"
ST3="$(mkstate)"
cat > "$TMP/envT3" <<EOF
DISK_MOUNTS="/ /boot /data"
ALERT_TO=prod-a@example.test,prod-b@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
EOF
: > "$MAILBOX"; run_iso "$ST3" "$TMP/envT3"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -eq 0 && "$out" == *ALL_OK* \
  && "$out" == *check=disk-root* && "$out" == *check=disk-boot* && "$out" == *check=disk-data* \
  && "$out" == *free=* && "$out" == *inode=* ]]; then
  pass "T3 healthy mounts green with per-mount %free + inode (rc=$rc)"
else
  fail "T3 healthy (rc=$rc) -- $out"
fi
if [[ ! -s "$MAILBOX" ]]; then pass "T3b no mail when green"; else fail "T3b unexpected mail: $(cat "$MAILBOX")"; fi

# ---- T4: / at ~12% free -> WARN, pages prod, dedupes within 4h ----
write_vals \
  "/|ext4|$((436*GB))|$((52*GB))|29097984|20604622|/dev/nvme0n1p3" \
  "/boot|ext3|$((1*GB))|$((750*1024*1024))|65536|64931|/dev/nvme0n1p2" \
  "/data|ext4|$((469*GB))|$((171*GB))|31260672|26582009|/dev/nvme1n1"
ST4="$(mkstate)"
cat > "$TMP/envT4" <<EOF
DISK_MOUNTS="/ /boot /data"
ALERT_TO=prod-a@example.test,prod-b@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
EOF
: > "$MAILBOX"
set +e
STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$TMP/envT4" STATE_DIR="$ST4" SAMPLE_DIR="$ST4/samples" LOCK_FILE="$TMP/lock-t4a" MSMTP_OUT="$MAILBOX" PATH="$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$TMP/o1" 2>&1; rc1=$?
STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$TMP/envT4" STATE_DIR="$ST4" SAMPLE_DIR="$ST4/samples" LOCK_FILE="$TMP/lock-t4b" MSMTP_OUT="$MAILBOX" PATH="$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$TMP/o2" 2>&1; rc2=$?
set -e
out1="$(cat "$TMP/o1")"; out2="$(cat "$TMP/o2")"
mails="$(grep -c '^ARGS:' "$MAILBOX" || true)"
if [[ "$rc1" -ne 0 && "$out1" == *WARN* && "$out1" == *disk-root* && "$mails" -eq 2 ]] \
  && grep -q '^ARGS: send --from alerts --to prod-a@example.test --subject ' "$MAILBOX" \
  && grep -q '^ARGS: send --from alerts --to prod-b@example.test --subject ' "$MAILBOX"; then
  pass "T4 warn pages prod once (rc=$rc1)"
else
  fail "T4 warn (rc1=$rc1 rc2=$rc2 mails=$mails) -- $out1 || $out2"
fi
if [[ "$rc2" -ne 0 && "$mails" -eq 2 ]]; then
  pass "T4b second failing run deduped (no mail spam)"
else
  fail "T4b dedupe (rc2=$rc2 mails=$mails)"
fi

# ---- T5: crit space (5% free) + crit inode (3% free) ----
write_vals \
  "/|ext4|$((436*GB))|$((21*GB))|29097984|20604622|/dev/nvme0n1p3" \
  "/boot|ext3|$((1*GB))|$((750*1024*1024))|65536|64931|/dev/nvme0n1p2" \
  "/data|ext4|$((469*GB))|$((171*GB))|31260672|936821|/dev/nvme1n1"
ST5="$(mkstate)"
cat > "$TMP/envT5" <<EOF
DISK_MOUNTS="/ /boot /data"
ALERT_TO=prod-a@example.test,prod-b@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
EOF
: > "$MAILBOX"; run_iso "$ST5" "$TMP/envT5"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -ne 0 && "$out" == *FAIL*check=disk-root* && "$out" == *FAIL*check=disk-data* ]]; then pass "T5 crit space+inode FAILs"; else fail "T5 crit (rc=$rc) -- $out"; fi

# ---- T6: storagebox 95% full is report-only, never paged ----
write_vals \
  "/|ext4|$((436*GB))|$((218*GB))|29097984|20604622|/dev/nvme0n1p3" \
  "/boot|ext3|$((1*GB))|$((750*1024*1024))|65536|64931|/dev/nvme0n1p2" \
  "/data|ext4|$((469*GB))|$((171*GB))|31260672|26582009|/dev/nvme1n1" \
  "/home/alexey/storagebox|fuse.sshfs|$((1024*GB))|$((50*GB))|2047865007|2047759766|u685332@storagebox"
ST6="$(mkstate)"
cat > "$TMP/envT6" <<EOF
DISK_MOUNTS="/ /boot /data"
ALERT_TO=prod-a@example.test,prod-b@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
EOF
: > "$MAILBOX"; run_iso "$ST6" "$TMP/envT6"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -eq 0 && "$out" == *INFO*storagebox* && ! -s "$MAILBOX" ]]; then
  pass "T6 storagebox report-only, no page"
else
  fail "T6 storagebox (rc=$rc) -- $out / mail: $(cat "$MAILBOX")"
fi

# ---- T7: sustained fill trend -> CRIT even when free% looks healthy ----
# Recent-window confirmation is required, so the fixture must keep declining
# through the last hour (a step long ago + flat now must NOT page: see T11).
ST7="$(mkstate)"; mkdir -p "$ST7/samples"
write_vals \
  "/|ext4|$((100*GB))|$((40*GB))|29097984|20604622|/dev/nvme0n1p3"
now="$(date +%s)"; sixh=$(( now - 6*3600 )); threeh=$(( now - 3*3600 ))
oneh=$(( now - 3600 )); halfh=$(( now - 1800 ))
printf '%s %s %s\n' "$sixh" "$((80*GB))" "$((100*GB))" > "$ST7/samples/root.log"
printf '%s %s %s\n' "$threeh" "$((60*GB))" "$((100*GB))" >> "$ST7/samples/root.log"
printf '%s %s %s\n' "$oneh" "$((47*GB))" "$((100*GB))" >> "$ST7/samples/root.log"
printf '%s %s %s\n' "$halfh" "$((44*GB))" "$((100*GB))" >> "$ST7/samples/root.log"
cat > "$TMP/envT7" <<EOF
DISK_MOUNTS="/"
ALERT_TO=prod-a@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
FILL_WINDOW_H=6
FILL_CRIT_H=24
EOF
: > "$MAILBOX"; run_iso "$ST7" "$TMP/envT7"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -ne 0 && "$out" == *fills\ within* ]]; then pass "T7 fill-trend CRIT (fills within 24h)"; else fail "T7 trend (rc=$rc) -- $out"; fi

# ---- T8: drill goes to ops-only with timestamp, then clears ----
ST8="$(mkstate)"
write_vals \
  "/|ext4|$((436*GB))|$((218*GB))|29097984|20604622|/dev/nvme0n1p3" \
  "/boot|ext3|$((1*GB))|$((750*1024*1024))|65536|64931|/dev/nvme0n1p2" \
  "/data|ext4|$((469*GB))|$((171*GB))|31260672|26582009|/dev/nvme1n1"
cat > "$TMP/envT8a" <<EOF
DISK_MOUNTS="/ /boot /data"
ALERT_TO=prod-a@example.test,prod-b@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
DISK_DRILL=1
EOF
cat > "$TMP/envT8b" <<EOF
DISK_MOUNTS="/ /boot /data"
ALERT_TO=prod-a@example.test,prod-b@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
DISK_DRILL=0
EOF
: > "$MAILBOX"
set +e
STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$TMP/envT8a" STATE_DIR="$ST8" SAMPLE_DIR="$ST8/samples" LOCK_FILE="$TMP/lock-t8a" MSMTP_OUT="$MAILBOX" PATH="$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$TMP/od" 2>&1; rcd=$?
STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$TMP/envT8b" STATE_DIR="$ST8" SAMPLE_DIR="$ST8/samples" LOCK_FILE="$TMP/lock-t8b" MSMTP_OUT="$MAILBOX" PATH="$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$TMP/oc" 2>&1; rcc=$?
set -e
outd="$(cat "$TMP/od")"; outc="$(cat "$TMP/oc")"
if [[ "$rcd" -ne 0 && "$outd" == *DRILL* && "$outc" == *ALL_OK* \
  && "$(grep -c '^ARGS:' "$MAILBOX")" -eq 2 ]] \
  && grep -q 'ops@example.test' "$MAILBOX" \
  && ! grep -q 'prod-a@example.test' "$MAILBOX" && grep -q 'RECOVERED' "$MAILBOX"; then
  pass "T8 drill to ops-only with timestamp, then RECOVERED + clear"
else
  fail "T8 drill (rcd=$rcd rcc=$rcc) -- drill: $outd || clear: $outc || mail: $(cat "$MAILBOX")"
fi

# ---- T9: tmpfs excluded ----
write_vals \
  "/|ext4|$((436*GB))|$((218*GB))|29097984|20604622|/dev/nvme0n1p3" \
  "/run|tmpfs|$((6*GB))|$((6*GB))|1644130|1642929|tmpfs"
ST9="$(mkstate)"
cat > "$TMP/envT9" <<EOF
DISK_MOUNTS="/ /run"
ALERT_TO=prod-a@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
EOF
: > "$MAILBOX"; run_iso "$ST9" "$TMP/envT9"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$out" == *SKIP* ]]; then pass "T9 tmpfs excluded"; else fail "T9 tmpfs (rc=$rc) -- $out"; fi

# ---- T10: failed send must not start the dedupe window (review FIX1) ----
mkdir -p "$TMP/stubbin-fail"
printf '#!/usr/bin/env bash\necho "error: This endpoint takes a client API key." >&2\nexit 1\n' > "$TMP/stubbin-fail/datamailer"
printf '#!/usr/bin/env bash\necho "msmtp: connection refused" >&2\nexit 1\n' > "$TMP/stubbin-fail/msmtp"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "${LOGGER_OUT:-/dev/null}"\nexit 0\n' > "$TMP/stubbin-fail/logger"
chmod +x "$TMP/stubbin-fail/datamailer" "$TMP/stubbin-fail/msmtp" "$TMP/stubbin-fail/logger"
write_vals \
  "/|ext4|$((436*GB))|$((52*GB))|29097984|20604622|/dev/nvme0n1p3"
ST10="$(mkstate)"
cat > "$TMP/envT10" <<EOF
DISK_MOUNTS="/"
ALERT_TO=prod-a@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
EOF
: > "$TMP/logger10.log"
set +e
STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$TMP/envT10" STATE_DIR="$ST10" SAMPLE_DIR="$ST10/samples" LOCK_FILE="$TMP/lock-t10a" MSMTP_OUT="$MAILBOX" LOGGER_OUT="$TMP/logger10.log" DATAMAILER_BIN="$TMP/stubbin-fail/datamailer" ALERT_MSMTP_BIN="$TMP/stubbin-fail/msmtp" PATH="$TMP/stubbin-fail:$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$TMP/o10a" 2>&1; rc10a=$?
STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$TMP/envT10" STATE_DIR="$ST10" SAMPLE_DIR="$ST10/samples" LOCK_FILE="$TMP/lock-t10b" MSMTP_OUT="$MAILBOX" LOGGER_OUT="$TMP/logger10.log" DATAMAILER_BIN="$TMP/stubbin-fail/datamailer" ALERT_MSMTP_BIN="$TMP/stubbin-fail/msmtp" PATH="$TMP/stubbin-fail:$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$TMP/o10b" 2>&1; rc10b=$?
set -e
out10a="$(cat "$TMP/o10a")"; out10b="$(cat "$TMP/o10b")"
last_alert="$(grep LAST_ALERT "$ST10/disk-root.state" | cut -d= -f2)"
if [[ "$rc10a" -ne 0 && "$rc10b" -ne 0 && "$last_alert" == "0" \
  && "$out10a" == *WARN*Relay*delivery*failed*This\ endpoint\ takes\ a\ client\ API\ key* \
  && "$out10b" == *WARN*Relay*delivery*failed* ]] \
  && grep -q 'This endpoint takes a client API key' "$TMP/logger10.log" \
  && grep -q 'msmtp: connection refused' "$TMP/logger10.log"; then
  pass "T10 failed send logs real Relay+msmtp errors, emits syslog, and retries immediately (no 4h mute)"
else
  fail "T10 failed-send retry (rc=$rc10a/$rc10b last=$last_alert) -- $out10a || $out10b || logger: $(cat "$TMP/logger10.log")"
fi

echo "---- T11/T12: step-then-flat vs sustained growth (t91e8a710) ----"
# T11 replays the RMTHZ /data false CRIT: a one-off bulk move drops free
# space in a single step, then usage is flat. Long-window slope is still
# steep, but the recent window is flat -> must NOT page.
ST11="$(mkstate)"; mkdir -p "$ST11/samples"
write_vals \
  "/data|ext4|$((100*GB))|$((40*GB))|31260672|26582009|/dev/nvme1n1"
now="$(date +%s)"
for h in 6 5 4 3; do
  printf '%s %s %s\n' "$(( now - h*3600 ))" "$((80*GB))" "$((100*GB))" >> "$ST11/samples/data.log"
done
for m in 120 90 60 30; do
  printf '%s %s %s\n' "$(( now - m*60 ))" "$((40*GB))" "$((100*GB))" >> "$ST11/samples/data.log"
done
cat > "$TMP/envT11" <<EOF
DISK_MOUNTS="/data"
ALERT_TO=prod-a@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
FILL_WINDOW_H=6
FILL_CRIT_H=24
EOF
: > "$MAILBOX"; run_iso "$ST11" "$TMP/envT11"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -eq 0 && "$out" == *ALL_OK* && "$out" != *fills\ within* && ! -s "$MAILBOX" ]]; then
  pass "T11 step-then-flat does not page (no fill CRIT, no mail)"
else
  fail "T11 step-then-flat (rc=$rc) -- $out / mail: $(cat "$MAILBOX")"
fi

# T12: sustained growth through both windows -> must still page CRIT.
ST12="$(mkstate)"; mkdir -p "$ST12/samples"
write_vals \
  "/data|ext4|$((100*GB))|$((40*GB))|31260672|26582009|/dev/nvme1n1"
now="$(date +%s)"
printf '%s %s %s\n' "$(( now - 6*3600 ))" "$((80*GB))" "$((100*GB))" >> "$ST12/samples/data.log"
printf '%s %s %s\n' "$(( now - 5*3600 ))" "$((73*GB))" "$((100*GB))" >> "$ST12/samples/data.log"
printf '%s %s %s\n' "$(( now - 4*3600 ))" "$((67*GB))" "$((100*GB))" >> "$ST12/samples/data.log"
printf '%s %s %s\n' "$(( now - 3*3600 ))" "$((60*GB))" "$((100*GB))" >> "$ST12/samples/data.log"
printf '%s %s %s\n' "$(( now - 2*3600 ))" "$((53*GB))" "$((100*GB))" >> "$ST12/samples/data.log"
printf '%s %s %s\n' "$(( now - 3600 ))" "$((47*GB))" "$((100*GB))" >> "$ST12/samples/data.log"
printf '%s %s %s\n' "$(( now - 1800 ))" "$((44*GB))" "$((100*GB))" >> "$ST12/samples/data.log"
cat > "$TMP/envT12" <<EOF
DISK_MOUNTS="/data"
ALERT_TO=prod-a@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
FILL_WINDOW_H=6
FILL_CRIT_H=24
EOF
: > "$MAILBOX"; run_iso "$ST12" "$TMP/envT12"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -ne 0 && "$out" == *fills\ within* && "$out" == *FAIL*check=disk-data* ]] \
  && grep -q 'prod-a@example.test' "$MAILBOX"; then
  pass "T12 sustained growth still pages CRIT"
else
  fail "T12 sustained growth (rc=$rc) -- $out / mail: $(cat "$MAILBOX")"
fi

echo "---- T13: RMTHZ 2026-10-26 regression replay 17:50Z-19:00Z (t91e8a710) ----"
# Real samples from RMTHZ ~/.local/state/hetzner-disk-check/samples/data.log
# (bulk move 17:45-17:50Z, then flat). Replay the full check at every 5-min
# tick 17:50Z-19:00Z with DISK_NOW pinned: none may CRIT, none may mail.
# Fixture is a verbatim copy of the production samples (timestamps + bytes).
FIXTURE="$REPO/monitors/tests/fixtures/hetzner-disk-data-20261026.log"
if [[ ! -f "$FIXTURE" ]]; then
  fail "T13 fixture missing: $FIXTURE"
else
  t13_fail=0
  # 17:50Z=1793037001 .. 19:00Z=1793041201 step 300s (15 ticks)
  for tick in 1793037001 1793037301 1793037601 1793037901 1793038201 1793038501 1793038801 1793039101 1793039401 1793039701 1793040001 1793040301 1793040601 1793040901 1793041201; do
    # avail at tick = last fixture sample <= tick, else last fixture avail (flat hold)
    avail_at_tick="$(awk -v t="$tick" '$1<=t{a=$2} END{print a}' "$FIXTURE")"
    if [[ -z "$avail_at_tick" ]]; then avail_at_tick="$(tail -n 1 "$FIXTURE" | awk '{print $2}')"; fi
    size_at_tick="$(awk -v t="$tick" '$1<=t{s=$3} END{print s}' "$FIXTURE")"
    if [[ -z "$size_at_tick" ]]; then size_at_tick="$(tail -n 1 "$FIXTURE" | awk '{print $3}')"; fi
    ST13="$(mkstate)"; mkdir -p "$ST13/samples"
    cp "$FIXTURE" "$ST13/samples/data.log"
    write_vals "/data|ext4|${size_at_tick}|${avail_at_tick}|31260672|26582009|/dev/nvme1n1"
    cat > "$TMP/envT13" <<EOF
DISK_MOUNTS="/data"
ALERT_TO=prod-a@example.test
ALERT_OPS_TO=ops@example.test
RECOVER_NOTIFY_MIN_SEC=0
FILL_WINDOW_H=6
FILL_CRIT_H=24
DISK_NOW=${tick}
EOF
    : > "$MAILBOX"; run_iso "$ST13" "$TMP/envT13"
    out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
    if [[ "$rc" -eq 0 && "$out" == *ALL_OK* && "$out" != *fills\ within* && ! -s "$MAILBOX" ]]; then
      : # tick green
    else
      fail "T13 tick $tick CRIT or mail (rc=$rc) -- $out / mail: $(cat "$MAILBOX")"
      t13_fail=1
    fi
  done
  if [[ "$t13_fail" -eq 0 ]]; then
    pass "T13 RMTHZ step-then-flat replay 17:50Z-19:00Z: zero CRITs (15/15 ticks green)"
  fi
fi

echo "---- T14: t1885u WARN/RECOVERED never mail alexey@, hysteresis, and sustained CRIT breach ----"
ST14="$(mkstate)"
cat > "$TMP/envT14" <<EOF
DISK_MOUNTS="/"
ALERT_TO=alexey@datatalks.club,dev@dtcdev.click
ALERT_OPS_TO=dev@dtcdev.click
RECOVER_NOTIFY_MIN_SEC=0
DISK_BREACH_RUNS=2
EOF
# 14a: 14% free -> WARN goes to dev@ only + digest, NEVER alexey@
write_vals "/|ext4|$((100*GB))|$((14*GB))|29097984|20604622|/dev/nvme0n1p3"
: > "$MAILBOX"; run_iso "$ST14" "$TMP/envT14"
if grep -q 'dev@dtcdev.click' "$MAILBOX" && ! grep -q 'alexey@datatalks.club' "$MAILBOX" && [[ -s "$ST14/digest/queue.tsv" ]]; then
  pass "T14a WARN (14% free) routes to dev@ + digest only, never alexey@"
else
  fail "T14a WARN routing -- mail: $(cat "$MAILBOX")"
fi
# 14b: Hysteresis: 16% free (< DISK_WARN_RECOVER_PCT=17%) stays in WARN (no premature RECOVERED flap)
write_vals "/|ext4|$((100*GB))|$((16*GB))|29097984|20604622|/dev/nvme0n1p3"
: > "$MAILBOX"; run_iso "$ST14" "$TMP/envT14"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -ne 0 && "$out" == *WARN* && ! -s "$MAILBOX" ]]; then
  pass "T14b hysteresis keeps 16% free in WARN without flapping"
else
  fail "T14b hysteresis (rc=$rc) -- $out / mail: $(cat "$MAILBOX")"
fi
# 14c: 18% free (>= 17%) recovers, RECOVERED goes to dev@ only, never alexey@
write_vals "/|ext4|$((100*GB))|$((18*GB))|29097984|20604622|/dev/nvme0n1p3"
: > "$MAILBOX"; run_iso "$ST14" "$TMP/envT14"
out="$(cat "$LAST_OUT")"; rc="$(cat "$LAST_RC")"
if [[ "$rc" -eq 0 && "$out" == *ALL_OK* ]] && grep -q 'RECOVERED' "$MAILBOX" && ! grep -q 'alexey@datatalks.club' "$MAILBOX"; then
  pass "T14c recovery at 18% free sends RECOVERED to dev@ only, never alexey@"
else
  fail "T14c recovery routing (rc=$rc) -- $out / mail: $(cat "$MAILBOX")"
fi
# 14d/14e: CRIT pages dev@ only. alexey@ in ALERT_TO is stripped up front
# (intake 19fefe6f: infra alerts go ONLY to dev@dtcdev.click), so even a
# sustained breach never pages a personal inbox.
write_vals "/|ext4|$((100*GB))|$((5*GB))|29097984|20604622|/dev/nvme0n1p3"
: > "$MAILBOX"; run_iso "$ST14" "$TMP/envT14"
if grep -q 'dev@dtcdev.click' "$MAILBOX" && ! grep -q 'alexey@datatalks.club' "$MAILBOX"; then
  pass "T14d CRIT run 1/2 pages dev@ only, never alexey@"
else
  fail "T14d CRIT run 1/2 -- $(cat "$LAST_OUT") / mail: $(cat "$MAILBOX")"
fi
: > "$MAILBOX"; run_iso "$ST14" "$TMP/envT14"
if ! grep -q 'alexey@datatalks.club' "$MAILBOX" && grep -q 'CHECKS_FAILED' "$LAST_OUT"; then
  pass "T14e CRIT run 2/2 (sustained breach) never escalates to alexey@"
else
  fail "T14e CRIT run 2/2 -- $(cat "$LAST_OUT") / mail: $(cat "$MAILBOX")"
fi

echo "---- T14f: personal and orin@ recipients are stripped from ALERT_TO/ALERT_OPS_TO (intake 19fefe6f) ----"
ST14F="$(mkstate)"
cat > "$TMP/envT14f" <<EOF
DISK_MOUNTS="/"
ALERT_TO=alexey.s.grigoriev@gmail.com,orin@dtcdev.click,Alexey@DataTalks.Club
ALERT_OPS_TO=orin@dtcdev.click
RECOVER_NOTIFY_MIN_SEC=0
DISK_BREACH_RUNS=1
EOF
write_vals "/|ext4|$((100*GB))|$((5*GB))|29097984|20604622|/dev/nvme0n1p3"
: > "$MAILBOX"; run_iso "$ST14F" "$TMP/envT14f"
if grep -q 'dev@dtcdev.click' "$MAILBOX" && ! grep -qi -E 'alexey|grigoriev|orin@' "$MAILBOX"; then
  pass "T14f CRIT with only personal/orin recipients configured pages dev@dtcdev.click only"
else
  fail "T14f personal/orin strip -- $(cat "$LAST_OUT") / mail: $(cat "$MAILBOX")"
fi

echo "---- T15: retain seven days of five-minute disk samples ----"
ST15="$(mkstate)"; mkdir -p "$ST15/samples"
now="$(date +%s)"
for ((i=2500; i>=1; i--)); do
  printf '%s %s %s\n' "$((now - i*300))" "$((50*GB))" "$((100*GB))"
done > "$ST15/samples/root.log"
cat > "$TMP/envT15" <<EOF
DISK_MOUNTS="/"
DISK_NOW=$now
RECOVER_NOTIFY_MIN_SEC=0
EOF
write_vals "/|ext4|$((100*GB))|$((50*GB))|29097984|20604622|/dev/nvme0n1p3"
: > "$MAILBOX"; run_iso "$ST15" "$TMP/envT15"
sample_count="$(wc -l < "$ST15/samples/root.log")"
sample_first="$(awk 'NR==1 {print $1}' "$ST15/samples/root.log")"
sample_last="$(tail -n 1 "$ST15/samples/root.log" | awk '{print $1}')"
if [[ "$sample_count" -eq 2500 && "$sample_first" -le "$((now - 7*24*3600))" \
  && "$sample_last" -eq "$now" ]]; then
  pass "T15 root sample history retains >=7d after append (2500 rows)"
else
  fail "T15 sample retention count=$sample_count first=$sample_first last=$sample_last now=$now"
fi

echo "---- T16: root WARN and CRIT both trigger rmthz-disk-gc.service ----"
if grep -q 'level" == "WARN" || "$level" == "CRIT"' "$SCRIPT"; then
  pass "T16 root WARN and CRIT trigger rmthz-disk-gc.service"
else
  fail "T16 root CRIT missing from rmthz-disk-gc.service trigger condition"
fi

echo "---- T17: Relay failure logs real error and falls back to msmtp (intake 26e2a207 AC2) ----"
mkdir -p "$TMP/stubbin-fallback"
printf '#!/usr/bin/env bash\necho "error: This endpoint takes a client API key. Operator keys must call it through the admin API" >&2\nexit 1\n' > "$TMP/stubbin-fallback/datamailer"
cat > "$TMP/stubbin-fallback/msmtp" <<'EOF'
#!/usr/bin/env bash
{
  echo "MSMTP_ARGS: $*"
  cat
  echo "---END---"
} >> "${MSMTP_OUT:-/dev/null}"
exit 0
EOF
chmod +x "$TMP/stubbin-fallback/datamailer" "$TMP/stubbin-fallback/msmtp"
ST17="$(mkstate)"
cat > "$TMP/envT17" <<EOF
DISK_MOUNTS="/"
ALERT_TO=dev@dtcdev.click
ALERT_OPS_TO=dev@dtcdev.click
RECOVER_NOTIFY_MIN_SEC=0
EOF
write_vals "/|ext4|$((436*GB))|$((52*GB))|29097984|20604622|/dev/nvme0n1p3"
: > "$MAILBOX"
set +e
STUB_VALS="$TMP/vals" HETZNER_DISK_ENV_FILE="$TMP/envT17" STATE_DIR="$ST17" SAMPLE_DIR="$ST17/samples" LOCK_FILE="$TMP/lock-t17" MSMTP_OUT="$MAILBOX" DATAMAILER_BIN="$TMP/stubbin-fallback/datamailer" ALERT_MSMTP_BIN="$TMP/stubbin-fallback/msmtp" PATH="$TMP/stubbin-fallback:$TMP/stubbin:/usr/bin:/bin" bash "$SCRIPT" >"$TMP/o17" 2>&1; rc17=$?
set -e
out17="$(cat "$TMP/o17")"
if [[ "$rc17" -ne 0 ]] \
  && grep -q 'WARN: Relay delivery failed for disk-root: error: This endpoint takes a client API key' <<< "$out17" \
  && grep -q 'ALERT check=disk-root .* via=msmtp to=dev@dtcdev.click' <<< "$out17" \
  && grep -q 'Primary Relay delivery failed (error: This endpoint takes a client API key' "$MAILBOX"; then
  pass "T17 Relay failure logs real error and delivers via msmtp fallback with delivery warning"
else
  fail "T17 Relay fallback (rc=$rc17) -- $out17 || mail: $(cat "$MAILBOX")"
fi

echo "---- $PASS passed, $FAILN failed ----"
[[ "$FAILN" -eq 0 ]]
