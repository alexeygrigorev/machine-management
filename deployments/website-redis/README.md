# website-redis (contabo-a)

Cache Redis for the DataTalksClub website: db0 is the Django `default` cache
and db1 is the anonymous page cache.  Production (`nax9srpks6z7w1jgpebiuwuo`),
staging (`d18vjytnnuq6xyzi71ulnnhk`) and the website service
`k7iwuoavkuajhiyhrvpgovr2` reach it as `redis://website-redis:6379/0` on the
`coolify` Docker network.  It is a plain `docker run` container (no Coolify
resource, no compose file); this directory is its definition.

- `website-redis.env`: image, maxmemory, eviction policy, container limit.
- `ensure.sh check|live|recreate`: show drift, apply in place, or replace the
  container so a restart keeps the values (keys are copied by replication
  first; see the script header).

No persistence (`--save ""`, no AOF): a restart starts empty and the site
refills it (boot warm, sitemap warm, traffic).  The website code is fail-open
on Redis errors (`core/cache_backends.py::FailOpenRedisCache`).

## History

- 2026-12-07: created at `--maxmemory 512mb`, limit 640 MiB.
- 2026-12-10 03:39 UTC (intake e232976d): 2 GB / 2.5 GiB.  Before: 482 MB of
  512 MB used, 156,982 keys evicted in 2.37 days against 602,540 SETs (26%).
  Applied with `live`, then `recreate` (20,451 page keys kept, 0 5xx).
