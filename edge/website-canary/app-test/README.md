# Private Django edge rehearsal

Run from the machine-management repository root on the Hetzner Docker host.

```sh
python3 edge/website-canary/app-test/rehearse.py --session <Hub-session-ID>
```

The runner reads the current DTC website GitHub `main` SHA and unpacks only tracked files into a unique `/dev/shm` directory. The sibling `../cf-invalidation/website` checkout is an optional read-only Git object cache. Pass `--source-cache` to use another, or let the runner fetch the exact commit into its temporary directory. It installs the upstream lockfile from the local uv cache in offline mode.

Prerequisites are a local Docker daemon, Python 3, uv with the upstream Python and its dependencies already cached, passwordless sudo for entering the private network namespace, and Bubblewrap. Preload the CRS image pinned in the adjacent `compose.yml` and the PostgreSQL 16.15 Alpine and Nginx images named in the runner. The runner reports missing images without pulling them. Check available memory, `/dev/shm`, and Docker storage before running on a shared host.

The database container creates a Docker `none` network namespace and keeps PostgreSQL data in tmpfs. The WAF and cache share that namespace, and the runner checks that it has only loopback and no routes. Django and the HTTP driver also run there, with Bubblewrap restricting filesystem access to system runtime files, the interpreter, test scripts and scratch space. There are no published ports or shared service networks. The runner mounts the sibling `waf.conf` and generates a temporary overlay of the sibling `cache.conf`. The overlay changes the listener and origin to private loopback, fixes the upstream scheme to HTTPS for Django, and forwards viewer credentials so the actual app can enforce CSRF and session rules on cache bypass. The tests use the apex Host header solely to exercise the app's public cache policy and connect only to loopback with redirects disabled.

The runner sends generated fixture credentials through standard input. It applies the real PostgreSQL migrations and collects real static assets. Mail is local or suppressed, media is local, and the signed webhook creates a durable intent for a deferred handler. There is no job worker. Named test containers have the supplied session label and use Docker auto-removal. Cleanup also stops the private processes and deletes the temporary tree on success, assertion failure, or interruption.

## Coverage and limits

The driver checks anonymous cache MISS/HIT, tracker normalization, shared HEAD, WAF inspection of a warm cache key, private cache bypass, verified-member password sign-in, application CSRF and Origin checks, and an authenticated JSON mutation. The Studio upload uses a fixture-created staff session with one explicit capability. The suite sends a small synthetic PNG through the real multipart route and checks the content-addressed file in the local media store. The GitHub webhook cases verify signature rejection, signed acceptance, replay and the persisted job and receipt.

The private HTTP hop models the scheme asserted by the trusted edge. This run does not measure live TLS, an external OAuth provider, signed client-IP forwarding, Traefik rate limiting, the deployed origin trust channel, external job delivery, or production performance. Mixed load is a small behavioral smoke test using only synthetic state.

## Hetzner replay on 29 December 2026

Website GitHub main was `7975a352eb3a4266c84c91d63d6323d8e089dcb0`. The rehearsal used PostgreSQL 16.15, Nginx Unprivileged 1.28, and the CRS digest pinned in the adjacent Compose file. The base cache and tuned WAF policy SHA-256 values were `55fc7a86f8c1fe9c0ec32ef20ba47022077d289b3e658424d45317f262ccd026` and `151df110119318e22a9a51f1a213f6d1e65a345890074e567a477560c49324c0`.

| Fixture | Observed |
| --- | --- |
| Home, About, real design-system CSS, legacy Slack redirect | MISS then HIT. Home also hit for tracker-only GET and HEAD. An unknown query bypassed. The WAF probe returned 403 before the warm cache. |
| Events, courses, project gallery and Slack | HTTP 200 on all four. The first three bypassed under the current allowlist. Slack used the site's checked-in synthetic editorial fixture. |
| Sitemap index and main sitemap | HTTP 200 XML, MISS on both requests for each route. The direct application path does not install the optional sitemap TTL adapter. |
| Member sign-in and private reads | Password POST 302 with a Secure, HttpOnly session cookie. Settings and signed-in home returned 200 with BYPASS and no-store. The anonymous home remained byte-identical on a subsequent HIT. Missing login CSRF returned 403 and created no session. |
| Authenticated timezone update | Missing CSRF and a foreign Origin were rejected with 403. The valid JSON POST returned 200 and persisted `Europe/Berlin` for the synthetic member. |
| Studio multipart event picture | Ordinary member and staff request without CSRF returned 403. Staff with the explicit event capability returned 201. The database contained the synthetic event and the local store contained exactly one PNG with matching bytes. |
| Course repository webhook | Bad signature returned 401. Signed delivery and replay returned 202 with one receipt and one deferred job intent. |
| Mixed smoke | 100 requests at 5 requests/s over 20 seconds, 0 errors, 60 HIT and 40 BYPASS, p95 106.9 ms. |

The full run exited successfully. The three session-labeled containers and the run's temporary directory were removed. The shared CRS image remained available for the integration owner's independent replay.
