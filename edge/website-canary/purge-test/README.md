# Staged website cache purge

Run the operator on the staged host from `/opt/website-edge-canary`. It
targets the `cache` service of the `website-edge-canary` Compose project on the
local Docker socket. It validates Nginx, atomically writes a fresh namespace,
reloads the cache, then confirms the new namespace using a loopback request
from the cache container. Each invocation generates its own namespace.
The prior entries age out under the existing cache limits. In-flight requests
can finish on the previous workers during a graceful reload.

## Install and deploy

On first installation, put the checked-in
[`namespace.conf`](namespace.conf) at `cache-version/namespace.conf` and
install this directory as `purge-test/` under the stage directory. Bind-mount
the entire `cache-version/` directory read-only into the cache container at
`/etc/nginx/cache-version`. Keep that host directory across deploys and
rollbacks, including when restoring a release bundle. Seed `v1` only when
first bringing up the cache.

Nginx includes the namespace file inside the `$website_cache_version` map,
uses the value as the first component of the cache key and sends it in
`X-Website-Canary-Cache-Version` on cache proxy responses. The probe expects
the synthetic file `snapshot/static/canary-purge.txt` to be served at
`/static/canary-purge.txt` with a public shared TTL. Its baseline is
`canary purge baseline` followed by a newline.

After the new release or content is active at the staged origin, run this
command. For a content rollback, activate the prior content first and run the
same command again. Serialize content activation and purge in the operator
workflow.

```sh
cd /opt/website-edge-canary
sudo -n python3 purge-test/purge.py purge
```

If validation, reload or verification fails, inspect the staged cache and
rerun `purge` after resolving the error. A retry allocates a fresh namespace.
Keep the namespace file written by the failed run in place.

## Rehearse a content change and rollback

```sh
cd /opt/website-edge-canary
sudo -n python3 purge-test/purge.py rehearse
```

Run between deploys and content syncs. The drill warms the one synthetic
fixture, updates its body and confirms the existing namespace still serves
the old body. It rotates to a new namespace and verifies MISS then HIT with the
new body. It restores the baseline and verifies MISS then HIT with that body
under a third namespace. The rollback runs in cleanup if an assertion fails.
After an interruption that prevents cleanup, restore the baseline fixture
contents and run `purge` once.

The [disabled website content-sync integration](CONTENT-SYNC.md) includes
the review patch and offline checks against the website workflow.
