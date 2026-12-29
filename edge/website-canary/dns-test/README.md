# Website canary origin DNS drill

Run from the repository root with Python 3 and the local Docker Engine on
`/var/run/docker.sock`. Preload the image digest specified by the cache and
origin in [compose.yml](../compose.yml). The drill uses that digest by default.
Pass your registered Hub or native session ID.

```sh
python3 -B edge/website-canary/dns-test/drill.py --session YOUR_SESSION_ID
```

The drill creates a unique internal Docker network, a cache and two successive
origins. All resources carry the session label. The cache's public listener is
queried from within its container and no host port is published. The origins
use the checked-in origin configuration with a synthetic read-only snapshot
under `/dev/shm`. The drill also adds a synthetic `Vary: Accept-Language` header
to the stale fixture, changes its body in the replacement origin, and sends
Nginx errors to the cache container's stderr. It only inspects diagnostics for
synthetic requests. Cleanup runs on success, assertion failure, SIGINT and
SIGTERM.

The first origin is stopped and auto-removed. The drill queries Docker's
embedded resolver from the cache container, waits for the name to lose its
address, then checks the cache container log for a resolver failure. The
replacement origin uses the same DNS alias at a different IP address. Recovery
uses the same cache process and the same cache keys.

To rerun the regression control, pass an original cache configuration with
`--baseline --cache-config /absolute/path/to/baseline.conf`. The original
configuration is available as `4173b43:edge/website-canary/cache.conf`.

## Cache behavior

At request time, Nginx's variable-based origin resolver can generate a 502
before the cache's upstream failure handler gets a chance to check the saved
stale deadline. The cache now connects to an origin proxy on a Unix socket in
its own cache tmpfs. The origin proxy performs the same request-time Docker DNS
lookup and closes the socket on a locally generated 502, 503 or 504. The outer
proxy handles this as an upstream connection failure. Nginx can then serve an
expired response only while its stored `stale-if-error` interval still permits
it. The origin proxy preserves the origin's own HTTP error responses and
forwards its cache policy, including the internal sitemap TTL. [Nginx stale cache handling](https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_cache_use_stale)

The fixture has a 2-second fresh lifetime and 30 seconds of stale-if-error.
The drill checks the healthy cache, confirms the old body is usable during
the outage, continues reading near the deadline, then checks that the same key
returns 503 after the deadline. The stale response and branded 503 both carry
`no-store`. The 503 also carries `Retry-After: 60`. Cache eviction can shorten
the window. Cold, TTL-only, credentialed, range, viewer no-cache, and unknown
query requests receive the branded 503 during the outage. The subsequent cold
request reaches the replacement origin and becomes a cache hit on repeat.

The origin proxy only listens on a Unix socket. The public cache listener
remains behind the WAF in Compose. This drill exercises cache and origin
behavior directly. It uses synthetic content and does not qualify WAF rules,
the public snapshot inventory, or the remote deployment.

## Loopback cache rehearsal

The existing `http://origin:8080` substitution in
`scripts/rehearse-website-cache.py` still applies. Before starting local Nginx,
replace both references to `/var/cache/nginx/origin.sock` with
`f"{root}/origin.sock"` and allow that exact Unix listen directive in the
listener validation alongside the two loopback listeners.
