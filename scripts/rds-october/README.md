# October 2026 RDS deletion pass

The standing order covers the four former main-account databases in Ireland. The job verifies STS using the main profile, then matches the 88 original AWS Backup ARNs against the SHA-256 pinned inventory in the supervisor workspace. Separate RDS manual snapshots must belong to those same sources and have an October 2026 UTC creation date. It never edits retention, vault settings, active databases or automated backups.

The enabled user timer on Hetzner checks at five minutes past each UTC hour. The first run of the day attempts all remaining eligible points. A verified pass suppresses further calls that day. Failed or incomplete passes retry at the next tick. A closed main gate requires the usual operator grant. The timer cannot renew it. User lingering and persistent scheduling allow catch-up after reboot.

The deployed working directory is ~/git/burn-ws/mm-main. Preserve TRACK-STATUS.md, its daily table marker, track67/october-verification.json and track67/daily/ there. These files are local operator evidence. The unit runs the checkout directly. Each daily JSON records both inventories, outcomes and request IDs. Incomplete runs are archived on retry. Only a successful delete response followed by absence from both inventories counts as deleted. The separate decline column includes lifecycle expiry. Unknown means verification failed.

Inspect or retry from that workspace with the following commands. Starting the service after a completed pass is a no-op.

```sh
systemctl --user list-timers dtc-october-rds.timer
systemctl --user status dtc-october-rds.service
journalctl --user -u dtc-october-rds.service -n 10
systemctl --user start dtc-october-rds.service
python3 -B -m unittest discover -s scripts/rds-october
```
