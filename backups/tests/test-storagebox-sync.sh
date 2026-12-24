#!/usr/bin/env bash
# Targeted unit tests for backups/storagebox-sync.sh:
# - Flat rsync skips subdirectories (e.g. chmod 000 manual-* dirs) without Permission denied
# - Symlinked staging directories (dumps, base) are mapped into Storagebox tree
# - Failing mirror run logs ERROR: one or more mirror steps failed and sends 1 alert to dev@dtcdev.click
# - Passing mirror run pulls dumps from both origins (contabo-b pg-shared/relay,
#   contabo-obs pg-umami), maps them, writes .last-sync, logs ALL_DONE, 0 alerts
# - contabo-obs dump dir missing -> WARN only; contabo-obs unreachable -> ERROR + alert
# - Monthly umami archive copies the mirrored dump into coolify/postgres-archive/,
#   is idempotent, and the real prune-storagebox.sh never expires it
# - Live website DB tree (contabo-c pg-website) is mirrored nested; a pull
#   without a website dump younger than 36h fails the run and alerts
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SYNC="$REPO/backups/storagebox-sync.sh"

PASS=0
FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }

TMP="$(mktemp -d)"
trap 'chmod -R u+rwx "$TMP" 2>/dev/null || true; rm -rf "$TMP"' EXIT

# T1: syntax
if bash -n "$SYNC" && bash -n "$REPO/backups/install-storagebox-sync.sh"; then
  pass "T1 syntax ok"
else
  fail "T1 syntax"
fi

# T2: real rsync with --include='*.dump.gz' --exclude='*' skips unreadable manual-* subdir
SRC_DUMPS="$TMP/src-dumps"
DST_DUMPS="$TMP/dst-dumps"
mkdir -p "$SRC_DUMPS/manual-70e1399b" "$DST_DUMPS"
printf 'dump-bytes' > "$SRC_DUMPS/website-pg-shared-20261208T0230+0100.dump.gz"
printf 'secret' > "$SRC_DUMPS/manual-70e1399b/manual.dump.gz"
chmod 000 "$SRC_DUMPS/manual-70e1399b"
if rsync -a --include='*.dump.gz' --exclude='*' "$SRC_DUMPS/" "$DST_DUMPS/" 2>"$TMP/rsync.err"; then
  if [[ -f "$DST_DUMPS/website-pg-shared-20261208T0230+0100.dump.gz" && ! -e "$DST_DUMPS/manual-70e1399b" ]]; then
    pass "T2 real rsync skips unreadable manual-* subdir"
  else
    fail "T2 rsync copied unexpected files"
  fi
else
  fail "T2 real rsync failed: $(cat "$TMP/rsync.err")"
fi
chmod 755 "$SRC_DUMPS/manual-70e1399b"

# Setup stub environment for full storagebox-sync.sh runs
mkdir -p "$TMP/bin" "$TMP/sb/s3" "$TMP/staging" "$TMP/real-dumps" "$TMP/real-base"
ln -s "$TMP/real-dumps" "$TMP/staging/dumps"
ln -s "$TMP/real-base" "$TMP/staging/base"

cat > "$TMP/bin/datamailer" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "RELAY_ARGS: $*" >> "$MAILBOX"
cat >> "$MAILBOX"
echo "---MAIL-END---" >> "$MAILBOX"
EOF
chmod +x "$TMP/bin/datamailer"

cat > "$TMP/bin/ssh" <<'EOF'
#!/usr/bin/env bash
# Remote `test -d` dump-dir probe: SSH_TEST_RC=1 -> dir missing, 255 -> unreachable.
if [[ "$*" == *"test -d"* ]]; then exit "${SSH_TEST_RC:-0}"; fi
exit 0
EOF
chmod +x "$TMP/bin/ssh"

cat > "$TMP/bin/rsync" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${FAIL_RSYNC:-0}" == "1" && "$*" == *"/var/backups/coolify-postgres/"* ]]; then
  echo "rsync: simulated failure" >&2
  exit 23
fi
if [[ "${FAIL_RSYNC_UMAMI:-0}" == "1" && "$*" == *"contabo-obs:/data/umami/"* ]]; then
  echo "rsync: simulated contabo-obs failure" >&2
  exit 23
fi
if [[ "$*" == *"contabo-a:/var/backups/coolify-cp/"* && "${CP_RSYNC_RC:-0}" != "0" ]]; then
  d="${*: -1}"
  [[ "${CP_STAGE_FILES:-1}" == "1" ]] && printf 'cp-json' > "${d%/}/coolify-deploy-inputs-contabo-a-163-20261215T0330+0100.json"
  echo "rsync: [sender] send_files failed to open x: Permission denied (13)" >&2
  exit "$CP_RSYNC_RC"
fi
# Populate staged dumps per origin to test symlinked staging traversal:
# contabo-b -> pg-shared, contabo-obs -> pg-umami (verified .dump -> gzipped .dump.gz).
dest="${*: -1}"
if [[ "$*" == *"contabo-b:/var/backups/coolify-postgres/"* ]]; then
  printf 'hello-dump' > "${dest%/}/website-pg-shared-20261208T0230+0100.dump.gz"
  [[ "${WITH_PREMIG:-0}" == "1" ]] && printf 'x' > "${dest%/}/website-premig-20261214T155119Z.dump.gz"
elif [[ "$*" == *"contabo-ci-2:/var/backups/coolify-cp/"* ]]; then
  [[ "$*" == *"--rsync-path=sudo -n rsync"* ]] || exit 23
  if [[ "${NO_CP_DUMP:-0}" != "1" ]]; then
    head -c 4096 /dev/zero > "${dest%/}/coolify-db-contabo-ci-2-20261224T0330+0100.dump.gz"
  fi
elif [[ "$*" == *"contabo-c:/var/backups/website-primary/coolify/postgres/pg-website/"* ]]; then
  # Live website DB tree (already nested). WEBSITE_DUMP=none|stale|fail|fresh.
  [[ "$*" == *"--exclude=.*"* ]] || exit 23
  case "${WEBSITE_DUMP:-fresh}" in
    fail) echo "rsync: simulated contabo-c failure" >&2; exit 12 ;;
    none) : ;;
    *)
      mkdir -p "${dest%/}/website/2026/12/24"
      wf="${dest%/}/website/2026/12/24/website-pg-website-20261224T023001+0100.dump.gz"
      head -c 4096 /dev/zero > "$wf"
      [[ "${WEBSITE_DUMP:-fresh}" == "stale" ]] && touch -d '40 hours ago' "$wf"
      ;;
  esac
elif [[ "$*" == *"contabo-obs:/data/umami/"* ]]; then
  printf 'umami-dump-bytes' > "${dest%/}/20261220T012301Z.dump"
  printf 'deadbeef\n' > "${dest%/}/20261220T012301Z.verified"
  # Unverified dump should be skipped, not mirrored
  printf 'partial-dump' > "${dest%/}/20261220T012400Z.dump"
fi
exit 0
EOF
chmod +x "$TMP/bin/rsync"

cat > "$TMP/acme.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$TMP/prune.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP/acme.sh" "$TMP/prune.sh"
touch "$TMP/relay.toml"

export PATH="$TMP/bin:$PATH"
export DATAMAILER_BIN="$TMP/bin/datamailer"
export RELAY_MONITOR_CONFIG="$TMP/relay.toml"
export RELAY_ALERT_LIB="$REPO/monitors/relay-alert-lib.sh"
export MAILBOX="$TMP/mailbox"
export STORAGEBOX_ROOT="$TMP/sb"
export STAGING_ROOT="$TMP/staging"
export ACME_BACKUP_BIN="$TMP/acme.sh"
export PRUNE_STORAGEBOX_BIN="$TMP/prune.sh"

# T3: passing run with symlinked staging dirs
: > "$MAILBOX"
if bash "$SYNC" >"$TMP/t3.out" 2>&1; then
  UMAMI_OUT="$TMP/sb/s3/coolify/postgres/pg-umami/umami/2026/12/20/umami-pg-umami-20261220T0123+0000.dump.gz"
  if grep -q "ALL_DONE contabo-direct mirror + edge-tls + prune" "$TMP/t3.out" \
    && grep -q "rsync ok dumps (contabo-b: 1 staged)" "$TMP/t3.out" \
    && grep -q "rsync ok dumps (contabo-obs: 2 staged)" "$TMP/t3.out" \
    && grep -q "skip unverified umami dump: 20261220T012400Z.dump" "$TMP/t3.out" \
    && [[ -f "$TMP/sb/s3/coolify/postgres/pg-shared/website/2026/12/08/website-pg-shared-20261208T0230+0100.dump.gz" ]] \
    && [[ -f "$UMAMI_OUT" ]] \
    && [[ "$(gzip -dc "$UMAMI_OUT")" == "umami-dump-bytes" ]] \
    && [[ ! -e "$TMP/sb/s3/coolify/postgres/pg-umami/umami/2026/12/20/umami-pg-umami-20261220T0124+0000.dump.gz" ]] \
    && [[ -f "$TMP/sb/s3/.last-sync" ]] \
    && [[ ! -s "$MAILBOX" ]]; then
    pass "T3 passing run maps symlinked staging + umami-obs verified dump and sends 0 alerts"
  else
    fail "T3 passing run assertions failed"; cat "$TMP/t3.out"
  fi
else
  fail "T3 passing run exited non-zero"; cat "$TMP/t3.out"
fi

# T4: failing run sends exactly 1 alert to dev@dtcdev.click
: > "$MAILBOX"
if FAIL_RSYNC=1 bash "$SYNC" >"$TMP/t4.out" 2>&1; then
  fail "T4 expected non-zero exit on failure"
else
  mail_count="$(grep -c -- "---MAIL-END---" "$MAILBOX" || true)"
  if grep -q "ERROR: one or more mirror steps failed" "$TMP/t4.out" \
    && [[ "$mail_count" -eq 1 ]] \
    && grep -q -- "--to dev@dtcdev.click" "$MAILBOX" \
    && grep -q "one or more mirror steps failed" "$MAILBOX"; then
    pass "T4 failing run sends 1 alert to dev@dtcdev.click"
  else
    fail "T4 alert assertions failed (mail_count=$mail_count)"; cat "$TMP/t4.out"; cat "$MAILBOX"
  fi
fi

# T5: contabo-obs dump dir not there yet -> WARN only, run still succeeds, 0 alerts
: > "$MAILBOX"
if FAIL_RSYNC_UMAMI=1 SSH_TEST_RC=1 bash "$SYNC" >"$TMP/t5.out" 2>&1 \
  && grep -q "WARN: no dump dir yet on contabo-obs" "$TMP/t5.out" \
  && grep -q "ALL_DONE" "$TMP/t5.out" && [[ ! -s "$MAILBOX" ]]; then
  pass "T5 missing contabo-obs dump dir is a WARN, not a failure"
else
  fail "T5 missing contabo-obs dump dir"; cat "$TMP/t5.out"; cat "$MAILBOX"
fi

# T6: contabo-obs unreachable (ssh 255) must NOT be downgraded to the WARN
: > "$MAILBOX"
if FAIL_RSYNC_UMAMI=1 SSH_TEST_RC=255 bash "$SYNC" >"$TMP/t6.out" 2>&1; then
  fail "T6 expected non-zero exit when contabo-obs is unreachable"; cat "$TMP/t6.out"
elif grep -q "rsync failed for dumps (contabo-obs; dir check rc=255)" "$TMP/t6.out" \
  && ! grep -q "WARN: no dump dir yet" "$TMP/t6.out" \
  && [[ "$(grep -c -- "---MAIL-END---" "$MAILBOX" || true)" -eq 1 ]]; then
  pass "T6 unreachable contabo-obs fails the run and sends 1 alert"
else
  fail "T6 unreachable contabo-obs assertions failed"; cat "$TMP/t6.out"; cat "$MAILBOX"
fi

# T7: monthly umami archive from the T3 mirror tree + real prune keeps it forever
ARCHIVE="$REPO/backups/umami-monthly-archive.sh"
ARCH_FILE="$TMP/sb/s3/coolify/postgres-archive/pg-umami/umami/2026/12/umami-pg-umami-20261220T0123+0000.dump.gz"
DAILY_FILE="$TMP/sb/s3/coolify/postgres/pg-umami/umami/2026/12/20/umami-pg-umami-20261220T0123+0000.dump.gz"
: > "$MAILBOX"
if MONTH=2026/12 S3_WRITER_ENV="$TMP/no-such.env" bash "$ARCHIVE" >"$TMP/t7a.out" 2>&1 \
  && grep -q "ALL_DONE month=2026/12" "$TMP/t7a.out" \
  && grep -q "WARN: no S3 writer env" "$TMP/t7a.out" \
  && cmp -s "$DAILY_FILE" "$ARCH_FILE" \
  && MONTH=2026/12 S3_WRITER_ENV="$TMP/no-such.env" bash "$ARCHIVE" >"$TMP/t7b.out" 2>&1 \
  && grep -q "EXISTS month=2026/12" "$TMP/t7b.out"; then
  touch -d '400 days ago' "$ARCH_FILE" "$DAILY_FILE"
  if STORAGEBOX_ROOT="$TMP/sb" bash "$REPO/backups/prune-storagebox.sh" --apply --keep-days 30 >"$TMP/t7c.out" 2>&1 \
    && [[ -f "$ARCH_FILE" && ! -e "$DAILY_FILE" ]] && [[ ! -s "$MAILBOX" ]]; then
    pass "T7 monthly archive written once, idempotent, never pruned"
  else
    fail "T7 prune touched the archive or kept the expired daily dump"; cat "$TMP/t7c.out"
  fi
else
  fail "T7 monthly archive run failed"; cat "$TMP/t7a.out" "$TMP/t7b.out" 2>/dev/null
fi

# T8: CP rsync partial (rc 23, files staged) + one-off premig dump -> WARN, run succeeds, marker written
: > "$MAILBOX"; rm -f "$TMP/sb/s3/.last-sync"
if CP_RSYNC_RC=23 WITH_PREMIG=1 bash "$SYNC" >"$TMP/t8.out" 2>&1 \
  && grep -q "WARN: rsync partial for control-plane contabo-a-163 (rc=23" "$TMP/t8.out" \
  && grep -q "skip one-off snapshot: website-premig-20261214T155119Z.dump.gz" "$TMP/t8.out" \
  && ! grep -q "ERROR" "$TMP/t8.out" \
  && [[ -f "$TMP/sb/s3/.last-sync" ]] && [[ ! -s "$MAILBOX" ]]; then
  pass "T8 partial CP rsync + premig dump no longer fail the mirror"
else
  fail "T8 partial CP rsync assertions failed"; cat "$TMP/t8.out"; cat "$MAILBOX"
fi

# T9: CP rsync rc 23 with nothing staged, or other rc -> still a failure
rm -rf "$TMP"/staging/cp-contabo-a-163
: > "$MAILBOX"
if CP_RSYNC_RC=23 CP_STAGE_FILES=0 bash "$SYNC" >"$TMP/t9.out" 2>&1; then
  fail "T9 expected failure when CP rsync stages nothing"
elif grep -q "ERROR: rsync failed for control-plane contabo-a-163 (rc=23)" "$TMP/t9.out"; then
  pass "T9 CP rsync with nothing staged still fails"
else
  fail "T9 assertions failed"; cat "$TMP/t9.out"
fi

# T10: live control-plane dump is mirrored from contabo-ci-2 via sudo rsync
CP_OUT="$TMP/sb/s3/coolify/control-plane/contabo-ci-2/2026/12/24/coolify-db-contabo-ci-2-20261224T0330+0100.dump.gz"
: > "$MAILBOX"
if bash "$SYNC" >"$TMP/t10.out" 2>&1 \
  && grep -q "rsync ok control-plane contabo-ci-2 (1 staged)" "$TMP/t10.out" \
  && [[ -f "$CP_OUT" && ! -s "$MAILBOX" ]]; then
  pass "T10 contabo-ci-2 coolify-db dump mirrored"
else
  fail "T10 contabo-ci-2 dump not mirrored"; cat "$TMP/t10.out"; cat "$MAILBOX"
fi

# T11: no fresh coolify-db dump from the live control plane -> failure + 1 alert
rm -rf "$TMP"/staging/cp-contabo-ci-2
: > "$MAILBOX"
if NO_CP_DUMP=1 bash "$SYNC" >"$TMP/t11.out" 2>&1; then
  fail "T11 expected failure without a fresh coolify-db dump"
elif grep -q "no coolify-db dump younger than 36h from contabo-ci-2" "$TMP/t11.out" \
  && [[ "$(grep -c -- "---MAIL-END---" "$MAILBOX" || true)" -eq 1 ]]; then
  pass "T11 missing control-plane dump fails the run and alerts"
else
  fail "T11 assertions failed"; cat "$TMP/t11.out"; cat "$MAILBOX"
fi

# T12: live website DB (pg-website on contabo-c) is mirrored nested, in place
WEB_OUT="$TMP/sb/s3/coolify/postgres/pg-website/website/2026/12/24/website-pg-website-20261224T023001+0100.dump.gz"
: > "$MAILBOX"
if bash "$SYNC" >"$TMP/t12.out" 2>&1 \
  && grep -q "rsync ok pg-website (contabo-c: 1 dumps on Storagebox)" "$TMP/t12.out" \
  && grep -q "pg-website newest dump: coolify/postgres/pg-website/website/2026/12/24/website-pg-website-20261224T023001+0100.dump.gz (4096 bytes)" "$TMP/t12.out" \
  && [[ -f "$WEB_OUT" && ! -s "$MAILBOX" ]]; then
  pass "T12 contabo-c pg-website dump mirrored"
else
  fail "T12 pg-website dump not mirrored"; cat "$TMP/t12.out"; cat "$MAILBOX"
fi

# T13: the pull succeeds but the newest website dump is 40h old -> failure + 1 alert
# (the retired contabo-a source stayed "green" this way for 8 days).
for mode in stale none; do
  rm -rf "$TMP/sb/s3/coolify/postgres/pg-website"
  : > "$MAILBOX"; rm -f "$TMP/sb/s3/.last-sync"
  if WEBSITE_DUMP="$mode" bash "$SYNC" >"$TMP/t13.out" 2>&1; then
    fail "T13 expected failure with website dump=$mode"; cat "$TMP/t13.out"
  elif grep -q "ERROR: no website dump younger than 36h from contabo-c (pg-website)" "$TMP/t13.out" \
    && [[ ! -e "$TMP/sb/s3/.last-sync" ]] \
    && [[ "$(grep -c -- "---MAIL-END---" "$MAILBOX" || true)" -eq 1 ]]; then
    pass "T13 website dump=$mode fails the run, keeps the marker stale and alerts"
  else
    fail "T13 assertions failed (dump=$mode)"; cat "$TMP/t13.out"; cat "$MAILBOX"
  fi
done

# T14: contabo-c unreachable -> failure + 1 alert
rm -rf "$TMP/sb/s3/coolify/postgres/pg-website"
: > "$MAILBOX"
if WEBSITE_DUMP=fail bash "$SYNC" >"$TMP/t14.out" 2>&1; then
  fail "T14 expected failure when the contabo-c rsync fails"; cat "$TMP/t14.out"
elif grep -q "ERROR: rsync failed for pg-website (contabo-c, rc=12)" "$TMP/t14.out" \
  && [[ "$(grep -c -- "---MAIL-END---" "$MAILBOX" || true)" -eq 1 ]]; then
  pass "T14 failed contabo-c rsync fails the run and alerts"
else
  fail "T14 assertions failed"; cat "$TMP/t14.out"; cat "$MAILBOX"
fi

echo "=== $PASS passed, $FAILN failed ==="
[[ "$FAILN" -eq 0 ]]
