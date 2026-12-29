# AISL Click test edge

AISL Click is the first [on-demand staging candidate](../on-demand/). This rehearsal demonstrates origin switching on a test hostname only. Leave the production apex and its AWS resources intact. The separate cold-start test uses aisl-wake.dtcdev.click.

| Name | Role |
| --- | --- |
| aisl-click-edge.dtcdev.click | Test ingress on contabo-obs, 62.171.137.73. The isolated site block in [test.caddy](test.caddy) is appended to the shared Caddyfile at /data/umami/Caddyfile. |
| aisl-wake.dtcdev.click | Active HTTPS upstream on contabo-b, socket-activated behind Traefik. Restricted to the test edge and operator IPs. |
| aisl-click-canary.dtcdev.click | Stopped warm fallback on contabo-b, 169.58.124.141. Primary Coolify, dtc-prod staging, service lbhujkrmp1bbtihggqekcxey, redirector port 8080. |
| d2da54idgcr11s.cloudfront.net | AWS rollback origin independent of apex DNS. Retain the distribution, API Gateway, Lambda, certificate and hosted zone. |

[Source 983c32f](https://github.com/alexeygrigorev/aisl-click/commit/983c32fb3dd80e0b125cf1ff1ce7e2a4fcfeaf07)
was published by [run 52512072755](https://github.com/alexeygrigorev/aisl-click/actions/runs/52512072755).
[compose.yml](compose.yml) pins the manifest. The live container matched the digest, 64 MiB limit, 0.25 CPU, 32 PIDs, read-only root and two 5 MB logs. The Coolify route uses TLS and port 8080 internally. The health endpoint is /healthz.

The default Traefik HTTP redirect returned 302/307 and normalized raw paths. The test edge answers HTTP GET and HEAD with 301 and the exact original path and query. It proxies HTTPS to the container through verified TLS. Never point the public apex directly at the Coolify test IP while that mismatch exists. The test proxy shares a failure domain with analytics. Verify dedicated ownership, monitoring, recovery and certificate renewal before promoting this design.

## Verification

Run from the repository root. The check uses the Python standard library, verifies TLS and never follows a redirect.

```sh
python3 edge/aisl-click/check.py
python3 edge/aisl-click/check.py aisl.click
python3 edge/aisl-click/check.py aisl-wake.dtcdev.click
python3 edge/aisl-click/check.py d2da54idgcr11s.cloudfront.net
```

At 13:30 UTC the same 114 comparisons passed with the on-demand origin, including the switch to CloudFront and back. The previous warm staging service is stopped.

At 12:03 UTC the public test edge served Coolify, then CloudFront, then Coolify. Each phase passed all 19 HTTP and 19 HTTPS cases. The /healthz response changed from 200 to 404 and back to 200. Both pre-existing analytics hosts retained their HTTP status over TLS. The origin-only probes cover HTTPS.

The operator Storagebox copy is under backups/aws-exit/aisl-click/ followed by the 64-character manifest digest in compose.yml. The archive SHA-256 is `fe271a1762cc48a8b10e74d4f8ee12087f0ad19d0120a46c42028f58e1cb391d`. Copy the matching tar to a disposable Docker host, verify the archive digest and OCI manifest, configuration and layer digests, then load it with docker load. The 29 December readback and reload on the build host passed all 19 origin cases. A cold-host recovery remains a separate check.

## Repeating the test

Change only the test site's HTTPS upstream and upstream Host. Use the independent CloudFront origin above to rehearse rollback. Check live config against disk first, validate the candidate, reload gracefully and recheck other virtual hosts. Avoid proxying to the apex itself, which could create a loop.

Run both protocol probes after each change. Restore the last passing configuration immediately on a mismatch. Finish with the test edge pointing at the verified on-demand origin. If runtime units are unavailable after reboot, use CloudFront until the listener is restored. This exercise covers routing only. A stateful app also needs a write fence, full reconciliation and a verified recovery path before traffic can return to its previous writer.
