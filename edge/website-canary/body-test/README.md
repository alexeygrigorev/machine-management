# Project facet import body limit

The app's authenticated bulk endpoint is the slashless `POST /api/v1/admin/project-enrichment/facets/import`. Its JSON parser accepts up to **8,388,608 bytes** and returns 413 above that bound. The app also supports gzip and independently bounds the decompressed bytes. This check uses identity-encoded JSON and the static canary's 204 response marker. It exercises transport and WAF limits. Django authentication, semantic validation, gzip, and write behavior are outside this run. [App URL table](https://github.com/DataTalksClub/website/blob/7975a352eb3a4266c84c91d63d6323d8e089dcb0/management_api/urls.py#L699) · [Facet import view](https://github.com/DataTalksClub/website/blob/7975a352eb3a4266c84c91d63d6323d8e089dcb0/management_api/project_enrichment_views.py#L79) · [JSON parser](https://github.com/DataTalksClub/website/blob/7975a352eb3a4266c84c91d63d6323d8e089dcb0/management_api/json_input.py)

## Run

From the repository root, validate fixtures offline with Python 3.

```sh
python3 -B edge/website-canary/body-test/check.py
```

With the fixture and limits active, use curl 7.84 or later with the usual trusted CA store.

```sh
python3 -B edge/website-canary/body-test/check.py --run website-edge-canary.dtcdev.click
```

The runner permits only the two canary hostnames, verifies TLS and follows no redirects. It sends fixed requests sequentially, with 1.2 seconds between them for the separate import rate limit. It exits at the first discrepancy. It sends no credentials and prints only status, byte counts and whether the fixture marker matched. Accepted imports must report the full upload size and `X-Canary-Import: accepted`. Rejections may occur before curl sends the body. The last request declares exactly 8 MiB + 1 byte.

| Request | Expected result |
| --- | --- |
| Ordinary GET and small JSON POST | 200 |
| Ordinary JSON POST at 128 KiB + 1 | 400 from the ordinary WAF no-file limit |
| Ordinary JSON POST at 1 MiB + 1 | 413 from the ordinary ingress body cap |
| Trailing-slash variant at 128 KiB + 1 | 400 under the ordinary WAF policy |
| GET and plain-text POST to the import URI | 415 from the import dispatch gate |
| Small JSON POST to the exact import URI | 204 with the fixture marker |
| Small import with the harmless WAF fixture header | 403 |
| Import at 1 MiB + 1 and exactly 8 MiB | 204 with the fixture marker |
| Import at 8 MiB + 1 | 413 |

One 172,816-byte case contains 72 synthetic items. Boundary cases use one dry-run item and trailing whitespace to reach the declared size. This keeps the test inexpensive and exercises the wire limit. A dense import with many fields and long strings uses more parser memory. All 13 offline and verified TLS cases passed on 29 December 2026. The import WAF peaked at 111,415,296 bytes with zero cgroup OOM events during these tests. This is a lower bound for dense payloads.

## Recommended limits and isolation

- Keep the ordinary ingress cap at `1m` and the ordinary pinned WAF's non-file limit at 131,072. The pinned image also defaults to a whole-body limit of 13,107,200 bytes and `Reject`. Its stock Nginx template uses `client_max_body_size 0` in the proxy location, so the first hop needs an explicit ingress limit to return 413 before the WAF parses oversized ordinary JSON. The Docker WAF thresholds were inspected in the earlier pinned replay. [CRS Nginx image defaults](https://github.com/coreruleset/modsecurity-crs-docker/blob/main/nginx/Dockerfile) · [CRS proxy template](https://github.com/coreruleset/modsecurity-crs-docker/blob/main/nginx/templates/conf.d/default.conf.template) · [Nginx request-body directives](https://nginx.org/en/docs/http/ngx_http_core_module.html#client_max_body_size)
- Scope `client_max_body_size 8m` to the canonical import path at ingress and gate the method and JSON media type before proxying. Use a separate internal instance of the same CRS digest for the bulk route so the image's process-wide `MODSEC_REQ_BODY_LIMIT` and `MODSEC_REQ_BODY_NOFILES_LIMIT` can both be `8388608`. Keep request inspection on and the limit action set to `Reject`. Ensure the cache and its internal origin proxy accept 8 MiB for that traffic, behind the constrained ingress. Have the stage origin answer with a non-writing fixture.
- Cap the import route at one in-flight request across viewers before the bulk WAF and keep the separate rate limit. ModSecurity appends body bytes to an in-process buffer and JSON parsing and CRS transformations can allocate additional copies. Nginx can spill request bodies above its small client-body buffer into temporary files. Spilling does not bound ModSecurity memory, and tmpfs and file cache can also count against cgroup memory. During the approved run, record the bulk WAF's cgroup memory peak and OOM counters, watch temp-space use, and confirm the ordinary GET control still passes. The padded fixture measures the transport boundary and gives only a lower bound for parser pressure. [ModSecurity transaction processing](https://raw.githubusercontent.com/owasp-modsecurity/ModSecurity/v3/master/src/transaction.cc) · [Nginx body buffering](https://nginx.org/en/docs/http/ngx_http_core_module.html#client_body_buffer_size) · [Nginx concurrency limiting](https://nginx.org/en/docs/http/ngx_http_limit_conn_module.html)
