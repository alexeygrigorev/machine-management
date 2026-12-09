# Host canary: first slow episodes, 2026-12-09

Intake 4bb1793b. Canary: observability/host-canary. Query/regenerate: `ssh contabo-a python3 - --from 2026-12-09T14:20Z < episodes.py`.

## Summary
contabo-a (vmd210004): 11 episodes in 3 h, totalling 73 of 182 minutes. The longest ran 16:37-16:55Z (18 min). The episode starting 17:19Z was still running when the report ran. They come in bursts 3-18 min long, separated by 2-30 min of normal operation.
contabo-b (vmd210005): no slow episode in the same 3 h.

| Episode (UTC) | Loop wall (thread CPU) | Redis PING | SELECT 1 | Ping peer / third | Missing jiffies | Guest busy | Website cpu_ms p50/p95 before -> during |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 14:37-14:43 | 1.3x (1.3x) | 6.8x | 6.2x | 7.9x / 1.1x | 1.6% -> 12.8% | 12.6% -> 19.0% | 4/34 -> 15/110 |
| 14:46-14:55 | 1.3x (1.3x) | 5.7x | 5.0x | 14.4x / 1.2x | -> 17.0% | -> 18.3% | 8/86 -> 13/99 |
| 15:00-15:05 | 1.2x (1.2x) | 4.5x | 2.5x | 1.8x / 1.0x | -> 9.7% | -> 19.6% | 7/31 -> 9/51 |
| 15:20-15:24 | 1.3x (1.3x) | 9.7x | 3.8x | 2.0x / 1.0x | -> 3.2% | -> 14.1% | 7/22 -> 4/33 |
| 15:56-16:02 | 1.2x (1.2x) | 2.4x | 2.7x | 3.5x / 1.1x | -> 8.3% | -> 16.1% | 2/6 -> 4/33 |
| 16:15-16:18 | 1.2x (1.2x) | 7.6x | 3.4x | 3.5x / 1.0x | -> 5.5% | -> 20.6% | 3/27 -> 4/33 |
| 16:20-16:26 | 1.1x (1.1x) | 4.7x | 3.9x | 4.1x / 1.1x | -> 4.8% | -> 21.1% | 7/33 -> 4/37 |
| 16:37-16:55 | 1.3x (1.3x) | 6.2x | 5.8x | 10.9x / 1.3x | -> 22.5% | -> 20.9% | 5/51 -> 15/120 |
| 16:58-17:02 | 1.3x (1.3x) | 14.5x | 3.2x | 15.9x / 1.6x | -> 25.5% | -> 19.9% | 11/98 -> 13/99 |
| 17:06-17:15 | 1.3x (1.3x) | 6.7x | 7.3x | 12.9x / 1.2x | -> 23.3% | -> 21.2% | 12/88 -> 12/107 |
| 17:19-17:22+ | 1.3x (1.3x) | 6.8x | 4.8x | 7.2x / 1.1x | -> 22.3% | -> 27.3% | 13/140 -> 10/71 |

## Is the slowdown inside the guest with no in-guest load?
Yes. The slowdown happens inside the contabo-a guest, and in-guest load does not cause it:
- The canary's fixed CPU loop does the same work every minute. In every episode its thread CPU time rises together with its wall time, by 1.1-1.3x. The thread is not waiting for a CPU; the same instructions simply take more CPU time to run.
- Reported steal stays at 0. Meanwhile the share of time missing from /proc/stat rises from a 1.6% baseline to 3-26%: the guest loses time it cannot account to any state.
- The guest stays mostly idle. Its busy share goes from 12.6% to 14-27% of 16 vCPUs, which fits the same work taking longer rather than new work arriving. The website's request load did not change.
- Loopback Redis and SELECT 1, which never leave the VM, slow down 2.4-14.5x.
- The website's CPU time per request on DB-free routes rises at the same time, with p95 up to 99-120 ms against a 6-34 ms normal.
- contabo-b runs the same canary with a similar load and has no episode in these 3 hours.
- Ping from contabo-a to the third host barely moves (1.0-1.6x), while ping to contabo-b over the private tunnel inflates up to 16x. The tunnel is encrypted in the guest, which probably explains the difference. The outside network looks normal, so the cause sits in contabo-a's vCPU.

Verbatim episodes.py output follows.

## contabo-a: 182 minutes, 2026-12-09 14:20 .. 2026-12-09 17:21 UTC
Baseline (p20): loop 10.84 ms (thread CPU 10.77), Redis PING 0.051 ms, SELECT 1 0.112 ms, ping peer 1.56 / third 34.77 ms, guest busy 12.6%, missing jiffies 1.6%

### Episode 2026-12-09 14:37 - 2026-12-09 14:43 UTC (6 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 14.19 | 1.3x |
| Fixed loop thread CPU, ms | 10.77 | 14.20 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 3.80 | -x |
| Redis PING, ms | 0.051 | 0.344 | 6.8x |
| SELECT 1, ms | 0.112 | 0.693 | 6.2x |
| Ping other host, ms | 1.56 | 12.33 | 7.9x |
| Ping third host, ms | 34.77 | 37.97 | 1.1x |
| Guest busy share | 0.126 | 0.190 | 1.5x |
| Missing jiffies share | 0.016 | 0.128 | 8.1x |
| Website cpu_ms p50 / p95, DB-free routes | 4 / 34 (n=240, the 6 min before) | 15 / 110 (n=150) | |

### Episode 2026-12-09 14:46 - 2026-12-09 14:55 UTC (9 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 13.67 | 1.3x |
| Fixed loop thread CPU, ms | 10.77 | 13.67 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 3.05 | -x |
| Redis PING, ms | 0.051 | 0.287 | 5.7x |
| SELECT 1, ms | 0.112 | 0.564 | 5.0x |
| Ping other host, ms | 1.56 | 22.46 | 14.4x |
| Ping third host, ms | 34.77 | 42.20 | 1.2x |
| Guest busy share | 0.126 | 0.183 | 1.5x |
| Missing jiffies share | 0.016 | 0.170 | 10.7x |
| Website cpu_ms p50 / p95, DB-free routes | 8 / 86 (n=251, the 9 min before) | 13 / 99 (n=359) | |

### Episode 2026-12-09 15:00 - 2026-12-09 15:05 UTC (5 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 13.22 | 1.2x |
| Fixed loop thread CPU, ms | 10.77 | 13.18 | 1.2x |
| Largest busy-loop gap, ms | 0.00 | 0.00 | -x |
| Redis PING, ms | 0.051 | 0.227 | 4.5x |
| SELECT 1, ms | 0.112 | 0.282 | 2.5x |
| Ping other host, ms | 1.56 | 2.86 | 1.8x |
| Ping third host, ms | 34.77 | 36.12 | 1.0x |
| Guest busy share | 0.126 | 0.196 | 1.6x |
| Missing jiffies share | 0.016 | 0.097 | 6.1x |
| Website cpu_ms p50 / p95, DB-free routes | 7 / 31 (n=160, the 5 min before) | 9 / 51 (n=183) | |

### Episode 2026-12-09 15:20 - 2026-12-09 15:24 UTC (4 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 13.89 | 1.3x |
| Fixed loop thread CPU, ms | 10.77 | 13.89 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 2.16 | -x |
| Redis PING, ms | 0.051 | 0.488 | 9.7x |
| SELECT 1, ms | 0.112 | 0.425 | 3.8x |
| Ping other host, ms | 1.56 | 3.09 | 2.0x |
| Ping third host, ms | 34.77 | 35.47 | 1.0x |
| Guest busy share | 0.126 | 0.141 | 1.1x |
| Missing jiffies share | 0.016 | 0.032 | 2.0x |
| Website cpu_ms p50 / p95, DB-free routes | 7 / 22 (n=227, the 4 min before) | 4 / 33 (n=135) | |

### Episode 2026-12-09 15:56 - 2026-12-09 16:02 UTC (6 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 13.44 | 1.2x |
| Fixed loop thread CPU, ms | 10.77 | 13.42 | 1.2x |
| Largest busy-loop gap, ms | 0.00 | 1.32 | -x |
| Redis PING, ms | 0.051 | 0.122 | 2.4x |
| SELECT 1, ms | 0.112 | 0.300 | 2.7x |
| Ping other host, ms | 1.56 | 5.48 | 3.5x |
| Ping third host, ms | 34.77 | 38.20 | 1.1x |
| Guest busy share | 0.126 | 0.161 | 1.3x |
| Missing jiffies share | 0.016 | 0.083 | 5.2x |
| Website cpu_ms p50 / p95, DB-free routes | 2 / 6 (n=1462, the 6 min before) | 4 / 33 (n=1157) | |

### Episode 2026-12-09 16:15 - 2026-12-09 16:18 UTC (3 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 13.03 | 1.2x |
| Fixed loop thread CPU, ms | 10.77 | 13.01 | 1.2x |
| Largest busy-loop gap, ms | 0.00 | 2.28 | -x |
| Redis PING, ms | 0.051 | 0.385 | 7.6x |
| SELECT 1, ms | 0.112 | 0.382 | 3.4x |
| Ping other host, ms | 1.56 | 5.48 | 3.5x |
| Ping third host, ms | 34.77 | 35.70 | 1.0x |
| Guest busy share | 0.126 | 0.206 | 1.6x |
| Missing jiffies share | 0.016 | 0.055 | 3.5x |
| Website cpu_ms p50 / p95, DB-free routes | 3 / 27 (n=529, the 3 min before) | 4 / 33 (n=473) | |

### Episode 2026-12-09 16:20 - 2026-12-09 16:26 UTC (6 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 12.22 | 1.1x |
| Fixed loop thread CPU, ms | 10.77 | 12.11 | 1.1x |
| Largest busy-loop gap, ms | 0.00 | 1.19 | -x |
| Redis PING, ms | 0.051 | 0.236 | 4.7x |
| SELECT 1, ms | 0.112 | 0.438 | 3.9x |
| Ping other host, ms | 1.56 | 6.45 | 4.1x |
| Ping third host, ms | 34.77 | 36.55 | 1.1x |
| Guest busy share | 0.126 | 0.211 | 1.7x |
| Missing jiffies share | 0.016 | 0.048 | 3.0x |
| Website cpu_ms p50 / p95, DB-free routes | 7 / 33 (n=1045, the 6 min before) | 4 / 37 (n=1198) | |

### Episode 2026-12-09 16:37 - 2026-12-09 16:55 UTC (18 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 13.89 | 1.3x |
| Fixed loop thread CPU, ms | 10.77 | 13.80 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 2.95 | -x |
| Redis PING, ms | 0.051 | 0.313 | 6.2x |
| SELECT 1, ms | 0.112 | 0.649 | 5.8x |
| Ping other host, ms | 1.56 | 16.99 | 10.9x |
| Ping third host, ms | 34.77 | 45.94 | 1.3x |
| Guest busy share | 0.126 | 0.209 | 1.7x |
| Missing jiffies share | 0.016 | 0.225 | 14.2x |
| Website cpu_ms p50 / p95, DB-free routes | 5 / 51 (n=2718, the 18 min before) | 15 / 120 (n=1996) | |

### Episode 2026-12-09 16:58 - 2026-12-09 17:02 UTC (4 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 13.98 | 1.3x |
| Fixed loop thread CPU, ms | 10.77 | 13.98 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 11.96 | -x |
| Redis PING, ms | 0.051 | 0.732 | 14.5x |
| SELECT 1, ms | 0.112 | 0.362 | 3.2x |
| Ping other host, ms | 1.56 | 24.77 | 15.9x |
| Ping third host, ms | 34.77 | 55.03 | 1.6x |
| Guest busy share | 0.126 | 0.199 | 1.6x |
| Missing jiffies share | 0.016 | 0.255 | 16.1x |
| Website cpu_ms p50 / p95, DB-free routes | 11 / 98 (n=279, the 4 min before) | 13 / 99 (n=273) | |

### Episode 2026-12-09 17:06 - 2026-12-09 17:15 UTC (9 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 14.27 | 1.3x |
| Fixed loop thread CPU, ms | 10.77 | 14.22 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 5.72 | -x |
| Redis PING, ms | 0.051 | 0.340 | 6.7x |
| SELECT 1, ms | 0.112 | 0.822 | 7.3x |
| Ping other host, ms | 1.56 | 20.10 | 12.9x |
| Ping third host, ms | 34.77 | 43.43 | 1.2x |
| Guest busy share | 0.126 | 0.212 | 1.7x |
| Missing jiffies share | 0.016 | 0.233 | 14.7x |
| Website cpu_ms p50 / p95, DB-free routes | 12 / 88 (n=630, the 9 min before) | 12 / 107 (n=552) | |

### Episode 2026-12-09 17:19 - 2026-12-09 17:22 UTC (3 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.84 | 14.08 | 1.3x |
| Fixed loop thread CPU, ms | 10.77 | 14.06 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 4.42 | -x |
| Redis PING, ms | 0.051 | 0.345 | 6.8x |
| SELECT 1, ms | 0.112 | 0.537 | 4.8x |
| Ping other host, ms | 1.56 | 11.24 | 7.2x |
| Ping third host, ms | 34.77 | 39.55 | 1.1x |
| Guest busy share | 0.126 | 0.273 | 2.2x |
| Missing jiffies share | 0.016 | 0.223 | 14.1x |
| Website cpu_ms p50 / p95, DB-free routes | 13 / 140 (n=220, the 3 min before) | 10 / 71 (n=285) | |

## contabo-b: 182 minutes, 2026-12-09 14:20 .. 2026-12-09 17:21 UTC
Baseline (p20): loop 14.79 ms (thread CPU 14.70), Redis PING - ms, SELECT 1 0.115 ms, ping peer 1.44 / third 34.98 ms, guest busy 17.3%, missing jiffies 1.6%

No slow episode.

