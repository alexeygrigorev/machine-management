# Host canary: first slow episodes, 2026-12-09

Intake 4bb1793b. The canary is in [`observability/host-canary`](../observability/host-canary/README.md). To regenerate this report:
`ssh contabo-a python3 - --from 2026-12-09T14:20Z --to 2026-12-09T17:33Z < observability/host-canary/episodes.py`.

The range is 14:20-17:33Z, 193 minutes per host. It ends where the canary code changed (17:33Z, the CPU cap and the sub-millisecond gap maximum), so every minute here was measured the same way.
Every time below is the minute in which the canary took its sample (it runs at hh:mm:30). The website cpu_ms is for exactly those minutes.

Corrected version. The first version (38e83ad) labelled each sample with the following minute, so its episode times were one minute late. It also took the website cpu_ms from that shifted window, ended at 17:21Z with the last episode cut off, and did not show the website's rolling deploys.

## Summary
contabo-a (vmd210004) had 12 episodes in 193 minutes, 80 slow minutes in total. They lasted 3-18 minutes and were separated by 2-32 minutes of normal operation. The longest ran 16:36-16:54Z. No episode is cut off at either end of the range.
contabo-b (vmd210005) had no episode in the same minutes.
More than 5% of the guest's time was missing from /proc/stat in 100 of 196 minutes on contabo-a, against 6 of 195 on contabo-b. It was over 20% in 53 minutes on contabo-a and in none on contabo-b.

Baseline on contabo-a (20th percentile of the range): fixed loop 10.88 ms wall (10.78 ms thread CPU), Redis PING 0.050 ms, SELECT 1 0.115 ms, ping to contabo-b 1.59 ms and to the third host 34.78 ms, missing time 1.6%, guest busy 12.8% of 16 vCPUs.
In the table, "New website container" lists website containers created during the episode or up to 5 minutes before it, because a fresh container's first requests are slower.

| Episode (UTC) | Loop wall (thread CPU) | Redis PING | SELECT 1 | Ping peer / third | Missing jiffies | Guest busy | Website cpu_ms p50/p95 before -> during | New website container |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 14:36-14:42 | 1.3x (1.3x) | 6.9x | 6.0x | 7.8x / 1.1x | 12.8% | 19.0% | 3/25 -> 13/100 | 14:33, 14:35 |
| 14:45-14:54 | 1.3x (1.3x) | 5.8x | 4.9x | 14.1x / 1.2x | 17.0% | 18.3% | 9/89 -> 11/99 | none |
| 14:59-15:04 | 1.2x (1.2x) | 4.6x | 2.5x | 1.8x / 1.0x | 9.7% | 19.6% | 7/38 -> 10/53 | none |
| 15:19-15:23 | 1.3x (1.3x) | 9.8x | 3.7x | 1.9x / 1.0x | 3.2% | 14.1% | 7/23 -> 5/25 | none |
| 15:55-16:01 | 1.2x (1.2x) | 2.5x | 2.6x | 3.5x / 1.1x | 8.3% | 16.1% | 2/5 -> 4/32 | 15:51 |
| 16:14-16:17 | 1.2x (1.2x) | 7.8x | 3.3x | 3.4x / 1.0x | 5.5% | 20.6% | 3/25 -> 4/30 | 16:13 |
| 16:19-16:25 | 1.1x (1.1x) | 4.8x | 3.8x | 4.1x / 1.1x | 4.8% | 21.1% | 5/33 -> 5/38 | 16:21 |
| 16:36-16:54 | 1.3x (1.3x) | 6.3x | 5.6x | 10.7x / 1.3x | 22.5% | 20.9% | 5/48 -> 14/114 | 16:33, 16:37 |
| 16:57-17:01 | 1.3x (1.3x) | 14.8x | 3.1x | 15.6x / 1.6x | 25.5% | 19.9% | 10/107 -> 13/90 | none |
| 17:05-17:14 | 1.3x (1.3x) | 6.9x | 7.2x | 12.7x / 1.2x | 23.3% | 21.2% | 12/88 -> 12/97 | none |
| 17:18-17:21 | 1.3x (1.3x) | 7.0x | 4.7x | 7.1x / 1.1x | 22.3% | 27.3% | 18/155 -> 9/60 | 17:13, 17:17 |
| 17:25-17:32 | 1.3x (1.3x) | 7.3x | 4.1x | 21.5x / 1.8x | 32.4% | 33.0% | 14/117 -> 20/138 | 17:20, 17:25, 17:26 |

## Is the slowdown present inside the guest with no in-guest load?
The slowdown is inside the contabo-a guest, and in-guest load does not explain it. A production host never has zero load, so this cannot be shown literally. The canary's own pinned single-thread loop is the closest we can get to a measurement with no load, and the five episodes with no website deploy rule out the deploys.
- **Same work, more CPU time.** The canary runs the same fixed loop every minute on one pinned vCPU. In every episode its thread CPU time rises with its wall time (1.1-1.3x). The thread was not waiting in a run queue. The guest kernel counted it as running while it did less work. This is what time taken away below the guest looks like when steal is not reported.
- **Missing time.** Reported steal stays at 0. The share of time missing from /proc/stat rises from a 1.6% baseline to 3-32% in the episodes.
- **Little in-guest load.** Guest busy share was 14-21% of 16 vCPUs in the five episodes with no new website container (14:45, 14:59, 15:19, 16:57, 17:05Z), so at least 12 vCPUs were idle. A 1.3x inflation of the baseline 12.8% alone gives about 17%. Those five episodes show the same loop inflation (1.2-1.3x), Redis 4.6-14.8x, SELECT 1 2.5-7.2x and missing time 3-26% as the episodes that overlap a deploy.
- **Deploys overlap some episodes but do not explain them.** The website was redeployed about every 5-10 minutes this afternoon. 7 of the 12 episodes include a new container. The highest busy share (33.0%, 17:25-17:32Z) came with three new containers, and that episode also had the highest missing time (32%).
- **Loopback slows too.** Redis PING and SELECT 1 slow 2.5-15x even though they never leave the VM.
- **The other host is fine.** contabo-b runs the same canary at a higher baseline busy share (17.4%) and had no episode.
- **The outside network is normal.** Ping to the third host barely moves (1.0-1.8x). Ping to contabo-b over WireGuard inflates up to 21x, but WireGuard runs in the guest.
- **Website.** Its cpu_ms on DB-free routes is 4-20 ms p50 and 25-138 ms p95 in the episodes. The "before" windows sit in the same degraded afternoon (episodes are 2-32 minutes apart), so the before/after step is small. The fair reference is the healthy morning after the migration: hourly p50 2 ms and p95 8-19 ms, 05-11Z (intake note 8).

The `Largest busy-loop gap` baseline reads 0.00 because, before 17:33Z, the canary reported 0 when no gap exceeded 1 ms. Since then it reports the largest step even when it is under 1 ms.

## Verbatim episodes.py output

## contabo-a: 193 minutes, 2026-12-09 14:20 .. 2026-12-09 17:32 UTC
Baseline (p20): loop 10.88 ms (thread CPU 10.78), Redis PING 0.050 ms, SELECT 1 0.115 ms, ping peer 1.59 / third 34.78 ms, guest busy 12.8%, missing jiffies 1.6%

### Episode 2026-12-09 14:36 - 2026-12-09 14:42 UTC (6 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 14.19 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 14.20 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 3.80 | -x |
| Redis PING, ms | 0.050 | 0.344 | 6.9x |
| SELECT 1, ms | 0.115 | 0.693 | 6.0x |
| Ping other host, ms | 1.59 | 12.33 | 7.8x |
| Ping third host, ms | 34.78 | 37.97 | 1.1x |
| Guest busy share | 0.128 | 0.190 | 1.5x |
| Missing jiffies share | 0.016 | 0.128 | 7.8x |
| Website cpu_ms p50 / p95, DB-free routes | 3 / 25 (n=249, the 6 min before) | 13 / 100 (n=175) | |
| Same, containers created >= 5 min before the window only | 3 / 8 (n=24) | 27 / 27 (n=2) | |

Website containers created during or just before the episode (rolling deploy): 2026-12-09T14:33:38Z, 2026-12-09T14:35:15Z, 2026-12-09T14:35:16Z.

### Episode 2026-12-09 14:45 - 2026-12-09 14:54 UTC (9 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.67 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 13.67 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 3.05 | -x |
| Redis PING, ms | 0.050 | 0.287 | 5.8x |
| SELECT 1, ms | 0.115 | 0.564 | 4.9x |
| Ping other host, ms | 1.59 | 22.46 | 14.1x |
| Ping third host, ms | 34.78 | 42.20 | 1.2x |
| Guest busy share | 0.128 | 0.183 | 1.4x |
| Missing jiffies share | 0.016 | 0.170 | 10.4x |
| Website cpu_ms p50 / p95, DB-free routes | 9 / 89 (n=229, the 9 min before) | 11 / 99 (n=379) | |
| Same, containers created >= 5 min before the window only | 27 / 27 (n=2) | 11 / 99 (n=379) | |

### Episode 2026-12-09 14:59 - 2026-12-09 15:04 UTC (5 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.22 | 1.2x |
| Fixed loop thread CPU, ms | 10.78 | 13.18 | 1.2x |
| Largest busy-loop gap, ms | 0.00 | 0.00 | -x |
| Redis PING, ms | 0.050 | 0.227 | 4.6x |
| SELECT 1, ms | 0.115 | 0.282 | 2.5x |
| Ping other host, ms | 1.59 | 2.86 | 1.8x |
| Ping third host, ms | 34.78 | 36.12 | 1.0x |
| Guest busy share | 0.128 | 0.196 | 1.5x |
| Missing jiffies share | 0.016 | 0.097 | 5.9x |
| Website cpu_ms p50 / p95, DB-free routes | 7 / 38 (n=158, the 5 min before) | 10 / 53 (n=177) | |

### Episode 2026-12-09 15:19 - 2026-12-09 15:23 UTC (4 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.89 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 13.89 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 2.16 | -x |
| Redis PING, ms | 0.050 | 0.488 | 9.8x |
| SELECT 1, ms | 0.115 | 0.425 | 3.7x |
| Ping other host, ms | 1.59 | 3.09 | 1.9x |
| Ping third host, ms | 34.78 | 35.47 | 1.0x |
| Guest busy share | 0.128 | 0.141 | 1.1x |
| Missing jiffies share | 0.016 | 0.032 | 2.0x |
| Website cpu_ms p50 / p95, DB-free routes | 7 / 23 (n=226, the 4 min before) | 5 / 25 (n=145) | |

### Episode 2026-12-09 15:55 - 2026-12-09 16:01 UTC (6 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.44 | 1.2x |
| Fixed loop thread CPU, ms | 10.78 | 13.42 | 1.2x |
| Largest busy-loop gap, ms | 0.00 | 1.32 | -x |
| Redis PING, ms | 0.050 | 0.122 | 2.5x |
| SELECT 1, ms | 0.115 | 0.300 | 2.6x |
| Ping other host, ms | 1.59 | 5.48 | 3.5x |
| Ping third host, ms | 34.78 | 38.20 | 1.1x |
| Guest busy share | 0.128 | 0.161 | 1.3x |
| Missing jiffies share | 0.016 | 0.083 | 5.1x |
| Website cpu_ms p50 / p95, DB-free routes | 2 / 5 (n=1435, the 6 min before) | 4 / 32 (n=1174) | |
| Same, containers created >= 5 min before the window only | None / None (n=0) | None / None (n=0) | |

Website containers created during or just before the episode (rolling deploy): 2026-12-09T15:51:41Z, 2026-12-09T15:51:41Z.

### Episode 2026-12-09 16:14 - 2026-12-09 16:17 UTC (3 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.03 | 1.2x |
| Fixed loop thread CPU, ms | 10.78 | 13.01 | 1.2x |
| Largest busy-loop gap, ms | 0.00 | 2.28 | -x |
| Redis PING, ms | 0.050 | 0.385 | 7.8x |
| SELECT 1, ms | 0.115 | 0.382 | 3.3x |
| Ping other host, ms | 1.59 | 5.48 | 3.4x |
| Ping third host, ms | 34.78 | 35.70 | 1.0x |
| Guest busy share | 0.128 | 0.206 | 1.6x |
| Missing jiffies share | 0.016 | 0.055 | 3.3x |
| Website cpu_ms p50 / p95, DB-free routes | 3 / 25 (n=574, the 3 min before) | 4 / 30 (n=550) | |
| Same, containers created >= 5 min before the window only | None / None (n=0) | 2 / 2 (n=2) | |

Website containers created during or just before the episode (rolling deploy): 2026-12-09T16:13:07Z, 2026-12-09T16:13:10Z.

### Episode 2026-12-09 16:19 - 2026-12-09 16:25 UTC (6 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 12.22 | 1.1x |
| Fixed loop thread CPU, ms | 10.78 | 12.11 | 1.1x |
| Largest busy-loop gap, ms | 0.00 | 1.19 | -x |
| Redis PING, ms | 0.050 | 0.236 | 4.8x |
| SELECT 1, ms | 0.115 | 0.438 | 3.8x |
| Ping other host, ms | 1.59 | 6.45 | 4.1x |
| Ping third host, ms | 34.78 | 36.55 | 1.1x |
| Guest busy share | 0.128 | 0.211 | 1.6x |
| Missing jiffies share | 0.016 | 0.048 | 2.9x |
| Website cpu_ms p50 / p95, DB-free routes | 5 / 33 (n=1033, the 6 min before) | 5 / 38 (n=1145) | |
| Same, containers created >= 5 min before the window only | None / None (n=0) | 13 / 38 (n=360) | |

Website containers created during or just before the episode (rolling deploy): 2026-12-09T16:21:40Z, 2026-12-09T16:21:44Z.

### Episode 2026-12-09 16:36 - 2026-12-09 16:54 UTC (18 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.89 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 13.80 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 2.95 | -x |
| Redis PING, ms | 0.050 | 0.313 | 6.3x |
| SELECT 1, ms | 0.115 | 0.649 | 5.6x |
| Ping other host, ms | 1.59 | 16.99 | 10.7x |
| Ping third host, ms | 34.78 | 45.94 | 1.3x |
| Guest busy share | 0.128 | 0.209 | 1.6x |
| Missing jiffies share | 0.016 | 0.225 | 13.8x |
| Website cpu_ms p50 / p95, DB-free routes | 5 / 48 (n=2714, the 18 min before) | 14 / 114 (n=2126) | |
| Same, containers created >= 5 min before the window only | None / None (n=0) | 7 / 60 (n=224) | |

Website containers created during or just before the episode (rolling deploy): 2026-12-09T16:33:41Z, 2026-12-09T16:37:21Z, 2026-12-09T16:37:54Z.

### Episode 2026-12-09 16:57 - 2026-12-09 17:01 UTC (4 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.98 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 13.98 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 11.96 | -x |
| Redis PING, ms | 0.050 | 0.732 | 14.8x |
| SELECT 1, ms | 0.115 | 0.362 | 3.1x |
| Ping other host, ms | 1.59 | 24.77 | 15.6x |
| Ping third host, ms | 34.78 | 55.03 | 1.6x |
| Guest busy share | 0.128 | 0.199 | 1.5x |
| Missing jiffies share | 0.016 | 0.255 | 15.6x |
| Website cpu_ms p50 / p95, DB-free routes | 10 / 107 (n=294, the 4 min before) | 13 / 90 (n=263) | |

### Episode 2026-12-09 17:05 - 2026-12-09 17:14 UTC (9 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 14.27 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 14.22 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 5.72 | -x |
| Redis PING, ms | 0.050 | 0.340 | 6.9x |
| SELECT 1, ms | 0.115 | 0.822 | 7.2x |
| Ping other host, ms | 1.59 | 20.10 | 12.7x |
| Ping third host, ms | 34.78 | 43.43 | 1.2x |
| Guest busy share | 0.128 | 0.212 | 1.7x |
| Missing jiffies share | 0.016 | 0.233 | 14.3x |
| Website cpu_ms p50 / p95, DB-free routes | 12 / 88 (n=630, the 9 min before) | 12 / 97 (n=571) | |

### Episode 2026-12-09 17:18 - 2026-12-09 17:21 UTC (3 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 14.08 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 14.06 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 4.42 | -x |
| Redis PING, ms | 0.050 | 0.345 | 7.0x |
| SELECT 1, ms | 0.115 | 0.537 | 4.7x |
| Ping other host, ms | 1.59 | 11.24 | 7.1x |
| Ping third host, ms | 34.78 | 39.55 | 1.1x |
| Guest busy share | 0.128 | 0.273 | 2.1x |
| Missing jiffies share | 0.016 | 0.223 | 13.7x |
| Website cpu_ms p50 / p95, DB-free routes | 18 / 155 (n=196, the 3 min before) | 9 / 60 (n=295) | |
| Same, containers created >= 5 min before the window only | 24 / 188 (n=90) | 12 / 55 (n=16) | |

Website containers created during or just before the episode (rolling deploy): 2026-12-09T17:13:25Z, 2026-12-09T17:17:45Z.

### Episode 2026-12-09 17:25 - 2026-12-09 17:32 UTC (7 min)

| Metric | Baseline | Episode median | Inflation |
| --- | --- | --- | --- |
| Fixed loop wall, ms | 10.88 | 13.88 | 1.3x |
| Fixed loop thread CPU, ms | 10.78 | 13.85 | 1.3x |
| Largest busy-loop gap, ms | 0.00 | 4.51 | -x |
| Redis PING, ms | 0.050 | 0.363 | 7.3x |
| SELECT 1, ms | 0.115 | 0.475 | 4.1x |
| Ping other host, ms | 1.59 | 34.16 | 21.5x |
| Ping third host, ms | 34.78 | 64.22 | 1.8x |
| Guest busy share | 0.128 | 0.330 | 2.6x |
| Missing jiffies share | 0.016 | 0.324 | 19.8x |
| Website cpu_ms p50 / p95, DB-free routes | 14 / 117 (n=750, the 7 min before) | 20 / 138 (n=837) | |
| Same, containers created >= 5 min before the window only | 12 / 55 (n=16) | 16 / 127 (n=52) | |

Website containers created during or just before the episode (rolling deploy): 2026-12-09T17:20:56Z, 2026-12-09T17:25:09Z, 2026-12-09T17:26:34Z.

## contabo-b: 193 minutes, 2026-12-09 14:20 .. 2026-12-09 17:32 UTC
Baseline (p20): loop 14.82 ms (thread CPU 14.75), Redis PING - ms, SELECT 1 0.116 ms, ping peer 1.50 / third 34.98 ms, guest busy 17.4%, missing jiffies 1.7%

No slow episode.

