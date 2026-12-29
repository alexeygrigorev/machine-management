# Private gzip rehearsal

The canary's import WAF expects JSON and returns 400 for gzip bytes. The
private [Django rehearsal](../app-test/README.md) has an opt-in
`--normalize` mode for the exact POST import route. No service in the
public Compose project loads this code.

The loopback Gunicorn process accepts the buffered request from the
rehearsal ingress. It enforces a 2 MiB wire limit, decodes a single gzip member with an 8 MiB output
bound, rejects trailing data, and forwards JSON to the dedicated CRS
listener. The adapter fixes the destination and request path, limits the
headers passed through and leaves authentication to Django. It never
contacts the origin directly. The separate direct Django tests run in the
driver as controls.

Run `python3 -B edge/website-canary/import-adapter/check.py` for offline
size, integrity, route and forwarding checks. Use both private rehearsal
modes to compare the current edge and the candidate with PostgreSQL.

## Compatibility gate

Django's global request middleware sees the decoded bytes in this mode.
It enforces a 2 MiB incoming body limit before the facets parser runs.
The parser itself supports 8 MiB after gzip expansion. For payloads above
2 MiB the two paths can therefore differ. Keep this experiment private.
Before rollout, preserve the original wire limit and the expanded limit
independently, prove the WAF inspected the decoded content, and repeat
the database checks. Do not raise the site-wide limit or turn off CRS.
