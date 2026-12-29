# Private Django edge rehearsal

Run from the machine-management repository root on the Hetzner Docker host.

```sh
python3 edge/website-canary/app-test/rehearse.py --session <Hub-session-ID>
```

To exercise the optional private gzip adapter, run:

```sh
python3 edge/website-canary/app-test/rehearse.py --session <Hub-session-ID> --normalize
```

Append `--fetch-dependencies` if the lockfile's dependencies are missing from the local uv cache. That flag allows downloads during setup, before the isolated app starts.

The runner reads the current DTC website GitHub `main` SHA and unpacks only tracked files into a unique `/dev/shm` directory. The sibling `../cf-invalidation/website` checkout is an optional read-only Git object cache. Pass `--source-cache` to use another, or let the runner fetch the exact commit into its temporary directory. It installs the upstream lockfile from the local uv cache in offline mode.

Prerequisites are a local Docker daemon, Python 3, uv with the upstream Python and its dependencies already cached, passwordless sudo for entering the private network namespace, and Bubblewrap. Preload the CRS image pinned in the adjacent `compose.yml` and the PostgreSQL 16.15 Alpine and Nginx images named in the runner. The runner reports missing images without pulling them. Check available memory, `/dev/shm`, and Docker storage before running on a shared host.

The database container creates a Docker `none` network namespace and keeps PostgreSQL data in tmpfs. The ingress, ordinary WAF, dedicated import WAF and cache share that namespace, and the runner checks that it has only loopback and no routes. Django and the HTTP driver also run there, with Bubblewrap restricting filesystem access to system runtime files, the interpreter, test scripts and scratch space. There are no published ports or shared service networks. The runner mounts the sibling `waf.conf`, reads both WAF service settings from `compose.yml`, and generates temporary loopback overlays of `ingress.conf` and `cache.conf`. The ingress retains the exact import path, JSON media-type gate, rate and concurrency limits, and 8 MiB boundary. With `--normalize`, only that import upstream goes through the sibling adapter, which sends decoded JSON to a dedicated CRS instance and forwards the original bytes only after a matching inspection receipt. The overlay changes the listener and origin to private loopback, fixes the upstream scheme to HTTPS for Django, and forwards viewer credentials so the actual app can enforce CSRF and session rules on cache bypass. The tests use the apex Host header solely to exercise the app's public cache policy and connect only to loopback with redirects disabled.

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

## Authenticated facets import replay

The run uses a synthetic staff principal with `courses.change_project` and an expiring credential scoped to `courses.project_facets.import`. It submits to the exact slashless import URI through the private ingress and the dedicated pinned CRS instance. An isolated direct-to-Django control compares the application's compressed input handling with the edge. The database checks that rejected requests create no facets and successful requests store the canonical `bigquery` warehouse fact.

Tested on website GitHub main `7975a352eb3a4266c84c91d63d6323d8e089dcb0`. Base ingress SHA-256 `f2395f20ccea6caea26598068c4acb4eaaa64535f7f14d1b603a46ef6784f92f`, cache SHA-256 `2b111ca1ee6d636dda3d6ce64739eff85c36ac3fe212cffb7669ea9ef3cdb54f`, WAF SHA-256 `151df110119318e22a9a51f1a213f6d1e65a345890074e567a477560c49324c0`.

| Fixture | Raw edge policy |
| --- | --- |
| Valid 368-byte identity JSON without credentials | Django 401. |
| Authenticated gzip, 220 bytes on the wire and 368 bytes expanded | CRS 400 before the cache. Django direct returned 200 and created one repository's facets. |
| Dense authenticated identity JSON, exactly 2,097,152 bytes with 100 records | 200 BYPASS, 100 created and 0 rejected. All 100 canonical warehouse facts persisted. |
| Authenticated identity JSON at 2,097,153 and 8,388,608 bytes | 413 BYPASS from Django's global wire cap for both. |
| Authenticated identity JSON at 8,388,609 bytes | Ingress 413 before the cache. |
| Gzip replay of the dense 100-item batch, 8,028 bytes on the wire | CRS 400. The dedicated WAF probe returned 403. |
| Authenticated gzip, 7,428 bytes on the wire and 2,097,153 bytes expanded | Django direct returned 200 and persisted its fixture. This request is below the app's wire cap. |
| Authenticated gzip, 28,789 bytes on the wire and 8,388,609 bytes expanded | Raw CRS returned 400. Django direct returned 413 at the parser's decompressed-body cap. |

The first adapter rehearsal forwarded oversized identity requests. One independent replay got 503 for 8,388,608 bytes instead of 413. The reason for that intermittent response is unconfirmed. The revised private adapter enforces the application’s 2 MiB wire limit before forwarding. The raw path is unchanged.

In the first decoder experiment at `e7ddfb5`, gzip reached CRS as JSON. The 220-byte compressed import returned 200 BYPASS and created the fixture's facets. The 8,028-byte compressed replay of the 100-item batch returned 200 BYPASS with 100 unchanged and zero rejected. The same replay with the WAF fixture header returned 403.

That first decoder sent expanded bytes to Django. A 7,428-byte gzip body expanding to 2,097,153 bytes therefore returned Django 413 BYPASS through the adapter, even though Django accepted the same compressed body directly. The adapter returned 413 before the cache for the 8,388,609-byte expansion. The database verified the successful fixture writes and absence of facets after the denials in both modes.

Independent replay on 29 December 2026 confirmed the revised adapter returned 413 before the cache for both 2,097,153 and 8,388,608 bytes of identity JSON. No rejected case wrote facets. The raw and revised runs each completed the 100-request mixed smoke with zero errors, 60 HIT and 40 BYPASS. The respective p95 values were 29.7 and 32.6 ms. Both runs removed all temporary containers and scratch directories.

## Original gzip bytes after inspection, 29 December 2026

The current [private adapter](../import-adapter/README.md) uses a separate
inspection backend. The test driver compared SHA-256 of every successful
gzip import with the bytes at Django’s WSGI input. All matched on website
`7975a352e`. No public WAF configuration changed.

| Wire bytes | Expanded bytes | Observed result |
| ---: | ---: | --- |
| 7,428 | 2,097,153 | 200, created one fact. Direct Django replay returned 200 unchanged. |
| 45,602 | 8,388,608 | A private phase-two rule matched the marker at the end of the last brief. HTTP 403 before cache, zero facts created. |
| 45,570 | 8,388,608 | Clean batch returned 200 BYPASS, all 100 created and persisted. Direct replay returned 200 with all 100 unchanged. |
| 28,789 | 8,388,609 | Adapter and direct Django both returned 413. No facts created. |

Plain 2 MiB still wrote all 100 items and one byte over returned 413.
PostgreSQL verified 200 dense fixtures and two controls in total. The
import WAF peaked at 119,681,024 bytes during the checks with zero OOM
events. The mixed smoke passed 100/100 at 5 requests per second, p95
25.8 ms. The body marker and WSGI witness exist only in the private run.
The live canary still uses the raw policy. Review peer authentication,
inspection isolation and response handling before staging this candidate.
