# pg-relay container OOM kill 2026-12-13, refired 2026-12-30 (`H2_container_oom_kill`)

Hub intake: `86784692-5bf8-4ca0-bebb-1d5bd9390043`.

## Symptom

At `2026-12-30T04:15:49Z`, OBS alert `H2_container_oom_kill` fired for
`mqimefrti7ratmaliirnikov` (`postgres:16`, pg-relay) on contabo-b with
`container_oom_events_total=1`, a 12 GiB spec limit, usage ~11.9 GiB
(cache ~11.5 GiB, rss ~204 MiB), and `container_health_state=1`;
`relay.datatalks.club/health/` and `dev.relay.datatalks.club/health/` returned 200.

## Actual OOM event: 2026-12-13T03:22:52Z

The Dec 30 alert was a refire of a 17-day-old counter. Evidence:

- VictoriaMetrics `container_oom_events_total{name="mqimefrti7ratmaliirnikov"}`:
  `0` until the `2026-12-13T03:24Z` scrape, `1` from then on, unchanged at Dec 30.
- Postgres log (docker json-log): `2026-12-13 03:22:52.597 GMT [1] LOG: server
  process (PID 3557995) was terminated by signal 9: Killed`, followed by crash
  recovery (`database system is ready to accept connections` at 03:23:09Z,
  end-of-recovery checkpoint wrote 50183 buffers). Container PID 1, `StartedAt`
  (2026-10-22) and `RestartCount=0` never changed: the memcg OOM killer picked
  the largest backend, and the postmaster reinitialized the rest.
- Kernel journal for Dec 13 has rotated away (`-- No entries --`); host was not
  under global memory pressure (62 GiB RAM, ~46 GiB available).

Memory shape before the kill (VictoriaMetrics, 60 s steps):

- Normal nights: anon RSS `container_memory_rss` ~0.16–0.25 GiB flat
  (Dec 12 daytime, Dec 14 night).
- `2026-12-12T20:40Z`: RSS jumps 0.17 → 2.91 GiB within ~10 minutes, plateaus
  ~3.2 GiB until 23:20Z, dips to 0.62 GiB, jumps again 23:50Z, then climbs
  2 → 6.5 GiB by `2026-12-13T03:20Z`.
- `container_memory_usage_bytes` pinned at exactly 8589934592 (8.00 GiB, the
  limit at the time) 03:10–03:23Z while file cache was evicted down to
  ~1.1–1.9 GiB. A further allocation by the big backend could not be satisfied
  under the 8 GiB cgroup even after cache reclaim, so the kernel OOM-killed
  PID 3557995 at 03:22:52Z. RSS collapsed to ~53 MiB at the next sample.

The allocating session is not identifiable from surviving evidence: VictoriaLogs
for Dec 12–13 has aged out, `pg_stat_statements` is not installed, and statement
logging was off (`log_min_duration_statement=-1`). Ruled out by timestamp:
the nightly `pg_dump` (01:31–01:35Z, ok), the weekly `pg_basebackup`
(02:02–02:18Z, ok), and relay `taskdeck_taskrun` jobs (longest 3.5 min that
night; `send_campaign_email_batch` max ~3 min). Postgres config at the time
(unchanged since): `shared_buffers=1GB`, `work_mem=32MB`,
`maintenance_work_mem=512MB`, `effective_cache_size=16GB`,
`max_connections=100` — a small number of backends running multi-node plans,
or an unbounded aggregate (`array_agg`/`string_agg` style), can reach
multi-GiB anon despite `work_mem`; Dec 12 afternoon also shows interactive
psql probing in the server log (syntax errors, missing-relation errors).
Treat "which query" as unknown; do not re-litigate without new evidence.

At steady state since, the 19 GiB `relay` database (+2.3 GiB `relay_dev`)
keeps the 12 GiB cgroup full of *reclaimable* file cache (~12.2 GiB) with only
~0.25 GiB anon RSS — usage near the limit alone is not the hazard; unreclaimable
anon+shmem growth is.

## Why it fired on 2026-12-30T04:15Z

VictoriaMetrics on contabo-obs was down from ~`2026-12-29T17:15Z` until the
`victoria-metrics` container started again at `2026-12-30T04:14:44Z` (no
`up{job="cadvisor",host="contabo-b"}` samples in between; history before the
gap is intact after restart). For the first samples after the gap,
`increase(container_oom_events_total[5m])` evaluates to the full counter
value `1` (single-sample window after a >5m gap), then returns to `0` by
04:20Z once ≥2 samples exist. The live `H2_container_oom_kill` rule is
`increase(...[5m]) > 0` in `coolify-observability:configs/vmalert/rules-vm.yml`
(not this repo) — it therefore refires for ~5 minutes after any VM outage
longer than 5 minutes, for every container whose cumulative OOM counter is
non-zero. `memory.events oom_kill` in the container stayed `1` throughout;
no new kill occurred on Dec 30. Fixing that rule (e.g. requiring ≥2 samples
in the window, or alerting on `max_over_time − min_over_time`) belongs in
coolify-observability and is out of scope here; recorded here so the next
VM restart does not spawn a duplicate investigation.

## Latent budget drift found

The runtime limit was raised 8 → 12 GiB at ~`2026-12-21T09:45Z`
(VictoriaMetrics `container_spec_memory_limit_bytes`), presumably as the
Dec 13 follow-up — but only via `docker update`. Coolify still persisted
`limits_memory=8g / limits_memory_swap=8g` for pg-relay, so any container
recreate would have silently reverted to the size that OOM-killed Dec 13.
`deployments/postgres-budgets.py` still targeted 8 GiB for both databases
and gated on cache-inclusive `docker stats` usage, which reads ~the limit
at steady state and so could not pass.

## Fix applied (2026-12-30)

- `deployments/postgres-budgets.py`: per-database audited budgets —
  pg-relay 12 GiB memory / 16 GiB memory+swap (matching the Dec 21 runtime
  raise), pg-shared unchanged 8 GiB / 8 GiB. Headroom gate now uses cgroup
  v2 `anon`+`shmem` from `memory.stat` (non-cache memory) instead of
  docker-stats MemUsage. Tests updated in
  `deployments/tests/test_postgres_budgets.py`.
- Ran the updated tool with `--apply` through the `127.0.0.1:18000` tunnel:
  Coolify now persists pg-relay `12g`/`16g`, pg-shared `8g`/`8g`, CPU shares
  4096; runtime verified identical; rollback snapshots under
  `~/.secrets/postgres-budgets-backups/` on the operator host. No container
  restart (`StartedAt` unchanged for both).
- pg-relay live, no restart: `ALTER SYSTEM SET log_min_duration_statement='60s'`,
  `log_autovacuum_min_duration='60s'`, `pg_reload_conf()`. Persisted in
  `postgresql.auto.conf` on the data volume; verified `1min`/`1min` in a new
  session. `work_mem` deliberately unchanged: the Dec 13 growth was not
  work_mem-bound, and PG 16 has no `statement_memory_limit`.

## Verification

- Coolify API: pg-relay `limits_memory=12g`, `limits_memory_swap=16g`,
  `status=running:healthy`; pg-shared `8g`/`8g`, healthy.
- `docker inspect`: pg-relay Memory=12884901888, MemorySwap=17179869184,
  CpuShares=4096, StartedAt=2026-10-22T15:13:26Z, RestartCount=0,
  Health=healthy; pg-shared likewise unchanged.
- Budget dry-run after apply: non-cache memory pg-relay ~1.29 GiB,
  pg-shared ~1.10 GiB (both far below half-limit gates).
- `https://relay.datatalks.club/health/` and
  `https://dev.relay.datatalks.club/health/`: 200.
- VictoriaMetrics: `increase(container_oom_events_total[5m])=0` from
  04:20Z on; cgroup `memory.events oom_kill=1` (the Dec 13 event only);
  `container_health_state=1`.

## Rollback

Re-run `postgres-budgets.py --apply` with the pre-change `LIMITS` (snapshots
in `~/.secrets/postgres-budgets-backups/` record the previous Coolify and
runtime values), or PATCH the Coolify budgets back to `8g`/`8g`.
`ALTER SYSTEM RESET log_min_duration_statement; ALTER SYSTEM RESET
log_autovacuum_min_duration; SELECT pg_reload_conf();` removes the logging.
