# Website canary authentication and response review

**29 December 2026, 22:49 UTC · Hold authenticated staging and production.**
Reviewed `f806e16` against the running snapshot on contabo-c. Keep the
[private gzip result](../app-test/README.md) as evidence of byte preservation
and request inspection. It does not qualify public application writes.

## Public snapshot

The five host files (Compose, ingress, cache, origin and WAF rules) matched
the checkout by SHA-256. The files visible in all five containers matched
the host copies. No container had a host port binding. Only ingress joined
the shared Coolify network. Both WAFs were healthy and connected only to
the internal inspection network. The cache joins that network and the
origin network. The snapshot origin joins only the latter.

Both running CRS configurations had request and response inspection on,
rejected excess request bodies and disabled audit logging. The ordinary
non-file cap was 131,072 bytes and the import cap was 8,388,608 bytes.
Both listed only text/plain, text/html and text/xml for response bodies,
with partial inspection above 1 MiB. Do not claim JSON response-body
inspection. The private adapter sends only the receipt back through CRS.

Run `python3 -B edge/website-canary/qualification/response_review.py` from
the repository root. This checks only the snapshot hostname over TLS and
uses dummy context. Never send live credentials. Results from this review:

| Probe | Observed |
|---|---|
| Anonymous home before and after context requests | 200 HIT both times, same bytes |
| Dummy Authorization, Cookie and X-Management-Token separately | 200 BYPASS, no-store each, no reflection |
| Set-Cookie fixture and simulated origin loss | 200 MISS and 503, both no-store |
| Plain JSON import fixture | 204 BYPASS, no-store. The static origin returns a fixed response without authenticating or writing |
| WAF header marker and raw gzip | 403 and 400 before cache, neither explicitly no-store |

The [cache](../cache.conf) strips credentials after inspection. The
private harness changes that behavior for isolated Django. The disabled
[live preview](../live-origin.conf.example) accepts only allowlisted
anonymous reads and drops request headers and bodies. It could pass
Set-Cookie or absolute production redirects back to the viewer. Keep it
disabled for this purpose.

## Findings and release checks

1. **Authenticate the service path.** Ingress resolves the Traefik peer
   at startup or reload. A recycled IP cannot establish persistent identity.
   The cache listens on both internal networks. The private receipt is a
   digest of the body, which demonstrates equality but cannot authenticate
   the responder. Use separate, authenticated connections or exclusive
   local sockets per hop. Give the inspection service only a non-mutating
   backend. Prove that a wrong peer, a stale proxy address, a missing
   receipt and a direct cache connection cannot dispatch an import.
2. **Limit credential propagation.** The [adapter](../import-adapter/normalize.py)
   copies Authorization to the inspection request and to delivery. The
   receipt backend needs no bearer credential. Strip credentials before
   receipt delivery, restrict application delivery to the authenticated
   import path and verify redaction at every hop. Preserve the client
   address set by trusted ingress. The adapter omits X-Canary-Client,
   which cache.conf uses to rebuild X-Real-IP and X-Forwarded-For.
   Test observed identity through Django and repeat after proxy recreation.
   Keep the [origin rollover](ROLLOVER.md) as a separate production gate.
3. **Validate the application response.** The offline report reproduced
   a one-byte 200 with a declared length of ten being returned as a
   successful one-byte response. HTML passed as 200. Encoded bytes lost
   Content-Encoding, a 302 lost Location and status 599 raised ValueError.
   The rehearsal wire digest is explicitly forwarded. Require complete
   framing, identity encoding and the endpoint's JSON status and media
   contract. Reject unexpected responses with a generic no-store gateway
   error. Strip test headers, cookies and redirects. Preserve safe 401
   challenges and 429 retry metadata. Never automatically retry a write
   after an ambiguous failure. Review JSON response inspection separately.
4. **Apply limits before buffering.** The adapter currently reads up to
   8 MiB before enforcing the 2 MiB incoming limit. Enforce the wire limit
   at admission for this candidate, keep the separate 8 MiB expansion
   limit and test total deadlines. Ensure every import denial including
   ingress and WAF errors has explicit no-store. Recheck all controls
   with a disposable authenticated application on a restricted hostname
   before enabling any public route.

## Reproduce the private review

Run `python3 -B edge/website-canary/import-adapter/review.py` for an
offline behavior report with synthetic HTTP responses. The report lists
observations, including failures of the proposed response contract.
It asserts cookie removal, no-store, challenge and retry preservation,
and no delivery after inspection denial. Run
`python3 -B edge/website-canary/import-adapter/check.py` for the four
existing size, integrity, routing and fail-closed regression tests.
Neither command connects to the public application.
