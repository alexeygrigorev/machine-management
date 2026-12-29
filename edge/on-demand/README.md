# HTTP wake rehearsal on contabo-b

Traefik connects to a private socket. Systemd queues the first connections until the pinned origin passes a local readiness probe, then starts the unprivileged TCP forwarder. The forwarder exits after connections drain and the idle interval elapses. StopWhenUnneeded releases the origin. Only the socket remains. Requests are never replayed. A long-lived client can extend the active period.

## Persistent staging layout

- Place the three unit templates and exit-wake-boot.service in /etc/systemd/system. Install boot.py, launch and stop in /usr/local/lib/exit-wake, owned by root with mode 0755. Put the two non-secret environment files in /etc/exit-wake with mode 0644. The search rehearsal needs the verified synthetic search-index.zsx under /var/lib/exit-wake/search/index.
- Check listener and loopback port availability. Preload both images and verify the image IDs and revisions. The search fixture uses a local image ID. Keep these images available when pruning stopped containers. Check the bridge gateway against the Traefik backend URL.
- Reload systemd and enable and start exit-wake-boot.service. It runs after Docker and UFW, waits for the running Coolify proxy by retrying on failure, and discovers its current address and bridge. It recreates the two socket drop-ins and narrow firewall rules, then starts only the sockets. Drop-ins and rule bookkeeping in /run are disposable. A changed bridge gateway requires operator review.
- Use aisl.yml in the watched Traefik directory. Only the operator and test edge may reach the wake hostname. Unexpected direct clients now get 403. Previously their unmatched requests reached the shared 503 fallback. The public [test edge](../aisl-click/README.md) handles plain HTTP and HTTPS. Do not add upstream health polling.
- After replacing the Coolify proxy or reloading UFW independently, drain test traffic and restart exit-wake-boot.service to reconcile addresses and rules. For teardown withdraw the test route first, wait for idle, then disable and stop exit-wake-boot.service.

## Verification

Run the following on the allowed operator host before a maintenance window. Record the current boot ID.

```sh
python3 edge/on-demand/check-boot.py
```

After an approved host reboot, pass the recorded value with `--previous-boot-id`. The command fails on the same boot ID. It checks unit persistence, bridge rules, idle state, direct HTTPS and both public test edge protocols. The command never reboots the machine.

On 29 December 2026 systemd's simulated default boot transaction with empty /run included Docker and exit-wake-boot.service. On the running server, with the test edge on CloudFront, the operator stopped both listeners, withdrew their runtime units and rules and started the persistent boot service. Both listeners and rules returned. Direct HTTPS passed 19/19 and the restored edge passed 38/38. The synthetic PodWiki query passed cold and warm, then the container exited. This drill did not restart shared production services or the host kernel.

## AISL apex identity

The encrypted host credential on contabo-obs is named aisl-apex. Only root can read its sealed bundle. The production certificate for aisl.click expires 29 March 2027 at 13:10:29 UTC. Plan renewal by 27 February via the authoritative DNS operator. Preserve the existing validation TXT until authorized cleanup. No automatic renewal is configured.

The operator passes CASES from the redirect checker and the session ID to check() in prove-apex.py over SSH on contabo-obs. The probe decrypts in memory, supplies JSON to an isolated Caddy process over stdin, disables config persistence and verifies normal chain validation, SNI and redirect semantics on loopback port 18443. It stops the test container afterward. Public traffic still uses AWS. Install the identity on the selected production ingress and retest before any switch.

Stateful origins must obtain runtime identity securely, keep a separate writer fence and close their connection pools when stopped. Keep scheduled work outside HTTP containers.
