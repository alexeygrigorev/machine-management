# HTTP wake rehearsal on contabo-b

One socket unit accepts queued connections from the existing Traefik bridge. Systemd starts the digest-pinned origin first, then starts its unprivileged TCP forwarder after local readiness succeeds. The forwarder exits once connections drain and the idle interval elapses. StopWhenUnneeded releases the origin. The socket remains bound. No application request is replayed. Long-lived connections extend the active period.

## Test-only configuration

The AISL example is specific to the current bridge, proxy address and external probe host. Recheck all three after any network change. Stage only on an unused hostname, bridge port and loopback port. Never route a production name with this sample.

1. Pre-pull the exact digest in aisl.env and check its source revision and architecture. Check for port, unit and container name collisions.
2. Install launch, stop and the non-secret instance environment in root-owned /run/exit-wake. Install the three templates in /run/systemd/system and aisl.conf as exit-wake@aisl.socket.d/override.conf under that directory. Verify the units, reload systemd and start only exit-wake@aisl.socket.
3. Permit the proxy's exact source IP on the specified bridge interface to the listener IP and port only. Keep the listener off public interfaces. Install aisl.yml in the watched Traefik dynamic directory. Confirm a trusted certificate and restrict probes to the designated sources, including the test edge. Never add a periodic upstream health check.
4. Check for inactive origin and forwarder and no matching container before each cold trial. Test a single request and a simultaneous burst, compare the [redirect cases](../aisl-click/check.py), and confirm both services exit after the final request. Record latency from the probe host, including TLS.
5. For teardown withdraw the test route, drain clients, stop the socket and both services, and withdraw the exact temporary firewall rule. Runtime units and firewall rules do not survive a reboot. The dynamic route is persistent and must be withdrawn separately.

For a read-only search index, set INDEX_DIR to /run/exit-wake/ followed by the instance name and /index. The test accepts either a pinned registry manifest or a verified local image ID. The staging sample does not inject credentials. Stateful adapters must obtain runtime identity securely, keep a separate writer fence and close their connection pools when stopped. Keep scheduled work outside HTTP containers.
