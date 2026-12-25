# DTC website timers and their dispatcher

GitHub's own cron fires about twice a day for DataTalksClub/website, so three
Hetzner (RMTHZ) user timers are that repository's schedules:

| Timer | Minutes | Workflow | Install |
| --- | --- | --- | --- |
| `dtc-website-promote.timer` | 07, 37 | `deploy-coolify-prod.yml -f scheduled=true` (30-minute production release) | `install-dtc-website-promote.sh` |
| `dtc-website-content-sync.timer` | 03, 13, ... 53 | `content-sync.yml` | `install-dtc-website-content-sync.sh` |
| `dtc-website-mail-canary-watch.timer` | 11, 26, 41, 56 | `mail-canary-watch.yml -f drill=false` | `install-dtc-website-mail-canary-watch.sh` |

Each service runs [`dtc-website-dispatch.py`](dtc-website-dispatch.py)
(installed to `~/.local/lib/dtc-website-dispatch/`), and each has an
`OnFailure=` unit that emails dev@dtcdev.click when a dispatch fails.

## Why a dispatcher and not `gh` in the unit

The units used to run `%h/.local/bin/gh workflow run ...`. That wrapper looks
`gh` up on PATH, and the user systemd manager's PATH starts with the agent
guard directory `~/.local/share/agent-hub-ops/guard-bin` (imported from an
agent shell). So every timer dispatch went through the agent push-hold shim
(agent-hub `ops/guard-bin/push-hold-check`), which:

- asks `hub repos holds`, but `hub` (`~/.local/bin`) is not on the user
  manager's PATH, so a timer could never read Hub itself (journal: "Hub
  unreadable; using hold list cached Ns ago" on every tick since 18 Dec 2026);
- falls back to a cache that only agent shells refresh, valid for 24 hours;
- refuses the command when neither answers.

The Hub human session on RMTHZ expired on 23 Dec 2026 at 21:38 UTC, nothing
refreshed the cache after that, and from 24 Dec 21:39 UTC every dispatch was
refused: no production release (last one 21:37 UTC), no content sync, no mail
canary watch, until 25 Dec 01:48 UTC. A schedule must not need a human login or
an agent session to stay alive.

The dispatcher therefore runs `/usr/bin/gh` directly. With `--honour-hold`
(release and content sync, which change what production serves) it still obeys
an owner push hold on DataTalksClub/website:

- Hub answers: a hold skips the dispatch (exit 0, no alert mail), and the list
  is stored in `~/.local/state/dtc-website-dispatch/push-holds.json`;
- Hub is unreadable: the newest stored list (that file or the agent guard's
  `push-holds-cache.json`), at any age, decides. A hold in it skips the
  dispatch; otherwise the dispatch goes out and the journal says the list was
  stale.

So a hold set while this host cannot read Hub is not seen by the timers. To
stop production releases with certainty, set the repository variable
`PROD_PIN_VERSION` (website `_docs/runbooks/coolify-production-deployments.md`);
GitHub's backup cron never consulted Hub holds either. The mail canary watch is
monitoring and ignores holds.

## Checks

```
systemctl --user list-timers 'dtc-website-*'
journalctl --user -u dtc-website-promote.service --since -2h
gh run list --repo DataTalksClub/website --workflow deploy-coolify-prod.yml --limit 5
```

A line `dtc-website-dispatch: Hub push holds are unreadable; ...` on every tick
means the Hub session on the host needs `hub auth login` (owner); dispatches
continue meanwhile.
