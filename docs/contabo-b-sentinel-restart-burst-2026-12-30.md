# `coolify-sentinel` hourly recreate and `H5_container_restart_burst` on `contabo-b` (2026-12-30)

**Alert:** `[OBS FIRING] H5_container_restart_burst (H5) contabo-b` at `2026-12-30T04:28:05Z`  
**Container:** `coolify-sentinel` (`docker.io/coollabsio/sentinel:1.1.10`) on `contabo-b` (`169.58.124.141` / `10.100.0.2:9101`)  
**Hub intake:** `ed1d5908-6f49-4942-82ba-e23fcf0a9688`

## Root Cause

1. **Unreachable `PUSH_ENDPOINT` (`http://77.216.178.4:8000`):**
   - In Coolify (`contabo-ci-2`), `server_settings.sentinel_custom_url` for `contabo-vps16-2` (`server_id = 1`, `contabo-b`) was set to `http://77.216.178.4:8000`.
   - On `contabo-ci-2` (`77.216.178.4`), the `coolify` container binds port `8000` only to `10.100.0.5:8000` (WireGuard) and `127.0.0.1:8000`, and UFW blocks external port `8000` on `eth0`.
   - Every 60-second push from `coolify-sentinel` on `contabo-b` timed out:
     `WARN push: push operation failed error=http: error sending request for url (http://77.216.178.4:8000/api/v1/sentinel/push)`
   - As a result, `servers.sentinel_updated_at` in `coolify-db` on `contabo-ci-2` remained stale at `2026-12-26 00:25:19`.

2. **Hourly Coolify Sentinel recreate:**
   - Because `sentinel_updated_at` was stale, Coolify's hourly server check recreated `coolify-sentinel` on `contabo-b` every ~60 minutes (observed in VictoriaLogs at `00:23:18Z`, `01:24:16Z`, `02:24:29Z`, `03:25:16Z`, and `04:25:24Z`).
   - `dockerd` / `containerd` journal logs on `contabo-b` confirmed container `0cbb6a60141d...` (started `03:25:15Z`) was stopped and replaced by `4bb935cfffa9...` (`04:25:20Z`, `container_start_time_seconds=1798604720`, `container_oom_events_total=0`).

3. **Why `H5_container_restart_burst` fired:**
   - `H5_container_restart_burst` (`/data/obs/rules/rules-vm.yml` on `contabo-obs`) evaluates `changes(container_start_time_seconds{...}[15m]) > 1` for `2m`.
   - On `contabo-b`, cAdvisor (`--docker_only=true`) omits the container `id` label so `container_start_time_seconds` keeps the same series identity across recreates; VictoriaMetrics MetricsQL `changes(...[15m])` returned `1` on the steady series at `04:20:00Z` and `2` (`> 1`) after the `04:25:20Z` recreate, firing the alert at `04:28:05Z`.

## Fix

1. Verified from inside `coolify-sentinel` on `contabo-b` that the Coolify API HTTPS endpoint `https://coolify.169.58.119.163.sslip.io/api/v1/sentinel/push` (proxied via `contabo-a` HAProxy to `contabo-ci-2` Traefik `coolify-api-gha.yml`) is reachable (`HTTP/2 401 {"message":"Unauthorized"}` without token).
2. Updated `ServerSetting.sentinel_custom_url` for `server_id = 1` (`contabo-vps16-2` / `contabo-b`) in Coolify on `contabo-ci-2` via `php artisan tinker` to `https://coolify.169.58.119.163.sslip.io`, triggering `ServerSetting::updated` -> `restartSentinel()` cleanly at `2026-12-30T04:36:17Z`.

> Note: `contabo-c` (`server_id = 2`) has the same stale `http://77.216.178.4:8000` `sentinel_custom_url` (`sentinel_updated_at = 2026-12-26 00:26:12`) and was left untouched as out of scope for this `contabo-b` alert.

## Verification

- `coolify-sentinel` (`6cb0f6d51e60`) on `contabo-b` is `Up ... (healthy)` with `PUSH_ENDPOINT=https://coolify.169.58.119.163.sslip.io`.
- Container logs show `INFO push: pushing url=https://coolify.169.58.119.163.sslip.io/api/v1/sentinel/push` with no push failure warnings.
- `servers.sentinel_updated_at` in `coolify-db` on `contabo-ci-2` updated from `2026-12-26 00:25:19` to `2026-12-30 04:37:20`.
- VictoriaMetrics on `contabo-obs` reports `container_health_state{host="contabo-b",name="coolify-sentinel"} = 1`.
- Alertmanager on `contabo-obs` shows no `H5_container_restart_burst` alert firing.
