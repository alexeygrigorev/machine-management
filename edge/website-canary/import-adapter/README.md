# Private gzip inspection

The public canary's import WAF expects JSON and returns 400 for raw gzip.
Only the [private Django rehearsal](../app-test/README.md) with
`--normalize` uses this adapter. No public Compose service loads it.

1. The ingress routes the exact facets import POST to the adapter on
   loopback port 8084. The adapter retains the original request body in
   memory. It applies the 2 MiB incoming limit and decodes one gzip member
   with an 8 MiB output bound. It rejects malformed streams, concatenated
   members and trailing bytes.
2. The adapter sends the decoded JSON through the pinned import CRS on
   port 8082. Its sole backend in this mode is a receipt service on 8085
   with no path to Django in its handler. The service hashes the complete
   body. Only a 200 response with the matching SHA-256 digest permits
   forwarding. Errors, missing receipts and mismatches stop the request.
3. The adapter sends the original bytes and encoding to the cache on 8081
   once. The HTTP client derives Content-Length from those bytes. The POST
   bypasses caching and reaches Django's normal authentication, global
   wire-size check and decompression limit.
4. A test-only WSGI wrapper at Django's input hashes the bytes and rewinds
   the stream for Django. The driver compares this digest against each
   successful compressed request. A private phase-two rule blocks a
   synthetic marker in the final JSON field to check decoded inspection.

The receipt checks content equality inside one disposable network
namespace. It does not authenticate a remote inspection service. Production
would require isolated, authenticated peers, a non-mutating inspection
backend, and an independent review of request and response header handling.
The response bypasses CRS in this experiment. Keep the witness header and
marker rule private.

Run `python3 -B edge/website-canary/import-adapter/check.py` for offline
size, integrity, route and fail-closed checks. Use the private rehearsal
to verify both limits against PostgreSQL and the real WAF.
