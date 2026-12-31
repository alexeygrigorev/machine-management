# Weekly stored-backup restore drill (RTO drill) — t1119u

**Timezone:** Europe/Berlin  
**Schedule:** **Sundays 05:30** (`CRON_TZ=Europe/Berlin`) on the **Hetzner** operator box.  
**Why that slot:** after the Contabo nightly logical dumps (02:30) **and** the 04:30 Storagebox mirror, so the drill restores this morning's mirrored dumps; quiet before Monday.

> History: until 2026-12-11 this drill (Sundays 04:30) took **fresh** dumps from live Contabo and restored those — it proved restore mechanics and RTO but never proved the **stored** backups were restorable, and it skipped `biz_metrics` (audit-2026-12-03 P1/P3). The 2026-12-11 rewrite restores the **mirrored backup artifacts** instead, covers every dumped DB including `biz_metrics` and Umami, and asserts per-DB census + row counts.

## What it does

1. Locates the **latest daily dump of every active database** in the Storagebox S3 mirror (`~/storagebox/backups/s3/coolify/postgres/<stack>/<db>/…`): `pg-shared` → aisl, biz_metrics, dataqna, boulder_plan, solo_ai_berlin (`cmp` dropped 2026-12-14 after final archive; see `backups/README.md`), `pg-website` (contabo-c, the live website DB; until 2026-12-24 the drill restored the copy left in `pg-shared`) → website, `pg-relay` → relay/**relay_dev**, `pg-umami` (contabo-obs) → umami. Falls back to a direct S3 read only if a DB has no mirror file and S3 is readable with existing access.
2. Rejects any backup older than **26 h** (the daily-dump RPO) — a stale artifact fails the drill and pages, it never counts as a pass.
3. Restores all dumps into a throwaway Postgres (local socket, no published port, bind-mounted `/dumps:ro`, `wal_level=minimal`), **one DB at a time**, recording **per-DB wall seconds and total RTO**, capturing each DB's size/schema/key-table census and immediately dropping that DB (`DROP_AFTER_CENSUS=1`) so peak disk usage is bounded by the single largest database (`relay`) rather than the sum of all databases, using whichever of `$STAGE` or Docker's data-root has more free space.
4. Per-DB sanity: at least one table in a non-system schema, `pg_database_size`, and `count(*)` of key tables compared both with the previous drill (state file `~/.local/state/dr-fast-pg-raise/rowcounts.env`) and with a live read-only count on Contabo. Warn on ≥ 20 % drop, FAIL + alert on ≥ 50 % drop.
5. Pushes metrics via `contingency/push-dr-raise-metrics.sh`: **direct** POST to Hetzner-local VM (`$VM_URL`, default `http://127.0.0.1:8428`, 400d retention) **plus** SSH relay to contabo-a for its obs VMUI. New series since the rewrite: `dr_fast_pg_raise_db_restore_seconds{db}`, `dr_fast_pg_raise_backup_age_seconds{db}` (existing `rto_seconds`, `db_bytes`, `last_success/last_run_unixtime`, `ok` unchanged — the dead-man keeps working).
6. Alerts via the existing Relay path (`dev@dtcdev.click`) on restore failure, stale backup, or alert-level row-count drop. The 8-day dead-man (`dr-raise-stale-check`) stays as backstop.
7. Tears down the throwaway container/volume (`TEARDOWN=1` default).

**Hard guards:** no CF/DNS flip, no Coolify prod restart, no RDS touch. Read-only towards production databases (dump artifacts + SELECT counts only). The weekly container uses its local socket through `docker exec`.

Override key tables per DB with `KEY_TABLES_<DB>`. Entries may be bare
table names or schema-qualified names such as `dataqna.items`. The current
and previous count files use literal keys such as `dataqna.dataqna.items`.

| DB | Key tables |
|----|------------|
| aisl | `email_app_emaillog`, `analytics_useractivity` |
| website | `courses_cmphistoryclaim`, `courses_answer` |
| biz_metrics | `metric_daily` |
| dataqna | `dataqna.items dataqna.writer` |
| boulder_plan | `boulder.migration boulder.items` |
| solo_ai_berlin | `solo_v1.imported_snapshot solo_v1.applications` |
| opsworkbox | `app.items app.journal` |
| relay | `email_events`, `contacts` |
| relay_dev | `email_events` |
| umami | `website_event`, `session` |

The installer also provides `/usr/local/lib/dr-fast-pg-raise/backups/coolify-pg-replay.sh` for physical recovery. It reads the WAL segment size from the base backup, checks continuity on one timeline, and decompresses archived segments on demand. `REPLAY_TIMEOUT` defaults to 1,800 seconds. Set `WORKDIR` to a dedicated empty scratch directory with room for the extracted base and compressed WAL.

## Scripts

| Path | Role |
|------|------|
| `contingency/fast-pg-raise.sh` | Core raise (pinned `postgres:16.15-alpine`); `SEQUENTIAL=1` restores one DB at a time and writes `$LOGDIR/per-db-times.txt` |
| `contingency/weekly-fast-pg-raise.sh` | Orchestrator (mirror locate → age check → raise → census → metrics/alerts → teardown) |
| `contingency/push-dr-raise-metrics.sh` | VM import helper (also takes `DB_TIMES_FILE`, `DB_AGES_FILE`) |
| `contingency/weekly-fast-pg-raise.cron` | Hetzner `/etc/cron.d/` unit, Sundays 05:30 (runs the stable copy) |
| `contingency/mirror-dr-raise-metrics.sh` | Hourly copy of the newest DR series Hetzner VM → contabo-a VM (obs vmui) |
| `contingency/dr-raise-metrics-mirror.cron` | Hetzner `/etc/cron.d/` unit, hourly :17 |
| `contingency/install-weekly-fast-pg-raise.sh` | `sudo` on Hetzner: stable copy in `/usr/local/lib/dr-fast-pg-raise/` + both crons |
| `monitors/dr-raise-stale-check.sh` | 8-day dead-man → email |
| `monitors/dr-raise-stale-check.cron` | Hetzner daily 09:00 (loopback VM) |

Cron runs the stable copy, **never a git checkout**: until 68147e6c the unit
pointed at `~/git/machine-management`, which lagged origin/main by 100+
commits, so the Sunday run would have used a push script without the local
VM leg. Re-run `sudo ./contingency/install-weekly-fast-pg-raise.sh` from a
fresh origin/main worktree after changing any of these scripts
(`/usr/local/lib/dr-fast-pg-raise/REVISION` records the deployed SHA).

## Metrics (VictoriaMetrics)

| Metric | Meaning |
|--------|---------|
| `dr_fast_pg_raise_rto_seconds{host,result}` | Wall-clock RTO of last run (sum of sequential per-DB restores) |
| `dr_fast_pg_raise_db_restore_seconds{host,db}` | Per-DB restore wall seconds |
| `dr_fast_pg_raise_backup_age_seconds{host,db}` | Age of the restored backup artifact at drill time |
| `dr_fast_pg_raise_last_success_unixtime{host}` | Unix time of last **pass** |
| `dr_fast_pg_raise_ok{host}` | 1 pass / 0 fail |
| `dr_fast_pg_raise_db_bytes{host,db}` | Restored DB size bytes |
| `dr_fast_pg_raise_last_run_unixtime{host,result}` | Last attempt (pass or fail) |

**vmui** (WireGuard): `http://10.100.0.1:8428/vmui/`

On the contabo-a obs vmui the series come from the hourly mirror (its own VM
keeps ~2d); the Hetzner loopback VM `127.0.0.1:8428` is the 400d source of truth.
The mirror writes one sample per hour, so a bare instant query (vmui Table/JSON
tab) is empty for most of the hour; the Graph tab is continuous. RTO + last
success age at a glance, any tab: `last_over_time(dr_fast_pg_raise_rto_seconds[2h])`
and `time() - max(last_over_time(dr_fast_pg_raise_last_success_unixtime[2h]))`.

Example queries:

```
dr_fast_pg_raise_rto_seconds
dr_fast_pg_raise_db_restore_seconds
dr_fast_pg_raise_backup_age_seconds
dr_fast_pg_raise_last_success_unixtime
dr_fast_pg_raise_db_bytes
time() - max(max_over_time(dr_fast_pg_raise_last_success_unixtime[8d]))
```

Note: VM default `search.latencyOffset` ≈ 30s — wait briefly after push before instant queries.

## Alert

`monitors/dr-raise-stale-check.sh` on **Hetzner**, querying the local 400d
source VM (the old Contabo schedule was disabled on 2026-11-03 because it ran
an obsolete script against the 2d VM). For read-only verification, run
`DRY_RUN=1 bash monitors/dr-raise-stale-check.sh` — queries only, sends no
mail, changes no state:

- Fires if metric **missing** or age **> 691200 s (~8 days)**.
- Searches samples over `STALE_SECONDS` (`[691200s]`, equivalent to `[8d]` by
  default). Weekly push metrics disappear from instant-query lookback between
  runs; the range keeps successes visible throughout the existing stale window.
- Distinguishes **"no attempts recorded"** (both `last_success` and
  `last_run` missing) from **"recent attempts but no success"** (a fresh
  `last_run` with stale/missing `last_success`, i.e. the raise runs but
  fails) — see `monitors/tests/test-dr-raise-missing-vs-failed.sh`.
- Email `ALERT_TO` via Relay (sender `alerts@dtcdev.click`); RECOVERED and non-production state dirs go to `dev@dtcdev.click` only.
- Deduped to at most once per day while still failing; sends RECOVERED on clear.

Direct failure alerts (no 8-day wait) come from `weekly-fast-pg-raise.sh`
itself via `monitors/relay-alert-lib.sh`: restore failure, stale backup
(> 26 h), or alert-level (≥ 50 %) row-count drop page `ALERT_TO`
(default `dev@dtcdev.click`) immediately with the drill report attached.

Read-only proof on Hetzner (queries the loopback VM; sends no mail and changes no state):

```bash
sudo DRY_RUN=1 /usr/local/sbin/dr-raise-stale-check.sh
```

Exit 0 means fresh; exit 1 still means missing/unreadable or stale. Regression
checks: `bash monitors/tests/test-dr-raise-stale-check.sh`.

## Install

```bash
# Hetzner, from a fresh origin/main worktree (never the shared checkout)
sudo ./contingency/install-weekly-fast-pg-raise.sh   # stable copy + weekly + mirror crons
sudo ./monitors/install-dr-raise-stale-check.sh       # stale-check cron + env (no secrets)
cat /usr/local/lib/dr-fast-pg-raise/REVISION          # deployed SHA

# Contabo's obsolete stale-check cron was disabled on 2026-11-03; the
# authoritative scheduled check is on Hetzner against its local 400d VM.
```

Manual one-shot (does not conflict with t1118u ports):

```bash
TEARDOWN=1 /usr/local/lib/dr-fast-pg-raise/contingency/weekly-fast-pg-raise.sh
```

## Locking (single owner — fixed 2026-10-27)

- **Owner:** `contingency/weekly-fast-pg-raise.sh` itself (`flock -n` on
  `$LOCK`, default `/tmp/weekly-fast-pg-raise.lock`, held for the whole run).
- **Cron** (`weekly-fast-pg-raise.cron`) calls the script directly with NO
  outer `flock`. The 2026-10-22→25 outage was a double lock: cron held the
  same file via `/usr/bin/flock -n`, so the script's inner `flock -n 9`
  always failed and every Sunday run logged `another weekly raise is
  running` and exited 0 without doing anything.
- **Contended run** (a second instance while one holds the lock): logs
  `SKIP: another weekly raise is running (lock contended on ...)` and exits
  **75** (`EX_TEMPFAIL`). It exits before the locate/raise stages, so it never
  pushes metrics and `last_success.env` is untouched — a no-op is
  distinguishable from `done result=pass` (exit 0).

## History

- Real-data raise first proved **~26 s** RTO 2026-10-22 (cmp 393 MB / aisl 133 MB / relay 270 MB / website 18 MB). Metrics were seeded from that success so the dead-man did not false-alert before the first Sunday cron.
- Fresh-dump era passes: 11-02 31 s, 11-08 31 s, 11-15 59 s, **11-22 FAIL** (rc=125, docker port bind), 11-27 manual 110 s, 11-29 92 s, 12-06 119 s.
- 2026-12-11: switched to stored-artifact mode (this doc) — first run against the mirror restores all 7 DBs incl. `biz_metrics` + Umami with per-DB census; see `backups/README.md` for the Umami job and monthly archive.
