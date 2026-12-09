# Host canary (contabo-a, contabo-b)

Runs every minute on both Contabo VMs (vmd210004 = contabo-a, vmd210005 = contabo-b). Each run measures
how fast the VM is right now, from inside the guest, without loading it. The aim is to record each
hidden-steal episode (see [`../../docs/contabo-hidden-steal-2026-12-08.md`](../../docs/contabo-hidden-steal-2026-12-08.md))
with its start, end and size.

A run uses one vCPU (`CPUAffinity=12`) for about 1.1 s, of which roughly 0.27 s is CPU time, so about 0.45% of one core.
It uses the Python standard library only. There is no `CPUQuota`, because throttling would show up as fake scheduling gaps.

| Metric (label `host`) | What |
| --- | --- |
| `canary_loop_wall_ms{stat=min\|max}`, `canary_loop_cpu_ms{stat=min\|max}` | Wall and thread CPU time of a fixed Python loop (200k iterations, 3 runs). If both grow together, the vCPU itself got slower. If only wall time grows, the guest preempted the thread. |
| `canary_gap_max_ms`, `canary_gap_count{over=1ms\|5ms\|20ms}`, `canary_gap_run_delay_ms` | Largest clock gap in a 150 ms busy loop ([`gap_probe.py`](../hidden-steal/gap_probe.py)). A gap with no run_delay means the time was taken below the guest. |
| `canary_missing_jiffies_ratio{cpu=all\|pinned}`, `canary_guest_busy_ratio{cpu=all\|pinned}` | Over the last minute: the share of expected jiffies missing from `/proc/stat` (hidden steal, from [`analyze.py`](../hidden-steal/analyze.py)), and the guest's own non-idle share (in-guest load). |
| `canary_redis_ping_ms{stat=p50\|max}` | 20 Redis PINGs to `website-redis` over the container's own 127.0.0.1 (contabo-a only) |
| `canary_select1_ms{stat=p50\|max}` | 20 `SELECT 1` round trips over the Postgres container's own 127.0.0.1: pg-website on A, pg-shared on B. The session is read-only. pg_hba already trusts 127.0.0.1, so no password is stored. PgBouncer is not used. |
| `canary_ping_ms{target=peer\|third,stat=avg\|max}`, `canary_ping_loss_ratio` | 5 ICMP pings to the other host over WireGuard, and to the Hetzner host 135.181.114.209 |
| `canary_probe_error{probe}`, `canary_self_cpu_ms`, `canary_run_seconds` | Probe health and the canary's own cost |

Redis and Postgres are reached by entering the container's network namespace (`setns`) and connecting to 127.0.0.1.
Nothing in the containers is changed, and no `docker exec` is used. The container PID is cached in `/var/lib/host-canary`.
`docker inspect` runs only when the cached PID is stale.

## Install, update, uninstall

From a machine-management checkout with `ssh contabo-a` / `ssh contabo-b` (passwordless `sudo -n`):

```bash
observability/host-canary/install.sh contabo-a    # also: contabo-b; re-run to update
observability/host-canary/uninstall.sh contabo-a  # stops the timer, removes units, /opt/host-canary, /etc/host-canary.env
```

The install script copies `canary.py`, `../hidden-steal/analyze.py` and `../hidden-steal/gap_probe.py` to `/opt/host-canary/`.
It also installs [`hosts/<host>.env`](hosts/) as `/etc/host-canary.env`, plus `host-canary.service` and `host-canary.timer`.
It enables the timer (`WantedBy=timers.target`, so it survives a reboot) and runs the service once.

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

A minute counts as slow when the loop's best wall time is at least 1.5x its baseline, or when Redis PING and SELECT 1 are both at least 2x theirs.
The baseline is the 20th percentile of the range.
Slow minutes 1 minute apart are merged, and episodes shorter than 3 minutes are dropped.
Retention is 2 days on the host, then the daily S3 archive (see [`../README.md`](../README.md)).
