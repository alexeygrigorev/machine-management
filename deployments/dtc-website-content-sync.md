# DTC website content sync timer

`dtc-website-content-sync.timer` (minutes 03, 13, 23, 33, 43 and 53; install
with `deployments/install-dtc-website-content-sync.sh`) dispatches
DataTalksClub/website `content-sync.yml` every ten minutes. The workflow asks
production whether `DataTalksClub/content`, `DataTalksClub/faq` and
`DataTalksClub/docs` are already synchronised and exits at once when nothing
changed; when a source moved it runs the parsers and refreshes the CloudFront
edge.

GitHub's own `*/10` cron for that workflow fired about twice a day (53 runs
between 20 Nov and 11 Dec 2026) and the source repositories have no webhook, so
a content push stayed unpublished until an operator dispatched the workflow by
hand. This timer is the schedule, and it also retries a sync that a production
deploy interrupts. A failed dispatch emails dev@dtcdev.click.

Inspect with `systemctl --user list-timers dtc-website-content-sync.timer` and
`journalctl --user -u dtc-website-content-sync.service`; the runs are under
`gh run list --repo DataTalksClub/website --workflow content-sync.yml`.
