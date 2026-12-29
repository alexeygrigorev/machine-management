# Website canary review · 29 December 2026

**Staging only.** The public canary serves an isolated snapshot. The 20:22 UTC deployment changed only the website-edge-canary project on contabo-c. The deployed Compose, ingress, origin, cache and purge operator hashes matched the working tree. Shared Traefik, production routing and AWS were untouched.

## Follow-up qualification on 29 December

- **Body limits.** [13 verified TLS cases](../body-test/README.md) passed. The exact JSON POST went through dedicated CRS inspection, including a 72-item import and exactly 8 MiB. One extra byte returned 413. The WAF marker returned 403. Ordinary requests retained the lower caps. This confirms transport to a synthetic 204 origin. The [private Django rehearsal](../app-test/README.md) verified authenticated gzip through 8 MiB expanded. The [public inspection review](INSPECTION.md) records the remaining blockers.
- **Purge.** The [operator](../purge-test/README.md) exercised a warm stale fixture, changed the origin, rotated the key namespace, observed MISS then HIT and repeated with the original content under a third version. A separate operator purge moved both public names to the same fresh version. The operator warms the sslip.io fixture itself. The dtcdev.click fixture missed then hit. Production deploy and content-sync automation still need their own hook and rollback drill.
- **Forwarding.** Only ingress joins the shared network. The cache and both WAFs have no published ports. The ingress resolves coolify-proxy on startup and trusts only its final appended client address. After CRS, the cache rebuilds one client address, HTTPS scheme, port 443 and the selected host from controlled inputs. The no-store origin probe compared values without reflecting them. Real and forged-header controls passed. A wrong expected IP returned 409, a direct untrusted peer 403 and an unknown host 421. Recheck the proxy IP and reload ingress on any proxy replacement, before its old IP can be reused. Docker IP trust depends on network ownership. Production needs a stable authenticated peer boundary, the [origin rollover](ROLLOVER.md) and end-to-end application checks.
- **Admission before WAF.** Traefik returned four 429s in a 12-request burst and recovered. The shared import budget admitted one request per second and one concurrent upload. A second upload after 1.5 seconds returned 429 while the first was held open. The ordinary GET, original upload and later import succeeded. The ingress also caps total traffic at 40 requests/s with burst 24 and 32 concurrent requests. Those aggregate ceilings were configured and syntax-checked, not saturated. All 11 public route comparisons passed.
- **Upstream coverage remains open.** [Contabo documents default filtering](https://help.contabo.com/en/support/solutions/articles/103000269957-does-my-server-come-with-a-ddos-protection-/). The canary resolves directly to contabo-c. Host limits cannot protect a saturated upstream link or exhausted TLS listener. No flood test was run. Require provider evidence of network coverage, incident escalation and capacity for this endpoint, plus Developer review of residual HTTP flood risk or a qualified upstream proxy before switching.

Run the following sequentially from the repository root on a public IPv4 host without source NAT. Allow two seconds between runs. The peer check runs on the canary host.

```sh
python3 -B edge/website-canary/body-test/check.py --run website-edge-canary.dtcdev.click
python3 -B edge/website-canary/qualification/forwarding.py
python3 -B edge/website-canary/qualification/concurrency.py
ssh contabo-c 'sudo -n python3 -B -' < edge/website-canary/qualification/peer.py
ssh contabo-c 'cd /opt/website-edge-canary && sudo -n python3 -B purge-test/purge.py rehearse'
```

For staging rollback stop only the canary ingress and import-waf, restore the canary Compose, origin and cache configs from 4160285, then recreate the original three canary services. Keep the namespace directory for a forward redeploy and rotate after activation. Repeat the HTTPS suite. Never restart shared Traefik as part of this rollback.

The follow-up DNS withdrawal drill again passed stale, private 503 and recovery checks. A load run overlapped that deliberate outage and saw a 503. Repeating separately after recovery gave 300/300 HTTP 200 over 60 seconds at 5 requests/s, 240 HIT and 60 BYPASS, p50 39.22 ms, p95 40.45 ms, p99 42.11 ms and maximum 157.48 ms.

## Earlier load and isolation baseline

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
- The [CRS replay](../waf-test/README.md) reduced false positives from 4/14 to 0/14 with narrow field exclusions. All 16 negative and boundary checks retained their expected outcomes. That baseline blocked a legitimate import above 128 KiB. The follow-up above covers the dedicated path.
- Production remains gated on [switch and rollback checks](../README.md#production-switch-and-rollback-runbook), including end-to-end identity and trusted forwarding, real traffic and purge behavior, protection upstream of Contabo and the [coordinated origin credential change](ROLLOVER.md).

## Isolated application

The [Django rehearsal](../app-test/README.md) passed twice on website main `7975a352` with the tuned CRS rules, cache overlay and a temporary PostgreSQL database. The independent replay verified loopback-only isolation, login and private cache separation, CSRF and Origin checks, persisted timezone, scoped PNG upload and one webhook receipt and deferred intent after signed replay. No job was dispatched externally. The second mixed run served 100/100 requests at 5 requests/s with 60 HIT and 40 BYPASS, p95 73.1 ms. The two raw XML routes repeatedly missed without the separate TTL adapter. The test overlay forwards credentials on the private network. The public snapshot continues to strip them.
