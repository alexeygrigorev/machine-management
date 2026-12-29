# Website canary review · 29 December 2026

**Staging only.** The public canary serves an isolated snapshot. Only its cache and WAF configs changed on contabo-c. Local and deployed SHA-256 values matched for cache.conf (`55fc7a86f8c1fe9c0ec32ef20ba47022077d289b3e658424d45317f262ccd026`) and waf.conf (`151df110119318e22a9a51f1a213f6d1e65a345890074e567a477560c49324c0`). To undo these changes, restore both files from 4173b43 and recreate only the canary cache and WAF services. Repeat the HTTPS suite.

## Load and isolation

CloudWatch Requests for E1VNMGFFIXBOXX through 12:44 UTC averaged 4.25 requests/s over 24 hours. Across 1,440 one-minute buckets p95 was 7.03 and peak was 11.23. Across 1,008 ten-minute buckets over seven days peak was 17.93. These aggregates do not measure bursts.

The two one-minute runs overlapped. All requests returned 200 with expected cache behavior. Warm-up is excluded. The higher rate exercised WAF and cache directly on the host, outside the per-client Traefik limiter. This synthetic 80% cacheable mix measures neither production capacity nor upstream flood protection.

| Path | Requests/s | HIT | BYPASS | p50 ms | p95 ms | p99 ms | max ms |
|---|---:|---:|---:|---:|---:|---:|---:|
| Hetzner to public HTTPS | 5 | 240 | 60 | 43.68 | 79.85 | 100.79 | 172.61 |
| contabo-c to private WAF | 20 | 960 | 240 | 2.46 | 3.65 | 4.41 | 7.77 |

Run the first two commands in separate terminals. Wait for both to finish before the remaining checks. The final drill temporarily stops only the canary snapshot origin. It restores it on exit. If interrupted during recovery, run `sudo docker compose start origin` in the same canary directory and verify HTTPS again.

```sh
python3 -B edge/website-canary/qualification/load.py
ssh contabo-c 'sudo -n python3 - --private-waf' < edge/website-canary/qualification/load.py
python3 -B edge/website-canary/verify.py
python3 -B scripts/check-website-edge.py
ssh contabo-c 'cd /opt/website-edge-canary && sudo -n python3 -' < edge/website-canary/qualification/dns_outage.py
```

## Failure and enforcement checks

- The HTTPS suite passed including TLS, redirects, bypass, expiry, enforcement before cache, fallback and three 429 responses in a 12-request burst.
- With Docker DNS withdrawn, an expired eligible object returned STALE. A dynamic request and a cookie-bearing request returned branded 503 with no-store and Retry-After 60. Both paths recovered. The [isolated DNS drill](../dns-test/EVIDENCE.md) also tested expiry beyond the stale window and a changed IP.
- The [CRS replay](../waf-test/README.md) reduced false positives from 4/14 to 0/14 with narrow field exclusions. All 16 negative and boundary checks retained their expected outcomes. A legitimate import above 128 KiB still fails. Review the non-file limit and 1 MiB proxy cap against the app's 8 MiB import contract before production.
- Production remains gated on [switch and rollback checks](../README.md#production-switch-and-rollback-runbook), including end-to-end identity and trusted forwarding, real traffic and purge behavior, protection upstream of Contabo and the [coordinated origin credential change](ROLLOVER.md).

## Isolated application

The [Django rehearsal](../app-test/README.md) passed twice on website main `7975a352` with the tuned CRS rules, cache overlay and a temporary PostgreSQL database. The independent replay verified loopback-only isolation, login and private cache separation, CSRF and Origin checks, persisted timezone, scoped PNG upload and one webhook receipt and deferred intent after signed replay. No job was dispatched externally. The second mixed run served 100/100 requests at 5 requests/s with 60 HIT and 40 BYPASS, p95 73.1 ms. The two raw XML routes repeatedly missed without the separate TTL adapter. The test overlay forwards credentials on the private network. The public snapshot continues to strip them.
