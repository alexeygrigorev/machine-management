# Contabo-b CPU pressure alert F4 (`F4_cpu_pressure_high`), 2026-12-08

Hub intake: `5754bcd8-249d-4357-ada7-185b40149d12`.

## Symptom

At `2026-12-08T02:51:53Z`, OBS alert `F4_cpu_pressure_high` fired for `contabo-b` (`vmd210005`, `169.58.124.141`).
At `03:02Z`, host `/proc/pressure/cpu` reported sustained `some avg60=78.42%` and `avg300=78.76%` while the 16-vCPU host showed `72–87%` idle in `vmstat`, `st=0%`, `cpuset=0-15`, load ~5, and WAL health `ALL_OK`.

## Root cause (live evidence)

Linux cgroup v2 propagates CFS quota throttling stalls from a child cgroup into root `/proc/pressure/cpu` even when other host CPUs are idle.

On `contabo-b`, `/sys/fs/cgroup/system.slice/docker-20402eb6...scope` (`obs-cadvisor`, capped at `cpus: "0.5"`, `cpu.max=100000 200000`) was continuously hitting its CFS quota:

- `obs-cadvisor` cgroup `cpu.pressure`: `some avg10=76.03 avg60=77.79 avg300=78.37`
- Root `/proc/pressure/cpu`: `some avg10=77.49 avg60=78.10 avg300=78.56`
- Throttling: `25/25` periods throttled in a 5s window while cAdvisor's `fsHandler` walked overlayfs directories across 63+ containers (54 threads, 76% `system_usec`, `1.451 GiB` RAM).

`contabo-b:/data/obs-cadvisor/docker-compose.yml` was missing the `--docker_only=true` and `--disable_metrics=...` flags that were already present on `contabo-a:/data/obs-cadvisor/docker-compose.yml`.

## Fix applied

Backed up `contabo-b:/data/obs-cadvisor/docker-compose.yml` to:
`/data/obs-cadvisor/backups/docker-compose.yml.pre-disable-metrics-20261208T0306Z`

Updated `command` in `contabo-b:/data/obs-cadvisor/docker-compose.yml` (tracked in [`observability/obs-cadvisor/docker-compose.yml`](../observability/obs-cadvisor/docker-compose.yml)) to match `contabo-a`:

```diff
-    command: ["--store_container_labels=false", "--housekeeping_interval=30s"]
+    command: ["--store_container_labels=false", "--housekeeping_interval=30s", "--docker_only=true", "--disable_metrics=disk,diskIO,advtcp,cpuset,hugetlb,memory_numa,process,referenced_memory,resctrl,sched,tcp,udp,percpu"]
```

Recreated only the `obs-cadvisor` container (`docker compose up -d`). No application, database, proxy, or Coolify containers were restarted, and no alert thresholds were changed.

## Verification

At `2026-12-08T03:09:48Z` (initial post-fix check) and re-verified at `2026-12-08T03:12:18Z`:

- `obs-cadvisor` (`54d09bb466ba`): `Up 6 minutes (healthy)`, `CPU=0.00%` (`0.25%` at 03:09Z), `MEM=25.15 MiB / 2 GiB` (down from `1.451 GiB`).
- `obs-cadvisor` cgroup `cpu.pressure`: `some avg10=0.05 avg60=0.15 avg300=0.13` (down from `~78%`).
- Host `/proc/pressure/cpu`: `some avg10=4.64–11.03 avg60=7.50–8.56` (`avg300` decaying to `28.41` over the 5-minute window).
- VictoriaMetrics `rate(node_pressure_cpu_waiting_seconds_total{host="contabo-b"}[2m])`: `0.0944` (`0.0806` at 03:09Z, down from `0.7869`).
- VictoriaMetrics `up{host="contabo-b",job="cadvisor"}`: `1` (all 64 `container_*` alert metrics preserved).
- Alertmanager (`http://127.0.0.1:9093/api/v2/alerts` on `contabo-a`): `F4_cpu_pressure_high` cleared (`f4_alerts=[]`).
- Database and service health: `pg-relay-wg-bridge` and `pg-shared-wg-bridge` up 6 weeks, `pg-relay`/`pg-shared` healthy with 0 long queries, `coolify-healthcheck` `ALL_OK`.

## Rollback

Restore `/data/obs-cadvisor/backups/docker-compose.yml.pre-disable-metrics-20261208T0306Z` over `/data/obs-cadvisor/docker-compose.yml` on `contabo-b` and run `docker compose up -d` in `/data/obs-cadvisor`.
