# pg-backbone backup and restore evidence

2026-12-29 UTC, branch `t0-backup`. Backup installation commit
`7dbfba6`, drill startup fix `1a1f8a2`, and archived recovery settings
`5ddbf4c`. The source was PostgreSQL 16.15 in Coolify container
`q79qtqylw3m34fvmyjjt7lpr` on contabo-b. Restore targets ran on RMTHZ using
`postgres:16.15`, `--network none`, `--rm`, and the session label
`agent.session=e36d835d`.

## Live installation

Installed daily custom-format dumps of `dataops` and `dapier` at 02:25
Berlin time, a weekly physical backup on Sunday at 03:00, and source WAL
shipping and off-host pulls every minute. Local outbox
`/var/backups/pg-backbone` has two-day retention for acknowledged copies.
The authoritative Storagebox archive at
`/home/alexey/storagebox/backups/pg-backbone` has 30-day retention with
exceptions for WAL required by a retained base, timeline history, and the
last base during a prolonged outage. RMTHZ pulls over SSH using its existing
SSHFS mount. Each handoff verifies SHA-256 before the earlier copy becomes
eligible for deletion. The contabo-b monitor independently detects loss of
the RMTHZ heartbeat. On both hosts the monitors use the existing Relay
alert transport. The README describes thresholds and outage behavior.

Commands run to seed and enable:

```bash
./backups/pg-backbone/install.sh prepare q79qtqylw3m34fvmyjjt7lpr
ssh contabo-b sudo -n /usr/local/sbin/pg-backbone-backup dump
ssh contabo-b sudo -n /usr/local/sbin/pg-backbone-backup base --fast-checkpoint
ssh contabo-b sudo -n /usr/local/sbin/pg-backbone-backup ship
/usr/local/sbin/pg-backbone-backup pull dump
/usr/local/sbin/pg-backbone-backup pull base
/usr/local/sbin/pg-backbone-backup pull wal
./backups/pg-backbone/install.sh enable q79qtqylw3m34fvmyjjt7lpr
```

Verified objects under `/home/alexey/storagebox/backups/pg-backbone/`:

| Object | SHA-256 |
| --- | --- |
| `dump/dataops-20261229T120417Z-b0c998/database.dump` | `f862ff86cb51efad6a132a3e95fec67e9bd09fb433e765452fa58bc0568139ae` |
| `dump/dapier-20261229T120419Z-6ee863/database.dump` | `9d1cb3f99c8d58401cda58d2912b9e77e32607d37d644376e3aafc348a51f5c3` |
| `base/20261229T120456Z-e9e189/cluster.tar.gz` | `3346d958e12a54ba17e79afca97e5c8dfe385d402e297281d2da951a21656969` |

```text
backup successfully verified
OK check=pg-backbone-source-health 2026-12-29T12:08:15Z OK source-health
OK check=pg-backbone-archive-health 2026-12-29T12:08:15Z OK archive-health
OK check=pg-backbone-source-health 2026-12-29T12:09:02Z OK source-health
OK check=pg-backbone-archive-health 2026-12-29T12:09:01Z OK archive-health
```

`systemctl is-active cron` returned `active` on both hosts.
`sha256sum` matched both installed binaries and both cron files to the
worktree copies. The source outbox and Storagebox root were both 0700,
the source config was 0600, and sampled archive files were 0600.
`df -h /data /home/alexey/storagebox` reported 10 GiB and 640 GiB
available before the final rehearsal and live drill. Contabo-b had 93 GiB
available immediately before enablement.

## Throwaway rehearsal

```bash
env PYTHONDONTWRITEBYTECODE=1 ./backups/pg-backbone/drill.py --label e36d835d
```

Final rehearsal source size was 209,099,799 bytes. The dump restored in
8.66 seconds, and PITR restored in 12.72 seconds. Both matched the source's
ordered SHA-256 digests and row counts. Restored counts were 500 accounts
and 23,000 events in both targets, with two marker rows in the dump and
only `before-target` in PITR. Observed later-marker commit to verified
off-host WAL was 25.75 seconds with manually driven ship and pull.

Files were read from
`/home/alexey/storagebox/backups/pg-backbone-drill-7025614e/`:

```text
dump/restore_drill-20261229T120905Z-58ec9e/database.dump
base/drill-20261229T120759Z-f866c3/cluster.tar.gz
wal/00000001000000000000000F/segment.gz
wal/000000010000000000000010/segment.gz
wal/000000010000000000000011/segment.gz
wal/000000010000000000000012/segment.gz
```

Earlier attempts exposed a host Unix socket alias issue, missing host
`pg_waldump`, and a check that queried PostgreSQL before PITR promotion
finished. The final run used the direct socket path, verified the backup
manifest and file checksums with `pg_verifybackup --no-parse-wal`, then
waited for promotion and checked the restored data after replay. The
rehearsal archive, its scratch directory and all three containers were
removed.

## Live restore drills

```bash
env PYTHONDONTWRITEBYTECODE=1 ./backups/pg-backbone/drill.py --label e36d835d --live q79qtqylw3m34fvmyjjt7lpr
```

The source `restore_drill` database occupied 209,165,335 bytes and was
owned by the NOLOGIN role `restore_drill_owner`. The tables included
`bytea`, `numeric`, `jsonb`, and `timestamptz`, primary and secondary
indexes, and an events-to-accounts foreign key. The dump used the same
job and format as the daily logical schedule, with `restore_drill` as its
explicit database argument.

The first live attempt observed **163.35 seconds** from the later marker
write to the verified Storagebox copy of `000000010000000000000015`, and
its logical restore passed in 9.27 seconds. Its PITR container exited during
startup and Docker removed it before the script could read the log. The
retry copied the source recovery settings, including
`max_connections=150`, and saved the target startup log through the
attached Docker process. The retry passed the dump in 9.48 seconds and PITR
in 13.28 seconds, with 109.32 seconds to off-host WAL. Both live attempts
used `archive_timeout=1min` and waited for the scheduled ship and pull. A
separate startup segment took
341 seconds from spool to acknowledgment during manual seeding before
enablement.

### Recovery from the self-describing scheduled-format base

Independent review reproduced the startup failure as a mismatch between
the target default `max_connections=100` and the source value of 150.
Coolify's `postgresql.conf` is outside PGDATA. The source now records all
six recovery settings in each new base's metadata and the restore reads
them from the Storagebox. The archive included these values:

```text
max_connections=150
max_worker_processes=8
max_wal_senders=10
max_prepared_transactions=0
max_locks_per_transaction=64
track_commit_timestamp=off
```

```bash
./backups/pg-backbone/install.sh prepare q79qtqylw3m34fvmyjjt7lpr
ssh contabo-b sudo -n /usr/local/sbin/pg-backbone-backup base --fast-checkpoint
/usr/local/sbin/pg-backbone-backup pull base
jq . /home/alexey/storagebox/backups/pg-backbone/base/20261229T121916Z-f5d2bb/metadata.json
env PYTHONDONTWRITEBYTECODE=1 ./backups/pg-backbone/drill.py --label e36d835d --live q79qtqylw3m34fvmyjjt7lpr --base 20261229T121916Z-f5d2bb
```

The base was taken before creating the final `restore_drill` database.
The restored database, its tables and data therefore had to be recreated
entirely by replaying the archived WAL. The target was
**2026-12-29 12:19:43.398717 UTC**, and the later commit was in segment
`000000010000000000000036`.

Both restores matched source row counts and ordered content SHA-256 digests.

| Table | Dump rows | PITR rows | SHA-256 (source and restored) |
| --- | ---: | ---: | --- |
| `accounts` | 500 | 500 | `273503d553289b8914493b703bf336c369beb6f94a32c7deeb2417079870a6f8` |
| `events` | 23,000 | 23,000 | `e9e48e1153a296fd9dfba001e2813c4cf1db9d165282e49b4ddedbcf0fc23fc7` |
| `markers` | 2 | 1 | Dump `cdcab6615f411bbeac952f3b23d8588b664304d80fc0f0103b11ec585b18085e`, PITR `ed2f6a4c3b196a023794f4d7aa2f3d9c9c870464d2238342f5b783d527781f2d` |

```text
DUMP PASS wall_seconds=10.58
WAL later_commit_to_verified_offhost_seconds=173.85
2026-12-29T12:22:40Z OFFHOST wal=000000010000000000000036 spool_to_ack=166s
2026-12-29 12:23:35.421 GMT LOG: recovery stopping before commit of transaction 781, time 2026-12-29 12:19:46.8325+00
2026-12-29 12:23:35.543 GMT LOG: archive recovery complete
PITR markers=before-target
PITR PASS wall_seconds=11.36
```

Files actually consumed under `/home/alexey/storagebox/backups/pg-backbone/`:

```text
dump/restore_drill-20261229T122241Z-5ebdae/database.dump
base/20261229T121916Z-f5d2bb/cluster.tar.gz
base/20261229T121916Z-f5d2bb/metadata.json
wal/000000010000000000000029/segment.gz
wal/00000001000000000000002A/segment.gz
wal/00000001000000000000002B/segment.gz
wal/00000001000000000000002C/segment.gz
wal/00000001000000000000002D/segment.gz
wal/00000001000000000000002E/segment.gz
wal/00000001000000000000002F/segment.gz
wal/000000010000000000000030/segment.gz
wal/000000010000000000000031/segment.gz
wal/000000010000000000000032/segment.gz
wal/000000010000000000000033/segment.gz
wal/000000010000000000000034/segment.gz
wal/000000010000000000000035/segment.gz
wal/000000010000000000000036/segment.gz
```

The dump SHA-256 was
`cada32308e2b64464080fff39624f54448c242684a7525759c4ed6bc7e861b05`.
The base SHA-256 was
`b3464ef1833b103c77265c7718890f862e9c1e1e977e9b6b73f7bb66b97170a9`.
The later-marker WAL SHA-256 was
`eb9cae83e00cf7062ec684367d13533192e2eff76e22c04479fe614c1453d7f5`.

The drill dropped `restore_drill` and `restore_drill_owner` and removed both
target containers, the synthetic dump copies, and its temporary directory.
An independent source query confirmed both counts were zero:

```bash
ssh contabo-b sudo -n docker exec -i q79qtqylw3m34fvmyjjt7lpr psql -U pgadmin -XAt -d postgres <<'SQL'
SELECT (SELECT count(*) FROM pg_database WHERE datname='restore_drill'),
       (SELECT count(*) FROM pg_roles WHERE rolname='restore_drill_owner');
SQL
# 0|0
docker ps -a --filter label=agent.session=e36d835d --format '{{.Names}}'
find /data -maxdepth 1 -name 'pg-backbone-drill-*' -print
find /home/alexey/storagebox/backups -maxdepth 1 -name 'pg-backbone-drill-*' -print
```

The last three commands printed nothing. Searches for drill artifacts under
both live backup roots returned no results. The scheduled-format base and
its WAL remain available. Neither host's pg-backbone journal had a
`FAIL` or `RECOVERED` entry between the import start at 12:20 UTC and
the post-drill check. The last manual base was taken at 12:19:16 UTC.

## Checks and limits

- `backups/tests/test-pg-backbone.sh` passed five tests plus the no-Relay
  dry-run check. It covers checksum failure without acknowledgment, the
  idempotent retry, modes, retention, freshness, and metadata validation.
- `bash backups/tests/test-storagebox-sync.sh` returned 15 passed and 0
  failed. The last observed production mirror line was
  `2026-12-29T03:54:45Z ALL_DONE contabo-direct mirror + edge-tls + prune`.
  It predates this installation. The existing matcher, retention script,
  and backup upload scripts matched `origin/main`.
- Python and shell syntax, ShellCheck, and `git diff --check` passed.
  Scheduled WAL transfer and both health cron jobs ran during the drill.
  The daily and weekly producer commands were seeded manually in this
  session. The next normal daily and weekly calendar runs and actual
  Relay alert delivery were outside the drill.
- Retention and the 12 GiB staging reserve bound normal local use. An
  extended receiver outage with continued writes can still fill contabo-b
  because unacknowledged WAL is retained.

## Alert delivery test, 29 December 12:49 UTC

The installed `pg-backbone-healthcheck` ran on both hosts under cron's
environment with a stub in place of the backup program and a separate state
directory, so real alert state was untouched. Each host sent one FAIL and one
RECOVERED through Relay; a second FAIL was suppressed as designed. The stub
simulates the failure result: detection itself is covered by the unit tests.

| Hop | Result |
| --- | --- |
| Relay and SES | 4 of 4 delivered within 2 s |
| `dev@dtcdev.click` intake to Dapier `dev-mailbox` | 4 of 4 completed, class `routine_alert` |
| Hub on-call ingest | 4 of 4 HTTP 202 |
| On-call inbox on RMTHZ | 4 of 4 saved. FAIL alerts took 35 s and 204 s from sending; the first poll failed on two items and one was saved twice |

A `routine_alert` goes to the on-call and orchestrator inboxes only. It does
not wake Developer or email Alexey. The path depends on the production Dapier
workflow, so repeat this test after the Dapier cutover.

## Full-size restore with Dapier data, 29 December 18:21 to 18:28 UTC

The whole instance was rebuilt on RMTHZ from the Storagebox only: base
`20261229T121916Z-f5d2bb` plus 238 WAL segments, every file checked against
its recorded SHA-256. The base predates the `dapier_rehearsal` database, so
all of that data came from WAL replay.

| Step | Time |
| --- | ---: |
| Copy and verify base and WAL | 14 s |
| Extract, start and replay to the end of the archive | 137 s |

`dapier_rehearsal`: 891,447 application rows in 16 source tables. For all 22
tables, row counts and per-table content digests equal the live source, as do
34 indexes and 63 constraints. The replay ended at the last committed
transaction, 18:04:06 UTC.

- `dapier_rehearsal` is not in the daily logical dumps. Base and WAL cover it.
- PostgreSQL settings came from the values stored with the base.
- The restored copy held real mail and was deleted after the comparison.
