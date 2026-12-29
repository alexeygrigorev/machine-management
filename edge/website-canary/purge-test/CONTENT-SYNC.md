# Website content sync to staged cache purge

[Review patch](content-sync.patch) for website `origin/main` at
`7975a352e`. It changes only `.github/workflows/content-sync.yml`. The
repository variable `WEBSITE_VERSIONED_PURGE` must equal the string `true`
for the new job to run. Leave it unset during review. The job targets only
the staged cache through a fixed local command. The existing sync and
promotion calls to `edge-refresh.yml` stay in place. The new job has an
empty permissions map and uses no AWS role, checkout, or new credential.

## Commit and retry behavior

The real Content Sync workflow sends a pinned HEAD to
`content_sync/ci_trigger.py`, then polls the source and latest sync log.
The patch builds on its existing request timestamp fence and terminal
`success` branch. It also checks the source, requested SHA, committed
`last_synced_commit`, and equality of the source's `last_synced_at` and
the log's `finished_at`. Pinned community-base v0.5.66 writes the log
first and the source marker second. The timestamp comparison matters for
a forced re-sync of the same SHA. Failed, partial, skipped and rolled-back
syncs contribute no purge output. A successful sibling in a mixed matrix
can still trigger the one batch-level purge.

This is a committed publication marker for a fully successful sync. The
engine can commit individual content writes before a partial or failed
result. Exiting `coalesced_invalidations()` in `run_sync` also bumps the
origin's anonymous page-cache generation **after** the source marker has
been saved. A purge during that gap could refill the new edge namespace
with old origin content. Treat origin freshness as a separate approval
condition. Before approving the job, verify the stage origin serves the
intended committed content and its page caches have refreshed. An
unattended rollout needs an origin-ready signal that accounts for that
ordering and replica visibility.

The purge job tries up to three times. The staged operator always
allocates a fresh namespace, including when a previous invocation
reloaded Nginx but did not confirm success. If the attempts are exhausted,
rerun the purge job from the original run or use the staged operator after
checking origin freshness. A later sync of the same content SHA can skip
and will not automatically repair the failed purge. The sync stays
committed when purge fails.

## Integration after review

Configure a dedicated `website-versioned-purge` runner group and label
restricted to this workflow on the protected main branch. Configure the
environment of the same name with required reviewer approval for the
origin-freshness check. Give the runner only the no-argument sudo command
`/usr/local/sbin/website-versioned-purge` from the
[host wrapper](website-versioned-purge). Keep the runner outside the
Docker group. Install the wrapper and a reviewed copy of `purge.py` at its
fixed library path with root ownership. Stage configuration, cache
namespace state and parent directories must be writable only by trusted
operators. Leave the feature flag unset until these controls are in place
and the stage canary has been exercised.

## Offline evidence

```sh
python3 -B edge/website-canary/purge-test/check_content_sync.py -v
```

Set `WEBSITE_SYNC_REFERENCE` if the reference checkout is outside the
default sibling directory. The check applies the patch to an ephemeral
copy of the pinned workflow and executes the original and added shell
branches with stubbed commands. Two SQLite connections make the publication
marker observable only after commit and exercise rollback. The tests check
the disabled path, a successful forced same-SHA sync after the commit is
visible, one failed purge attempt followed by success, exhausted retries,
and zero purge attempts on rolled-back, failed, partial or skipped syncs.
The fixture uses no real workflow, runner, service or credentials.
