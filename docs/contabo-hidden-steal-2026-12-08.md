# Contabo VMs lose CPU to their KVM hosts (hidden steal), 2026-12-08

Hub intake: `78768c42-83fe-4579-884c-f4db9b39881f`. This was a read-only diagnosis: no host, container or database was changed.

## Symptom

The datatalks.club web (contabo-a) talks to Postgres `pg-shared` (contabo-b) over WireGuard
(`10.100.0.2:5432` -> `docker-proxy`/DNAT -> `pg-shared-wg-bridge` socat -> `pg-shared`).
Round trips have a long, heavy tail. A page makes 16-40 of them, so the site is slow even when its own load is low.

## Cause

Both `contabo-a` and `contabo-b` are KVM guests that lose CPU to the hypervisor. Contabo turns off steal
reporting (the `/proc/stat` `steal` column is `0`), so the lost time does not show as `st` in `top` or in node-exporter.
It shows in two places:

1. **CPU time missing from accounting:** a vCPU that the host deschedules while it is busy misses its ticks. The sum of all
   `/proc/stat` modes then falls short of `HZ * ncpu * dt`.
2. **Wall-clock gaps without guest scheduling:** a busy loop pinned to one vCPU sees gaps of 50-260 ms
   while its own `schedstat` run_delay stays at about 0. The guest scheduler did not cause the gap; the hypervisor took the vCPU.

Measured on 2026-12-08, 13:49-13:56 CET:

| Measurement | Result |
| --- | --- |
| contabo-b missing CPU time (180 s) | 8.0% overall, 15-41% in stall seconds; one 1 s sampler sleep took 1.64 s |
| contabo-a missing CPU time (120 s, a later window) | 12.0% (contabo-b 4.3% in the same window) |
| Busy-loop gaps on contabo-b, cpu12 | 51 gaps >20 ms in 180 s, max 259.5 ms with run_delay 0.08 ms |
| A->B WireGuard ping, 5/s | p50 5.2, p95 64.1, p99 192 ms |
| SELECT 1 from the website container to pg-shared | p50 9.8, p95 80.3, p99 180.8 ms |
| SELECT 1 on the same VM (B -> pg-shared, A -> pg-standby-shared) | p50 0.6-1.0, p95 3.1-5.8, p99 23.8-25.7 ms |
| Worst A->B ping per second when B hidden steal >=12% vs <5% | 64.1 ms vs 9.6 ms (SELECT 1: 90.3 vs 20.0 ms) |
| 24 h history, `1 - sum(rate(node_cpu_seconds_total))/ncpu` | A 2.0-13.2%, B 3.1-12.8%, peaks 17:00-19:00, lowest 03:00-07:00 |

Candidates ruled out on contabo-b: softirq (1.5-2.5%, flat across stalls), irq (0), conntrack (3-6k of 262k, no drops),
docker healthcheck exec churn (5 execs/s, 120-540 forks/s; correlation with stalls 0.22), Traefik and Postgres CPU
(these cannot cause gaps on a pinned vCPU whose run_delay stays at about 0), snapd (idle).

A changing guest kernel settings, a tenant or a container cannot remove this. Inside the guests, the only lever is how many
stalling hops a query crosses: a same-VM query is 8-12x faster at p50 than a cross-VM one. Even so, the hidden steal leaves
same-VM p99 near 25 ms. A durable fix needs host-level action from Contabo (move the VMs off the contended host) or dedicated-CPU
plans.

## Reproduce

The scripts are in [`observability/hidden-steal/`](../observability/hidden-steal/). Copy them to the host and run them at the same time:

```bash
scp observability/hidden-steal/{collect.sh,gap_probe.py} contabo-b:/tmp/
ssh contabo-b 'bash /tmp/collect.sh 180' > b_collect.txt &          # per-second /proc/stat, PSI, conntrack
ssh contabo-b 'python3 /tmp/gap_probe.py 180 12' > b_gaps.txt &     # busy loop pinned to vCPU 12 (uses one vCPU)
ssh contabo-a 'ping -D -i 0.2 -c 900 10.100.0.2' > a_wg.txt &
wait
python3 observability/hidden-steal/analyze.py b_collect.txt cpu cpu12   # "miss" column = hidden steal
```

`select1_probe.py` measures SELECT 1 round trips over one persistent connection, using the container's own `DATABASE_URL`.
Copy it into the website container with `docker cp` and run `python /tmp/select1_probe.py 1800 0.2` for the 30-minute AC2 window.
It prints only timestamps and latencies, never the URL.
