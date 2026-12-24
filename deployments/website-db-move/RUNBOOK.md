# Website database move: contabo-b (pg-shared) -> contabo-a (pg-website)

Hub intake `78768c42` (machine-management). Design and evidence: [`docs/website-db-colocation-2026-12-08.md`](../../docs/website-db-colocation-2026-12-08.md).
PgBouncer step: website intake `2c77c9e3`, website repo `_docs/runbooks/website-pgbouncer.md`.
Decision (Alexey, 2026-12-08): zero downtime, close monitoring, backup first. Option (a): physical standby on A,
promoted inside one PgBouncer `PAUSE`. No restart of `pg-shared`, no announced write pause.

## Status (2026-12-24): historical, do not run

This runbook describes the 2026-12-08..14 move from contabo-b to contabo-a. It is no longer the live layout:

| Item | Now |
| --- | --- |
| Primary | `pg-website` on **contabo-c** (`161.97.85.10`), database `website`, since 2026-12-16 |
| Production web + worker | on contabo-c, `DATABASE_URL` straight to `pg-website:5432`, no pooler, `READ_DATABASE_URL` empty |
| `website-pgbouncer-prod` | not running. Coolify service `wktcl8offpggqwei2kqpim0i` still exists (env upstream `pg-website`); a stopped compose copy sits on contabo-c under `/etc/dtc-vds` (profile `rollback`, upstream `pg-website`) |
| Standby | `pg-website` on contabo-b, slot `website_b_standby` on the primary |
| `website` in `pg-shared` (contabo-b, `10.100.0.2:5432`) | **retired leftover**, last written 2026-12-15 19:06 UTC. Read-only since 2026-12-24 (`ALTER DATABASE website SET default_transaction_read_only = on`; undo with `RESET`). Not dropped |

`cutover.sh` and `rollback.sh` refuse `DB=website`. Every step below that names `10.100.0.2` as the website
primary or as a rollback target is history. The guard that pages when production is pointed anywhere but the live
primary is `website-db-target` in [`monitors/README.md`](../../monitors/README.md#website-database-target-2026-12-24).

## What existed (built 2026-12-08)

| Item | Value |
| --- | --- |
| Target | container `pg-website` on contabo-a, `postgres:16.15` (16.15 Debian pgdg13+2, same build as `pg-shared`) |
| Data dir | `/srv/pg-website` (700, uid 999); original `postgresql.auto.conf.from-pg-shared` kept |
| Listen | `127.0.0.1:5546` and the `coolify` network as `pg-website:5432`. No public or WireGuard listener yet |
| Replication | physical, async, from `pg-shared` via `10.100.0.2:5432` (socat bridge on B), slot `website_a_target` on B, `application_name=website_a_target` |
| Settings | `wal_level=logical` (ready for reverse replication after promotion, no restart), tuning as `pg-shared` (shared_buffers 1GB ...), `hot_standby_feedback=off`, `archive_mode=on` with the same spool `archive_command` (inactive while standby) |
| Limits | `--cpus 6 --memory 8g --shm-size 1g`, restart `unless-stopped` |
| Safety on B | slot retention capped by B's existing `max_slot_wal_keep_size=2GB` (~4 h of B's WAL at ~8 MB/min); a dead standby gets its slot invalidated, B's disk is never at risk |
| Monitoring | `coolify-healthcheck` every 5 min: A `STANDBY_CHECKS="website=pg-website"` (recovery, streaming, replay gap, receiver silence), B `SLOT_CHECKS="website_a_target"` (active, wal_status, retained WAL < 1 GiB) |

Scripts in this directory: `standby-basebackup.sh`, `standby-configure-start.sh` (how it was built; rebuild = the same
two scripts after a new slot), `consistency-check.sh`, `bridge-start.sh`, `cutover.sh`, `reverse-subscribe.sh`, `rollback.sh`.

## Prerequisites for the cutover (all must be true)

Status 2026-12-08 18:00 UTC: (1) PgBouncer is live: `website-pgbouncer-prod` started 17:29 UTC, prod web apps
`d18vjytnnuq6xyzi71ulnnhk`/`nax9srpks6z7w1jgpebiuwuo` and the worker have `DATABASE_URL` on it with
`DATABASE_POOL_MODE=transaction` since ~17:42-17:47 UTC, upstream `10.100.0.2:5432`; soak ends ~17:47 UTC 9 Dec,
so the earliest cutover window is **10 Dec 02:00-04:00 CET**. (3) open: `READ_DATABASE_URL` still points at
`pg-standby-shared`. (2), (4)-(8) open.

1. **PgBouncer live and soaked >= 24 h** (website intake `2c77c9e3`): prod web replicas and worker reach the
   primary through `website-pgbouncer-prod` with `DATABASE_POOL_MODE=transaction`, upstream still `10.100.0.2:5432`.
   No 5xx attributable to the pooler in the soak window; `SHOW POOLS` shows no persistent `cl_waiting`.
2. **No direct writers on B's `website` DB.** On B, client backends of `datname='website'` equal the server
   connections in PgBouncer `SHOW SERVERS` (they all appear from the socat address, so compare counts), and drop to 0
   while a `PAUSE` is held (checked during the dev rehearsal). Any cron/job with a direct `DATABASE_URL` must be moved
   to PgBouncer first.
3. **Reads moved to `pg-website` before the cutover.** The website router compares the primary's
   `pg_current_wal_lsn()` with the replica's `pg_last_wal_replay_lsn()`. After promotion, A and B have different
   WAL histories, so a replica that keeps following B (`pg-standby-shared`) could be judged "caught up" while it
   misses the user's own write: stale reads. Fix: a rolling deploy that sets `READ_DATABASE_URL` host to
   `pg-website` (same credentials, same DB name) while `pg-website` is still a standby of B. Before the cutover this
   behaves exactly like today (another same-VM standby of B). After promotion the replica alias is the primary
   itself: always current. Recommended, website side: route `READ_DATABASE_URL` through a PgBouncer alias as well,
   so a rollback can move reads with a `RELOAD` instead of a deploy (see rollback step 4).
4. **Dev rehearsal passed** (below), with measured hold time and zero failed staging requests.
5. **Fresh verified backup** taken that night before the cutover: `backups/website-premigration/backup-website-snapshot.sh`
   on B (snapshot dump, row counts, S3 copy) plus a test restore with `restore-test.sh`. Its path is `BACKUP_REF`.
6. **Bridge for the reverse subscription**: `TARGET=pg-website BRIDGE_PORT=5546 ./bridge-start.sh` on A, then from B
   `sudo docker exec ekm57uezdngrrscn0aqzidr8 pg_isready -h 10.100.0.1 -p 5546` returns "accepting connections".
   Do this the day before; it only adds a WireGuard-only listener on A.
7. **Website migration freeze** announced in the website repo for the cutover night and the rollback window
   (logical replication A -> B does not carry DDL; a migration on A breaks the reverse stream).
8. Healthcheck green on both hosts; `consistency-check.sh` IDENTICAL on the day.

## Dev rehearsal (staging, `website_dev`)

Promotion is one-way, so the rehearsal uses a second, throwaway standby of `pg-shared` and the staging pooler
`website-pgbouncer-dev` (staging web apps on `website_dev`). It exercises every command of the prod cutover and of the
rollback. Needs prerequisite 1 for the dev pooler. Run from the operator host; per-second probes on staging pages
(anonymous and signed-in, one write per second, e.g. a homework draft save) the whole time.

```bash
# 1. second slot + standby (B: SQL only; A: ~3 min copy at 20 MB/s)
echo "SELECT pg_create_physical_replication_slot('website_rehearsal', true);" | ssh contabo-b 'sudo docker exec -i -u postgres ekm57uezdngrrscn0aqzidr8 psql -XAt -U pgadmin -d postgres'
ssh contabo-a 'sudo NAME=pg-website-rehearsal SLOT=website_rehearsal bash -s' < standby-basebackup.sh
ssh contabo-a 'sudo NAME=pg-website-rehearsal SLOT=website_rehearsal PORT=5547 bash -s' < standby-configure-start.sh
ssh contabo-a 'sudo TARGET=pg-website-rehearsal BRIDGE_PORT=5547 bash -s' < bridge-start.sh
TARGET=pg-website-rehearsal DB=website_dev ./consistency-check.sh
# 2. cutover of staging (window check off)
R="DB=website_dev PGB_FILTER=website-pgbouncer-dev TARGET=pg-website-rehearsal PUB=website_dev_rev IGNORE_WINDOW=1"
ssh contabo-a "sudo $R MODE=check bash -s" < cutover.sh
ssh contabo-a "sudo $R MODE=execute CUTOVER_CONFIRM=yes BACKUP_REF=rehearsal bash -s" < cutover.sh
ssh contabo-b 'sudo DB=website_dev PUB=website_dev_rev BRIDGE_PORT=5547 bash -s' < reverse-subscribe.sh
# 3. prove: staging writes land on A and arrive on B (compare max(id)/count of the written table on both)
# 4. rollback of staging (pgadmin password piped from B's Coolify env, never shown)
scp rollback.sh contabo-a:/tmp/rollback-78768c42.sh
ssh contabo-b "sudo docker inspect ekm57uezdngrrscn0aqzidr8 --format '{{range .Config.Env}}{{println .}}{{end}}'" | sed -n 's/^POSTGRES_PASSWORD=//p' \
  | ssh contabo-a "sudo $R MODE=execute ROLLBACK_CONFIRM=yes bash /tmp/rollback-78768c42.sh"
# 5. after: staging on B again, B website_dev has every staging write, sequences ahead of max(id)
```

Pass criteria: cutover and rollback each hold writes < 3 s (script prints `writes held N ms`); zero non-2xx/3xx on
the staging probes; every write made while on A is present on B after the rollback; next inserts on B succeed (no
duplicate key). Record the numbers on the intake.

Cleanup after the rehearsal (deliberately, not part of the scripts): on B `ALTER SUBSCRIPTION website_dev_rev DISABLE`,
`ALTER SUBSCRIPTION website_dev_rev SET (slot_name = NONE)`, `DROP SUBSCRIPTION website_dev_rev`, and
`SELECT pg_drop_replication_slot('website_rehearsal')` (otherwise it retains up to 2 GB WAL until invalidated);
on A stop `pg-website-rehearsal` and its bridge. Keep the data dir until the move is closed.

## Cutover (02:00-04:00 Europe/Berlin, the night after the PgBouncer soak)

Monitoring running from T-15 min to T+60 min: `check30.sh`, per-second `/health/ready` and real pages from contabo-a
(the Hetzner IP gets CloudFront 403 since 2026-12-08), `aishippinglabs.com`, `relay.datatalks.club`, access-log 5xx
count, PgBouncer `SHOW POOLS`, B load/PSI.

| Step | Where | Command | Expected |
| --- | --- | --- | --- |
| T-60 | B | `backup-website-snapshot.sh`, then `restore-test.sh` on A | dump + S3 copy + 200/200 counts identical; note path as `BACKUP_REF` |
| T-30 | ops | `./consistency-check.sh` | tables IDENTICAL; only sequence pre-logging differences |
| T-10 | A | `MODE=check ./cutover.sh` | `preflight OK`, gap < 16 MiB, PgBouncer upstream `10.100.0.2:5432` |
| T-0 | A | `MODE=execute CUTOVER_CONFIRM=yes BACKUP_REF=... ./cutover.sh` | `writes held` ~1000-3000 ms; PgBouncer `website -> pg-website:5432` |
| T+1 | Coolify | service `website-pgbouncer-prod` env `PGB_UPSTREAM_HOST=pg-website`, `PGB_UPSTREAM_PORT=5432` (no restart) | a later restart keeps the new upstream |
| T+2 | B | `./reverse-subscribe.sh` | `b_sessions|0`, subscription worker pid, `latest_end_lsn` moving |
| T+3 | A/B | healthcheck env: A remove `STANDBY_CHECKS` entry, add `SLOT`-style watch of `website_rev` on A (see below); B remove `website_a_target` from `SLOT_CHECKS` | no false "promoted" alert |
| T+5 | A | WAL archiving for the new primary (see Backups) | spool empties every minute |
| T+5..60 | ops | site probes, `check30.sh`, `observability/hidden-steal/select1_probe.py` from the web container against `pg-website` | no 5xx; SELECT 1 p95 < 5 ms |

What the hold does, in order (`cutover.sh`): `PAUSE` (in-flight transactions finish, new ones wait in PgBouncer,
`query_wait_timeout` 30 s) -> `IDENTIFY_SYSTEM` on B gives B's flushed LSN X (all website commits are <= X) -> wait
until `pg-website` replayed X (normally < 100 ms) -> `pg_promote(true, 30)` -> `CREATE PUBLICATION website_rev FOR ALL
TABLES` + `pg_create_logical_replication_slot('website_rev','pgoutput')` (before the first write on A, so the reverse
stream misses nothing) -> rewrite `host=10.100.0.2 port=5432` to `host=pg-website port=5432` for `website` and
`website_session` in `/tmp/pgb/pgbouncer.ini`, `RELOAD` -> `RESUME`.

Abort rules (built into the script): any failure before `pg_promote` -> `RESUME` on B, nothing changed. Any failure
after `pg_promote` but before `RESUME` -> `RESUME` without repoint: the site stays on B with zero loss (A received no
write); `pg-website` must then be rebuilt from a new base backup.

After the cutover the old physical slot `website_a_target` on B is inactive. It retains WAL up to the 2 GB cap and is
then invalidated by Postgres; drop it with `pg_drop_replication_slot('website_a_target')` when the move is closed.

## Rollback (any time in the rollback window, while the reverse subscription is healthy)

1. `MODE=check` run of `rollback.sh` on A, with the pgadmin password piped on stdin from B's container env exactly as
   in the rehearsal block (never echo it).
2. `MODE=execute ROLLBACK_CONFIRM=yes ./rollback.sh`: `PAUSE` -> A's LSN Y -> wait until the slot's
   `confirmed_flush_lsn >= Y` (B applied everything) -> `setval` every sequence on B to A's value (logical
   replication does not carry sequences) -> repoint PgBouncer to `10.100.0.2:5432`, `RELOAD` ->
   `ALTER SUBSCRIPTION website_rev DISABLE` on B -> `RESUME`. Writes held ~1-3 s.
3. Coolify: `PGB_UPSTREAM_HOST=10.100.0.2`, `PGB_UPSTREAM_PORT=5432`.
4. Reads: if `READ_DATABASE_URL` points at `pg-website`, move it back to `pg-standby-shared` (rolling deploy, or a
   PgBouncer `RELOAD` if the read alias exists). Until then other users read the state as of the rollback moment; a
   user's own writes stay correct (the router pins them to the primary because the promoted A never "replays" B's LSNs).
5. Healthcheck env back; rebuild `pg-website` as a standby of B (new slot, the two build scripts) if the move is retried.

Rollback window: until Alexey/orchestrator closes it (suggest 48 h). Then on B `DROP SUBSCRIPTION website_rev`
(drops the slot on A too) and lift the migration freeze. B's `website` DB is kept, not dropped.

## Backups after the cutover: state on 2026-12-24

The primary now runs on **contabo-c** (not A; A was retired 2026-12-16), so the plan below was carried out there
with `/usr/local/sbin/dtc-website-backup` instead of the `coolify-*` scripts. Details: `backups/README.md`,
"Live website DB".

| Plan item | State |
| --- | --- |
| 1 WAL archive | done on contabo-c: per-minute `dtc-website-backup wal` to S3 `coolify/postgres/pg-website/wal/` (`backups/dtc-website-backup.sh`). Freshness alert `wal-pg-website` on contabo-c since 2026-12-24 |
| 2 Nightly dump + `EXPECT_DBS` | done: 02:30 dump on contabo-c; healthcheck `dump-website` runs on contabo-c since 2026-12-24 (`DUMP_NESTED=1`) |
| 2 `rds-export` repoint | done 2026-12-24: Hetzner crontab reads `contabo-c:/var/backups/website-primary/.../website-pg-website-*.dump.gz` |
| 3 Weekly base backup | done on contabo-c (Sunday 03:00). No PITR replay drill of it yet. The weekly dump-restore drill (`contingency/weekly-fast-pg-raise.sh`) reads the `pg-website` dump since 2026-12-24 |
| 4 Storagebox mirror | done 2026-12-24: `backups/storagebox-sync.sh` step 1d pulls from contabo-c (rsync, not S3) |
| B's nightly dump of `website` | stopped 2026-12-24: `website` removed from `PG_SHARED_DBS` and from the healthcheck `EXPECT_DBS` on B |
| 5 Leftover copies | B still holds `website` in `pg-shared` (no clients, subscription `dtc_website_back` enabled but with no slot on the primary). Not dropped; decision for Alexey |

## Backups after the cutover (original plan, kept for reference)

Before the cutover nothing changes: B's nightly `coolify-pg-dump` (02:30), `coolify-wal-shipper` and weekly base
backup keep covering `website`, and `pg-website` is a byte copy of B. After the cutover:

1. **WAL archive of the new primary.** `pg-website` archives into `/srv/pg-website/wal_spool` (same
   `archive_command` as `pg-shared`). Install `backups/coolify-wal-shipper.sh` on A with a `pg-website` stack
   (container `pg-website`, S3 prefix `coolify/postgres/pg-website/wal/`, timeline 2); add the stack mapping to the
   script's `CONTAINER_FOR`. Until then the spool grows ~8 MB/min (A has 144 GB free), and the healthcheck WAL check
   on A must be enabled (`WAL_STACKS=pg-website`, `SKIP_BACKUP_CHECKS=0` for that stack).
2. **Nightly dump** of `website` from `pg-website` with `backups/coolify-pg-dump.sh` on A (`PG_SHARED_CONTAINER=pg-website`,
   `PG_SHARED_DBS=website`, stack name `pg-website`), and `EXPECT_DBS` on A. B's nightly dump of `website` stays
   current while the reverse subscription runs, so the Hetzner `rds-export` (glob on contabo-b) keeps working;
   repoint `rds-export` to A before the subscription is dropped.
3. **Weekly base backup** of `pg-website` (`backups/coolify-pg-basebackup.sh`, new stack) and add it to
   `contingency/fast-pg-raise.sh` / the PITR drill.
4. Storagebox mirror: add the new S3 prefixes to `backups/storagebox-sync.sh`.
5. The physical copy also contains `cmp`, `aisl`, `biz_metrics` (stale after promotion). Leave them; drop them only
   by a separate decision after the rollback window.
