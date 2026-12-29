# Local origin DNS outage evidence

29 December 2026. Docker Engine 29.2.1, session `dnsq67`. Both control and
candidate used the Compose-pinned Nginx 1.30.9 Alpine image from
[compose.yml](../compose.yml) on this machine's default Unix socket.
The network was internal and had no published ports.

| Step | Observed result |
| --- | --- |
| Healthy origin | Docker DNS returned `172.18.0.3`. Public fixtures went from MISS to HIT. The relative 301 and sitemap also hit. The sitemap's internal TTL was honored and absent from the viewer response. The stale fixture retained its origin Cache-Control and Vary. The private and Set-Cookie fixtures repeatedly missed and sent no-store. |
| Remove origin | Docker DNS returned SERVFAIL and Nginx logged a resolver failure for `origin`. |
| Regression control | The expired object with a 30-second stale-if-error window returned the branded 503 during the window. |
| Candidate during the window | The same request returned 200 STALE with the original body and no-store after the DNS lookup failed. HEAD and the normalized tracker-query request were also STALE. A cold eligible key, a warm key whose TTL had expired without stale-if-error, credentialed requests, Range, viewer no-cache, and an unknown query received the branded 503 with no-store and Retry-After 60. |
| Candidate past the deadline | Repeated stale hits still returned the old object at roughly 29 seconds after warming. By the 35-second check, that key returned the branded 503 with no-store. |
| Restore origin at a new IP | Docker DNS returned `172.18.255.254`. The cold key went from 503 to MISS to HIT. The stale key went from EXPIRED to HIT and carried the replacement body. The cache stayed running across withdrawal and recovery. |

The companion loopback replay passed on Nginx 1.24 with synthetic anonymous
HTML and redirect headers, cookie bypass, and both raw and adapted sitemap
responses. Raw sitemap responses repeatedly missed. Both adapted responses
hit on repeat. The loopback check used the patched socket substitution and
listener validation in `scripts/rehearse-website-cache.py`.

The drill also completed on the preloaded Nginx 1.28.2 image. An initial
candidate run on the pinned image hit a local Docker daemon timeout while
checking the stale deadline. Its test cache container and network were
removed when the daemon responded again. The results above are from the
completed rerun.
