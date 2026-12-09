# Host canary (contabo-a, contabo-b)

Runs every minute on both Contabo VMs (vmd210004 = contabo-a, vmd210005 = contabo-b). Each run measures
how fast the VM is right now, from inside the guest, without loading it. The aim is to record each
hidden-steal episode (see [`../../docs/contabo-hidden-steal-2026-12-08.md`](../../docs/contabo-hidden-steal-2026-12-08.md))
with its start, end and size.

A run uses one vCPU (`CPUAffinity=12`) for about 1.1 s, of which roughly 0.22-0.30 s is CPU time on a healthy host.
Each run is capped so it stays under 600 ms of CPU (1% of one core per minute) even in a slow episode. There are no child processes: ICMP is sent from the canary itself over a raw socket. The `ping` children it used before cost 8-70 ms of CPU per run, and the cap could not see that CPU.
During an episode every CPU-bound step costs 2-17x more CPU time. The canary therefore runs the fixed loop again only while the soft budget (`CPU_BUDGET_MS` = 330 ms) still covers another run, and shortens the busy loop (100 ms at most, 150 ms before 2026-12-09 18:23Z) to the budget that is left.
Past the hard cap (`CPU_HARD_CAP_MS` = 400 ms) the run stops at the next check point and pushes what it has. The check points are each tenth of a loop run, each round trip and each ICMP wait. Interpreter start-up happens once, when the service starts. A run cut short in its only loop run reports that run scaled to the full work (`canary_loop_partial`).
The cap is checked against `getrusage`, not with an `ITIMER_PROF` signal: in these guests the kernel's process CPU timer lagged `getrusage` by up to 4x during an episode.
`canary_loop_runs`, `canary_gap_seconds`, `canary_budget_limited` and `canary_budget_exceeded` record when that happened.
It uses the Python standard library only. There is no `CPUQuota`, because throttling would show up as fake scheduling gaps.

| Metric (label `host`) | What |
| --- | --- |
| `canary_loop_wall_ms{stat=min\|max}`, `canary_loop_cpu_ms{stat=min\|max}`, `canary_loop_runs` | Wall and thread CPU time of a fixed Python loop (200k iterations, 3 runs, fewer when the CPU budget is short). If both grow together, the vCPU itself got slower. If only wall time grows, the guest preempted the thread. |
| `canary_gap_max_ms`, `canary_gap_count{over=1ms\|5ms\|20ms}`, `canary_gap_run_delay_ms`, `canary_gap_seconds` | Largest clock step in a busy loop of up to 100 ms ([`gap_probe.py`](../hidden-steal/gap_probe.py)), including steps under 1 ms (before 2026-12-09 17:33Z it reported 0 when no gap exceeded 1 ms). Gaps over 1/5/20 ms are counted. A gap with no run_delay means the time was taken below the guest. |
| `canary_missing_jiffies_ratio{cpu=all\|pinned}`, `canary_guest_busy_ratio{cpu=all\|pinned}` | Over the last minute: the share of expected jiffies missing from `/proc/stat` (hidden steal, from [`analyze.py`](../hidden-steal/analyze.py)), and the guest's own non-idle share (in-guest load). |
| `canary_redis_ping_ms{stat=p50\|max}` | 20 Redis PINGs to `website-redis` over the container's own 127.0.0.1 (contabo-a only) |
| `canary_select1_ms{stat=p50\|max}` | 20 `SELECT 1` round trips over the Postgres container's own 127.0.0.1: pg-website on A, pg-shared on B. The session is read-only. pg_hba already trusts 127.0.0.1, so no password is stored. PgBouncer is not used. |
| `canary_ping_ms{target=peer\|third,stat=avg\|max}`, `canary_ping_loss_ratio` | 5 ICMP echoes 0.2 s apart (1 s timeout) to the other host over WireGuard, and to the Hetzner host 135.181.114.209, sent in-process over a raw socket |
| `canary_probe_error{probe}`, `canary_self_cpu_ms`, `canary_run_seconds`, `canary_budget_limited`, `canary_budget_exceeded`, `canary_loop_partial` | Probe health, the canary's own CPU time (process and children) and wall time, and whether the budget or the hard cap shortened this run |

Redis and Postgres are reached by entering the container's network namespace (`setns`) and connecting to 127.0.0.1.
Nothing in the containers is changed, and no `docker exec` is used. The container PID is cached in `/var/lib/host-canary`.
When the cached PID is stale, the canary asks the Docker Engine API over `/var/run/docker.sock` (`GET /containers/<name>/json`, read-only), not the docker CLI, which costs 100-300 ms of CPU.

## Install, update, uninstall

From a machine-management checkout with `ssh contabo-a` / `ssh contabo-b` (passwordless `sudo -n`):

```bash
observability/host-canary/install.sh contabo-a    # also: contabo-b; re-run to update
observability/host-canary/uninstall.sh contabo-a  # stops the service, removes the unit, /opt/host-canary, /etc/host-canary.env
```

The install script copies `canary.py`, `../hidden-steal/analyze.py` and `../hidden-steal/gap_probe.py` to `/opt/host-canary/`.
It also installs [`hosts/<host>.env`](hosts/) as `/etc/host-canary.env`, plus `host-canary.service`.
It enables the service (`WantedBy=multi-user.target`, `Restart=always`, so it survives a reboot) and restarts it.
The service is one long-lived process (`canary.py --serve`) that measures at hh:mm:30 every minute. Each run's CPU is counted from the start of that run. The earlier oneshot service with `host-canary.timer` (until 2026-12-09 18:40Z) paid Python start-up every minute, which cost 400-600 ms of CPU in the worst minutes of an episode. The install script removes that timer.

Measured cost of the long-lived service: systemd `CPUUsageNSec` was 6.41 s on contabo-a and 4.18 s on contabo-b from 18:39:54Z to 19:04:50Z (about 25 min), so 0.43% and 0.28% of one core.

Dry run (measures and prints, pushes nothing, writes no state). Run it on a host:

```bash
sudo env $(grep -v '^#' /etc/host-canary.env | xargs) CANARY_STATE_DIR=/tmp python3 -I /opt/host-canary/canary.py --dry-run
```

Offline tests: `python -m pytest observability/host-canary/test_canary.py`.

## Query

VictoriaMetrics on contabo-a (`:8428`, vmui at `/vmui`), for example:

```bash
ssh contabo-a 'curl -s http://127.0.0.1:8428/api/v1/query --data-urlencode "query=canary_loop_wall_ms{stat=\"min\"}"'
```

Each run also logs one JSON line to the journal: `journalctl -u host-canary.service -o cat`.

Episodes, with the website's `cpu_ms` p50/p95 on DB-free requests (`db_n=0 dbp_n=0` in the access log, from VictoriaLogs) in the same minutes:

```bash
ssh contabo-a python3 - --from 2026-12-09T14:20Z [--to ...] [--baseline FROM,TO] < observability/host-canary/episodes.py
```

Row `hh:mm` holds the sample the canary took at `hh:mm:30`, so an episode `[start, end)` and its website window cover the same wall-clock minutes.
An episode that is still slow at the last minute of the range is marked as cut off (its true end is later).
Website containers created in or up to 5 min before a window are listed, because a fresh gunicorn worker is slower; cpu_ms is then also given for warm containers only.
A minute counts as slow when the loop's best wall time is at least 1.5x its baseline, or when Redis PING and SELECT 1 are both at least 2x theirs.
The baseline is the 20th percentile of the range.
Slow minutes 1 minute apart are merged, and episodes shorter than 3 minutes are dropped.
Retention is 2 days on the host, then the daily S3 archive (see [`../README.md`](../README.md)).
