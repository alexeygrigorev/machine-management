# Machine audit · 2026-12-30

Owner **Developer**. Live host snapshot began at 07:17 UTC. GitHub, cloud and follow-up checks ran afterward. All nine named machines responded. All fleet checks were read-only.

Hetzner is for agents only, without services or Coolify membership. CI/CD belongs on contabo-ci. Services belong on contabo-b, with the DTC website on contabo-c. Proposed placement below records the operational interpretation of that rule and existing dedicated roles.

**Classes.** AGENT MACHINERY covers execution hosts, aplexer, agent sessions and the on-call drain. SERVICE covers application, database, proxy and operational endpoints. CI covers builds, releases and runner upkeep. DATA covers retained stores and backup/restore workflows. OTHER identifies test, vendor, workstation, monitoring-job and host-administration duties. Test stacks with service-like processes are classified by their observed purpose. Installed definitions and stopped containers are included for context.

## Fleet at a glance

| Machine | Observed role | Live Coolify registry |
| --- | --- | --- |
| hetzner | Agent execution plus live applications, test stacks, deployment, backup and operations jobs | Absent |
| contabo-b | Relay, AISHL, DataQnA and other applications, production data services, and DTC website staging/standby | Registered as contabo-vps16-2 |
| contabo-c | DTC production website, PostgreSQL and Redis, website edge canary and course/Q&A integrations | Registered as contabo-c |
| contabo-ci | 43 runners, observability relays and a legacy Coolify ingress | Absent |
| contabo-ci-2 | Live Coolify control plane, private Traefik and its database/cache | Registered as local server |
| contabo-obs | Observability, Umami analytics and 19 GitHub runners | Absent |
| pgx1 | PGX model serving and stopped training runs | Absent |
| pgx2 | PGX model serving, research and model training containers | Absent |
| desktop | Windows workstation, active agent clients and two GitHub runners | Absent |

## Coolify control plane

The live registry is on **contabo-ci-2**, not contabo-c. Contabo-c has the managed proxy and Sentinel, and has no running Coolify application or control-plane database. The live Coolify PostgreSQL `servers` query returned exactly these records.

| ID | Name | Address | SSH port |
| --- | --- | --- | --- |
| 0 | contabo-ci-2 | host.docker.internal | 22 |
| 1 | contabo-vps16-2 | 169.58.124.141 | 22 |
| 2 | contabo-c | 161.97.85.10 | 22 |

Hetzner is absent by hostname and by address. No other live Coolify control plane was found across the audited hosts. Coolify access tunnels and cron jobs are separate evidence and do not imply server registration. Historical or external registries outside this fleet were not queryable from this audit.


## hetzner

**RMTHZ.** Agent execution plus live applications, test stacks, deployment, backup and operations jobs. **Coolify:** Absent.

The process sample showed 246 aplexer processes, plus Claude, Codex, Hermes, Antigravity and OpenCode sessions. The on-call poller and health timer are active agent machinery. Hub2 is a service even though its clients are agents. `hub2 serve` runs under `agent-hub2-host.service`; the host listener sample does not expose a distinct Hub2 TCP bind. The public Hub uses a separate GCP origin, verified below. Nginx routes `pf.dtcdev.click` to PF and the phone remote hostname to the SSH-forwarded relay. The StorageBox mounts are SSHFS clients, not the backing storage.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `MainThread` | `127.0.0.1:19120`, `127.0.0.1:19333`, `127.0.0.1:51153`, `127.0.0.1:8787` | AGENT MACHINERY | Agent Branches or agent tooling |
| `MainThread` | `127.0.0.1:44423` | OTHER | Local development tooling or consumer unverified |
| `MainThread` | `127.0.0.1:18082`, `127.0.0.1:18083`, `127.0.0.1:18084`, `127.0.0.1:18090` | SERVICE | Residential proxy |
| `adb` | `127.0.0.1:5037` | OTHER | Local development tooling or consumer unverified |
| `agy` | `127.0.0.1:33433`, `127.0.0.1:33939`, `127.0.0.1:34265`, `127.0.0.1:35153`, `127.0.0.1:36803`, `127.0.0.1:37117`, `127.0.0.1:37927`, `127.0.0.1:39089`, `127.0.0.1:43287`, `127.0.0.1:43567`, `127.0.0.1:44131`, `127.0.0.1:44203`, `127.0.0.1:45407`, `127.0.0.1:45797` | AGENT MACHINERY | Agent or agent workstation tooling |
| `claude` | `127.0.0.1:32775`, `127.0.0.1:32983`, `127.0.0.1:33209`, `127.0.0.1:33535`, `127.0.0.1:33551`, `127.0.0.1:33647`, `127.0.0.1:33687`, `127.0.0.1:33781`, `127.0.0.1:33937`, `127.0.0.1:34063`, `127.0.0.1:34163`, `127.0.0.1:34309`, `127.0.0.1:34367`, `127.0.0.1:34501`, `127.0.0.1:34525`, `127.0.0.1:34607`, `127.0.0.1:34657`, `127.0.0.1:34873`, `127.0.0.1:35259`, `127.0.0.1:35305`, `127.0.0.1:35693`, `127.0.0.1:35717`, `127.0.0.1:35723`, `127.0.0.1:35781`, `127.0.0.1:35925`, `127.0.0.1:35935`, `127.0.0.1:36149`, `127.0.0.1:36281`, `127.0.0.1:36337`, `127.0.0.1:36545`, `127.0.0.1:36673`, `127.0.0.1:36989`, `127.0.0.1:37119`, `127.0.0.1:37669`, `127.0.0.1:37737`, `127.0.0.1:38005`, `127.0.0.1:38165`, `127.0.0.1:39207`, `127.0.0.1:39781`, `127.0.0.1:39793`, `127.0.0.1:40113`, `127.0.0.1:40317`, `127.0.0.1:40393`, `127.0.0.1:40897`, `127.0.0.1:40949`, `127.0.0.1:40955`, `127.0.0.1:41119`, `127.0.0.1:42117`, `127.0.0.1:42457`, `127.0.0.1:43177`, `127.0.0.1:43635`, `127.0.0.1:43711`, `127.0.0.1:43921`, `127.0.0.1:44923`, `127.0.0.1:44987`, `127.0.0.1:45627`, `127.0.0.1:45949`, `127.0.0.1:46195`, `127.0.0.1:46231`, `127.0.0.1:46241`, `127.0.0.1:46349`, `127.0.0.1:46561` | AGENT MACHINERY | Agent or agent workstation tooling |
| `code-6d62b1d5da` | `127.0.0.1:39921` | AGENT MACHINERY | Agent or agent workstation tooling |
| `codex` | `127.0.0.1:32991`, `127.0.0.1:33063`, `127.0.0.1:33079`, `127.0.0.1:33087`, `127.0.0.1:33117`, `127.0.0.1:33233`, `127.0.0.1:33423`, `127.0.0.1:33447`, `127.0.0.1:33465`, `127.0.0.1:33579`, `127.0.0.1:33587`, `127.0.0.1:33667`, `127.0.0.1:33709`, `127.0.0.1:33727`, `127.0.0.1:33779`, `127.0.0.1:33809`, `127.0.0.1:33915`, `127.0.0.1:33973`, `127.0.0.1:34005`, `127.0.0.1:34023`, `127.0.0.1:34109`, `127.0.0.1:34207`, `127.0.0.1:34211`, `127.0.0.1:34227`, `127.0.0.1:34389`, `127.0.0.1:34485`, `127.0.0.1:34713`, `127.0.0.1:34831`, `127.0.0.1:34859`, `127.0.0.1:35021`, `127.0.0.1:35159`, `127.0.0.1:35217`, `127.0.0.1:35277`, `127.0.0.1:35359`, `127.0.0.1:35363`, `127.0.0.1:35383`, `127.0.0.1:35531`, `127.0.0.1:35537`, `127.0.0.1:35677`, `127.0.0.1:35769`, `127.0.0.1:35813`, `127.0.0.1:35837`, `127.0.0.1:35967`, `127.0.0.1:36165`, `127.0.0.1:36367`, `127.0.0.1:36401`, `127.0.0.1:36801`, `127.0.0.1:36953`, `127.0.0.1:37045`, `127.0.0.1:37049`, `127.0.0.1:37059`, `127.0.0.1:37095`, `127.0.0.1:37229`, `127.0.0.1:37245`, `127.0.0.1:37317`, `127.0.0.1:37417`, `127.0.0.1:37717`, `127.0.0.1:37815`, `127.0.0.1:37845`, `127.0.0.1:37889`, `127.0.0.1:38057`, `127.0.0.1:38091`, `127.0.0.1:38163`, `127.0.0.1:38211`, `127.0.0.1:38301`, `127.0.0.1:38351`, `127.0.0.1:38391`, `127.0.0.1:38497`, `127.0.0.1:38527`, `127.0.0.1:38727`, `127.0.0.1:38777`, `127.0.0.1:38843`, `127.0.0.1:39249`, `127.0.0.1:39255`, `127.0.0.1:39277`, `127.0.0.1:39457`, `127.0.0.1:39693`, `127.0.0.1:39699`, `127.0.0.1:39755`, `127.0.0.1:39789`, `127.0.0.1:39873`, `127.0.0.1:39875`, `127.0.0.1:39979`, `127.0.0.1:40073`, `127.0.0.1:40115`, `127.0.0.1:40165`, `127.0.0.1:40189`, `127.0.0.1:40431`, `127.0.0.1:40713`, `127.0.0.1:40771`, `127.0.0.1:40773`, `127.0.0.1:41017`, `127.0.0.1:41227`, `127.0.0.1:41281`, `127.0.0.1:41313`, `127.0.0.1:41325`, `127.0.0.1:41631`, `127.0.0.1:41651`, `127.0.0.1:41669`, `127.0.0.1:41687`, `127.0.0.1:41695`, `127.0.0.1:41995`, `127.0.0.1:42013`, `127.0.0.1:42091`, `127.0.0.1:42239`, `127.0.0.1:42273`, `127.0.0.1:42413`, `127.0.0.1:42463`, `127.0.0.1:42493`, `127.0.0.1:42549`, `127.0.0.1:42563`, `127.0.0.1:42627`, `127.0.0.1:42703`, `127.0.0.1:42897`, `127.0.0.1:42943`, `127.0.0.1:43065`, `127.0.0.1:43227`, `127.0.0.1:43265`, `127.0.0.1:43317`, `127.0.0.1:43341`, `127.0.0.1:43363`, `127.0.0.1:43431`, `127.0.0.1:43461`, `127.0.0.1:43479`, `127.0.0.1:43973`, `127.0.0.1:44077`, `127.0.0.1:44185`, `127.0.0.1:44205`, `127.0.0.1:44427`, `127.0.0.1:44451`, `127.0.0.1:44485`, `127.0.0.1:44597`, `127.0.0.1:44683`, `127.0.0.1:44729`, `127.0.0.1:44861`, `127.0.0.1:44885`, `127.0.0.1:44999`, `127.0.0.1:45031`, `127.0.0.1:45237`, `127.0.0.1:45299`, `127.0.0.1:45359`, `127.0.0.1:45365`, `127.0.0.1:45605`, `127.0.0.1:45677`, `127.0.0.1:45685`, `127.0.0.1:45867`, `127.0.0.1:45923`, `127.0.0.1:45957`, `127.0.0.1:46049`, `127.0.0.1:46217`, `127.0.0.1:46385`, `127.0.0.1:46399`, `127.0.0.1:46667` | AGENT MACHINERY | Agent or agent workstation tooling |
| `codex-proxy` | `127.0.0.1:18765` | AGENT MACHINERY | Agent or agent workstation tooling |
| `cupsd` | `0.0.0.0:631`, `[::]:631` | OTHER | Printing |
| `docker-proxy` | `0.0.0.0:2244`, `0.0.0.0:2245`, `0.0.0.0:2247`, `0.0.0.0:2271`, `127.0.0.1:2243`, `127.0.0.1:3325`, `127.0.0.1:3326`, `[::]:2244`, `[::]:2245`, `[::]:2247`, `[::]:2271` | AGENT MACHINERY | Published Docker port, see container bindings below |
| `docker-proxy` | `0.0.0.0:15434`, `[::]:15434` | DATA | Published Docker port, see container bindings below |
| `docker-proxy` | `0.0.0.0:4566`, `0.0.0.0:55432`, `0.0.0.0:55491`, `0.0.0.0:55492`, `0.0.0.0:55493`, `127.0.0.1:15433`, `127.0.0.1:33468`, `127.0.0.1:34790`, `127.0.0.1:35054`, `127.0.0.1:35055`, `127.0.0.1:35056`, `127.0.0.1:35244`, `127.0.0.1:41137`, `127.0.0.1:55439`, `127.0.0.1:55443`, `127.0.0.1:55488`, `127.0.0.1:55571`, `127.0.0.1:55605`, `127.0.0.1:55921`, `127.0.0.1:56379`, `[::]:4566`, `[::]:55432`, `[::]:55491`, `[::]:55492`, `[::]:55493` | OTHER | Published Docker port, see container bindings below |
| `docker-proxy` | `0.0.0.0:16686`, `0.0.0.0:4318`, `0.0.0.0:6573`, `0.0.0.0:6574`, `0.0.0.0:6575`, `127.0.0.1:18080`, `[::]:16686`, `[::]:4318`, `[::]:6573`, `[::]:6574`, `[::]:6575` | SERVICE | Published Docker port, see container bindings below |
| `hermes` | `127.0.0.1:33947`, `127.0.0.1:38477`, `127.0.0.1:39549`, `127.0.0.1:41961`, `127.0.0.1:42425`, `127.0.0.1:42881`, `127.0.0.1:44781`, `127.0.0.1:45991`, `127.0.0.1:56395`, `127.0.0.1:59611` | AGENT MACHINERY | Agent or agent workstation tooling |
| `nginx` | `0.0.0.0:80`, `135.181.114.209:443`, `[2a01:4f9:4b:1adc::2]:443`, `[::]:80` | SERVICE | Personal Finance and phone remote relay frontend |
| `opencode` | `0.0.0.0:4096` | AGENT MACHINERY | Agent or agent workstation tooling |
| `opencode.exe` | `127.0.0.1:49374` | AGENT MACHINERY | Agent or agent workstation tooling |
| `pf-admin` | `127.0.0.1:8765` | SERVICE | Personal Finance app |
| `prometheus-node` | `127.0.0.1:9100` | SERVICE | Host telemetry |
| `python3` | `127.0.0.1:18871` | OTHER | PocketShell consent test |
| `python3` | `172.17.0.1:18780` | SERVICE | DeepSWE inference relay |
| `ssh` | `127.0.0.1:15842`, `127.0.0.1:15847`, `127.0.0.1:34469`, `127.0.0.1:38065`, `127.0.0.1:39379`, `127.0.0.1:39523`, `127.0.0.1:42217`, `127.0.0.1:42477`, `127.0.0.1:43057`, `127.0.0.1:46443`, `127.0.0.1:50125`, `127.0.0.1:52293`, `127.0.0.1:53515`, `127.0.0.1:55606`, `127.0.0.1:56503`, `127.0.0.1:59213` | OTHER | Cron-associated SSH forward; destination not verified |
| `ssh` | `127.0.0.1:16001`, `127.0.0.1:18000`, `[::1]:18000` | SERVICE | Coolify access/health tunnel (IPv6 :18000 is a cron-associated SSH bind) |
| `sshd` | `0.0.0.0:22`, `127.0.0.1:18791`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `switch-console` | `127.0.0.1:38473` | OTHER | Switch/remote desktop tooling |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |
| `tailscaled` | `100.77.106.98%tailscale0:50392`, `[fd7a:115c:a1e0::f634:6a63]%tailscale0:42897` | OTHER | Mesh networking |
| `ttyd` | `127.0.0.1:7681` | AGENT MACHINERY | Agent or agent workstation tooling |
| `victoria-metric` | `127.0.0.1:8428` | SERVICE | Experiment TSDB |
| `websockify` | `127.0.0.1:6080`, `127.0.0.1:6180` | OTHER | Switch/remote desktop tooling |
| `x11vnc` | `127.0.0.1:5900`, `127.0.0.1:6181`, `[::1]:5900`, `[::1]:6181` | OTHER | Switch/remote desktop tooling |

### Docker containers

| Container | Image | State | Published ports | Class | Stack or purpose |
| --- | --- | --- | --- | --- | --- |
| `track5-dapier-scratch` | `postgres:16.15` | Up 12 hours | `127.0.0.1:55605->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `obs-drills-d09db0a2b1-target-pg-1` | `postgres:16-alpine` | Up 2 weeks (healthy) | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-drill-alerter-1` | `python:3.12-slim` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-smtp-proxy-1` | `python:3.12-slim` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-canary-1` | `python:3.12-slim` | Up 2 weeks (healthy) | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-restart-target-1` | `python:3.12-slim` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-target-http-1` | `python:3.12-slim` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-external-deadman-1` | `python:3.12-slim` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-vector-1` | `timberio/vector:0.60.0-debian` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-mailpit-1` | `axllent/mailpit:v1.21` | Up 2 weeks (healthy) | `127.0.0.1:35244->8025/tcp` | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-victoria-metrics-1` | `victoriametrics/victoria-metrics:v1.115.0` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `obs-drills-d09db0a2b1-victoria-logs-1` | `victoriametrics/victoria-logs:v1.15.0-victorialogs` | Up 2 weeks | — | OTHER | Observability/DR drill fixture |
| `relay-archive-restore-test` | `postgres:16` | Up 2 weeks | `0.0.0.0:15434->5432/tcp, [::]:15434->5432/tcp` | DATA | Relay archive restore database |
| `dtc-speed-neon-pg` | `postgres:16.15` | Up 2 weeks | `127.0.0.1:55488->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `aisl-dataops-64ee20a0-pg-tests` | `postgres:16.15` | Up 2 weeks | `127.0.0.1:35056->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `wa-cbf4c034-pg` | `postgres:16` | Up 2 weeks | `127.0.0.1:35055->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `aisl-intake-6da94c45-pg` | `postgres:16.15-alpine` | Up 2 weeks | `127.0.0.1:35054->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `fa3a-redis` | `redis:7-alpine` | Up 2 weeks | `127.0.0.1:56379->6379/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `dtc-pg-5e92fca7` | `cf78e76683b9` | Up 2 weeks | `127.0.0.1:41137->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `pg-921b7eb3` | `postgres:16` | Up 2 weeks | `127.0.0.1:55921->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `relay-240-pgci` | `postgres:16` | Up 5 weeks | `0.0.0.0:55493->5432/tcp, [::]:55493->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `relay-240-pg` | `postgres:16` | Up 5 weeks | `0.0.0.0:55492->5432/tcp, [::]:55492->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `relay-sendtp-pg` | `postgres:16` | Up 5 weeks | `0.0.0.0:55491->5432/tcp, [::]:55491->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `relay-triage-pg-20261119` | `postgres:16` | Up 5 weeks | `127.0.0.1:15433->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `pocketshell-test-agents-2245` | `c0fa620f8288` | Up 5 weeks (healthy) | `0.0.0.0:2245->22/tcp, [::]:2245->22/tcp` | AGENT MACHINERY | Agent or agent-client test/runtime |
| `pocketshell-test-agents-2244` | `195968e6410f` | Up 5 weeks (healthy) | `0.0.0.0:2244->22/tcp, [::]:2244->22/tcp` | AGENT MACHINERY | Agent or agent-client test/runtime |
| `relay-131k-test-pg` | `postgres:16` | Up 6 weeks | `127.0.0.1:55439->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `pocketshell-test-agents-2247` | `aa49ad272a40` | Up 6 weeks (healthy) | `0.0.0.0:2247->22/tcp, [::]:2247->22/tcp` | AGENT MACHINERY | Agent or agent-client test/runtime |
| `relay-cf-pg` | `postgres:16` | Up 7 weeks | `127.0.0.1:34790->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `pocketshell-j23-3101-b59135d5` | `pocketshell-5b87d4e3:agents` | Up 2 months (healthy) | `127.0.0.1:2243->22/tcp` | AGENT MACHINERY | Agent or agent-client test/runtime |
| `relay-pgwd2-test-pg2` | `cf78e76683b9` | Up 2 months | `127.0.0.1:55443->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `psecdbg-gw` | `psecdbg-gw2` | Up 2 months | `127.0.0.1:33468->8080/tcp` | OTHER | PocketShell debug fixture |
| `psecdbg-home` | `20c8cab3f229` | Up 2 months | — | OTHER | PocketShell debug fixture |
| `vectorai` | `actian/vectorai:latest` | Up 2 months | `0.0.0.0:6573-6575->6573-6575/tcp, [::]:6573-6575->6573-6575/tcp` | SERVICE | Actian VectorAI database, consumers unverified |
| `antigravity-desktop-aplexer-review` | `45f436868345` | Up 2 months | `127.0.0.1:3326->22/tcp` | AGENT MACHINERY | Agent or agent-client test/runtime |
| `antigravity-desktop-review` | `3c20ed13b91c` | Up 2 months | `127.0.0.1:3325->22/tcp` | AGENT MACHINERY | Agent or agent-client test/runtime |
| `order-tracker-app-1` | `order-tracker:local` | Up 3 months (healthy) | `127.0.0.1:18080->8000/tcp` | SERVICE | Order Tracker app |
| `jaeger` | `jaegertracing/all-in-one:1.57` | Up 3 months | `0.0.0.0:4318->4318/tcp, [::]:4318->4318/tcp, 0.0.0.0:16686->16686/tcp, [::]:16686->16686/tcp` | SERVICE | Trace collector and UI |
| `dtc-rehearsal-pg` | `cf78e76683b9` | Up 3 months | `0.0.0.0:55432->5432/tcp, [::]:55432->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `issue-81-template-catalog-localstack-1` | `localstack/localstack:4.4.0` | Up 3 months (healthy) | `0.0.0.0:4566->4566/tcp, [::]:4566->4566/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `aisl-1571-pg` | `postgres:16` | Up 3 months | `127.0.0.1:55571->5432/tcp` | OTHER | Application test, rehearsal or scratch fixture |
| `zcode-browser` | `zcode-browser:latest` | Up 8 weeks (healthy) | — | AGENT MACHINERY | Agent or agent-client test/runtime |
| `pocketshell-u6-agents` | `pocketshell-u6:agents` | Up 3 months | `0.0.0.0:2271->22/tcp, [::]:2271->22/tcp` | AGENT MACHINERY | Agent or agent-client test/runtime |
| `switch-onboarding` | `switch-onboarding:0.21.0` | Up 8 weeks (healthy) | — | OTHER | Switch onboarding test console |

### Local services and scheduled jobs

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | `agent-branches-coordinator.service`, `agent-branches-sidecar.service`, `opencode-web.service`, `ready-slim.service`, `tmuxctl.service`, `zai-codex-proxy.service` | AGENT MACHINERY | Active / running |
| Running systemd units | `storagebox-build-sshfs.service`, `storagebox-sshfs.service` | DATA | Active / running |
| Running systemd units | `containerd.service`, `docker.service`, `tailscaled.service`, `ttyd.service` | OTHER | Active / running |
| Running systemd units | `agent-hub2-host.service`, `bot-master.service`, `coolify-api-tunnel.service`, `coolify-realtime-health-tunnel.service`, `nginx.service`, `pf.service`, `pocketshell-gateway.service`, `prometheus-node-exporter.service`, `resi-proxy@cn.service`, `resi-proxy@de.service`, `resi-proxy@jp.service`, `resi-proxy@us.service`, `victoriametrics.service` | SERVICE | Active / running |
| systemd timer | `agent-container-cleanup.timer`, `agent-container-cleanup.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `agent-hub-oncall-poller.timer`, `agent-hub-oncall-poller.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `agent-hub-quota-monitor.timer`, `agent-hub-quota-monitor.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `agent-hub-quota-publish.timer`, `agent-hub-quota-publish.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `agent-hub2-host-update.timer`, `agent-hub2-host-update.service` | SERVICE | Next run scheduled |
| systemd timer | `agent-orphan-sweeper.timer`, `agent-orphan-sweeper.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `agentic-jobs-monthly.timer`, `agentic-jobs-monthly.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `aisl-q-peer-reviews-t1292u.timer`, `aisl-q-peer-reviews-t1292u.service` | OTHER | No next time shown |
| systemd timer | `aplexer-watch.timer`, `aplexer-watch.service` | AGENT MACHINERY | No next time shown |
| systemd timer | `astra-speed-da007371.timer`, `astra-speed-da007371.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `astra-speed-dispatch-07bef2bf.timer`, `astra-speed-dispatch-07bef2bf.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `certbot.timer`, `certbot.service` | OTHER | Next run scheduled |
| systemd timer | `checkout-sync.timer`, `checkout-sync.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `coolify-rolling-web.timer`, `coolify-rolling-web.service` | CI | Next run scheduled |
| systemd timer | `crash-triage.timer`, `crash-triage.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `desktop-orchestrator-watchdog.timer`, `desktop-orchestrator-watchdog.service` | AGENT MACHINERY | No next time shown |
| systemd timer | `dtc-fast-health.timer`, `dtc-fast-health.service` | OTHER | Next run scheduled |
| systemd timer | `dtc-october-rds.timer`, `dtc-october-rds.service` | DATA | Next run scheduled |
| systemd timer | `dtc-website-content-sync.timer`, `dtc-website-content-sync.service` | SERVICE | Next run scheduled |
| systemd timer | `dtc-website-mail-canary-watch.timer`, `dtc-website-mail-canary-watch.service` | OTHER | Next run scheduled |
| systemd timer | `dtc-website-promote.timer`, `dtc-website-promote.service` | CI | Next run scheduled |
| systemd timer | `fleet-disk.timer`, `fleet-disk.service` | OTHER | Next run scheduled |
| systemd timer | `gh-actions-monitor.timer`, `gh-actions-monitor.service` | CI | Next run scheduled |
| systemd timer | `gha-runner-cleanup.timer`, `gha-runner-cleanup.service` | CI | Next run scheduled |
| systemd timer | `github-actions-runner-policy.timer`, `github-actions-runner-policy.service` | CI | Next run scheduled |
| systemd timer | `hub-data-alert.timer`, `hub-data-alert.service` | OTHER | Next run scheduled |
| systemd timer | `hub-data-hygiene.timer`, `hub-data-hygiene.service` | OTHER | Next run scheduled |
| systemd timer | `hub-disk-alert.timer`, `hub-disk-alert.service` | OTHER | Next run scheduled |
| systemd timer | `hub-disk-hygiene.timer`, `hub-disk-hygiene.service` | OTHER | No next time shown |
| systemd timer | `hub-intake-recovery-alerts.timer`, `hub-intake-recovery-alerts.service` | OTHER | No next time shown |
| systemd timer | `hub-model-picker-monitor.timer`, `hub-model-picker-monitor.service` | OTHER | Next run scheduled |
| systemd timer | `hub-start-canary-full.timer`, `hub-start-canary-full.service` | OTHER | Next run scheduled |
| systemd timer | `hub-start-canary.timer`, `hub-start-canary.service` | OTHER | No next time shown |
| systemd timer | `oncall-health.timer`, `oncall-health.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `ops-watchdog.timer`, `ops-watchdog.service` | OTHER | Next run scheduled |
| systemd timer | `pf-backup.timer`, `pf-backup.service` | DATA | Next run scheduled |
| systemd timer | `principal-ping.timer`, `principal-ping.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `prometheus-node-exporter-apt.timer`, `prometheus-node-exporter-apt.service` | SERVICE | Next run scheduled |
| systemd timer | `prometheus-node-exporter-ipmitool-sensor.timer`, `prometheus-node-exporter-ipmitool-sensor.service` | SERVICE | No next time shown |
| systemd timer | `prometheus-node-exporter-mellanox-hca-temp.timer`, `prometheus-node-exporter-mellanox-hca-temp.service` | SERVICE | No next time shown |
| systemd timer | `prometheus-node-exporter-nvme.timer`, `prometheus-node-exporter-nvme.service` | SERVICE | Next run scheduled |
| systemd timer | `prometheus-node-exporter-smartmon.timer`, `prometheus-node-exporter-smartmon.service` | SERVICE | No next time shown |
| systemd timer | `resi-proxy-watchdog@cn.timer`, `resi-proxy-watchdog@cn.service` | SERVICE | Next run scheduled |
| systemd timer | `resi-proxy-watchdog@de.timer`, `resi-proxy-watchdog@de.service` | SERVICE | Next run scheduled |
| systemd timer | `resi-proxy-watchdog@jp.timer`, `resi-proxy-watchdog@jp.service` | SERVICE | Next run scheduled |
| systemd timer | `resi-proxy-watchdog@us.timer`, `resi-proxy-watchdog@us.service` | SERVICE | Next run scheduled |
| systemd timer | `rmthz-disk-gc-daily.timer`, `rmthz-disk-gc-daily.service` | AGENT MACHINERY | Next run scheduled |
| systemd timer | `rmthz-intake-cache-wake-20261106.timer`, `rmthz-intake-cache-wake-20261106.service` | AGENT MACHINERY | No next time shown |
| systemd timer | `rmthz-intake-proof-persistent-20261110.timer`, `rmthz-intake-proof-persistent-20261110.service` | AGENT MACHINERY | No next time shown |
| systemd timer | `slack-mod-app-backup.timer`, `slack-mod-app-backup.service` | DATA | Next run scheduled |
| systemd timer | `slack-mod-app-ban-batch.timer`, `slack-mod-app-ban-batch.service` | SERVICE | Next run scheduled |
| systemd timer | `slack-mod-app-dataops-sync.timer`, `slack-mod-app-dataops-sync.service` | SERVICE | Next run scheduled |
| systemd timer | `slack-mod-app-monitor.timer`, `slack-mod-app-monitor.service` | OTHER | Next run scheduled |
| systemd timer | `slack-mod-app-rollout.timer`, `slack-mod-app-rollout.service` | CI | Next run scheduled |
| systemd timer | `slack-moderation-deadman.timer`, `slack-moderation-deadman.service` | OTHER | Next run scheduled |
| systemd timer | `slack-moderation.timer`, `slack-moderation.service` | SERVICE | Next run scheduled |
| systemd timer | `small-exit37-retention.timer`, `small-exit37-retention.service` | OTHER | Next run scheduled |
| systemd timer | `storagebox-watchdog.timer`, `storagebox-watchdog.service` | DATA | Next run scheduled |
| Other local units | `agent-bus-win35-adapter.service`, `agent-hub-fleet-host.service`, `agent-hub-fleet-host.timer`, `agent-hub-quota-server.service`, `agent-hub-quota-server.timer`, `agent-hub-repos-refresh.service`, `agent-hub-repos-refresh.timer`, `agent-hub-session-host.service`, `claude-cred-sync.service`, `claude-cred-sync.timer`, `headless-root.service`, `openclaw-gateway.service`, `refill-loop.service`, `rmthz-disk-gc.service`, `supervision-watcher-1.timer`, `supervision-watcher-2.timer`, `supervision-watcher@.service`, `supervision.service`, `tbm-e2e-wake-24638f4e-codex-12h.service`, `tbm-e2e-wake-24638f4e-codex-12h.timer`, `tbm-e2e-wake-24638f4e-codex-24h.service`, `tbm-e2e-wake-24638f4e-codex-24h.timer`, `tbm-e2e-wake-24638f4e-codex-expiry.service`, `tbm-e2e-wake-24638f4e-codex-expiry.timer`, `tbm-e2e-wake-24638f4e-codex-preexpiry.service`, `tbm-e2e-wake-24638f4e-codex-preexpiry.timer`, `tbm-e2e-wake-24638f4e-review-full-check.service`, `tbm-e2e-wake-24638f4e-review-full-check.timer`, `tbm-e2e-wake-24638f4e-zai-check.service`, `tbm-e2e-wake-24638f4e-zai-check.timer`, `tbm-e2e-wake-24638f4e-zai-expiry.service`, `tbm-e2e-wake-24638f4e-zai-expiry.timer`, `tbm-e2e-wake-24638f4e-zai-preexpiry.service`, `tbm-e2e-wake-24638f4e-zai-preexpiry.timer`, `tbm-r4-codex-checkpoint.service`, `tbm-r4-codex-checkpoint.timer`, `tbm-r4-codex-expiry.service`, `tbm-r4-codex-expiry.timer`, `tbm-r4-codex-window.service`, `tbm-r4-codex-window.timer`, `win35-role-authority.service` | AGENT MACHINERY | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `cmp-release-poller-failure.service`, `cmp-release-poller.service`, `cmp-release-poller.timer`, `coolify-rolling-web-failure.service`, `dtc-website-promote-failure.service` | CI | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `dtc-website-mail-canary-watch-failure.service`, `experiment-metrics.service`, `slack-moderation-alert.service`, `xrdp-sesman.service`, `xrdp.service` | OTHER | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `dapier-worker.service`, `dtc-website-content-sync-failure.service`, `resi-proxy-watchdog@.service`, `resi-proxy-watchdog@.timer`, `resi-proxy@.service` | SERVICE | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Cron file | `hub2-backup-pull:4` `hub2-backup-pull.sh` | DATA | 35 5 * * * |
| Cron file | `fleet-disk:1` `fleet-disk-maintenance` | OTHER | 37 4 * * * |
| Cron file | `weekly-fast-pg-raise:21` `dr-fast-pg-raise, weekly-fast-pg-raise.sh` | OTHER | 30 5 * * 0 |
| Cron file | `pg-backbone-backup:6` `pg-backbone-backup` | DATA | * * * * * |
| Cron file | `pg-backbone-backup:7` `pg-backbone-backup` | DATA | */5 * * * * |
| Cron file | `pg-backbone-backup:8` `pg-backbone-backup` | DATA | */5 * * * * |
| Cron file | `pg-backbone-backup:9` `pg-backbone-backup` | DATA | 30 6 * * * |
| Cron file | `pg-backbone-backup:10` `pg-backbone-backup` | DATA | * * * * * |
| Cron file | `dr-raise-metrics-mirror:9` `dr-fast-pg-raise, mirror-dr-raise-metrics.sh` | OTHER | 17 * * * * |
| Cron file | `storagebox-backup-sync:20` `storagebox-backup-sync.sh` | DATA | 30 4 * * * |
| Cron file | `certbot:17` | OTHER | Packaged certificate renewal fallback, systemd timer present |
| Cron file | `hub2-backup-staleness:3` `hub2-db-backup-staleness.sh` | OTHER | */15 * * * * |
| Cron file | `ops-daily-digest:6` `ops-daily-digest.sh` | OTHER | 0 8 * * * |
| Cron file | `weekly-contabo-report:5` `weekly-contabo-report` | OTHER | 0 9 * * 1 |
| Cron file | `umami-monthly-archive:15` `umami-monthly-archive.sh` | DATA | 0 5 1 * * |
| Cron file | `contabo-recovery-monitor:5` `contabo-recovery-monitor` | OTHER | */2 * * * * |
| Cron file | `contabo-recovery-monitor:6` `contabo-recovery-monitor` | OTHER | */15 * * * * |
| Cron file | `contabo-recovery-monitor:7` `contabo-recovery-monitor` | OTHER | 23 * * * * |
| Cron file | `contabo-recovery-monitor:8` `contabo-recovery-monitor` | OTHER | 42 7 * * * |
| Cron file | `contabo-recovery-monitor:9` `contabo-recovery-monitor` | OTHER | 15 3 * * 2 |
| Cron file | `dr-raise-stale-check:9` `dr-raise-stale-check.sh` | OTHER | 0 9 * * * |
| Cron file | `alexey:10` `rds-export, notify_run.sh, contabo_dump_to_sqlite.py, website` | DATA | 0 20 * * * |
| Cron file | `alexey:13` `esc_zcodex` | AGENT MACHINERY | 0 3 * * * |
| Cron file | `alexey:19` `dmarc-monthly-check.sh` | OTHER | 0 9 1 * * |
| Cron file | `alexey:24` `contabo-deadman.sh` | OTHER | * * * * * |
| Cron file | `alexey:25` `hetzner-disk-check.sh` | AGENT MACHINERY | */5 * * * * |
| Cron file | `alexey:27` `storagebox-staleness-check.sh` | OTHER | 0 6,18 * * * |
| Cron file | `alexey:28` `manual-sessions-1031.sh` | AGENT MACHINERY | */10 * * * * |
| Cron file | `alexey:29` `alexey` | OTHER | */15 * * * * |
| Cron file | `alexey:34` `gha-runner-monitor.sh` | CI | */5 * * * * |
| Cron file | `alexey:38` `freelancer-upwork-daily` | OTHER | 0 10 * * * |
| Cron file | `alexey:42` `weekly.sh` | OTHER | 30 8 * * 1 |
| Cron file | `alexey:46` `monthly.sh` | OTHER | 15 9 1 * * |
| Cron file | `alexey:48` `apex-origin-tls-check.sh` | OTHER | 15 6,18 * * * |
| Cron file | `alexey:53` `daily.sh` | OTHER | 20 1 * * * |
| Cron file | `alexey:55` `monthly.sh` | OTHER | 30 9 1 * * |
| Cron file | `alexey:57` `dmarc-alignment-alert.sh` | OTHER | 15 9 * * 1 |
| Cron file | `alexey:59` `aisl-email-pipeline-alert.sh` | OTHER | */5 * * * * |
| Cron file | `alexey:61` `wake-neon.sh` | OTHER | */30 * * * * |
| Cron file | `alexey:63` `contabo-503-digest.sh` | OTHER | 5 8 * * * |
| Cron file | `alexey:65` `tick.sh` | OTHER | */15 * * * * |
| Cron file | `alexey:67` `indexnow_mlwiki.sh` | OTHER | 17 * * * * |


## contabo-b

**vmd210005 · 169.58.124.141.** Relay, AISHL, DataQnA and other applications, production data services, and DTC website staging/standby. **Coolify:** Registered as contabo-vps16-2.

The active website here is staging and there is a separate PostgreSQL standby/copy. Traefik also serves the production Hub edge and forwards to `http://agent-hub-vm.dtcdev.click:80`. The database map comes from the live Coolify resource names. Some compose standalone entries use only image IDs. `exit-wake@aisl.socket`, `exit-wake@search.socket`, `faq-http.socket` and `faq-model.socket` were listening. The latter is a Unix socket. The Traefik ports and database/exporter binds below distinguish wildcard, loopback and WireGuard addresses.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `docker-proxy` | `0.0.0.0:443`, `0.0.0.0:80`, `10.100.0.2:18082`, `10.100.0.2:5432`, `10.100.0.2:5433`, `10.100.0.2:8082`, `10.100.0.2:9101`, `10.100.0.2:9187`, `10.100.0.2:9188`, `127.0.0.1:8082`, `127.0.0.1:9101`, `[::]:443`, `[::]:80` | SERVICE | Published Docker port, see container bindings below |
| `node_exporter` | `*:9100` | SERVICE | Application or infrastructure listener |
| `python` | `10.0.1.1%br-d4066aebb4b0:19741` | SERVICE | Application or infrastructure listener |
| `redirector-http` | `10.0.1.1%br-d4066aebb4b0:19191` | SERVICE | Application or infrastructure listener |
| `sshd` | `0.0.0.0:22`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `systemd` | `10.0.1.1%br-d4066aebb4b0:19193` | SERVICE | Socket activation or WireGuard-facing service relay |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |

### Docker containers

| Container | Image | State | Published ports | Class | Stack or purpose |
| --- | --- | --- | --- | --- | --- |
| `website-edge-monitoring-relay-traefik-metrics-relay-1` | `83cc137be609` | Up About a minute | `10.100.0.2:18082->8080/tcp` | SERVICE | Fleet telemetry |
| `t4-route-web` | `t4-receiver:guard3` | Up 55 minutes | — | OTHER | Canary or rehearsal component |
| `coolify-sentinel` | `coollabsio/sentinel:1.1.10` | Up 3 hours (healthy) | — | SERVICE | — |
| `t4-route-web-guard2` | `t4-receiver:guard2` | Exited (137) 55 minutes ago | — | OTHER | Canary or rehearsal component |
| `t4-route-relay` | `003a97808e78` | Up 6 hours | — | OTHER | Canary or rehearsal component |
| `t4-route-db` | `postgres:16.15` | Up 6 hours | — | OTHER | Canary or rehearsal component |
| `w3mxfr6wzjnpg3hqaw3y0obq-20261229T172730` | `ghcr.io/ai-shipping-labs/website:deploy-52568388487-1-d6d0819d3aa5c757db97ae890681e0efb9160b89` | Up 14 hours (healthy) | — | SERVICE | aishl-production-rolling-web |
| `worker-mekt9kz74fvbixla6olinuma` | `ghcr.io/ai-shipping-labs/website:deploy-52568388487-1-d6d0819d3aa5c757db97ae890681e0efb9160b89` | Up 14 hours (healthy) | — | SERVICE | aisl-staging |
| `dev-web-mekt9kz74fvbixla6olinuma` | `ghcr.io/ai-shipping-labs/website:deploy-52568388487-1-d6d0819d3aa5c757db97ae890681e0efb9160b89` | Up 14 hours (healthy) | — | SERVICE | aisl-staging |
| `web-mekt9kz74fvbixla6olinuma` | `ghcr.io/ai-shipping-labs/website:deploy-52568388487-1-d6d0819d3aa5c757db97ae890681e0efb9160b89` | Up 14 hours (healthy) | — | SERVICE | aisl-staging |
| `t4-edge-7db74a06` | `postgres:16.15` | Exited (0) 16 hours ago | — | OTHER | Canary or rehearsal component |
| `qnadb-thz7fmbgwujsy2whvsv7i0an` | `postgres:16.15-alpine` | Up 18 hours (healthy) | — | SERVICE | qna-canary |
| `qnaedge-thz7fmbgwujsy2whvsv7i0an` | `003a97808e78` | Up 18 hours (healthy) | — | SERVICE | qna-canary |
| `qnaadmin-thz7fmbgwujsy2whvsv7i0an` | `f0be41a876a6` | Up 18 hours (healthy) | — | SERVICE | qna-canary |
| `qnapublic-thz7fmbgwujsy2whvsv7i0an` | `f0be41a876a6` | Up 18 hours (healthy) | — | SERVICE | qna-canary |
| `pgbouncer-backbone-j0xnuotbatfzdugkprzp2cxj` | `488422e38cff` | Up 19 hours (healthy) | — | SERVICE | pgbouncer-backbone |
| `q79qtqylw3m34fvmyjjt7lpr` | `postgres:16.15` | Up 19 hours (healthy) | — | SERVICE | pg-backbone |
| `worker-wodajblzizrjunwme3ossav3-20261229T100610` | `ghcr.io/datatalksclub/website:20261229-100450-7975a35` | Up 21 hours | — | SERVICE | website-staging |
| `web-wodajblzizrjunwme3ossav3-20261229T100610` | `ghcr.io/datatalksclub/website:20261229-100450-7975a35` | Up 21 hours | — | SERVICE | website-staging |
| `dtc-classifieds-review` | `58c3ebcd025e` | Up 3 days | — | SERVICE | — |
| `provider-events-worker-2-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `recipient-imports-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `scheduler-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `cmp-callbacks-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `inbound-deliveries-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `client-callbacks-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `provider-events-worker-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `tracking-worker-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `campaign-worker-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `web-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `worker-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `relay-pgbouncer-dev-t9uudl5ik40webxrzamrm8qy` | `ghcr.io/datatalksclub/relay:20261221-121948-57107d7` | Up 8 days (healthy) | — | SERVICE | relay-dev |
| `hrnxnzjrogoulxzotrymwjx4-20261220T182003` | `ghcr.io/datatalksclub/slack-mod-app:30a9ea73850c665658ae2767a304295bbc398977` | Up 9 days (healthy) | — | SERVICE | slack-mod-app |
| `oascx5kjeimc0ivpttag9z3q-20261218T064321` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 8 days (healthy) | — | SERVICE | relay-production-rolling-web |
| `scheduler-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 8 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-6-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `provider-events-worker-2-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `worker-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-10-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `aisl-ses-ingress-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-11-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `campaign-worker-2-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Exited (0) 8 days ago | — | SERVICE | relay-staging |
| `transactional-worker-5-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-9-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `client-callbacks-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `recipient-imports-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `web-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `campaign-worker-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-8-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-7-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `inbound-deliveries-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `provider-events-worker-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `campaign-worker-7-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Exited (0) 8 days ago | — | SERVICE | relay-staging |
| `campaign-worker-3-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Exited (0) 8 days ago | — | SERVICE | relay-staging |
| `ses-ingress-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `cmp-callbacks-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `provider-events-worker-3-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `inbound-ingress-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `sandbox-ses-ingress-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `tracking-worker-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-4-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `transactional-worker-2-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `campaign-worker-8-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Exited (0) 8 days ago | — | SERVICE | relay-staging |
| `campaign-worker-5-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Exited (0) 8 days ago | — | SERVICE | relay-staging |
| `transactional-worker-3-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `campaign-worker-4-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Exited (0) 8 days ago | — | SERVICE | relay-staging |
| `campaign-worker-6-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Exited (0) 8 days ago | — | SERVICE | relay-staging |
| `relay-pgbouncer-prod-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days (healthy) | — | SERVICE | relay-staging |
| `postgres-connections-monitor-fjnzwomg8n42lztloo34just` | `ghcr.io/datatalksclub/relay:20261218-063330-ad251c9` | Up 12 days | — | SERVICE | relay-staging |
| `rgxooxussdgurcmrnlfj5uq6-20261212T195021` | `d78801b8b3d7` | Up 13 days | — | SERVICE | slop-scorer |
| `website-pgbouncer-dev-i1hqnjp226yezghj85zwaatl` | `488422e38cff` | Up 13 days | — | SERVICE | website-pgbouncer-dev |
| `opsworkbox-recurrence-1` | `a6ec0c32eecc` | Up 13 days | — | SERVICE | opsworkbox / recurrence |
| `opsworkbox-web-1` | `a6ec0c32eecc` | Up 13 days | — | SERVICE | opsworkbox / web |
| `xtdimyxhoatrfze4vkwe6abb-20261209T214130` | `57aafd2a766b` | Up 13 days | — | SERVICE | lms-dev |
| `wlabhruegjede1dyorwy7r1z` | `f2f98726820d` | Up 13 days | — | SERVICE | lms-dev-db |
| `pg-website` | `postgres:16.15` | Up 13 days | — | SERVICE | — |
| `obs-cadvisor` | `ghcr.io/google/cadvisor:0.55.1` | Up 2 weeks (healthy) | `10.100.0.2:9101->8080/tcp, 127.0.0.1:9101->8080/tcp` | SERVICE | Fleet telemetry |
| `coolify-proxy` | `traefik:v3.7` | Up 3 weeks (healthy) | `0.0.0.0:80->80/tcp, [::]:80->80/tcp, 0.0.0.0:443->443/tcp, [::]:443->443/tcp, 0.0.0.0:443->443/udp, [::]:443->443/udp, 10.100.0.2:8082->8082/tcp, 127.0.0.1:8082->8082/tcp` | SERVICE | coolify-proxy / traefik |
| `vector-contabo-b` | `timberio/vector:0.60.0-debian` | Up 7 weeks | — | SERVICE | Fleet telemetry |
| `ac9b-worker-58e9e81d-v2` | `7c2557a85f5a` | Exited (137) 2 months ago | — | OTHER | Canary or rehearsal component |
| `ac9b-receiver-58e9e81d-v3` | `7c2557a85f5a` | Exited (137) 2 months ago | — | OTHER | Canary or rehearsal component |
| `ac9b-receiver-58e9e81d-v2` | `7c2557a85f5a` | Exited (137) 2 months ago | — | OTHER | Canary or rehearsal component |
| `ac9b-worker-58e9e81d` | `7c2557a85f5a` | Exited (137) 2 months ago | — | OTHER | Canary or rehearsal component |
| `ac9b-receiver-58e9e81d` | `7c2557a85f5a` | Exited (137) 2 months ago | — | OTHER | Canary or rehearsal component |
| `pg-relay-wg-bridge` | `alpine/socat:1.8.0.1` | Up 2 months | `10.100.0.2:5433->5433/tcp` | SERVICE | — |
| `lgtm-pgexp-postgres-exporter-relay-1` | `prometheuscommunity/postgres-exporter:v0.15.0` | Up 2 months | `10.100.0.2:9187->9187/tcp` | SERVICE | Fleet telemetry |
| `mqimefrti7ratmaliirnikov` | `9e2cf6287f25` | Up 2 months (healthy) | — | SERVICE | pg-relay |
| `ekm57uezdngrrscn0aqzidr8` | `9e2cf6287f25` | Up 2 months (healthy) | — | SERVICE | pg-shared |
| `lgtm-exporters-cadvisor-1` | `gcr.io/cadvisor/cadvisor:v0.49.1` | Exited (0) 7 weeks ago | — | SERVICE | Fleet telemetry |
| `pg-shared-wg-bridge` | `alpine/socat:1.8.0.1` | Up 2 months | `10.100.0.2:5432->5432/tcp` | SERVICE | pg-shared-wg-bridge / pg-shared-wg-bridge |
| `lgtm-exporters-node-exporter-1` | `prom/node-exporter:v1.8.2` | Up 2 months | — | SERVICE | Fleet telemetry |
| `lgtm-pgexp-postgres-exporter-shared-1` | `prometheuscommunity/postgres-exporter:v0.15.0` | Up 2 months | `10.100.0.2:9188->9187/tcp` | SERVICE | Fleet telemetry |

### Local services and scheduled jobs

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | `containerd.service`, `docker.service`, `host-canary.service` | OTHER | Active / running |
| Running systemd units | `exit-wake@aisl.service`, `faq-http.service`, `faq-model.service` | SERVICE | Active / running |
| systemd timer | `runner-idle-restart.timer`, `runner-idle-restart.service` | CI | Next run scheduled |
| Other local units | `ghcr-ipv4-egress.service` | CI | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `edge-docker-user-restore.service` | OTHER | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `exit-origin@.service`, `exit-wake-boot.service`, `exit-wake@.service`, `exit-wake@.socket`, `faq-http.socket`, `faq-ingress.service`, `faq-model.socket`, `pg-shared-wg-bridge.service` | SERVICE | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Cron file | `fleet-disk:1` `fleet-disk-maintenance` | OTHER | 37 4 * * * |
| Cron file | `coolify-proxy-networks.bak-20261103T060930-2818178:7` `coolify-proxy-networks.sh` | SERVICE | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `limit-dtc-dev:1` `limit-dtc-dev` | OTHER | * * * * * |
| Cron file | `relay-pg-dns-watchdog:7` `relay-pg-dns-watchdog.sh` | SERVICE | * * * * * |
| Cron file | `coolify-cp-backup:15` `coolify-cp-backup.sh` | DATA | 30 3 * * * |
| Cron file | `biz-metrics:7` `run.sh` | OTHER | 30 1 * * * |
| Cron file | `coolify-healthcheck:18` `coolify-healthcheck.sh` | OTHER | */5 * * * * |
| Cron file | `coolify-proxy-networks.bak-20261025T143216-720720:7` `coolify-proxy-networks.sh` | SERVICE | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `coolify-proxy-networks:7` `coolify-proxy-networks.sh` | SERVICE | */5 * * * * |
| Cron file | `coolify-pg-dump:15` `coolify-pg-dump.sh` | DATA | 30 2 * * * |
| Cron file | `staticroute:3` `staticroute` | OTHER | @reboot |
| Cron file | `coolify-image-retention:5` `coolify-image-retention.sh` | OTHER | 17 5 * * * |
| Cron file | `ops-daily-digest:6` `ops-daily-digest.sh` | OTHER | 0 8 * * * |
| Cron file | `coolify-wal-shipper:12` `coolify-wal-shipper.sh` | DATA | * * * * * |
| Cron file | `coolify-backup-metrics:6` `coolify-backup-metrics.sh` | OTHER | */5 * * * * |
| Cron file | `coolify-proxy-network-keep:8` `ensure-coolify-proxy-networks.sh` | SERVICE | */2 * * * * |
| Cron file | `pg-backbone-backup:5` `pg-backbone-backup` | DATA | 25 2 * * * |
| Cron file | `pg-backbone-backup:6` `pg-backbone-backup` | DATA | 0 3 * * 0 |
| Cron file | `pg-backbone-backup:7` `pg-backbone-backup` | DATA | * * * * * |
| Cron file | `pg-backbone-backup:8` `pg-backbone-backup` | DATA | 17 * * * * |
| Cron file | `pg-backbone-backup:9` `pg-backbone-backup` | DATA | * * * * * |
| Cron file | `coolify-pg-basebackup:4` `coolify-pg-basebackup.sh` | DATA | 0 3 * * 0 |
| Cron file | `coolify-healthcheck.bak-fable-20261110T161718Z:18` `coolify-healthcheck.sh` | OTHER | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |


## contabo-c

**161.97.85.10.** DTC production website, PostgreSQL and Redis, website edge canary and course/Q&A integrations. **Coolify:** Registered as contabo-c.

Production website web, worker, database and Redis run here. The two WireGuard web relays, PostgreSQL relay and worker-state socket support the website. The earlier `dtc-website-c` web/worker containers and PgBouncer are retained stopped entries.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `containerd` | `127.0.0.1:40899` | OTHER | Container runtime |
| `docker-proxy` | `0.0.0.0:443`, `0.0.0.0:80`, `0.0.0.0:8080`, `10.100.0.4:8082`, `127.0.0.1:5546`, `127.0.0.1:9100`, `127.0.0.1:9101`, `[::]:443`, `[::]:80`, `[::]:8080` | SERVICE | Published Docker port, see container bindings below |
| `sshd` | `0.0.0.0:22`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `systemd` | `10.100.0.4:18981` | SERVICE | Socket activation or WireGuard-facing service relay |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |
| `systemd-socket-` | `10.100.0.4%wg0:18001`, `10.100.0.4%wg0:18002`, `10.100.0.4%wg0:5546` | SERVICE | Socket activation or WireGuard-facing service relay |

### Docker containers

| Container | Image | State | Published ports | Class | Stack or purpose |
| --- | --- | --- | --- | --- | --- |
| `website-edge-monitoring-traefik-metrics-1` | `83cc137be609` | Up 4 minutes | `10.100.0.4:8082->8080/tcp` | SERVICE | Fleet telemetry |
| `coolify-sentinel` | `coollabsio/sentinel:1.1.10` | Up 51 minutes (healthy) | — | SERVICE | — |
| `website-edge-canary-ingress-1` | `83cc137be609` | Up 11 hours | — | OTHER | Canary or rehearsal component |
| `website-edge-canary-origin-1` | `83cc137be609` | Up 11 hours | — | OTHER | Canary or rehearsal component |
| `website-edge-canary-waf-1` | `b30b113eb1a3` | Up 11 hours (healthy) | — | OTHER | Canary or rehearsal component |
| `website-edge-canary-cache-1` | `83cc137be609` | Up 11 hours | — | OTHER | Canary or rehearsal component |
| `website-edge-canary-import-waf-1` | `b30b113eb1a3` | Up 11 hours (healthy) | — | OTHER | Canary or rehearsal component |
| `coolify-proxy` | `traefik:v3.7` | Up 15 hours (healthy) | `0.0.0.0:80->80/tcp, [::]:80->80/tcp, 0.0.0.0:443->443/tcp, [::]:443->443/tcp, 0.0.0.0:8080->8080/tcp, [::]:8080->8080/tcp, 0.0.0.0:443->443/udp, [::]:443->443/udp` | SERVICE | coolify-proxy / traefik |
| `d18vjytnnuq6xyzi71ulnnhk-20261229T103837` | `ghcr.io/datatalksclub/website:20261229-100450-7975a35` | Up 21 hours | — | SERVICE | website-production-rolling-web-b |
| `worker-k7iwuoavkuajhiyhrvpgovr2` | `ghcr.io/datatalksclub/website:20261229-100450-7975a35` | Up 21 hours | — | SERVICE | website-production-worker |
| `nax9srpks6z7w1jgpebiuwuo-20261229T103718` | `ghcr.io/datatalksclub/website:20261229-100450-7975a35` | Up 21 hours | — | SERVICE | website-production-rolling-web |
| `dtc-course-mcp-course-mcp-1` | `dtc-course-mcp:8bb7538ae` | Up 10 days (healthy) | — | SERVICE | dtc-course-mcp / course-mcp |
| `vector-contabo-c` | `timberio/vector:0.60.0-debian` | Up 13 days | — | SERVICE | Fleet telemetry |
| `obs-cadvisor` | `ghcr.io/google/cadvisor:0.55.1` | Up 13 days (healthy) | `127.0.0.1:9101->8080/tcp` | SERVICE | Fleet telemetry |
| `contabo-c-node-exporter` | `prom/node-exporter:v1.8.2` | Up 13 days | `127.0.0.1:9100->9100/tcp` | SERVICE | Fleet telemetry |
| `dtc-qna-relay` | `38ab5ba1bb82` | Up 13 days | — | SERVICE | dtc-qna-relay / relay |
| `dtc-website-c-web2-1` | `ghcr.io/datatalksclub/website:20261216-185035-34a43a3` | Exited (0) 13 days ago | — | SERVICE | dtc-website-c / web2 |
| `dtc-website-c-worker-1` | `ghcr.io/datatalksclub/website:20261216-185035-34a43a3` | Exited (0) 13 days ago | — | SERVICE | dtc-website-c / worker |
| `dtc-website-c-web1-1` | `ghcr.io/datatalksclub/website:20261216-185035-34a43a3` | Exited (0) 13 days ago | — | SERVICE | dtc-website-c / web1 |
| `dtc-website-c-website-redis-1` | `redis:7.4-alpine` | Up 13 days | — | SERVICE | dtc-website-c / website-redis |
| `dtc-website-c-website-pgbouncer-prod-1` | `edoburu/pgbouncer:v1.26.1-p0` | Exited (0) 13 days ago | — | SERVICE | dtc-website-c / website-pgbouncer-prod |
| `pg-website` | `postgres:16.15` | Up 13 days | `127.0.0.1:5546->5432/tcp` | SERVICE | — |

### Local services and scheduled jobs

The installed executable `/etc/cron.hourly/free` writes to the kernel drop-caches control. **OTHER · host maintenance.**

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | `containerd.service`, `docker.service` | OTHER | Active / running |
| Running systemd units | `dtc-web1-wg.service`, `dtc-web2-wg.service`, `pg-website-wg.service` | SERVICE | Active / running |
| Other local units | `dtc-web1-wg.socket`, `dtc-web2-wg.socket`, `dtc-worker-state.socket`, `dtc-worker-state@.service`, `pg-website-wg.socket` | SERVICE | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Cron file | `coolify-healthcheck:18` `coolify-healthcheck.sh` | OTHER | */5 * * * * |
| Cron file | `dtc-website-backup:6` `dtc-website-backup` | DATA | 30 2 * * * |
| Cron file | `dtc-website-backup:7` `dtc-website-backup` | DATA | 0 3 * * 0 |
| Cron file | `dtc-website-backup:8` `dtc-website-backup` | DATA | * * * * * |
| Cron file | `staticroute:3` `staticroute` | OTHER | @reboot |
| Cron file | `fleet-disk:1` `fleet-disk-maintenance` | OTHER | 37 4 * * * |
| Cron file | `dtc-website-dead-work-alert:5` `dtc-website-dead-work-alert` | OTHER | 5 * * * * |
| Cron file | `website-slack-monitor:2` `website-slack-monitor` | OTHER | */15 * * * * |


## contabo-ci

**169.58.119.163.** 43 runners, observability relays and a legacy Coolify ingress. **Coolify:** Absent.

The CI runner units and their local registrations agree with GitHub. HAProxy listens on the legacy Coolify ports under `legacy-ip.service`. The packaged `haproxy.service` is disabled; the live control-plane containers are on contabo-ci-2. The compatibility observability sockets and Hetzner exporter SSH tunnel are service dependencies alongside the runners.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `ci-node-exporte` | `10.100.0.1:9100`, `127.0.0.1:9100` | SERVICE | Application or infrastructure listener |
| `haproxy` | `0.0.0.0:443`, `0.0.0.0:6001`, `0.0.0.0:6002`, `0.0.0.0:80`, `0.0.0.0:8000` | SERVICE | Application or infrastructure listener |
| `ssh` | `127.0.0.1:9102` | SERVICE | Application or infrastructure listener |
| `sshd` | `0.0.0.0:22`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |
| `systemd-socket-` | `10.100.0.1:19100`, `10.100.0.1:8428`, `10.100.0.1:8429`, `10.100.0.1:9102`, `10.100.0.1:9428`, `127.0.0.1:8428`, `127.0.0.1:8429`, `127.0.0.1:8880`, `127.0.0.1:8881`, `127.0.0.1:9093`, `127.0.0.1:9428` | SERVICE | Socket activation or WireGuard-facing service relay |

### Docker containers

Docker returned no containers, including stopped containers.

### Local services and scheduled jobs

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | 43 runner services, one per local runner listed below | CI | Active / running |
| Running systemd units | `ci-node-exporter.service`, `containerd.service`, `docker.service`, `host-canary.service`, `legacy-ip.service` | OTHER | Active / running |
| Running systemd units | `obs-hetzner-node-tunnel.service`, `obsproxy-a-alert-8880.service`, `obsproxy-a-alert-8881.service`, `obsproxy-a-alert-9093.service`, `obsproxy-a-exporters-19100.service`, `obsproxy-a-exporters-9102.service`, `obsproxy-a-ingress-8428.service`, `obsproxy-a-ingress-8429.service`, `obsproxy-a-ingress-9428.service` | SERVICE | Active / running |
| Other local units | `ci-runner@.service`, `ghcr-ipv4-egress.service` | CI | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `control-wg-routing.service`, `edge-docker-user-restore.service` | OTHER | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `obsproxy-a-alert-8880.socket`, `obsproxy-a-alert-8881.socket`, `obsproxy-a-alert-9093.socket`, `obsproxy-a-exporters-19100.socket`, `obsproxy-a-exporters-9102.socket`, `obsproxy-a-exporters-9115.service`, `obsproxy-a-exporters-9115.socket`, `obsproxy-a-ingress-8428.socket`, `obsproxy-a-ingress-8429.socket`, `obsproxy-a-ingress-9428.socket`, `pg-website-wg.service`, `pg-website-wg.socket` | SERVICE | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Cron file | `fleet-disk:1` `fleet-disk-maintenance` | OTHER | 37 4 * * * |
| Cron file | `coolify-cp-backup:15` `coolify-cp-backup.sh` | DATA | 30 3 * * * |
| Cron file | `cmp-workers.bak-20261212-zai-cmp-shutdown:2` `cmp-check-workers` | OTHER | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `ci-maint:1` `ci-maint` | CI | 21 4 * * * |
| Cron file | `staticroute:3` `staticroute` | OTHER | @reboot |
| Cron file | `dr-raise-stale-check.disabled-68147e6c:6` `dr-raise-stale-check.sh` | OTHER | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `contabo-recovery-monitor-watch:5` `contabo-recovery-monitor` | OTHER | */5 * * * * |
| Cron file | `coolify-proxy-networks.bak-20261103T060721-1736983:7` `coolify-proxy-networks.sh` | SERVICE | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `ops-daily-digest:6` `ops-daily-digest.sh` | OTHER | 0 8 * * * |
| Cron file | `dr-raise-stale-check.pre-alerts-from.20261029-83a46dc5:6` `dr-raise-stale-check.sh` | OTHER | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `dr-raise-stale-check.pre-alerts-from-t1363u:6` `dr-raise-stale-check.sh` | OTHER | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `dr-raise-stale-check.pre-alerts-from:6` `dr-raise-stale-check.sh` | OTHER | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `coolify-proxy-networks.bak-20261025T143211-1820036:7` `coolify-proxy-networks.sh` | SERVICE | Filename ignored by Debian/Ubuntu cron when present in /etc/cron.d |
| Cron file | `weekly-contabo-report-deadman:5` `weekly-contabo-report` | OTHER | 0 13 * * * |


## contabo-ci-2

**77.216.178.4.** Live Coolify control plane, private Traefik and its database/cache. **Coolify:** Registered as local server.

The control-plane HTTP and realtime ports are private WireGuard or loopback binds. PostgreSQL and Redis remain Docker-network dependencies. A runner cleanup unit definition remains on disk without a corresponding local runner registration.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `docker-proxy` | `10.100.0.5:443`, `10.100.0.5:6001`, `10.100.0.5:6002`, `10.100.0.5:80`, `10.100.0.5:8000`, `10.100.0.5:8082`, `10.100.0.5:9101`, `127.0.0.1:8000`, `127.0.0.1:8082`, `127.0.0.1:9101` | SERVICE | Published Docker port, see container bindings below |
| `sshd` | `0.0.0.0:22`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |

### Docker containers

| Container | Image | State | Published ports | Class | Stack or purpose |
| --- | --- | --- | --- | --- | --- |
| `vector-contabo-ci-2` | `timberio/vector:0.60.0-debian` | Up 34 minutes | — | SERVICE | Fleet telemetry |
| `coolify-sentinel` | `coollabsio/sentinel:1.1.10` | Up 13 hours (healthy) | — | SERVICE | — |
| `coolify` | `coollabsio/coolify:4.4.7` | Up 13 hours | `10.100.0.5:6001-6002->6001-6002/tcp, 10.100.0.5:8000->8080/tcp, 127.0.0.1:8000->8080/tcp` | SERVICE | source / coolify |
| `obs-cadvisor` | `ghcr.io/google/cadvisor:0.55.1` | Up 13 hours (healthy) | `10.100.0.5:9101->8080/tcp, 127.0.0.1:9101->8080/tcp` | SERVICE | Fleet telemetry |
| `coolify-proxy` | `traefik:v3.7` | Up 13 hours | `10.100.0.5:80->80/tcp, 10.100.0.5:443->443/tcp, 10.100.0.5:8082->8082/tcp, 127.0.0.1:8082->8082/tcp` | SERVICE | coolify-proxy / traefik |
| `coolify-redis` | `redis:7-alpine` | Up 13 hours (healthy) | — | SERVICE | Coolify control-plane state |
| `coolify-db` | `postgres:15-alpine` | Up 13 hours (healthy) | — | SERVICE | Coolify control-plane state |

### Local services and scheduled jobs

The installed executable `/etc/cron.hourly/free` writes to the kernel drop-caches control. **OTHER · host maintenance.**

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | `containerd.service`, `docker.service` | OTHER | Active / running |
| Other local units | `gha-runner-cleanup.service`, `gha-runner-cleanup.timer` | CI | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Cron file | `fleet-disk:1` `fleet-disk-maintenance` | OTHER | 37 4 * * * |
| Cron file | `staticroute:3` `staticroute` | OTHER | @reboot |
| Cron file | `coolify-cp-backup:15` `coolify-cp-backup.sh` | DATA | 30 3 * * * |


## contabo-obs

**62.171.137.73.** Observability, Umami analytics and 19 GitHub runners. **Coolify:** Absent.

VictoriaMetrics, VictoriaLogs, alerting, Umami and its token bridge are live. The 19 active GitHub runner units match local registrations. Under the placement rule, those runners belong on contabo-ci.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `alertmanager` | `127.0.0.1:9093` | SERVICE | Application or infrastructure listener |
| `blackbox_export` | `127.0.0.1:9116` | SERVICE | Application or infrastructure listener |
| `caddy` | `*:443`, `*:80`, `10.100.0.3:13001`, `127.0.0.1:14181`, `127.0.0.1:2019` | SERVICE | Application or infrastructure listener |
| `docker-proxy` | `127.0.0.1:13000` | SERVICE | Published Docker port, see container bindings below |
| `oauth2-proxy` | `127.0.0.1:14180` | SERVICE | Application or infrastructure listener |
| `python3` | `127.0.0.1:14182` | SERVICE | Application or infrastructure listener |
| `sshd` | `0.0.0.0:22`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `systemd` | `10.100.0.3:8880`, `10.100.0.3:8881` | SERVICE | Socket activation or WireGuard-facing service relay |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |
| `systemd-socket-` | `10.100.0.3:9093`, `127.0.0.1:8428`, `127.0.0.1:8429`, `127.0.0.1:9102`, `127.0.0.1:9428` | SERVICE | Socket activation or WireGuard-facing service relay |
| `victoria-logs-p` | `10.100.0.3:9428` | SERVICE | Application or infrastructure listener |
| `victoria-metric` | `10.100.0.3:8428`, `10.100.0.3:8429` | SERVICE | Application or infrastructure listener |
| `vmalert-prod` | `127.0.0.1:8880`, `127.0.0.1:8881` | SERVICE | Application or infrastructure listener |

### Docker containers

| Container | Image | State | Published ports | Class | Stack or purpose |
| --- | --- | --- | --- | --- | --- |
| `obs-vmalert-vl` | `victoriametrics/vmalert:v1.115.0` | Up 34 minutes | — | SERVICE | coolify-obs-victoria / vmalert-vl |
| `obs-vmalert-vm` | `victoriametrics/vmalert:v1.115.0` | Up 3 hours | — | SERVICE | coolify-obs-victoria / vmalert-vm |
| `victoria-metrics-latency` | `victoriametrics/victoria-metrics:v1.115.0` | Up 3 hours | — | DATA | Metrics, logs or analytics storage |
| `victoria-metrics` | `victoriametrics/victoria-metrics:v1.115.0` | Up 3 hours | — | DATA | Metrics, logs or analytics storage |
| `umami-dashboard-oauth2-proxy-1` | `quay.io/oauth2-proxy/oauth2-proxy:v7.15.6` | Up 14 hours | — | SERVICE | umami-dashboard / oauth2-proxy |
| `obs-blackbox` | `prom/blackbox-exporter:v0.27.0` | Up 14 hours | — | SERVICE | obs-blackbox / blackbox |
| `umami-umami-1` | `ghcr.io/umami-software/umami:3.0.3` | Up 14 hours | `127.0.0.1:13000->3000/tcp` | SERVICE | umami / umami |
| `umami-postgresql-1` | `postgres:16-alpine` | Up 14 hours | — | DATA | Metrics, logs or analytics storage |
| `umami-proxy-1` | `caddy:2-alpine` | Up 14 hours | — | SERVICE | umami / proxy |
| `obs-alertmanager` | `prom/alertmanager:v0.28.0` | Up 14 hours | — | SERVICE | coolify-obs-victoria / alertmanager |
| `victoria-logs` | `victoriametrics/victoria-logs:v1.15.0-victorialogs` | Up 14 hours | — | DATA | Metrics, logs or analytics storage |

### Local services and scheduled jobs

The installed executable `/etc/cron.hourly/free` writes to the kernel drop-caches control. **OTHER · host maintenance.**

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | 19 runner services, one per local runner listed below | CI | Active / running |
| Running systemd units | `containerd.service`, `docker.service` | OTHER | Active / running |
| Running systemd units | `obsproxy-obs-alert-9093.service`, `obsproxy-obs-exporters-9102.service`, `obsproxy-obs-ingress-8428.service`, `obsproxy-obs-ingress-8429.service`, `obsproxy-obs-ingress-9428.service`, `opsworkbox-umami-token.service` | SERVICE | Active / running |
| systemd timer | `gha-runner-cleanup.timer`, `gha-runner-cleanup.service` | CI | Next run scheduled |
| systemd timer | `runner-idle-restart.timer`, `runner-idle-restart.service` | CI | Next run scheduled |
| Other local units | `ci-hooks-rollout.service`, `ci-hooks-rollout.timer` | CI | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Other local units | `obsproxy-obs-alert-8880.service`, `obsproxy-obs-alert-8880.socket`, `obsproxy-obs-alert-8881.service`, `obsproxy-obs-alert-8881.socket`, `obsproxy-obs-alert-9093.socket`, `obsproxy-obs-exporters-9102.socket`, `obsproxy-obs-exporters-9115.service`, `obsproxy-obs-exporters-9115.socket`, `obsproxy-obs-ingress-8428.socket`, `obsproxy-obs-ingress-8429.socket`, `obsproxy-obs-ingress-9428.socket` | SERVICE | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |
| Cron file | `fleet-disk:1` `fleet-disk-maintenance` | OTHER | 37 4 * * * |
| Cron file | `staticroute:3` `staticroute` | OTHER | @reboot |
| Cron file | `umami-archive:1` `umami-archive` | DATA | 23 2 * * * |


## pgx1

**thinkstationpgx-8225.** PGX model serving and stopped training runs. **Coolify:** Absent.

vLLM uses host networking. NVIDIA DGX dashboard/admin, telemetry and vendor support units are host management. The two exited training runs are retained.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `VLLM::EngineCor` | `127.0.0.1:33347`, `127.0.0.1:33835`, `127.0.0.1:34707`, `127.0.0.1:35413`, `127.0.0.1:37241`, `127.0.0.1:44661` | SERVICE | Model inference API or engine IPC |
| `cupsd` | `127.0.0.1:631`, `[::1]:631` | OTHER | Printing |
| `dashboard-servi` | `127.0.0.1:11000` | OTHER | NVIDIA DGX host dashboard |
| `python3` | `100.94.38.85:18781` | SERVICE | Model-side relay or service, see host notes |
| `sshd` | `0.0.0.0:22`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |
| `tailscaled` | `100.94.38.85%tailscale0:64759`, `[fd7a:115c:a1e0::e034:2656]%tailscale0:58299` | OTHER | Mesh networking |
| `vllm` | `0.0.0.0:8003` | SERVICE | Model inference API or engine IPC |

### Docker containers

| Container | Image | State | Published ports | Class | Stack or purpose |
| --- | --- | --- | --- | --- | --- |
| `arm11_lightedit_train` | `deslop-train:latest` | Exited (0) 44 hours ago | — | OTHER | Model training or research |
| `arm9_lightedit_train` | `deslop-train:latest` | Exited (0) 2 days ago | — | OTHER | Model training or research |
| `pgx-glimmer15` | `vllm/vllm-openai:nightly-aarch64` | Up 3 days | — | SERVICE | Model inference or inference test stack |

### Local services and scheduled jobs

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | `containerd.service`, `cups-browsed.service`, `cups.service`, `dgx-dashboard-admin.service`, `dgx-dashboard.service`, `docker.service`, `nvidia-dgx-telemetry.service`, `nvidia-persistenced.service`, `switcheroo-control.service`, `tailscaled.service` | OTHER | Active / running |
| systemd timer | `anacron.timer`, `anacron.service` | OTHER | Next run scheduled |
| Other local units | `restart-resolved.service` | OTHER | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |


## pgx2

**thinkstationpgx-8ab0.** PGX model serving, research and model training containers. **Coolify:** Absent.

vLLM and local model services use host networking. NVIDIA DGX dashboard/admin, telemetry and vendor support units are host management. The training, inference and transcription history below includes exited containers.

### Listening TCP sockets

| Process | Bind address and port | Class | Function |
| --- | --- | --- | --- |
| `VLLM::EngineCor` | `127.0.0.1:34853`, `127.0.0.1:36823`, `127.0.0.1:40051`, `127.0.0.1:41125`, `127.0.0.1:42279`, `127.0.0.1:46223` | SERVICE | Model inference API or engine IPC |
| `cupsd` | `127.0.0.1:631`, `[::1]:631` | OTHER | Printing |
| `dashboard-servi` | `127.0.0.1:11000` | OTHER | NVIDIA DGX host dashboard |
| `python` | `127.0.0.1:8010` | SERVICE | Model-side relay or service, see host notes |
| `sshd` | `0.0.0.0:22`, `[::]:22` | OTHER | SSH administration or forwarded session |
| `systemd-resolve` | `127.0.0.53%lo:53`, `127.0.0.54:53` | OTHER | Host DNS stub |
| `tailscaled` | `100.105.25.108%tailscale0:44502`, `[fd7a:115c:a1e0::2d34:196d]%tailscale0:41123` | OTHER | Mesh networking |
| `vllm` | `0.0.0.0:8006` | SERVICE | Model inference API or engine IPC |

### Docker containers

| Container | Image | State | Published ports | Class | Stack or purpose |
| --- | --- | --- | --- | --- | --- |
| `beautiful_ritchie` | `nvcr.io/nvidia/pytorch:25.11-py3` | Up 5 hours | — | OTHER | Model training or research |
| `pgx-glm53-flash` | `03a956544e9f` | Exited (0) 4 days ago | — | SERVICE | Model inference or inference test stack |
| `pgx-glm53-flash-ctx32k-2026-12-14` | `03a956544e9f` | Exited (0) 5 days ago | — | SERVICE | Model inference or inference test stack |
| `unslop-srv` | `deslop-fixable` | Up 26 hours | — | SERVICE | Model inference or inference test stack |
| `deslop-vllm-fixable` | `eugr/spark-vllm-b12x:nightly-20261015` | Up 4 days | — | SERVICE | Model inference or inference test stack |
| `deslop-vllm-dpo-r1` | `eugr/spark-vllm-b12x:nightly-20261015` | Exited (0) 4 days ago | — | SERVICE | Model inference or inference test stack |
| `deslop-vllm-r4` | `eugr/spark-vllm-b12x:nightly-20261015` | Exited (0) 3 days ago | — | SERVICE | Model inference or inference test stack |
| `deslop-merge-r4` | `deslop-train` | Exited (0) 2 weeks ago | — | OTHER | Model training or research |
| `deslop-sft-r4` | `deslop-train` | Exited (0) 2 weeks ago | — | OTHER | Model training or research |
| `deslop-vllm-base` | `eugr/spark-vllm-b12x:nightly-20261015` | Exited (0) 2 weeks ago | — | SERVICE | Model inference or inference test stack |
| `deslop-sft-r3` | `deslop-train` | Exited (137) 2 weeks ago | — | OTHER | Model training or research |
| `deslop-vllm-r2` | `eugr/spark-vllm-b12x:nightly-20261015` | Exited (0) 4 days ago | — | SERVICE | Model inference or inference test stack |
| `deslop-merge-r2` | `deslop-train` | Exited (0) 2 weeks ago | — | OTHER | Model training or research |
| `deslop-sft-r2` | `deslop-train` | Exited (0) 2 weeks ago | — | OTHER | Model training or research |
| `deslop-vllm-r1` | `eugr/spark-vllm-b12x:nightly-20261015` | Exited (0) 2 weeks ago | — | SERVICE | Model inference or inference test stack |
| `deslop-merge-r1` | `deslop-train` | Exited (0) 2 weeks ago | — | OTHER | Model training or research |
| `deslop-sft-r1` | `deslop-train` | Exited (0) 2 weeks ago | — | OTHER | Model training or research |
| `cohere-transcribe` | `vllm/vllm-openai:cohere-asr-v2` | Exited (0) 2 weeks ago | — | SERVICE | Model inference or inference test stack |
| `nemotron-transcribe` | `nvcr.io/nim/nvidia/nemotron-transcribe:1.0.0` | Exited (0) 2 weeks ago | — | SERVICE | Model inference or inference test stack |
| `pgx-glm53-flash-2026-12-10` | `03a956544e9f` | Exited (0) 2 weeks ago | — | SERVICE | Model inference or inference test stack |
| `pgx-glm53-flash-before-io-uring` | `03a956544e9f` | Exited (1) 2 weeks ago | — | SERVICE | Model inference or inference test stack |

### Local services and scheduled jobs

| Evidence | Item | Class | State / schedule |
| --- | --- | --- | --- |
| Running systemd units | `containerd.service`, `cups-browsed.service`, `cups.service`, `dgx-dashboard-admin.service`, `dgx-dashboard.service`, `docker.service`, `nvidia-dgx-telemetry.service`, `nvidia-persistenced.service`, `switcheroo-control.service`, `tailscaled.service` | OTHER | Active / running |
| systemd timer | `anacron.timer`, `anacron.service` | OTHER | Next run scheduled |
| Other local units | `restart-resolved.service` | OTHER | Installed definitions. Some are socket-activated, oneshot, disabled or failed. |


## desktop

**DESKTOP-FP4OP26.** Windows workstation, active agent clients and two GitHub runners. **Coolify:** Absent.

Windows has no Linux systemd/cron interface in this SSH environment. The TCP sample uses netstat joined to PowerShell Get-Process. Listener names such as node and python identify binaries only. Endpoint ownership and task coverage are limited by the non-admin SSH context.

| Evidence | Item | Class | Details |
| --- | --- | --- | --- |
| TCP listener | `AppleMobileDeviceService` | OTHER | `127.0.0.1:27015` |
| TCP listener | `LMS` | OTHER | `0.0.0.0:16992`, `0.0.0.0:623`, `[::]:16992`, `[::]:623` |
| TCP listener | `System` | OTHER | `0.0.0.0:445`, `0.0.0.0:5357`, `[::]:445`, `[::]:5357` |
| TCP listener | `ZCode` | AGENT MACHINERY | `127.0.0.1:47821` |
| TCP listener | `adb` | AGENT MACHINERY | `127.0.0.1:5037` |
| TCP listener | `codex` | AGENT MACHINERY | `127.0.0.1:55505`, `127.0.0.1:57714`, `127.0.0.1:65321` |
| TCP listener | `ios` | OTHER | `127.0.0.1:60105` |
| TCP listener | `jhi_service` | OTHER | `[::1]:49670` |
| TCP listener | `lsass` | OTHER | `0.0.0.0:49664`, `[::]:49664` |
| TCP listener | `node` | SERVICE | `127.0.0.1:19333`, `127.0.0.1:8790` |
| TCP listener | `python` | SERVICE | `0.0.0.0:8638`, `0.0.0.0:8639`, `0.0.0.0:8644`, `0.0.0.0:8731`, `127.0.0.1:49747`, `127.0.0.1:55167`, `127.0.0.1:62411`, `[::]:8638`, `[::]:8639`, `[::]:8644`, `[::]:8731` |
| TCP listener | `services` | OTHER | `0.0.0.0:49711`, `[::]:49711` |
| TCP listener | `sideloadly` | OTHER | `127.0.0.1:28811` |
| TCP listener | `spoolsv` | OTHER | `0.0.0.0:49669`, `[::]:49669` |
| TCP listener | `sshd` | OTHER | `0.0.0.0:22`, `0.0.0.0:2222`, `127.0.0.1:22024`, `[::]:22`, `[::]:2222` |
| TCP listener | `svchost` | OTHER | `0.0.0.0:135`, `0.0.0.0:3389`, `0.0.0.0:49666`, `0.0.0.0:49667`, `0.0.0.0:49668`, `0.0.0.0:5040`, `[::]:135`, `[::]:3389`, `[::]:49666`, `[::]:49667`, `[::]:49668` |
| TCP listener | `tailscaled` | OTHER | `100.103.182.57:34177`, `[fd7a:115c:a1e0::c634:b63d]:53617` |
| TCP listener | `wininit` | OTHER | `0.0.0.0:49665`, `[::]:49665` |
| Process | a | AGENT MACHINERY | Running |
| Process | aplexer | AGENT MACHINERY | Running |
| Process | claude | AGENT MACHINERY | Running |
| Process | codex | AGENT MACHINERY | Running |
| Windows processes | RunnerService / Runner.Listener | CI | Two of each. GitHub identifies both registrations in the runner table. |
| Docker | Docker CLI absent from PATH | OTHER | Docker inventory unavailable. WSL reports it is not installed. |
| Windows services | `sshd`, `cygsshd`, `ssh-agent`, `Tailscale` | OTHER | Service registration names verified through HKLM. Full Service Control Manager/CIM enumeration was denied in the SSH context. |
| Windows services | `actions.runner.alexeygrigorev-bots-management.desktop-bm-windows-1` and `actions.runner.alexeygrigorev-personal-finance.desktop-pf-windows-1` | CI | Registered in HKLM and online in GitHub. |
| Scheduled Tasks | Task Scheduler | OTHER | CIM access denied. schtasks returned visible Microsoft tasks only. Operator task inventory is incomplete. |


## Hetzner items outside agent execution

The table includes live services, test workloads, file/data operations and deployment jobs. Where consumers were inferred from a stack or unit, that is stated. Other host plumbing appears here for completeness. The host inventory above expands the exact container, socket, unit and cron names.

| Workload | Class | What runs and who uses it | Right home |
| --- | --- | --- | --- |
| Local Hub2 host process and lifecycle | SERVICE | `hub2 serve`, `agent-hub2-host.service`, updater and server start canaries. Agent clients and operators. Public Hub requests use contabo-b → Google Cloud, detailed below. | contabo-b · known, Track 3 in flight |
| Hub2 server maintenance and copies | DATA | Hub backup pull and staleness cron, data hygiene/alerts, model picker and intake recovery checks. The backup pull is documented as sourcing the GCP VM. Hub and on-call operators. | contabo-b for data and service-side checks · Track 3; execution-side on-call drain stays on Hetzner |
| Personal Finance | SERVICE | `pf.service` / `pf-admin`, nginx route `pf.dtcdev.click`, PF backup timer. PF users and operator. | contabo-b for API/UI and protected data backup |
| Phone remote bridge | SERVICE | Nginx HTTPS route to SSH listener on loopback 18791. Phone remote clients. | contabo-b for the service edge; coordinate with the existing cloud phone components |
| Telegram Bot Master | SERVICE | `bot-master.service` manages Telegram bot processes. Telegram bot users and bot operators; per-bot traffic was not measured. | contabo-b |
| Order Tracker | SERVICE | `order-tracker-app-1` on loopback 18080. Application operators; current consumers unverified. | contabo-b if retained |
| PocketShell host gateway and consent/debug fixtures | SERVICE | `pocketshell-gateway.service`, PocketShell consent test on 18871 and `psecdbg-*`. PocketShell clients and developers. Dedicated agent SDK/SSH test workers are recorded as agent machinery. | contabo-b for gateway; isolated CI/test host for fixtures |
| Residential proxies | SERVICE | `resi-proxy@{cn,de,jp,us}`, their watchdogs and four loopback forwarders. Residential egress clients; individual consumers unverified. | contabo-b or dedicated egress host if needed |
| DeepSWE inference relay | SERVICE | `deepswe-relay.py` on the Docker bridge. PGX/DeepSWE clients inferred from the process path. | pgx1 or PGX-side private proxy; contabo-b if a shared service endpoint is needed |
| Experiment and infrastructure telemetry | SERVICE | VictoriaMetrics on 8428, node exporter on 9100, Jaeger on 4318/16686, and the experiment metrics unit definition. Experiment users and fleet monitoring; contabo-ci carries the Hetzner exporter tunnel. | contabo-obs for collection, storage and Jaeger; local host exporter may remain as host instrumentation |
| VectorAI | SERVICE | Actian `vectorai` database on wildcard ports 6573–6575. Consumers and production status unverified. | contabo-b if a shared database; dedicated test host if a fixture |
| Observability drill and restore stack | OTHER | All `obs-drills-d09db0a2b1-*` containers, including drill PostgreSQL, SMTP/Mailpit, telemetry and probe targets; `relay-archive-restore-test` on wildcard 15434. Observability and DR operators. | contabo-obs or isolated DR/test host; backup data in the designated store |
| Relay and application test databases and fixtures | OTHER | `relay-240-*`, `relay-sendtp-pg`, `relay-triage-pg-20261119`, `relay-131k-test-pg`, `relay-cf-pg`, `relay-pgwd2-test-pg2`, `track5-dapier-scratch`, `dtc-speed-neon-pg`, `aisl-dataops-64ee20a0-pg-tests`, `wa-cbf4c034-pg`, `aisl-intake-6da94c45-pg`, `fa3a-redis`, `dtc-pg-5e92fca7`, `pg-921b7eb3`, `dtc-rehearsal-pg`, `aisl-1571-pg` and LocalStack. Project developers and test sessions inferred by name. | contabo-ci or isolated application/DR test host |
| Switch onboarding and remote desktop test tools | OTHER | `switch-onboarding`, switch-console, websockify and x11vnc. Switch testing or remote desktop users. | desktop or dedicated test host |
| Coolify remote access and deployment | CI | Coolify API/realtime tunnels, rolling web follower, website promotion and the installed CMP release poller definition. Deploy tooling and control-plane operators. | contabo-ci for deployment and necessary CI API access; contabo-obs for standalone health tunnel |
| Runner administration | CI | GHA monitoring, runner policy timer and installed cleanup/monitor units. No live runner listener or repo-level GitHub registration on Hetzner. Historical local runner account remains. | contabo-ci |
| Website operational workflows | SERVICE | Website content-sync and mail-canary timers; apex origin TLS check, IndexNow, and website SQLite export. DTC website/ML Wiki and operators. | contabo-c for website jobs; contabo-obs for independent monitoring; archive export with backup workflows |
| Slack moderation workflows | SERVICE | Moderation automation/deadman; Slack Mod App rollout, DataOps sync, monitor, ban batch and backup. DTC Slack moderators and ops. | contabo-b for automation, contabo-ci for releases, contabo-obs for independent monitoring |
| Cloud/database backup and maintenance | DATA | StorageBox mirror/mount/watchdog/staleness, weekly pg restore, DR metrics mirror and stale check, pg-backbone backup/metrics cron, Umami monthly archive and October RDS cleanup timer. Data and DR operators. The second SSHFS mount supports Cargo builds. | dedicated data/DR host and StorageBox for copies; contabo-ci for build mount; contabo-obs for independent checks |
| General operational monitors and reporting | OTHER | DTC fast health, Contabo deadman/recovery/503 reports, ops watchdog/digest, fleet disk, weekly Contabo report, AISL email pipeline, DMARC jobs and other user cron entries shown above. Developer and Ops. | contabo-obs or independent monitoring host where off-Contabo failure detection is required; job owners to confirm generic cron scripts |
| Freelancer, AISL and other external integrations | OTHER | Freelancer Upwork daily, Neon wake, generic weekly/monthly/daily/tick jobs, installed AISL peer-review timer and disabled Dapier worker. Job consumers inferred by name where possible; generic scripts and live consumers unverified. | appropriate app host on contabo-b or dedicated test/ops host |
| Host and workstation plumbing | OTHER | SSH, SSH session forwards, Tailscale, Docker/containerd, DNS, printing, cert renewal, desktop/ADB and other OS processes. Host operators and agents. | host-local where needed for agent execution; service-specific certificates/forwarders follow their workload |


## GitHub self-hosted runners

GitHub REST repo-level inventory used the existing `gh` identity. It enumerated all **360 accessible repositories with admin permission** and queried each repo’s paginated Actions runner endpoint. **26 repositories** returned **64 registered runners**, all online and idle at the time checked. Host matches use the repo, runner ID and registered name against the local `.runner` metadata on the Linux runner hosts. The two Windows registrations were corroborated by the corresponding Windows service registry names and the two pairs of runner processes.

- **contabo-ci** · 43 online, 0 offline.
- **contabo-obs** · 19 online, 0 offline. These are live CI workloads outside the designated CI host.
- **desktop** · 2 online, 0 offline. Both use Windows labels.
- **Hetzner** · 0 observed. No local runner configurations in the runner directory, active runner services or runner processes were found. The migration is reported as observed.
- **Other five machines** · no repo-level registrations matched.

The existing token lacks `admin:org` for the six accessible organization membership contexts (AI-Shipping-Labs, arkadij-click, DataTalksClub, open-data-science, PocketShell-io and TU-Berlin). Organization-wide runner pools and repos outside the credential’s admin visibility remain unverified. An authorized org runner reader would be needed to close that gap.

| Repository | Runner | Host | Labels | State | Busy |
| --- | --- | --- | --- | --- | --- |
| `AI-Shipping-Labs/ai-buildcamp-course` | `contabo-aisl-abc` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `AI-Shipping-Labs/banner-generator` | `contabo-aisl-banner` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `AI-Shipping-Labs/content` | `contabo-aisl-content` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `AI-Shipping-Labs/website` | `contabo-aisl-web` | contabo-obs | `self-hosted`, `Linux`, `X64`, `capacity-standby` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-4` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-5` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-6` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-7` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/website` | `contabo-ci-aisl-web-8` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `AI-Shipping-Labs/workshops-content` | `contabo-aisl-wc` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/au-tomator-lambda` | `contabo-automator` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/auth` | `contabo-auth` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/aws-infra` | `contabo-ci-aws-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/aws-infra` | `contabo-ci-aws-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/aws-infra` | `contabo-ci-aws-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/aws-infra` | `contabo-ci-aws-4` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/aws-infra` | `contabo-ci-aws-5` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/aws-infra` | `contabo-ci-aws-6` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/aws-infra` | `contabo-ci-aws-7` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/course-management-platform` | `contabo-ci-cmp-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/course-management-platform` | `contabo-cmp` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/dapier` | `contabo-dapier` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/dataops` | `contabo-ci-dataops-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops` | `contabo-ci-dataops-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops` | `contabo-ci-dataops-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops` | `contabo-ci-dataops-4` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops` | `contabo-dataops` | contabo-obs | `self-hosted`, `Linux`, `X64` | online | No |
| `DataTalksClub/dataops-knowledge` | `contabo-ci-dk-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops-knowledge` | `contabo-ci-dk-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops-knowledge` | `contabo-ci-dk-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops-knowledge` | `contabo-ci-dk-4` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataops-knowledge` | `contabo-ci-dk-5` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/dataqna` | `contabo-dataqna` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/datatalksclub.github.io` | `contabo-dtcsite` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/faq-assistant` | `contabo-faq` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/lms` | `contabo-ci-lms-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/lms` | `contabo-ci-lms-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/lms` | `contabo-ci-lms-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/podwiki` | `contabo-podwiki` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/relay` | `contabo-relay` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/relay` | `contabo-relay-2` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `DataTalksClub/slack-mod-app` | `contabo-ci-sma` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/slack-moderation` | `contabo-ci-smod` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `DataTalksClub/website` | `contabo-web` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `alexeygrigorev/agent-hub` | `contabo-ci-hub-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/agent-hub` | `contabo-ci-hub-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/agent-hub` | `contabo-ci-hub-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/agent-hub` | `contabo-ci-hub-4` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/agent-hub` | `contabo-ci-hub-5` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/agent-hub` | `contabo-hub` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `alexeygrigorev/aisl-click` | `contabo-aislclick` | contabo-obs | `self-hosted`, `Linux`, `X64`, `contabo` | online | No |
| `alexeygrigorev/bots-management` | `contabo-ci-bots-management-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/bots-management` | `contabo-ci-bots-management-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/bots-management` | `contabo-ci-bots-management-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/bots-management` | `desktop-bm-windows-1` | desktop | `self-hosted`, `X64`, `Windows`, `bots-management-windows` | online | No |
| `alexeygrigorev/evals-workshop` | `contabo-ci-evals-workshop-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/evals-workshop` | `contabo-ci-evals-workshop-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/personal-finance` | `contabo-ci-pf-1` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/personal-finance` | `contabo-ci-pf-2` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/personal-finance` | `contabo-ci-pf-3` | contabo-ci | `self-hosted`, `Linux`, `X64`, `contabo`, `contabo-ci` | online | No |
| `alexeygrigorev/personal-finance` | `desktop-pf-windows-1` | desktop | `self-hosted`, `X64`, `Windows`, `personal-finance-windows` | online | No |

## Google Cloud

### Credentials and inventory scope

- **Hetzner.** The `alexey` account has `~/.config/gcloud` configuration, credential databases and an application default credentials file. The existing active SDK configuration is `default`, pointed at `dtcdev-click`. `gcloud projects list` showed exactly one visible project, `dtcdev-click` (`ACTIVE`). That is the credential's visibility boundary.
- **Desktop.** Neither `C:\Users\dev\.config\gcloud` nor the Windows SDK default `%APPDATA%\gcloud` existed for the SSH user. No Cloud SDK was found in that user's PATH or by `where.exe`. No `CLOUDSDK_CONFIG` or `GOOGLE_APPLICATION_CREDENTIALS` override was observed. Other Windows profiles were outside this account's inspection scope.
- **Breadth.** Compute Engine, Cloud Run, Cloud Logging, Cloud Storage, Artifact Registry, regional Cloud Build, IAM and Pub/Sub were queried with existing access. Cloud Asset Inventory and the Cloud Functions, Cloud SQL, Cloud DNS, Cloud Scheduler, Secret Manager and Firestore APIs returned `SERVICE_DISABLED`. Both Cloud Functions generations were attempted and could not be enumerated. The infrastructure-wide resource list remains unavailable without an existing authorized inventory export or access to an enabled inventory API. Project visibility beyond `dtcdev-click` would require existing read access to those projects or their organization inventory.

### Live workloads and consumer evidence

| Resource | Class | Deployment and state | Consumers and observed dependencies |
| --- | --- | --- | --- |
| `agent-hub` | SERVICE | Running `e2-small` VM in `europe-west3-b`, static IPv4 `35.198.99.237`, 25 GiB attached boot disk | **Live public Hub2 origin.** Route 53 points `hub.dtcdev.click` at contabo-b. Its live `hub-prod.yml` Traefik route forwards to `http://agent-hub-vm.dtcdev.click:80`, whose A record points at this VM. The public Hub health check identified service `hub2`, and the VM's origin health returned HTTP 200. SSH with the existing Compute key confirmed Caddy on TCP 80, `agent-hub-hub2-slot-8791.service` on loopback 8791, and the node exporter on loopback 9100. Slot 8792 and the generic Hub2 and DNS updater unit definitions are installed. The VM runs the Hub2 database backup and staleness cron jobs at 04:20 and 04:50 UTC. The local `hub2 serve` process on Hetzner is tracked separately in Track 3. |
| `agent-browser-relay` | SERVICE | Running `e2-micro` VM in `europe-west3-b`, static IPv4 `35.207.133.223`, 10 GiB attached boot disk | **Live shared tools and PocketShell gateway.** Route 53 points both `tools.dtcdev.click` and `gateway.pocketshell.io` here. The tools health endpoint returned `dtc-tools`, protocol 2 and `gate=phone`, with zero desktop devices connected at the sample. The gateway supports the phone-approved remote agent browser path to desktop Chrome and retains the native PocketShell gateway hostname. SSH with the existing Compute key confirmed Caddy on 80/443, `dtc-tools.service` on loopback 19336 and `pocketshell-gateway.service` on loopback 19337. Exim is loopback-only. No application cron entry was observed. |
| `freelancer-proto` | SERVICE | Running `e2-small` VM in `europe-west3-b`, external IPv4 `34.185.143.174`, 30 GiB attached boot disk | **Live prototype and demo platform.** Route 53 points `prototypes.dtcdev.click` here and its landing page returned HTTP 200. SSH confirmed Traefik on 80/443, Nginx landing, Sablier idle-start controller and `p-sms-gate` running. 33 other demo containers were stopped, including voice/receptionist, SMS, support and RAG prototypes. Several had exited within a few hours of the audit. Prototype developers and demo viewers use this host. No sleeping container was activated for the audit. |
| `phone-cloud-gate` | SERVICE | Cloud Run in `europe-west3`, three revisions dated 2026-11-07. Revision `phone-cloud-gate-00003-cgw` receives 100% of configured traffic. | **Live phone-approved GCP credential broker.** The installed `gcloud_gate.py` client obtains an access token from the paired Google Cloud Gate before calling the SDK. The service uses the dedicated gate bucket and the `phone-gate-broker` / `phone-gate-access` service accounts. Request logs showed **96 requests over the preceding 24 hours** (93 HTTP 200 and 3 HTTP 403) and a successful POST on 2026-12-30. No matching Route 53 record was found for its default `run.app` endpoint. The logs establish traffic, though they do not establish which individual clients made each request. |

**For Developer to relay to head-small-apps.** The GCP `phone-cloud-gate` is a live sibling of the Tracks 1–2 **Phone AWS Gate**. The local clients for GCP and AWS are distributed under the same phone-gate tooling directory. The AWS client integrates with `tools.dtcdev.click` for phone approval flows, and the GCP broker has its own live Cloud Run revision, storage and IAM dependencies. Track the overlap before treating the AWS inventory as complete for phone approval. No gate or route was changed.

### Backing resources

| Resource | Class | Observed use |
| --- | --- | --- |
| `dtcdev-click-phone-cloud-gate-685623962041` | DATA | Gate state bucket, EUROPE-WEST3. Confirmed by the live revision's bucket setting. Two objects, one modified on the audit date. Object contents were not read. |
| `run-sources-dtcdev-click-europe-west3` | DATA | Cloud Run source staging bucket, EUROPE-WEST3, three objects from deployment day. No runtime binding to this bucket appeared in the active service configuration. |
| `cloud-run-source-deploy` | CI | Regional Docker Artifact Registry repository. Two `phone-cloud-gate` image versions listed. The active revision references this repository by digest. Three regional Cloud Build records were visible. |
| VM disks, VPCs and addresses | DATA / OTHER | Three attached boot disks above. Two VPCs, `agent-browser-relay` and `default`. Reserved addresses `agent-browser-relay` and `agent-hub-vm-ip` both in use. The prototypes address is attached to the VM and absent from the reserved-address list. Seven firewall rules support VM ingress and defaults. No Compute forwarding rules or standalone snapshots were returned. |
| `dtc-site-speed-probe-base-20261207` | DATA | One custom Compute image. No running probe VM appeared. Image reuse by off-project jobs was unverified. |
| IAM identities | OTHER | `github-deployer`, `phone-gate-builder`, `phone-gate-broker`, `phone-gate-access` and the default Compute account. The active gate revision directly names the broker and delegated access identity. Build and deployment identities are operational dependencies and were not exercised. |
| Cloud Run Jobs, domain mappings and Pub/Sub | CI / SERVICE | Successful list calls returned no Cloud Run jobs, Cloud Run domain mappings in europe-west3, Pub/Sub topics or Pub/Sub subscriptions. |
| BigQuery and Dataform | DATA / CI | BigQuery returned no visible datasets. Dataform returned no visible repositories in europe-west3. |

### Route 53 cross-check

Checked **156 record sets** across the six zones returned by the existing default and MAIN profiles. The accessible zones were `dtcdev.click` (51), `pocketshell.io` (20), `aisl.click` (8), `arkadij.click` (5), `datatalks.club` (48), and `aishippinglabs.com` (24). The four direct GCP VM A records are identified in the workload table. Five Google Workspace MX entries exist for `datatalks.club`. Google site-verification TXT records were present in four zones and their values were omitted. The scan found no Route 53 target under `run.app`, `googleusercontent.com`, `googlehosted.com`, `appspot.com` or `cloudfunctions.net`. The historical duplicate `dtcdev.click` zone referenced in the sandbox inventory was absent from both account lists and returned `NoSuchHostedZone` under both profiles. Other configured profiles could not list hosted zones.

### Evidence references

- [Machine-management AWS sandbox inventory](aws-sandbox-inventory.md) records the historical Hub edge, the duplicate DNS zone and the Phone AWS Gate inventory.
- The [Agent Hub Node VM runbook](https://github.com/alexeygrigorev/agent-hub/blob/main/docs/NODE-VM-DEPLOY.md) describes the VM runtime. This audit used the current DNS and Traefik route for the live edge.
- The [browser service runbook](https://github.com/alexeygrigorev/agent-browser/blob/main/docs/service.md) documents the shared tools health endpoint and the phone approval dependency.
