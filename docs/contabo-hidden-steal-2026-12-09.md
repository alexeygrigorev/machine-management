# Hidden steal after Contabo's live migration, 2026-12-09

Hub intake: `78768c42-83fe-4579-884c-f4db9b39881f`. This was measurement only: no host, container, database, PgBouncer or route was changed.
It follows [the 8 Dec diagnosis](contabo-hidden-steal-2026-12-08.md).

Contabo live-migrated both VPS (vmd210004 = contabo-a, vmd210005 = contabo-b) to another host on 9 Dec, 01:14-02:19 CET, without a reboot.

## Window 1, 08:10-08:40 CET

The same tools and probe load as on 8 Dec. Run with `observability/hidden-steal/window.sh <dir>` and `summarize.py <dir>` from the Hetzner host.

| Metric | 9 Dec 08:10 | 8 Dec |
| --- | --- | --- |
| Hidden steal contabo-b / contabo-a (missing jiffies) | 1.3% / 0.7% | 8.0% / 12.0% |
| Busy-loop gaps >20 ms on B cpu12 (180 s) | 1, max 21.2 ms | 51, max 259.5 ms |
| contabo-b loopback ping max | 1.67 ms | 9.9 ms |
| A->B WireGuard ping p50 / p95 / p99 | 0.99 / 3.35 / 6.0 ms | 5.2 / 64.1 / 192 ms |
| SELECT 1 web -> current primary (PgBouncer -> WG -> socat -> pg-shared), p50 / p95 / p99 | 2.24 / 22.3 / 44.3 ms | 13.4 / 125.5 / 295 ms |
| SELECT 1 web -> pg-website (same VM), p50 / p95 / p99 | 0.74 / 1.10 / 2.16 ms | 1.76 / 7.41 / 18.83 ms |
| SELECT 1 on B, same VM, p95 / p99 | 0.52 / 1.44 ms | 3.1-5.8 / ~24 ms |
| datatalks.club origin p95, all / anonymous / signed-in | 38-51 / 30-37 / 92-140 ms | 422-689 / 323-399 / 671-1077 ms |

Hidden steal has dropped to the noise level (1-4% per second).

The cross-VM SELECT 1 tail that is left does not come from the host. Of the 489 round trips over 10 ms, 420 sit in a narrow
40-50 ms band in every minute. Over the same link, ICMP p99 is 6 ms. That fixed ~40 ms is the signature of TCP delayed ACK combined with Nagle.
The `pg-shared-wg-bridge` socat on contabo-b (`TCP-LISTEN:5432,fork,reuseaddr TCP:<pg-shared>:5432`) is the only hop on that path
that does not set `TCP_NODELAY`. This is the likely cause but it is not proven yet. Adding `,nodelay` to both socat addresses would test it.
Moving the website database next to the web (the pg-website standby) removes that hop as well.

Windows 2 (11:15 CET) and 3 (15:15 CET) are recorded on the intake.
