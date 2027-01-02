#!/usr/bin/env bash
# Offline test for the website database target guard (check_website_db_target
# in coolify-healthcheck.sh). Runs the real script with a stub docker that
# returns canned `inspect`, `SHOW DATABASES` and `pg_is_in_recovery()` output.
# 2026-12-15: a pooler recreated with PGB_UPSTREAM_HOST=10.100.0.2 (retired
# primary) wrote production data to the old database; that state must be red.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../coolify-healthcheck.sh"
PASS=0; FAILN=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAILN=$((FAILN+1)); echo "FAIL: $1"; }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  start|restart|rm|stop|kill|run|create) echo "stub docker: mutating call forbidden: $*" >&2; exit 99 ;;
  ps)
    for a in "$@"; do [[ "$a" == "-aq" ]] && { [[ "${STUB_PS_RC:-0}" == 0 ]] || exit 1; echo c1; exit 0; }; done
    exit 0 ;;
  inspect)
    # The first STUB_VANISH inspects lose a container: survivors on stdout, rc 1.
    n=$(( $(cat "$STATE_DIR/inspects" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$STATE_DIR/inspects"
    if (( n <= ${STUB_VANISH:-0} )); then
      printf '%s\n' "${STUB_SURVIVORS:-}"; echo "Error: No such object: c1" >&2; exit 1
    fi
    printf '%s\n' "${STUB_INSPECT:-}"; exit 0 ;;
  exec)
    for a in "$@"; do
      case "$a" in
        'SHOW DATABASES') [[ "${STUB_SHOW_RC:-0}" == 0 ]] || { echo "psql: error"; exit 2; }
                          printf '%s\n' "${STUB_SHOW:-}"; exit 0 ;;
        *pg_is_in_recovery*) [[ "${STUB_RECOVERY_RC:-0}" == 0 ]] || { echo "psql: error: connection refused"; exit 2; }
                             echo "${STUB_RECOVERY:-f}"; exit 0 ;;
      esac
    done
    exit 0 ;;
esac
exit 0
STUB
for b in curl msmtp sendmail; do printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/$b"; done
chmod +x "$TMP/bin/"*
run() { # env assignments... -> output
  local st; st="$(mktemp -d "$TMP/st.XXXX")"
  env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" COOLIFY_HEALTHCHECK_ENV_FILE=/nonexistent \
    STATE_DIR="$st" LOCK_FILE="$st/lock" LOG_FILE="$st/log" SKIP_PG_SHARED=1 SKIP_PG_RELAY=1 \
    SKIP_BACKUP_CHECKS=1 SKIP_DISK_CHECK=1 SKIP_PUBLIC_HTTP_CHECKS=1 SKIP_CREATED_CHECK=1 \
    ALERT_TO=dev@example.invalid RELAY_ALERTS_URL= SES_SMTP_HOST= "$@" bash "$SCRIPT" 2>&1 || true
}
expect() { # label pattern output
  if grep -qE "$2" <<<"$3"; then pass "$1"; else fail "$1 (want /$2/)"; echo "$3" | tail -5; fi
}
refuse() { # label pattern output
  if grep -qE "$2" <<<"$3"; then fail "$1 (unexpected /$2/)"; echo "$3" | tail -5; else pass "$1"; fi
}

SECRET='s3cr3t-P@ss/w0rd'
web() { # name status host:port db
  printf '@@c /%s %s\nPATH=/usr/bin\nDATABASE_URL=postgresql://website_app:%s@%s/%s\nREAD_DATABASE_URL=\nDATABASE_POOL_MODE=\n' "$1" "$2" "$SECRET" "$3" "$4"
}
pooler() { # name status upstream_host read_host
  printf '@@c /%s %s\nPGB_DB_NAME=website\nPGB_DB_PASSWORD=%s\nPGB_UPSTREAM_HOST=%s\nPGB_UPSTREAM_PORT=5432\n' "$1" "$2" "$SECRET" "$3"
  [[ -z "${4:-}" ]] || printf 'PGB_READ_HOST=%s\nPGB_READ_PORT=5432\n' "$4"
}
show() { # host
  printf 'pgbouncer||6432|pgbouncer|pgbouncer|2\nwebsite|%s|5432|website||16\nwebsite_replica|pg-website|5432|website||16\nwebsite_session|%s|5432|website||2\n' "$1" "$1"
}
ON=(WEBSITE_DB_PRIMARY=pg-website)

o=$(run STUB_INSPECT="$(web web-1 running pg-website:5432 website)")
expect "unset -> SKIP" 'SKIP check=website-db-target \(WEBSITE_DB_PRIMARY unset' "$o"

# today's production: web and worker straight to the primary, no pooler
o=$(run "${ON[@]}" STUB_INSPECT="$(web web-1 running pg-website:5432 website; web worker-1 running pg-website:5432 website)")
expect "direct to primary -> OK" 'OK check=website-db-target: 2 running consumer\(s\) and no running pooler target pg-website:5432; pg-website is primary' "$o"
expect "direct to primary -> ALL_OK" 'ALL_OK' "$o"

# consumers through a pooler that points at the primary (saved env and live)
good="$(web web-1 running website-pgbouncer-prod:6432 website; pooler pgb-prod running pg-website pg-website)"
o=$(run "${ON[@]}" STUB_INSPECT="$good" STUB_SHOW="$(show pg-website)")
expect "pooler to primary -> OK" 'OK check=website-db-target: 1 running consumer\(s\) and pgb-prod target pg-website:5432' "$o"

# 2026-12-15: pooler recreated with the stale saved upstream
stale="$(web web-1 running website-pgbouncer-prod:6432 website; pooler pgb-prod running 10.100.0.2)"
o=$(run "${ON[@]}" STUB_INSPECT="$stale" STUB_SHOW="$(show 10.100.0.2)")
expect "stale pooler env -> FAIL" 'FAIL check=website-db-target: expected pg-website:5432: pgb-prod\(running\):PGB_UPSTREAM->10.100.0.2:5432;' "$o"
expect "stale pooler live config -> FAIL" 'pgb-prod:live website->10.100.0.2:5432; pgb-prod:live website_session->10.100.0.2:5432;' "$o"
expect "stale pooler -> CHECKS_FAILED" 'CHECKS_FAILED' "$o"
refuse "no credential in output" 's3cr3t|P@ss|w0rd' "$o"

# live config fixed by hand, saved env still stale: a restart re-renders it
o=$(run "${ON[@]}" STUB_INSPECT="$stale" STUB_SHOW="$(show pg-website)")
expect "stale env behind a fixed live config -> FAIL" 'FAIL check=website-db-target: expected pg-website:5432: pgb-prod\(running\):PGB_UPSTREAM->10.100.0.2:5432;$' "$o"

# saved env right, live config edited to the retired host
o=$(run "${ON[@]}" STUB_INSPECT="$good" STUB_SHOW="$(show 10.100.0.2)")
expect "live config wrong -> FAIL" 'FAIL check=website-db-target: expected pg-website:5432: pgb-prod:live website->10.100.0.2:5432;' "$o"

o=$(run "${ON[@]}" STUB_INSPECT="$good" STUB_SHOW_RC=2)
expect "pooler console unreadable -> FAIL" 'FAIL check=website-db-target: .*pgb-prod:live config unreadable \(rc=2\);' "$o"

# a stopped pooler with the stale target is one docker start away
o=$(run "${ON[@]}" STUB_INSPECT="$(web web-1 running pg-website:5432 website; pooler pgb-old exited 10.100.0.2)")
expect "stopped stale pooler -> FAIL" 'FAIL check=website-db-target: expected pg-website:5432: pgb-old\(exited\):PGB_UPSTREAM->10.100.0.2:5432;' "$o"

o=$(run "${ON[@]}" STUB_INSPECT="$(web web-1 running pg-website:5432 website; pooler pgb-prod running pg-website pg-standby-shared)" STUB_SHOW="$(show pg-website)")
expect "read alias elsewhere -> FAIL" 'FAIL check=website-db-target: .*pgb-prod\(running\):PGB_READ->pg-standby-shared:5432;' "$o"

# an app container pointed straight at the retired primary
o=$(run "${ON[@]}" STUB_INSPECT="$(web web-1 running pg-website:5432 website; web worker-1 running 10.100.0.2:5432 website)")
expect "direct to retired primary -> FAIL" 'FAIL check=website-db-target: expected pg-website:5432: worker-1\(running\):DATABASE_URL->10.100.0.2:5432/website;' "$o"
refuse "no credential in output (direct)" 's3cr3t|P@ss|w0rd' "$o"

# other databases on the host are not this check's business
o=$(run "${ON[@]}" STUB_INSPECT="$(web web-1 running pg-website:5432 website; web dev-web running 10.100.0.2:5432 website_dev)")
expect "website_dev elsewhere ignored -> OK" 'OK check=website-db-target: 1 running consumer' "$o"

o=$(run "${ON[@]}" STUB_INSPECT="$(web web-1 running pg-website:5432 website)" STUB_RECOVERY=t)
expect "primary in recovery -> FAIL" 'FAIL check=website-db-target: .*pg-website is in recovery \(a standby, not the primary\);' "$o"

o=$(run "${ON[@]}" STUB_INSPECT="$(web web-1 running pg-website:5432 website)" STUB_RECOVERY_RC=2)
expect "primary unreachable -> FAIL" 'FAIL check=website-db-target: .*primary pg-website did not answer \(rc=2\)' "$o"

o=$(run "${ON[@]}" STUB_INSPECT="$(web dev-web running pg-website:5432 website_dev)")
expect "no consumer -> FAIL" "FAIL check=website-db-target: .*no running container has a DATABASE_URL for 'website'" "$o"

o=$(run "${ON[@]}" STUB_PS_RC=1)
expect "docker not answering -> FAIL" 'FAIL check=website-db-target: cannot list containers' "$o"

# 2027-01-02: a deploy removed a container between `docker ps` and `docker inspect`
survivor="$(web web-1 running pg-website:5432 website)"
o=$(run "${ON[@]}" STUB_VANISH=1 STUB_SURVIVORS="$survivor" STUB_INSPECT="$survivor
$(web worker-2 running pg-website:5432 website)")
expect "container vanished before inspect -> OK on a fresh snapshot" 'OK check=website-db-target: 2 running consumer\(s\)' "$o"
refuse "vanished container does not page" 'FAIL check=website-db-target' "$o"

o=$(run "${ON[@]}" STUB_VANISH=1 STUB_SURVIVORS="$survivor" STUB_INSPECT="$survivor
$(web worker-2 running 10.100.0.2:5432 website)")
expect "stale replacement container after a vanish -> FAIL" 'FAIL check=website-db-target: expected pg-website:5432: worker-2\(running\):DATABASE_URL->10.100.0.2:5432/website;' "$o"

o=$(run "${ON[@]}" STUB_VANISH=99 STUB_INSPECT="$survivor")
expect "inspect failing every time -> FAIL" 'FAIL check=website-db-target: cannot list containers' "$o"

# alert-only: nothing mutating, exec only for the two read-only queries
if sed -n '/^website_db_target_records()/,/^# ---- run ----/p' "$SCRIPT" | grep -vE '^\s*#' | grep -Eq 'docker (start|restart|rm|stop|kill|run|create) '; then
  fail "alert-only violated"
else
  pass "alert-only (no mutating docker call)"
fi
grep -qF 'valid_checks["website-db-target"]=1' "$SCRIPT" && pass "prune keeps website-db-target state" || fail "prune valid_checks missing website-db-target"

echo "passed=$PASS failed=$FAILN"
[[ "$FAILN" -eq 0 ]]
