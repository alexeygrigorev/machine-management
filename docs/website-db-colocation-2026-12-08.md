# Moving the datatalks.club database next to the web (contabo-b -> contabo-a), 2026-12-08

Hub intake: `78768c42-83fe-4579-884c-f4db9b39881f`. Decision: Alexey, 2026-12-08, option (3) of intake `0ca13688`
("zero downtime, closely monitor, backup before"). Why: [contabo-hidden-steal-2026-12-08.md](contabo-hidden-steal-2026-12-08.md).

## Status

| Phase | State |
| --- | --- |
| 0 inventory | done, **two gate findings** (below). Design as briefed (logical replication) cannot start. |
| 1 backup | done and test-restored (below) |
| decision | 2026-12-08 18:00 CET: revised design **(a)** approved; (b) pg-shared restart and (c) write pause not approved |
| 2 standby on A | **done** 2026-12-08 17:07 UTC: `pg-website` streaming from `pg-shared` (below) |
| 3 consistency + lag | **done**: 200/200 tables identical (counts and full-row hashes); lag record below; monitored |
| rehearsal, cutover | **prepared, not executed**: [runbook](../deployments/website-db-move/RUNBOOK.md). Waits for the website PgBouncer step (intake `2c77c9e3`) live + 24 h soak; cutover 02:00-04:00 CET the night after |

## Inventory (2026-12-08 16:35-17:00 UTC)

- Source `pg-shared` on contabo-b (container `ekm57uezdngrrscn0aqzidr8`): PostgreSQL 16.15, `wal_level=replica`,
  `archive_mode=on` (WAL spool, shipped to S3 every minute), 10 slots / 10 WAL senders, one physical slot
  `standby_163_shared` -> `pg-standby-shared` on contabo-a.
- `website` DB: 866 MB, 200 tables (all with a primary key), 141 sequences, no large objects, only `plpgsql`.
- Consumers: Coolify project `dtc-prod` on contabo-a: `website-production-rolling-web`, `-rolling-web-b`
  (`DATABASE_URL` -> `10.100.0.2:5432/website` over WireGuard and the `pg-shared-wg-bridge` socat; `READ_DATABASE_URL`
  -> `pg-standby-shared:5432/website`) and `website-production-worker`. Staging (`website-staging`, `website-dev-web`)
  uses `website_dev` on the same `pg-shared`.
- Read routing in the website: `core/db_router.py` sends safe GETs to `replica` and pins to the primary after a write
  until the standby has replayed the write's LSN. Connections persist for the worker's lifetime
  (`CONN_MAX_AGE=None`, no health checks).
- Other readers of the website DB's backups: nightly `coolify-pg-dump` 02:30 Europe/Berlin, `coolify-wal-shipper`
  every minute, weekly base backup, Hetzner `rds-export` 20:00 CET (glob
  `contabo-b:/var/backups/coolify-postgres/website-pg-shared-*.dump.gz`).

## Gate findings

1. **`wal_level=replica` on `pg-shared`.** Logical replication needs `wal_level=logical`, which only applies after a
   restart of `pg-shared`. That instance also serves CMP, AISL and biz_metrics, and the brief forbids restarting it.
2. **Persistent connections without health checks.** Django connects straight to `10.100.0.2:5432` and keeps the
   connection. Any switch of the write path breaks in-use connections (5xx errors), or leaves old replicas writing to B
   while new ones write to A (split brain). Table locks on B cannot hold writes for long: the app's `lock_timeout` is 5 s.

## Restart-free design (approved as option (a), 2026-12-08 18:00 CET)

1. **Target:** a dedicated physical streaming standby on contabo-a, `pg_basebackup` from `pg-shared` over WireGuard
   with its own slot (`website_a_target`), PG 16.15, `wal_level=logical`, listening on 127.0.0.1 and the website docker
   network only. No restart or config change on B. The copy is byte-exact, so website migrations apply automatically
   until the switch. Monitor slot retention on B (`pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)`) and alert
   above 5 GB.
2. **Write path first:** a website PR routes `DATABASE_URL` through PgBouncer on contabo-a in transaction mode
   (`DISABLE_SERVER_SIDE_CURSORS=True`, timeouts moved from startup `options` to `ALTER ROLE website_app SET ...`).
   It runs against B first and is left to soak.
3. **Switch:** `PAUSE website` (in-flight transactions finish; new queries wait instead of failing) -> wait until the
   target's `pg_last_wal_replay_lsn()` reaches B's `pg_current_wal_lsn()` -> `SELECT pg_promote()` -> create a logical
   slot and publication on the new primary -> repoint PgBouncer at the local primary, `RELOAD`, `RESUME`. Writes are
   held for about 1-3 s. `READ_DATABASE_URL` is removed, so all reads go to the local primary.
4. **Rollback source:** B's `website` stays untouched. A subscription on B (`copy_data=false`, from the promotion
   slot) keeps it current, so a rollback loses nothing. B as a subscriber needs no restart.
5. **Rehearsal:** promotion is one-way, so rehearse with a second throwaway standby and the staging stack
   (`website_dev`).

Expected gain: same-VM `SELECT 1` was p50 0.6-1.0, p95 3.1-5.8, p99 24-26 ms, against p50 7.5-9.8, p95 39-80,
p99 64-190 ms across VMs. contabo-a also loses CPU to hidden steal, so p99 < 20 ms may still fail after the move.

## Phase 1 backup record

Snapshot-consistent, taken 2026-12-08 16:35:38 UTC (snapshot LSN `39/9A1E91E0`) with
[`backups/website-premigration/backup-website-snapshot.sh`](../backups/website-premigration/backup-website-snapshot.sh):

| File (`/var/backups/website-premigration-78768c42/` on contabo-b, copy on contabo-a) | Size | sha256 |
| --- | --- | --- |
| `website-pg-shared-premigration-20261208T163538Z.dump` | 304,348,723 | `8b9d92e7...a7accd4` |
| `...dump.gz` (also in S3) | 301,283,960 | `db562dab...6f8` |
| `...globals.sql` (also in S3, 600 root) | 3,185 | `91fc1e49...e808` |

S3: `s3://dtc-coolify-backups-387546586013/coolify/postgres/pg-shared/website/2026/12/08/website-pg-shared-premigration-20261208T163538Z.{dump.gz,globals.sql}`.

Test restore with [`restore-test.sh`](../backups/website-premigration/restore-test.sh) into `pg-restore-test-78768c42`
(contabo-a, no network): exit 0, all 200 table row counts identical to the snapshot counts. Two sequences were one
higher on the source, because sequences are not transactional and live inserts arrived after the dump.

## Phase 2 record (2026-12-08)

- B 16:53 UTC: `SELECT pg_create_physical_replication_slot('website_a_target', true)`. Only SQL on B.
- A 16:53:42-17:07:25 UTC: [`standby-basebackup.sh`](../deployments/website-db-move/standby-basebackup.sh)
  (`--max-rate=20M`, `--checkpoint=spread`, `-X stream`): 10.8 min waiting for B's spread checkpoint (no load), then
  2,091,785 kB in 2 min 55 s, rc 0; `pg_verifybackup`: verified.
- [`standby-configure-start.sh`](../deployments/website-db-move/standby-configure-start.sh): container `pg-website`,
  `/srv/pg-website`, `127.0.0.1:5546` + `coolify` network, `wal_level=logical`; consistent at `39/A62A25F8`,
  streaming 17:07:51 UTC.
- Watched every 2-3 s: datatalks.club `/health/ready`, aishippinglabs.com, relay.datatalks.club from contabo-a, 0
  failures; B load 8.3-8.5 before data moved, 8.6-12.5 while streaming, CPU PSI peak 48% for one 10 s window, IO PSI
  <= 1.1%. No rate change needed.

## Phase 3 record (2026-12-08)

- Consistency at the same LSN on both sides (`39/A8BE9858`, `39/A9093660`): row counts of all 200 `public` tables
  identical; order-independent full-row hashes identical for all 200 tables (the bytea column of
  `content_socialimage` hashed by md5). Sequences on A read up to 32 higher: WAL pre-logging of sequences on a standby;
  after promotion that is a gap, never a duplicate. Tool: [`consistency-check.sh`](../deployments/website-db-move/consistency-check.sh).
- Long reads on the standby are cancelled by recovery conflicts (`hot_standby_feedback=off`, on purpose, so the
  standby never holds back vacuum on B); a full `pg_dump` was cancelled that way and replay waited up to 21.7 s
  meanwhile. Real readers of the standby before the cutover are short web reads (same as `pg-standby-shared`).
- Lag, `pg_stat_replication` on B every 10 s, 17:10:12-17:44:12 UTC (34 min, 205 samples, always `streaming`):
  replay_lag p50 41.9, p95 156, p99 413, max 680 ms; unreplayed bytes p50 0, p95 77 kB; slot retention max 4.07 MB
  (cap 2 GB, ~4 h of B's ~8 MB/min WAL).
- Full read: `pg_dump -Fc website` from the standby with replay paused for 63 s: rc 0, 304,436,506 B.
- Preview of AC2 (30 min daytime, 17:45:54-18:15:54 UTC, SELECT 1 every 0.2 s over one persistent connection
  with the website's credentials, from a container on the website's `coolify` network on contabo-a):

  | Path | n | p50 | p90 | p95 | p99 | max | >20 ms |
  | --- | --- | --- | --- | --- | --- | --- | --- |
  | `pg-website` (A, same VM) | 8805 | 1.76 | 4.95 | 7.41 | 18.83 | 161 | 0.9% |
  | `pg-shared` direct over WireGuard (B) | 7847 | 10.38 | 64.70 | 109.51 | 264.48 | 1116 | 29.7% |
  | PgBouncer -> `pg-shared` (prod path since 17:42 UTC) | 7675 | 13.39 | 74.34 | 125.53 | 295.31 | 1073 | 36.5% |

  The move cuts p95 by ~17x and p99 by ~16x. p99 meets AC2 (< 20 ms); p95 7.4 ms is still above AC2's 5 ms because
  contabo-a also loses CPU to Contabo's hidden steal (see contabo-hidden-steal-2026-12-08.md). The cutover would not
  close that remainder; a Contabo host change or dedicated CPUs would.

## Host changes made (2026-12-08)

- contabo-b: new directory `/var/backups/website-premigration-78768c42/` (backup files). Nothing else.
- contabo-a: `/var/backups/website-premigration-78768c42/` (copy), and the scratch container
  `pg-restore-test-78768c42` (stopped) with data dir `/srv/pg-restore-test-78768c42`. Both were left in place
  because this task forbids deleting anything on the database hosts. Remove them deliberately once the migration is
  closed.
- contabo-b (Phase 2): physical replication slot `website_a_target` (SQL only). healthcheck env `SLOT_CHECKS`.
- contabo-a (Phase 2): container `pg-website`, data dir `/srv/pg-website`; healthcheck env `STANDBY_CHECKS`.
- both: `/usr/local/sbin/coolify-healthcheck.sh` updated to the version with standby/slot checks.
