#!/usr/bin/env bash
# Targeted unit tests for backups/storagebox-sync.sh:
# - Flat rsync skips subdirectories (e.g. chmod 000 manual-* dirs) without Permission denied
# - Symlinked staging directories (dumps, base) are mapped into Storagebox tree
# - Failing mirror run logs ERROR: one or more mirror steps failed and sends 1 alert to dev@dtcdev.click
# - Passing mirror run writes .last-sync, logs ALL_DONE, and sends 0 alerts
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
# Populate staged dump on dumps call to test symlinked staging traversal
if [[ "$*" == *"/var/backups/coolify-postgres/"* ]]; then
  dest="${*: -1}"
  printf 'hello-dump' > "${dest%/}/website-pg-shared-20261208T0230+0100.dump.gz"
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
  if grep -q "ALL_DONE contabo-direct mirror + edge-tls + prune" "$TMP/t3.out" \
    && grep -q "rsync ok dumps (1 staged)" "$TMP/t3.out" \
    && [[ -f "$TMP/sb/s3/coolify/postgres/pg-shared/website/2026/12/08/website-pg-shared-20261208T0230+0100.dump.gz" ]] \
    && [[ -f "$TMP/sb/s3/.last-sync" ]] \
    && [[ ! -s "$MAILBOX" ]]; then
    pass "T3 passing run maps symlinked staging and sends 0 alerts"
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

echo "=== $PASS passed, $FAILN failed ==="
[[ "$FAILN" -eq 0 ]]
