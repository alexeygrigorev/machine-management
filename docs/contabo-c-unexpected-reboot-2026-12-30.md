# `contabo-c` unexpected reboot at `07:23Z` (2026-12-30)

**Alert:** `[OUTAGE] [contabo-deadman] FAIL (node-contabo-c)` at `2026-12-30T07:23:19Z` (`hub-oncall-alert:7477d463-8a7c-4b39-b019-da6c893366bd`)  
**Host:** `contabo-c` (KVM/QEMU guest, `6.8.0-155-generic`)  
**Hub intake:** `94ca3f8a-032a-4687-98b9-616f2cee0e04`

## Root Cause (External / Hypervisor Reset)

`contabo-c` experienced an abrupt hard reset at ~`2026-12-30T07:22:01Z` (`08:22:01 CET`) and cold-booted at `07:22:57Z` (`08:22:57 CET`), with no guest-initiated shutdown, kernel panic, OOM kill, or unattended-upgrade reboot:

- **`last -x`**: Previous boot (`Wed Dec 16 19:30 - 08:23`) transitions directly to `reboot system boot Wed Dec 30 08:22` with no `shutdown` record.
- **`journalctl -b -1`**: Last entry is `Dec 30 08:22:01 contabo-c CRON[3589731]: pam_unix(cron:session): session opened for user root(uid=0) by root(uid=0)`. No `systemd-shutdown`, `System is rebooting`, `Out of memory` / `Killed process`, `Kernel panic`, `watchdog`, or `unattended-upgrade` reboot messages appear; `/sys/fs/pstore/` and `/var/lib/systemd/coredump/` contain no crash artifacts.
- **`/var/log/kern.log`**: Ends at `08:18:12 CET` on normal `veth` teardown and resumes with cold-boot kernel initialization (`Linux version 6.8.0-155-generic ... Hypervisor detected: KVM`) at `08:22:57.784279+01:00`.
- **`unattended-upgrades`**: Last ran `2026-12-30 06:49:15–06:49:31 CET` (`cryptsetup*`, `rsyslog`, `libsqlite3-0`); `Unattended-Upgrade::Automatic-Reboot` is commented out (`false`) in `/etc/apt/apt.conf.d/50unattended-upgrades`, and `/var/log/unattended-upgrades/unattended-upgrades-shutdown.log` is `0` bytes.
- **VictoriaMetrics (`contabo-obs`)**: Right before `07:22:30Z` (`1798615320`), `contabo-c` had `node_memory_MemAvailable_bytes = 24,401,305,600` (~24.4 GB of 31 GiB), CPU `idle` ~96.6%, `steal` ~0.3%, `node_pressure_memory_waiting_seconds_total` flat at `0.009546`, and `node_pressure_cpu_waiting_seconds_total` incrementing normally until all kernel counters reset between `07:22:00Z` (`1798615320`) and `07:23:30Z` (`1798615410`).
- **Sibling nodes**: `contabo-a` and `contabo-b` remained up (`up 69 days, 9:29`), confirming a single-VM hypervisor/host reset on `contabo-c`.

## Post-Reboot Finding & Fix on `contabo-c`

Following the reboot, `coolify-healthcheck` at `07:25:01Z` reported two follow-up failures:
1. `content-website-worker`: `curl http://10.100.0.4:18981/` failed (`rc=7`, connection refused).
2. `pgslot-website_b_standby`: replication slot `website_b_standby` inactive (standby disconnected).

**Cause:** Four WireGuard-bound systemd `.socket` units in `/etc/systemd/system/` on `contabo-c` (`dtc-worker-state.socket`, `pg-website-wg.socket`, `dtc-web1-wg.socket`, `dtc-web2-wg.socket`) had `After=wg-quick@wg0.service` combined with `WantedBy=sockets.target` (and implicit `DefaultDependencies=yes` -> `Before=sockets.target`), creating a systemd boot ordering cycle. At `08:22:54 CET`, `systemd[1]` deleted all four `.socket` jobs from the boot transaction (`Found ordering cycle ... Job .../start deleted to break ordering cycle starting with sockets.target/start`).

**Fix applied on `contabo-c`:**
- Updated all four `.socket` units to set `DefaultDependencies=no`, `Before=shutdown.target`, `Conflicts=shutdown.target`, and `WantedBy=multi-user.target` (retaining `After=wg-quick@wg0.service`).
- Ran `systemctl daemon-reload`, re-enabled (`sockets.target.wants` -> `multi-user.target.wants`), started all four `.socket` units, and verified cleanly with `systemd-analyze verify`.

## Verification

- `dtc-worker-state.socket` (`10.100.0.4:18981` -> `http=200`, `ok`), `pg-website-wg.socket` (`10.100.0.4%wg0:5546`), `dtc-web1-wg.socket` (`10.100.0.4%wg0:18001`), and `dtc-web2-wg.socket` (`10.100.0.4%wg0:18002`) are `active` and listening.
- `pg-website` replication slot `website_b_standby` is `active = t`, `wal_status = reserved`, `retained_bytes = 0`, and `pg_stat_replication` shows `streaming` (`replay_lsn = sent_lsn`).
- Production services on `contabo-c`: `https://datatalks.club/` -> `200`, `https://relay.datatalks.club/health/` -> `200`, `pg-website` accepting connections, `worker-k7iwuoavkuajhiyhrvpgovr2` running and processing jobs, `dtc-qna-relay` and website web containers (`d18vjytnnuq6xyzi71ulnnhk-20261229T103837`, `nax9srpks6z7w1jgpebiuwuo-20261229T103718`) `Up`, `systemctl --failed` empty.
