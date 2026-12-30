# Install the Dapier monitoring

Prepared on 30 December 2026 for the move of Dapier from AWS to a Contabo host. What the
checks do: "Dapier" in [monitors/README.md](../monitors/README.md). `contabo-b` below is the
Dapier host. Run everything on Hetzner as `alexey`, from this repository.

Other sessions change the same live files. Every step below changes only its own lines and
keeps a copy with the ending `.pre-dapier`. If a `.pre-dapier` copy is already there, stop and look.

## Before the cutover

These steps are safe while Dapier is still on AWS.

### 1. Direct channel to the on-call inbox (Hetzner)

```bash
for f in contabo-deadman incident-gate; do sudo cp -an /usr/local/sbin/$f.sh /usr/local/sbin/$f.sh.pre-dapier; done
cp -an ~/.contabo-deadman.env ~/.contabo-deadman.env.pre-dapier
diff /usr/local/sbin/incident-gate.sh monitors/incident-gate.sh    # only the lines of this change
sudo install -m 0644 monitors/incident-gate.sh /usr/local/sbin/incident-gate.sh
sudo install -m 0755 monitors/contabo-deadman.sh /usr/local/sbin/contabo-deadman.sh
echo 'DEADMAN_DIRECT_CMD="env PATH=/home/alexey/.local/bin:/home/alexey/bin:/usr/bin:/bin /home/alexey/bin/oncall-send -"' >> ~/.contabo-deadman.env
tail -3 ~/.local/state/contabo-deadman/cron.log    # after a minute: ALL_OK
```

Rollback: copy the three `.pre-dapier` files back with `cp -a` (`sudo` for the first two).

### 2. Scripts on the Dapier host, checks still off

```bash
scp monitors/coolify-healthcheck.sh monitors/incident-gate.sh contabo-b:/tmp/
ssh contabo-b 'for f in coolify-healthcheck incident-gate; do sudo cp -an /usr/local/sbin/$f.sh /usr/local/sbin/$f.sh.pre-dapier; done'
ssh contabo-b 'sudo install -m 0644 /tmp/incident-gate.sh /usr/local/sbin/incident-gate.sh && sudo install -m 0755 /tmp/coolify-healthcheck.sh /usr/local/sbin/coolify-healthcheck.sh'
```

On 30 December contabo-b had the version before `f800984` (website dumps in S3), and contabo-c
had `f800984`. The new part of that commit is off without `WEBSITE_BACKUP_S3=1`.

Rollback: copy the two `.pre-dapier` files back.

### 3. Public HTTP and content check

```bash
ssh contabo-b 'sudo cp -an /etc/coolify-healthcheck.env /etc/coolify-healthcheck.env.pre-dapier'
ssh contabo-b 'sudo tee -a /etc/coolify-healthcheck.env >/dev/null' <<'EOS'
APP_URLS="$APP_URLS dapier=https://dapier.dtcdev.click/health"
CONTENT_CHECKS="$CONTENT_CHECKS dapier_health=https://dapier.dtcdev.click/health::\"service\":\"dapier\""
LATENCY_PROBES="${LATENCY_PROBES/dapier.dtcdev.click\/::/dapier.dtcdev.click/health::}"
EOS
```

The last line corrects the live latency probe, which measures a 404 page.

Rollback: remove these three lines, or copy the `.pre-dapier` file back.

### 4. Alert rules (contabo-obs)

The change is in coolify-observability, branch `dapier-monitoring`. Do not run
`scripts/install-obs-alerting.sh` and do not copy the repository's file: the live file has
rules that are not in `main` (`obs-website-edge`), and the live scrape configuration differs.
Patch the live file. It is mounted as a single file, so write into it and do not replace it.

```bash
git -C <coolify-observability> diff origin/main...dapier-monitoring -- configs/vmalert/rules-vm.yml > /tmp/dapier-rules.patch
ssh contabo-obs 'sudo cp -an /data/obs/rules/rules-vm.yml /data/obs/rules/rules-vm.yml.pre-dapier; sudo cat /data/obs/rules/rules-vm.yml' > /tmp/rules-vm.yml
patch /tmp/rules-vm.yml /tmp/dapier-rules.patch
docker run --rm -v /tmp/rules-vm.yml:/r.yml:ro victoriametrics/vmalert:v1.115.0 -dryRun -rule=/r.yml
ssh contabo-obs 'sudo tee /data/obs/rules/rules-vm.yml >/dev/null' < /tmp/rules-vm.yml
ssh contabo-obs 'curl -fsS -X POST http://127.0.0.1:8880/-/reload; curl -s http://127.0.0.1:8880/api/v1/rules | grep -c UF_dapier_5xx'
```

Rollback: `patch -R` in the same way, then reload. The `.pre-dapier` copy also undoes what
others changed since.

## At the freeze

### 5. AWS alarms that would page falsely

Two alarms treat missing data as a failure. The third can fire if the bridge is off for 30 minutes.

```bash
aws cloudwatch disable-alarm-actions --region eu-west-1 --alarm-names \
  dapier-TelegramWebhookUnhealthyAlarm-JL4985lpXkJB \
  dapier-EmailEventsQuietAlarm-UhBX0nFVW1VI \
  dapier-EventQueueAgeAlarm-KHODf0HRXef0
```

Rollback: `enable-alarm-actions` with the same names. Do that for `EventQueueAgeAlarm` as
soon as the bridges run: then it watches them from outside.

A deployment of the stack can turn the actions on again.

## After Dapier answers on the new host

### 6. Host checks

Wait until all services run, `dapier-alarms` has run for five minutes and the public name points to the host.

```bash
ssh contabo-b 'echo CHECK_DAPIER=1 | sudo tee -a /etc/coolify-healthcheck.env'
ssh contabo-b 'sudo grep -E "check=dapier|DAPIER_STATUS" /var/log/coolify-healthcheck.log | tail -5'    # next run
```

Rollback: remove the line. Do this first in a rollback of Dapier to AWS.

### 7. Host status to the direct channel

Only after step 6 printed `DAPIER_STATUS`. A missing status is an alert.

```bash
echo 'DEADMAN_DAPIER_HOST=contabo-b' >> ~/.contabo-deadman.env
grep dapier-onhost ~/.local/state/contabo-deadman/cron.log | tail -1
```

Rollback: remove the line, before step 6 is rolled back.

### 8. First backup with data

```bash
ssh contabo-b 'sudo pg-backbone-backup dump dapier'
ls -la ~/storagebox/backups/pg-backbone/dump/ | grep dapier    # within five minutes
```

Nothing to roll back. The schedule, WAL, freshness check and retention already include the
database named `dapier`. A database with another name gets no dump.

## Test the whole path

Both drills carry a drill marker. The `dev-mailbox` workflow then wakes nobody, and the mail
still goes to the on-call inbox. Tell the on-call session first. State and lock are separate,
so no real incident opens or closes.

**Host, incident-gate, mail, Dapier, on-call inbox.** The target is a closed local port.

```bash
ssh contabo-b 'cat > /tmp/dapier-alert-drill.env' <<'EOS'
SKIP_PG_SHARED=1
SKIP_PG_RELAY=1
SKIP_DISK_CHECK=1
SKIP_BACKUP_CHECKS=1
SKIP_CREATED_CHECK=1
CONTENT_CHECKS=
LATENCY_PROBES=
LATENCY_PUSH_ENABLED=0
APP_URLS="alert_path_drill=http://127.0.0.1:9/?drill=true"
ALERT_TO=dev@dtcdev.click
ALERT_FROM=alerts@dtcdev.click
ALERT_MSMTP_ACCOUNT=alerts
RELAY_MONITOR_CONFIG=/etc/relay-monitors.toml
STATE_DIR=/tmp/dapier-alert-drill
LOCK_FILE=/tmp/dapier-alert-drill.lock
EOS
ssh contabo-b 'sudo COOLIFY_HEALTHCHECK_ENV_FILE=/tmp/dapier-alert-drill.env /usr/local/sbin/coolify-healthcheck.sh'
grep -l alert_path_drill ~/tmp/agent-reports/oncall/inbox/*.md ~/tmp/agent-reports/oncall/inbox/processed/*.md
dapier emails received
```

Expect one `ALERT ... via=relay` line, one new mail in Dapier and one inbox file, within two
minutes. Running it again prints `HOLD`: the gate sends one mail per incident.
Clean up with `ssh contabo-b 'sudo rm -r /tmp/dapier-alert-drill /tmp/dapier-alert-drill.env /tmp/dapier-alert-drill.lock'`.

**Direct channel.** One `[DRILL]` text arrives at once with `Direct copy`, and the mail follows through Dapier.

```bash
cat > /tmp/deadman-drill.env <<'EOS'
DEADMAN_HOSTS=" "
DEADMAN_URLS=" "
LATENCY_PROBES=" "
LATENCY_PUSH_ENABLED=0
STATE_DIR=/tmp/deadman-drill
LOCK_FILE=/tmp/deadman-drill.lock
DEADMAN_DIRECT_DRILL=1
DEADMAN_DIRECT_CMD="env PATH=/home/alexey/.local/bin:/home/alexey/bin:/usr/bin:/bin /home/alexey/bin/oncall-send -"
EOS
DRILL=1 DEADMAN_FORCE_FAIL=1 CONTABO_DEADMAN_ENV_FILE=/tmp/deadman-drill.env /usr/local/sbin/contabo-deadman.sh
```

## Certificates for AWS

The Dapier services sign in to AWS with certificates of 90 days. Cron on Hetzner runs
`~/bin/dapier-renew-certificates.sh contabo-b ~/.secrets/dapier-host` every day at 04:40 Berlin
time, with its log in `~/.local/state/dapier-certificates.log`. The script is a copy of
`deploy/host/renew-certificates.sh` in the Dapier repository. It renews 45 days ahead, and the
check `dapier-certificates` on contabo-b mails when fewer than 30 days are left.
