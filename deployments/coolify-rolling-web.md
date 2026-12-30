# Contabo production web: health-gated rolling replacement

Coolify 4.4.7 Compose Services run `docker compose up --force-recreate`.
There is no Compose Service setting that turns this into a rolling update.
`deploy.update_config.order: start-first` applies to Swarm, not standalone
Compose. Adding a second replica or a Traefik health check to a single
force-recreated Compose stack does not fix kill-before-start replacement.

Public production web now runs as native Coolify Applications. These start a
new container beside the current one, wait for health, and retain the current
container when the replacement fails. Docker health filtering and Traefik
active health checks gate traffic. An explicit pre-stop drain withdraws the
old backend before Docker terminates it. Retry and a short connection timeout
are additional protection; live tests demonstrated that they are insufficient
without draining.

## Resource ownership

| App | Public native Application | Private release/worker Compose Service | Node |
| --- | --- | --- | --- |
| AISHL | `w3mxfr6wzjnpg3hqaw3y0obq` | `mekt9kz74fvbixla6olinuma` | contabo-b |
| Relay production | `oascx5kjeimc0ivpttag9z3q` | `fjnzwomg8n42lztloo34just` | contabo-b |
| CMP production | `9gqubsq4lxubaxm27v1mtq9u` | `avcfd5kwb7cj9r1tx4ygjs6v` | contabo-a |
| DTC website | `nax9srpks6z7w1jgpebiuwuo` (Dockerfile Application) | `wodajblzizrjunwme3ossav3` (Compose Application, web + worker) | contabo-a |

The three private Services keep their existing `web` component name for
release validation, migrations, CMP scheduled `docker exec` tasks, and
compatibility with current CI/promotion pollers. They keep every worker,
environment variable, volume, image policy, network and scheduling rule.
Their web component has no domain in Coolify and explicitly disables Traefik:

```yaml
services:
  web:
    # Keep the existing image, command, environment, healthcheck and networks.
    labels:
      traefik.enable: "false"
```

This is an overlay, not a replacement Compose file. Component domain metadata
was cleared directly in Coolify's metadata model, avoiding managed-DNS cleanup
requests. No DNS or CloudFront configuration was changed. Saved/generated
Compose and actual recreated containers must all show `traefik.enable=false`.
Do not put production domains back on these private components.

The private release web remains an intentional extra container. This avoids
changing three independent CI pipelines or dropping workers/scheduled tasks
while moving public traffic onto native rolling replacement. The source
Service's Recreate/Restart actions can now replace its private containers
without stopping public web.

The website source is a Compose Application rather than a Compose Service.
A concurrent worker rollout converted its original Application to Compose,
which would have removed native rolling support. Its new worker is preserved
in that original resource, and public web has a separate native Application.
The source Application's top-level and per-service domains are unset in
Coolify metadata. Its checked-in Compose has no explicit proxy labels,
so future source deployments have no public web router. Do not put production
domains back on the release/worker resource.

## Release follower on Hetzner

[`coolify-rolling-web.json`](coolify-rolling-web.json) records the non-secret
production mapping and native settings. [`coolify-rolling-web.py`](coolify-rolling-web.py)
follows the healthy, actually running private web image, not the newest image
in a registry. Existing AISHL/CMP pollers and Relay's manual production
promotion remain the release authority. Relay dev is outside this mapping.

An application with `"follow": false` stays in the manifest, so the drain
and web-asset installers keep covering it, but the follower neither
reconciles it nor waits on its rollouts. The DTC website (`website`,
`website-b`) is set that way since 9 Dec 2026: DataTalksClub/website's
`deploy-coolify-prod.yml` promotes the newest certified release every 30
minutes, the migrating replica (`website`, web-migrate) first and ready before
`website-b`. Following every green run had rolled production about six times
an hour, racing the promote workflow and starting `website-b` before the
migration it needed (website intake 0f5c8c4d). Do not turn it back on
without retiring that schedule.

The DTC website's 30-minute release train is `dtc-website-promote.timer`
(minutes 07 and 37; install with `deployments/install-dtc-website-promote.sh`).
It dispatches DataTalksClub/website `deploy-coolify-prod.yml` with
`scheduled=true`, because GitHub's own cron for that workflow fired about
twice a day. A failed dispatch emails dev@dtcdev.click. The dispatcher it
shares with the content sync and mail canary timers is described in
[`dtc-website-dispatch.md`](dtc-website-dispatch.md).

The follower runs two minutes after each completed check. It reads the live drain hook through the container process filesystem and queries the Docker API for running containers. On each pass it performs these checks.

1. Inspects the source container over SSH. If it is absent/unhealthy, public
   web stays on its current release. Each private release deployment
   force-recreates its source web, so the follower reports `waiting` (exit 0)
   for up to 15 minutes from the first unavailable poll, tracked in
   `~/.local/state/coolify-rolling-web-source.json`. A stopped or missing
   `web-<uuid>` reports `no-running-container`. A running source with no
   healthy release reports `no-healthy-container`. A five-minute gap in
   observations restarts the grace period for an outage that has yet to
   alert. At the end of the grace period the follower sends one source
   alert and keeps the outage open across polls and observation gaps. The
   next successful reconciliation sends one recovery notice and clears
   the outage. Failed deliveries are retried. Other errors, including SSH
   errors, still fail the unit and invoke its usual failure notification.
2. Requires an immutable tag in the expected image repository. AISHL's
   `deploy-dev.yml` tags include the GitHub run ID, attempt, and full commit
   SHA; Relay and CMP use dated tags. For the website, require the healthy
   source's `dtc-website` image tag to be a full Git commit and pin the native
   Dockerfile build to it.
3. Verifies the control-plane drain-hook checksum and refuses native settings
   that prevent health-gated rolling replacement.
4. Skips queued/running deployments and makes no writes when already in sync.
   CMP is retired from automatic releases and recovery. Its manifest entry uses
   `follow: false` with no recovery tag so the shared follower timer can keep
   running. The CMP release poller is disabled and the Created-container watchdog
   on contabo-a skips `ghcr.io/datatalksclub/course-management-platform:*` images.
   A retired CMP container uses Docker restart policy `no`.

   For an app that opts in to `recover_stopped`, the follower checks Docker for running
   production containers of the public Application. If none exist, it
   requests a native deployment from the healthy private release even when
   the image and last successful deployment still match.
   If the private source has no running container, the follower may recover
   the stopped public application by redeploying its approved
   `stopped_recovery_image_tag` from the saved Coolify application. The saved
   registry image, tag and runtime `VERSION` must match, the last deployment
   must have finished, and migrations and embedded scoring must both be
   disabled. The follower checks the rolling settings and helper bindings
   and requests only the native deployment. A running public container,
   different pin, or failed last deployment blocks this recovery. The private
   source alert stays active until the source returns. With `follow: false`
   and an explicit recovery tag, only pinned recovery is enabled. For an
   authorized stop, pause the timer or remove the recovery tag first.
5. Copies runtime environment changes as literal values through the Coolify
   API, without printing them or deleting any secret.
6. Updates the native image and requests one normal native deployment.

AISHL overrides `BOOT_MODE=web` and `RUN_MIGRATIONS=false` on public replicas.
Its private release container still migrates before becoming healthy, so a
new native image is not promoted before that release has booted successfully.
The public replica never accidentally starts qcluster through the legacy
`RUN_MIGRATIONS=false` dispatch. Existing worker ownership remains unchanged.
CMP public replicas force `CMP_RUN_MIGRATIONS=0`; only the private release web
runs migrations. All releases must use backward-compatible migrations.

The follower preserves native-only variables; source variable removal does
not delete credentials. Explicit credential retirement is a separate task.
Failures produce only a name and exception class, never API bodies or values.

`coolify-rolling-web.service` and `cmp-release-poller.service` each have their
own `OnFailure` unit. The CMP poller alerts as "[infra] CMP release poller
failed" and names its own journal; it must not reuse the follower's alert
(on 2026-11-14 its GitHub API 403s paged as follower failures every five
minutes while the follower was green). `install-rolling-follower.sh` and
`install-cmp-release-poller.sh` both install `cmp-release-poller-failure.service`.

The website's `destination_environment` also protects its production database
URL, expected migration database/role, transactional dry-run policy, Relay configuration, settings module, and
media reader credentials when the same keys exist on the development source.
These values are managed on the native
production Application through Coolify's normal encrypted environment path.
Each required value must already be nonempty and runtime-enabled there;
otherwise reconciliation fails before any environment/image write or deployment. Source values never
fill missing destination credentials. Keep Website development dry-run enabled
and production dry-run disabled under the approved policy, without copying
the development database URL.
For Website production, `DEPLOY_EXPECTED_DATABASE=website` and
`DEPLOY_EXPECTED_ROLE=website_app` must agree with the production connection.
Development's preflight identity must never overwrite these assertions.
`destination_environment_optional` prevents source values from filling or
overwriting optional production identity settings and AWS session tokens.
In particular, a source session token must never be paired with the destination's
permanent media reader key. The website's `RELAY_NEWSLETTER_API_KEY` (the Relay key of client
`dtc-newsletter`) is production-only too: a staging value never fills or
replaces it. Optional values may be absent at the destination.

## Native Application settings

The first three Applications use `Docker Image`, with the source container's
immutable image and runtime environment. The launch helper preserves the
source container's actual entrypoint/CMD in `ROLLING_ORIGINAL_ENTRYPOINT` and
`ROLLING_ORIGINAL_COMMAND`. The website uses a separate Dockerfile Application
with the same Git source and `./entrypoint.sh web` startup. Its automatic Git
deployment is disabled: the follower promotes only the commit already running
healthy in the original private web/worker Application. Build-secret flags are
preserved when mirroring changed environment values.

| Setting | Value |
| --- | --- |
| Published host ports | empty |
| Consistent/custom container name | disabled/empty |
| Fixed `--ip` / `--ip6` | absent |
| Health check | enabled, command type |
| Health command | `python /opt/coolify-healthcheck.py` |
| Docker Run Options | `--entrypoint "python /opt/rolling-launch.py"` |
| Interval / timeout / retries | 2 seconds / 3 seconds / 60 |
| Start period | 45 seconds |
| Stop grace period | 45 seconds |
| Container network | existing external `coolify`, attached at creation |
| Container labels | manual mode; preserve the saved custom labels |

Coolify's deployment health polling waits through the start period; Docker
can report healthy earlier, allowing proxy discovery while the old instance
remains alive. The one-time routing migration used 180 seconds for this
coexistence window, then restored 45 seconds.

Create three Coolify file storages: `/opt/coolify-healthcheck.py` from
[`rolling-healthcheck.py`](rolling-healthcheck.py), `/opt/rolling-readiness.py`
from [`rolling-readiness.py`](rolling-readiness.py), and `/opt/rolling-launch.py`
from [`rolling-launch.py`](rolling-launch.py). Coolify persists and mounts them
for every replacement. All four images have Python;
do not depend on `curl`/`wget` existing in every image. Docker Run Options do
not support volume mounting in this Coolify version; use file storage.

Install their contents with the versioned asset installer:

```sh
python3 deployments/install-coolify-web-assets.py
python3 deployments/install-coolify-web-assets.py --apply
```

Each binding uses an exact host-file path under
`/data/coolify/rolling-assets/<application>/<sha256>/<filename>` and mounts it
at the corresponding `/opt` path. The installer preserves private rollback
metadata and does not restart containers. Update the manifest hashes when
changing helper code, install it, then deploy each native Application normally.
Verify the replacement's mount sources and in-container checksums before
acceptance. Coolify can retain an existing generated content file even after
its database content changes; updating content metadata alone did not install
the backlog fix in the running replicas. The follower checks host checksums
and exact storage bindings before promotion.

| App | Internal port | Health path |
| --- | --- | --- |
| AISHL | 8000 | `/ping` |
| Relay | 8000 | `/health/ready` |
| CMP | 80 | `/api/health/` |
| Website | 8000 | `/health/ready` |

AISHL `/ping` is a serving-process check, not a database readiness assertion.
Its entrypoint finishes Django initialization before binding Gunicorn; the
private release container completes migrations before promotion.

`ROLLING_APP_URL` points to the loopback application URL in the table. The
launch helper starts a small HTTP readiness process on internal port 8099,
then executes the original startup. A background probe checks the application
URL every two seconds with a two-second timeout. Startup requires one
successful probe. After that, `/ready` stays green until the drain marker is
created; a slow or failed probe updates `/saturated` but does not withdraw the
only backend. Docker's healthcheck probes the application URL directly, so
restart policy still owns liveness. The proxy probes `/ready` every five
seconds with a three-second timeout. Equivalent per-domain load-balancer
services are collapsed to one service per application, and each serving
router has one `rolling-retry` middleware. Draining waits three full proxy
intervals (15 seconds) after setting the marker.

The HTTP readiness listener keeps backlog 128 for synchronized Docker and
Traefik requests. `/saturated` returns `true` while the application probe is
failing and `false` when it responds; use it for diagnosis and alerting, never
as a traffic gate.
Neither the
application port nor the readiness port is published on the host. There is
no HTTP drain operation: the actuator runs only through local Docker exec.

Website public web also sets `GUNICORN_CMD_ARGS=--threads 4`. Its two worker
processes therefore use Gunicorn's threaded worker with eight request slots.
The follower's website environment override preserves this setting even if
the private source still uses synchronous workers. Slow page requests must
leave capacity for application health requests; overlap at deployment alone
does not prevent the sole steady-state backend from withdrawing when both
synchronous workers are occupied. See
[Gunicorn thread settings](https://gunicorn.org/reference/settings/#threads).
Readiness is a startup and drain signal only. Keep `/saturated`, direct
application liveness, latency alerts, and host pressure alerts observable;
never widen the readiness timeout or suppress those signals to hide saturation.

## Explicit pre-stop drain

Native Coolify waits for the replacement's health before stopping the old
container, but does not withdraw the old backend from Traefik first. This
left measured termination races even with retries. The tested 4.4.7
`ApplicationDeploymentJob` now invokes [`coolify-web-drain.py`](coolify-web-drain.py)
on the application host before stopping an old managed web replica.

The hook runs only after the replacement is healthy, and only for applications
using the readiness agent. The host actuator requires another healthy
container with the same `dtc.rolling-web.application` label. It waits three
seconds for replacement discovery, creates the old replica's local drain
marker, then waits 15 seconds (three active-health intervals). The old
application keeps serving in-flight requests during this period. Traefik
removes that backend after `/ready` returns 503. Only afterward does Coolify
send TERM and apply the 45-second stop grace. If the prerequisite fails, the
old container is retained.

For the two website production UUIDs only, keep Coolify's command health
configuration enabled. The pinned job replaces the generated Compose probe
with `disable: true` and substitutes a deployment-only HTTP check inside the
existing retry loop. The host helper uses root, nsenter and curl to reach the
exact candidate's loopback in its network namespace. It requires HTTP 200
from both the live app on port 8001 and the latched readiness agent on 8099,
with the same container ID, process ID and start time before and after.
A failed check stays in `starting` until Coolify retries or rolls back. The
drain hook checks the named replacement again after proxy discovery.
Other applications retain Docker health checks. Keep Traefik health checks
and independent monitoring active.

Coordinate this upgrade with a quiet deployment queue. Install the helper
and job together, then update the follower's pinned configuration before
resuming promotions. A checksum mismatch deliberately blocks promotion.
Verify each role on its next rolling deploy, including proxy readiness and
absence of recurring Docker checks. For rollback, restore the previous
job from the installer's private backup and matching follower configuration,
recreate only the control plane with the same Compose files and project,
and redeploy the website roles one at a time to restore Docker probes.
The new helper accepts the previous job's single-argument drain command.

[`patch-coolify-drain.py`](patch-coolify-drain.py) checks the complete original
job checksum and refuses an unreviewed source version. Install from Hetzner:

```sh
python3 deployments/install-coolify-drain.py
python3 deployments/install-coolify-drain.py --apply
```

The installer lints in the current PHP runtime, saves private rollback copies,
installs the actuator on both Contabo hosts and pins the control-plane image
to the tested 4.4.7 release. It mounts
`/data/coolify/custom/rolling/ApplicationDeploymentJob.php` read-only over
`/var/www/html/app/Jobs/ApplicationDeploymentJob.php` through the persistent
control-plane Compose override. It recreates only the control-plane container;
public web, databases and Traefik remain running. Automatic Coolify updates
were already disabled and remain disabled. Review/rebase the hook and rerun
the tests before a control-plane upgrade; never silently drop this mount.
The follower refuses deployments if the installed hook checksum changes.

## Traefik configuration

Install [`rolling-web-transport.yml`](rolling-web-transport.yml) on both
nodes as `/data/coolify/proxy/dynamic/rolling-web.yml`. The existing file
provider reloads this without restarting Traefik. It defines
`rolling-web@file` with a one-second dial timeout, so packets to an old
Docker address cannot consume the default long connection timeout.

Saved native Docker labels use the following settings for every numbered
HTTP/HTTPS load-balancer service. `<service>` is that native app's identifier,
not the retired Compose component's identifier:

```text
traefik.docker.network=coolify
traefik.enable=true
dtc.rolling-web.application=<native-application-uuid>
traefik.http.services.<service>.loadbalancer.server.port=<port>
traefik.http.services.<service>.loadbalancer.healthcheck.path=/ready
traefik.http.services.<service>.loadbalancer.healthcheck.port=8099
traefik.http.services.<service>.loadbalancer.healthcheck.hostname=localhost
traefik.http.services.<service>.loadbalancer.healthcheck.interval=5s
traefik.http.services.<service>.loadbalancer.healthcheck.timeout=3s
traefik.http.services.<service>.loadbalancer.serverstransport=rolling-web@file
traefik.http.middlewares.rolling-retry.retry.attempts=3
traefik.http.middlewares.rolling-retry.retry.initialinterval=100ms
```

Use `localhost` for the probe Host header: CMP rejects arbitrary backend IPs
through Django's host validation. HTTP health checks must succeed from the
proxy as well as from inside the container.

Native public routers retain their existing domains, entrypoints, TLS, gzip,
and explicitly configured priorities. Equivalent domain routers share one
load-balancer service. Serving routers have one `rolling-retry` middleware;
HTTPS redirects keep their existing behavior.

AISHL routers also use `aishl-rate-limit@file` and `aishl-in-flight@file`.
Install those file-provider middlewares and the guarded `dev.aishippinglabs.com`
router with [`edge/install-aishl-proxy-guard.sh`](../edge/install-aishl-proxy-guard.sh)
on contabo-b before allowing the follower to deploy AISHL. The file provider
reloads the new configuration without a proxy restart.

The secret-bearing `origin-enforce.yml` file remains private. Its allow
routers keep priority 200 and their exact verification rules; deny routers
keep priority 150 and their middleware. Backend service references were
switched to the new native identifiers after those backends were healthy.
Every allowed-origin router also appends `rolling-retry@docker` to its
middleware list. This is required: these higher-priority routes bypass the
middleware on the normal Docker routers. Without it, an origin request can
still fail against a stale address at old-container removal. Verification
rules, deny rules and TLS settings are unchanged. Direct origin access
remains denied. Never commit the origin file.
The existing private `origin-verify-canary.yml` routes also reference the new
Relay backend; their verification and deny rules remain unchanged.

The current label namespace is `<native-application-uuid>v3`. When changing
load-balancer settings, give the new configuration a new label namespace for
the transition. Two containers advertising the same service name with
different load-balancer configuration can make Traefik reject the service.
Switch private origin-file references only once the new namespace is healthy,
before Coolify retires the old container. Subsequent image-only rolling
deployments reuse the stable namespace and identical service configuration.
For a future namespace migration, hold traffic on the old namespace until
the new load balancer has passed its first active health check through
Traefik, using a loopback-restricted temporary canary route. Docker health
alone is insufficient for that one-time cutover: a new higher-priority router
can otherwise become selectable before its first active check succeeds.
Readiness-agent adoption included brief AISHL 503 samples while the previous
synchronous probe was still serving. The final cached-readiness and draining
deployments were measured separately.

## Install the follower

On Hetzner, preserve existing cron entries and private credential files:

```sh
install -m 755 deployments/coolify-rolling-web.py /home/alexey/tmp/bin/coolify-rolling-web.py
install -m 600 deployments/coolify-rolling-web.json /home/alexey/.config/coolify-rolling-web.json
python3 /home/alexey/tmp/bin/coolify-rolling-web.py --config /home/alexey/.config/coolify-rolling-web.json
```

Require all four entries to say `in-sync` before adding the single line in
[`coolify-rolling-web.cron`](coolify-rolling-web.cron). Keep its `flock` lock.
The token and SSH key are read from the referenced private files; the script
does not contain credentials. Preserve the existing source/promotion pollers.

## Verification and rollback

Run the focused behavior tests:

```sh
python3 -m unittest discover -s deployments/tests -p 'test_*rolling*.py' -v
```

For a controlled native redeploy, collect public probes and Docker lifecycle
events. Verify replacement start, then healthy, then old readiness withdrawal,
the propagation wait, and old-container stop. The deployment must log
`Draining old web backend before termination.` For a live actuator check,
observe old `/ready` fail while its application endpoint still succeeds.
Verify the Coolify deployment messages `Rolling update started`,
`New container is healthy`, and `Rolling update completed`. Also recreate the
private source Service and verify public traffic remains on the native web.
Check the normal `http-aishl` monitor result, not just container health.

Use the checked-in acceptance runner for a fresh website replacement:

```sh
flock -n /home/alexey/.local/state/coolify-rolling-web.lock \
  python3 deployments/verify-coolify-rolling.py --app website \
  --url https://datatalks.club/health/ready \
  --output /home/alexey/tmp/rolling-acceptance-UNIQUE --deploy
```

Coordinate the live deployment slot with other operators first. The existing
follower lock above serializes its cron with the measurement; it does not lock
Coolify's UI or other operators. The output directory must be new. The runner checks the installed hook,
versioned host assets, native eligibility, storage bindings and running helper
hashes before requesting a normal native deployment. It refuses an active
deployment or an unhealthy baseline. It samples public readiness approximately
every 300 milliseconds, including ten seconds before deployment and sixty
seconds after completion. It requires a different healthy replacement, Docker
events proving start then healthy then old drain then old termination, and at
least 15 seconds between drain and termination. Any non-200 response, timeout
or missing lifecycle proof fails acceptance. Sanitized probes, events and a
summary remain in the output directory even when the post-deploy check fails.
Lifecycle events stream from before deployment: querying Docker history only
after observation can lose early events to its bounded history buffer.
It does not automatically roll back a completed deployment after a failed
measurement. For CMP use `--app cmp --url
https://courses.datatalks.club/api/health/`; for AISHL use `--app aishl --url
https://aishippinglabs.com/ping`. Keep Relay on its slower measurement cadence.

On 2026-10-23 the replacement intake `131c6dea` found the original rolling fix
already landed at `6efd197`, with its final four-app acceptance at
15:16–15:24 UTC, after the reported 14:40/14:55 UTC website gaps. The concurrent
r3 recovery also found later readiness starvation from slow website pages and
landed the threaded serving override described above at `e82fe3e`. Missing old
Hub intakes or a stopped session are not evidence that the deployed fix is
absent. Check actual application ownership, installed helper checksums and raw
acceptance artifacts before reapplying configuration. The private dated
`coolify-rolling-0dt-orch1802` report records the independent follow-up.

Use cache-busting public probes for AISHL, CMP and the website origin. Relay
has a request-rate WAF rule: use a public probe every five seconds to avoid
turning the measurement into an intentional rate-limit block. High-frequency
origin probes, if needed, must keep origin credentials private.

Rollback a public release by pinning a previously healthy immutable tag in
the native Application and using a normal native deployment. Pause only the
new follower cron while doing so, otherwise it follows the promoted source
again. Preserve the old healthy public container until rollback is healthy.
Restore routing only from private pre-change snapshots after checking backend
readiness; enabling the original source domains reintroduces the Compose
recreate outage. Do not remove credentials, volumes, DNS records or ALBs.

## Incident reference

On 2026-10-23, Coolify activity 218 started at 14:02:02 Europe/Berlin and
errored at 14:02:15. Activities 219 and 220 started at 14:02:14 and 14:02:16,
finishing at 14:02:29 and 14:08:00. The production AISHL hostname was on the
single `web` component of the misleadingly named `aisl-staging` Compose
Service. Overlapping force-recreate operations removed the only web backend;
Traefik had no active load-balancer health gate. The public monitor observed
a real 503. `RUN_MIGRATIONS=true` and the long boot period extended the gap.
The separate creation-time network repair is preserved and is not this fix.

Website monitoring separately recorded readiness 503 responses at 14:40,
14:55 and 15:35 UTC, including one after the earlier rolling acceptance window.
At 15:35 the same native container was still running. Its access log shows
two synchronous workers handling slow event pages, including past-event
requests taking 6.08 and 6.40 seconds, while health completions paused.
Application health completions around the incident were 200. This supports
request starvation and readiness withdrawal, rather than a Compose replacement
gap, as the explanation for that later incident. Threaded serving capacity
addresses that additional failure mode. Preserve failed diagnostic samples
and record a separate post-change controlled replacement window.

Evidence, implementation test failures and final acceptance results are in
the private dated `coolify-rolling-0dt-t1287u` report under
`/home/alexey/tmp/agent-reports/`. They are not stored in knowledge.

References: [Coolify rolling updates](https://coolify.io/docs/applications/deployments/rolling-updates),
[Traefik load-balancer services](https://doc.traefik.io/traefik/reference/routing-configuration/http/load-balancing/service/),
[Traefik retry middleware](https://doc.traefik.io/traefik/reference/routing-configuration/http/middlewares/retry/).

## Installed follower service

Run `bash deployments/install-rolling-follower.sh` from a merged revision. It backs
up the installed manifest and crontab, removes the legacy follower cron, and
installs versioned code under `~/.local/lib/coolify-rolling-web/<commit>`.
An existing installed manifest is preserved: host overrides may belong to
another active resource owner. For a deliberate manifest update, compare the
installed file against the repository first, then pass `--update-config`.
First-time installation creates the manifest from the repository.
The API uses `http://127.0.0.1:18000` through the supervised SSH tunnel to
contabo-a loopback port 8000. No API credentials cross public HTTP.
After accepting each public app separately, start
`systemctl --user start coolify-rolling-web.timer`. Inspect failures with
`journalctl --user -u coolify-rolling-web.service`; failed runs also invoke the
independent on-host health monitor.

## CMP stop and restore

| Coolify resource | Kind | UUID |
|---|---|---|
| `cmp-production-rolling-web` | Application | `9gqubsq4lxubaxm27v1mtq9u` |
| `cmp-staging` | Service and release source | `avcfd5kwb7cj9r1tx4ygjs6v` |
| `cmp-dev` | Service | `qjnpmney8j8ehfuqcmzpjtzt` |

Use the operator host for the status checks. Select each resource in Coolify
by UUID. The checks query the three resources through the existing API
tunnel and require their registered names to match this table.

1. For an authorized public stop, run the following check both before and
   after the stop. It refuses to pass if either private service is stopped,
   unhealthy, or unavailable through the API. If it fails, restore the
   private services and rerun the check. Keep both services running throughout
   the maintenance window. Use Coolify's **Stop** action only for the public
   application after pausing the operator's `coolify-rolling-web.timer` and
   waiting for any active follower run to finish.

   ```bash
   python3 ~/.local/lib/coolify-rolling-web/current/coolify-rolling-web.py \
     --config ~/.config/coolify-rolling-web.json --check-cmp-maintenance stop
   ```

2. To restore, inspect both private services and the public application in
   Coolify. Start each stopped resource, beginning with `cmp-staging` and
   `cmp-dev`, then the public application. Wait for healthy status. Run the
   following check before declaring restoration complete. If it fails,
   inspect and resolve the status of the named resource in Coolify.
   PostgreSQL stays on Contabo Coolify throughout.

   ```bash
   python3 ~/.local/lib/coolify-rolling-web/current/coolify-rolling-web.py \
     --config ~/.config/coolify-rolling-web.json --check-cmp-maintenance after-restore
   ```

3. Resume `coolify-rolling-web.timer` if paused. Confirm `cmp: in-sync` in
   `journalctl --user -u coolify-rolling-web.service` and check the public
   and development routes.

## Resource budgets and host runtime guards

The follower persists each public app's 4 CPU / 1 GiB memory budget and CPU
weight4096 in Coolify, and rolls only when the budget changes. Worker fleets
have separate Compose budgets. `scripts/install-contabo-runtime-guards.sh`
backs up Docker configuration and container metadata, enables live restore
with a reload, holds Docker packages for deliberate maintenance, and gives
currently running proxy/Postgres/public containers weight4096. Reapply the
host CPU weights after replacing a database or proxy until its resource
owner persists them. This script does not upgrade packages or reboot hosts.
Reboots need a separate maintenance window after the DOCKER-USER-only restore
has been verified; perform one host at a time and observe public health.

Routing-definition changes require a separate namespace migration. During the
2026-11-10 website health-gate adoption, old 2s/1s and new 5s/3s checks shared
three service names. Traefik rejected those definitions at16:39:53Z and served
42 origin503s until16:40:09Z. The follower now compares desired definitions
against actual running public-container labels before writes, including when
Coolify metadata already contains the target configuration. A conflict keeps
the current release and reports failure; changing `label_namespace` in the
manifest alone does not migrate existing labels or file-provider origin routes.

The drain-hook installer forces control-plane recreation so persistent PHP
workers load a changed hook. Public applications and databases remain running.

The separate CMP private-release poller uses the same private API tunnel.
`bash deployments/install-cmp-release-poller.sh` extracts the app-owned script
from that repository's fetched `origin/main` into an installed commit directory,
backs up/removes only its old cron, and installs `cmp-release-poller.timer`.
It preserves the existing release-selection and migration authority. Verify one
service run, then start the timer. Its failure notification uses the installed
sanitized direct-SES follower notification. Existing credentials remain private.

### Audited PostgreSQL budgets

`postgres-budgets.py --token-file <private-token> --backup-dir <private-dir>`
plans limits for the two production PostgreSQL 16 containers on contabo-b.
Add `--apply` to persist pg-relay at 12 GiB memory / 16 GiB memory+swap and
pg-shared at 8 GiB / 8 GiB, CPU shares 4096, in Coolify, then update the
running cgroups without restarting PostgreSQL. The tool refuses
unhealthy/unexpected containers, non-cache memory (cgroup `anon`+`shmem`)
above half the container's limit, or an existing limit above the audited
limit. File page cache is excluded on purpose: the 19 GiB relay database
fills any limit with reclaimable cache, so cache-inclusive usage cannot
gate headroom. It snapshots only budget settings (no credentials)
and restores those settings on apply/verification failure. Run it through the
existing local API tunnel and verify database health, public routes and alerts
before proceeding to any other host. This does not size other services or add
host swap. Background and the 2026-12-13 OOM kill behind the pg-relay raise:
[`docs/pg-relay-oom-2026-12-13.md`](../docs/pg-relay-oom-2026-12-13.md).

For CMP poller upgrades, set `POLLER_HOME=/home/alexey` when invoking the
installer from an engine with an isolated home. `CMP_REVISION` may pin a merged
app revision; the installer refuses revisions outside `origin/main`, preserves
previous script/units, and refuses to overwrite a different script at an
existing immutable revision. Verify the app-owned hold-file path with unreadable
credential paths before resuming the timer. Its systemd service continues using
the supervised `127.0.0.1:18000` API tunnel and existing secret locations.

### Website source failure and the 2026-11-11 02:59 alert

Intake `91f3c6a7-3ea8-4716-b8f1-18c9d2f4fd7b` covers two distinct runs.
Times below are UTC; 01:59 UTC is 02:59 Europe/Berlin on November 11.

- The original website failure at November 10 17:43:15 followed private
  deployment `uvty3ibjziz73z0tcaupebmu`, which failed unhealthy at 17:42:28
  on `3c3474a2bef5685926373153ae5039011dd9b363`. That is the merge commit of
  [website PR #484](https://github.com/DataTalksClub/website/pull/484), merged
  at 17:27:36. Replaying an unhealthy source inspection against follower
  `74f404e1` raises `ValueError` in `source_state`, before API writes. The
  recorded public guard, helper bindings and required environment checks
  passed. The nearby worker restart and storage POST do not establish a
  storage-binding cause. The earlier 16:40 origin 503 was a separate routing
  definition conflict described above; it preceded the PR merge and source
  deployment.
- Source deployment `qgrbkecsof6ryvblbermid2w` recovered on
  `26125bf1271af30c0f8e552dadcfabc0f450d252` at 18:55:37. The follower then
  promoted that commit through native deployment `tny792b4veucnu75onsmao8o`
  (18:56:50–18:59:42). The same healthy website container was still serving
  during this intake's November 11 verification.
- Alert `15013b0a` at November 11 01:59:06 was an **AISHL source failure**:
  01:58:54 `SourceUnavailable; operation=source_state`, followed by Relay,
  CMP and website in sync, then exit 1 at 01:59:05. Installed code was
  `35a9497`, which continues independent applications after a pre-write
  source failure. The failed run must not be attributed to website merely
  because the earlier intake named website. AISHL subsequently completed
  native deployments at 02:01:17 and 02:03:32; the 02:04:31 run was green
  for all four applications. Recovery required no manual public replacement.

`dc63cb7` classified the original source refusal and `35a9497` prevented an
unavailable source from starving later applications. Source failures now also
log an allowlisted `source=no-running-container` or
`source=no-healthy-container` reason, without exception values. They remain
failures: retain the serving release, continue independent applications only
for this pre-write failure, and permit one deployment per run after recovery.
The regression reproduces the 02:59 ordering, checks no writes during source
failure, then checks one healthy promotion and subsequent no-write convergence.
Do not redeploy a retained healthy container solely to clear an alert.

During the 02:11 UTC follower upgrade, the previous installer replaced an
installed AISHL 3 GiB override with the repository's 1 GiB default. The 02:12
run requested an unnecessary same-image rollout. The installed manifest and
Coolify metadata were restored to 3 GiB; the new healthy container's memory
and swap limits were restored to the previous 3/6 GiB without restarting it.
Website remained on its existing healthy container. The installer now preserves
an existing manifest by default; its regression exercises first install,
upgrade with the AISHL override, backup, and explicit configuration update.

## GitHub API budget (github-green-main sources)

The `github-green-main` source polls every minute with the operator's `gh`
token, which shares one 5000/h core budget with `gha-runner-monitor.sh` and
every agent session. On 2026-12-07 that budget hit 0 every hour and the
follower failed with `operation=_gh_cli` (b5b1d794). The follower now keeps
`~/.local/state/coolify-rolling-web-github-<name>.json` (override with
`github_cache_file`): the runs list is fetched with `If-None-Match` (a 304
does not count against the limit) and each completed run's resolution
(version + digest, or rejected for failed core gates) is cached, so an
unchanged `main` costs no counted calls. Delete the file to force a full
re-resolve.
