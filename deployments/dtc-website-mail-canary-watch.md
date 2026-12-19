# DTC website mail canary watcher timer

`dtc-website-mail-canary-watch.timer` (minutes 11, 26, 41 and 56; install with
`deployments/install-dtc-website-mail-canary-watch.sh`) dispatches
DataTalksClub/website `mail-canary-watch.yml` with `drill=false`. The workflow
reads `https://datatalks.club/health/mail-canary` from outside the production
host and pages dev@dtcdev.click once when the hourly canary mail fails or stops
running, and once when it recovers (website `_docs/runbooks/mail-canary.md`).

GitHub's own cron for that workflow did not fire once in its first 3.5 hours
(19 Dec 2026), the same as the repository's other schedules, so this timer is
the schedule. A failed dispatch emails dev@dtcdev.click.

Inspect with `systemctl --user list-timers dtc-website-mail-canary-watch.timer`
and `journalctl --user -u dtc-website-mail-canary-watch.service`; the runs are
under `gh run list --repo DataTalksClub/website --workflow mail-canary-watch.yml`.
