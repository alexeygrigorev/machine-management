#!/usr/bin/env bash
# Tests for backups/check-coolify-native-s3-retention.sh (Hub intake 2a0450ad).
# - Live-like fixture (amount_s3 30/14) must MISMATCH (exit 1)
# - Fixed fixture (triple-zero S3) must pass (exit 0)
# - Disabled schedules and save_s3=false rows must be ignored
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
CHECK="$REPO/backups/check-coolify-native-s3-retention.sh"

PASS=0
FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }

# T1: syntax
if bash -n "$CHECK"; then
  pass "T1 syntax ok"
else
  fail "T1 syntax"
fi

# T2: live 2026-12-12 fixture (ids 2,3,4 arm native S3 delete) -> exit 1
LIVE_FIXTURE="1|ijoypycprguzifchjaywebmg|f|t|dtc|30|0|0|1
2|jxvrwgjsiw5d5fo7lsg5ly3z|t|t|dtc|30|0|0|7
3|rtrym7uzkkbfxkpz84wst0ht|t|t|cmp,aisl,website|14|0|0|2
4|i9y0quymjh2spyrgliinkeed|t|t|relay|14|0|0|2"
if printf '%s\n' "$LIVE_FIXTURE" | bash "$CHECK" --stdin >/tmp/mm-s3-ret-t2.log 2>&1; then
  fail "T2 live-like fixture should MISMATCH but exited 0"
else
  if grep -q "MISMATCH id=2" /tmp/mm-s3-ret-t2.log && grep -q "MISMATCH id=3" /tmp/mm-s3-ret-t2.log && grep -q "MISMATCH id=4" /tmp/mm-s3-ret-t2.log; then
    pass "T2 live-like fixture flags ids 2,3,4"
  else
    fail "T2 missing per-schedule MISMATCH lines: $(cat /tmp/mm-s3-ret-t2.log)"
  fi
fi

# T3: fixed fixture (triple-zero S3, local retention kept) -> exit 0
FIXED_FIXTURE="1|ijoypycprguzifchjaywebmg|f|t|dtc|30|0|0|1
2|jxvrwgjsiw5d5fo7lsg5ly3z|t|t|dtc|0|0|0|7
3|rtrym7uzkkbfxkpz84wst0ht|t|t|cmp,aisl,website|0|0|0|2
4|i9y0quymjh2spyrgliinkeed|t|t|relay|0|0|0|2"
if printf '%s\n' "$FIXED_FIXTURE" | bash "$CHECK" --stdin >/tmp/mm-s3-ret-t3.log 2>&1; then
  if grep -q "GUARD_OK" /tmp/mm-s3-ret-t3.log; then
    pass "T3 fixed fixture passes with GUARD_OK"
  else
    fail "T3 missing GUARD_OK: $(cat /tmp/mm-s3-ret-t3.log)"
  fi
else
  fail "T3 fixed fixture should pass but exited nonzero: $(cat /tmp/mm-s3-ret-t3.log)"
fi

# T4: disabled schedule with armed S3 retention is ignored (cleanup only runs enabled=true)
DISABLED_ONLY="1|ijoypycprguzifchjaywebmg|f|t|dtc|30|0|0|1"
if printf '%s\n' "$DISABLED_ONLY" | bash "$CHECK" --stdin >/tmp/mm-s3-ret-t4.log 2>&1; then
  pass "T4 disabled schedule ignored"
else
  fail "T4 disabled schedule should be ignored: $(cat /tmp/mm-s3-ret-t4.log)"
fi

# T5: save_s3=false with armed S3 retention is ignored (no S3 leg to clean)
NOS3_FIXTURE="5|aaaaaaaaaaaaaaaaaaaaaaaa|t|f|other|30|0|0|7"
if printf '%s\n' "$NOS3_FIXTURE" | bash "$CHECK" --stdin >/tmp/mm-s3-ret-t5.log 2>&1; then
  pass "T5 save_s3=false ignored"
else
  fail "T5 save_s3=false should be ignored: $(cat /tmp/mm-s3-ret-t5.log)"
fi

# T6: days-based S3 retention alone also arms native delete
DAYS_FIXTURE="6|bbbbbbbbbbbbbbbbbbbbbbbb|t|t|other|0|7|0|7"
if printf '%s\n' "$DAYS_FIXTURE" | bash "$CHECK" --stdin >/tmp/mm-s3-ret-t6.log 2>&1; then
  fail "T6 days_s3=7 should MISMATCH but exited 0"
else
  if grep -q "MISMATCH id=6" /tmp/mm-s3-ret-t6.log; then
    pass "T6 days_s3 retention flagged"
  else
    fail "T6 missing MISMATCH line: $(cat /tmp/mm-s3-ret-t6.log)"
  fi
fi

# T7: psql numeric formatting (0.0000000) counts as zero
NUMERIC_FIXTURE="7|cccccccccccccccccccccccc|t|t|other|0|0|0.0000000|7"
if printf '%s\n' "$NUMERIC_FIXTURE" | bash "$CHECK" --stdin >/tmp/mm-s3-ret-t7.log 2>&1; then
  if grep -q "GUARD_OK" /tmp/mm-s3-ret-t7.log; then
    pass "T7 numeric zero (0.0000000) accepted"
  else
    fail "T7 missing GUARD_OK: $(cat /tmp/mm-s3-ret-t7.log)"
  fi
else
  fail "T7 numeric zero should pass: $(cat /tmp/mm-s3-ret-t7.log)"
fi

echo "----"
echo "passed=${PASS} failed=${FAILN}"
[[ "$FAILN" -eq 0 ]]
