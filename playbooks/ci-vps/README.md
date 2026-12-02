# Contabo CI/CD VPS Playbook

End-to-end operator playbook for provisioning a new dedicated Ubuntu 24.04
Contabo VPS as a self-hosted GitHub Actions runner host (mirroring `contabo-ci`
and `contabo-ci-2`).

## Files in this directory

| Path | Purpose |
| --- | --- |
| [`bootstrap-ci-vps.sh`](bootstrap-ci-vps.sh) | Idempotent SSH-driven host bootstrap (operator user + sudo, SSH hardening after key verification, Docker/Node/uv/gh/Playwright libs, `gha-runner` user, `/opt/hostedtoolcache`, cleanup timer) |
| [`register-runners.sh`](register-runners.sh) | Idempotent helper to register 1..N GitHub Actions runners for a repo, install `actions.runner.*` systemd services with `20-resilience.conf`, and verify online status |
| [`templates/20-resilience.conf`](templates/20-resilience.conf) | Reference systemd drop-in (`Restart=always`, `RestartSec=10`, `StartLimitIntervalSec=0`, `MemoryHigh`/`MemoryMax`, `OOMScoreAdjust=200`) |
| [`templates/gha-runner-cleanup.service`](templates/gha-runner-cleanup.service) | Reference oneshot unit for `/usr/local/sbin/gha-runner-cleanup.sh` |
| [`templates/gha-runner-cleanup.timer`](templates/gha-runner-cleanup.timer) | Reference 6-hour timer for `gha-runner-cleanup.service` |

## Prerequisites

- A freshly provisioned Ubuntu 24.04 VPS (IPv4 + initial root password from Contabo).
- Local operator tools: `ssh`, `gh` (authenticated with repo admin scope to register runners), `jq`, `dataops`, and `sshpass` (only needed for first-contact root password login).
- Operator SSH public keys (for example `~/.ssh/id_ed25519.pub` and `~/.ssh/id_contabo.pub`).

---

## Step 1: Save the initial root password in DataOps

Never store passwords in git or paste them into shell history. Save the
Contabo-generated root password in DataOps under `contabo.<name>.root` (for
example `contabo.contabo-ci-3.root`), then extract it to a `0600` temp file for
the one-time bootstrap:

```bash
# Store in DataOps (prompts or reads from stdin/file — never echo the password)
dataops secrets set contabo.<name>.root --field password

# Extract to a temporary 0600 file for first contact only
umask 077
dataops secrets get contabo.<name>.root --field password --out /tmp/contabo-root.pw
```

Delete `/tmp/contabo-root.pw` as soon as Step 3 completes:

```bash
rm -f /tmp/contabo-root.pw
```

---

## Step 2: Add an SSH config entry

Add a `Host` stanza to `~/.ssh/config` on the operator machine (e.g. Hetzner
`RMTHZ` and laptop):

```sshconfig
Host contabo-ci-3 contabo-vmdXXXXXX
    HostName <VPS_IPV4>
    User alexey
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new
```

---

## Step 3: Run `bootstrap-ci-vps.sh`

Preview the plan with `--dry-run` first:

```bash
./playbooks/ci-vps/bootstrap-ci-vps.sh \
  --host <VPS_IPV4> \
  --pubkey ~/.ssh/id_ed25519.pub \
  --pubkey ~/.ssh/id_contabo.pub \
  --identity ~/.ssh/id_ed25519 \
  --root-password-file /tmp/contabo-root.pw \
  --dry-run
```

Then run it live:

```bash
./playbooks/ci-vps/bootstrap-ci-vps.sh \
  --host <VPS_IPV4> \
  --pubkey ~/.ssh/id_ed25519.pub \
  --pubkey ~/.ssh/id_contabo.pub \
  --identity ~/.ssh/id_ed25519 \
  --root-password-file /tmp/contabo-root.pw

rm -f /tmp/contabo-root.pw
```

What `bootstrap-ci-vps.sh` does, in order:

1. **Operator account & keys:** creates `alexey` with passwordless sudo
   (`/etc/sudoers.d/90-alexey`) and merges all `--pubkey` files into
   `/home/alexey/.ssh/authorized_keys`.
2. **Verified SSH hardening:** tests `ssh -o BatchMode=yes alexey@<host> 'sudo -n true'`
   **before** writing `/etc/ssh/sshd_config.d/10-hardening.conf`
   (`PermitRootLogin no`, `PasswordAuthentication no`,
   `KbdInteractiveAuthentication no`, `PubkeyAuthentication yes`), validates
   with `sshd -t`, and reloads `ssh`. If key login fails, the script aborts
   without locking out root/password access.
3. **CI toolchain:** installs Docker Engine + `buildx` + `compose`, `git`,
   `curl`, `jq`, `make`, `python3` (`venv`/`pip`), `uv`, Node.js 22 (`--node-major`),
   `gh`, and Ubuntu 24.04 Playwright Chromium system libraries.
4. **Runner user & cleanup:** creates `gha-runner` (added to the `docker` group
   by default on a dedicated CI VPS; pass `--no-docker-group` on shared hosts),
   creates `/opt/hostedtoolcache` owned by `gha-runner`, installs
   [`monitors/gha-runner-cleanup.sh`](../../monitors/gha-runner-cleanup.sh) to
   `/usr/local/sbin/gha-runner-cleanup.sh`, and enables
   `gha-runner-cleanup.timer`.

The script is idempotent — re-running it against the SSH alias (without
`--root-password-file`) connects as `alexey` via key and converges any missing
packages or unit files.

---

## Step 4: Register GitHub Actions runners

Preview with `--dry-run`, then register runners for each target repository:

```bash
./playbooks/ci-vps/register-runners.sh \
  --host contabo-ci-3 \
  --repo DataTalksClub/website \
  --prefix contabo-ci3-web \
  --count 2 \
  --labels self-hosted,linux,x64,contabo-ci-3 \
  --mem-high 6G \
  --mem-max 8G \
  --dry-run
```

Run live (remove `--dry-run`):

```bash
./playbooks/ci-vps/register-runners.sh \
  --host contabo-ci-3 \
  --repo DataTalksClub/website \
  --prefix contabo-ci3-web \
  --count 2 \
  --labels self-hosted,linux,x64,contabo-ci-3 \
  --mem-high 6G \
  --mem-max 8G
```

Notes:
- Registration tokens are fetched on demand via
  `gh api -X POST repos/<owner>/<name>/actions/runners/registration-token` and
  piped over stdin to the remote host; tokens are never printed, logged, or
  exposed in process arguments.
- Choose `--mem-high` / `--mem-max` based on VPS RAM (for example `2560M`/`3328M`
  on a 4 GB VPS like `contabo-ci`, or `6G`/`8G` on a 48 GB VPS like `contabo-ci-2`).
- When `--count 1`, the runner is named `<prefix>`. When `--count N` (`N > 1`),
  runners are named `<prefix>-1` through `<prefix>-N`.

---

## Step 5: Verify online status & update runbooks

1. Confirm systemd units and cleanup timer on the host:

```bash
ssh contabo-ci-3 'systemctl list-units --all "actions.runner.*" --no-pager'
ssh contabo-ci-3 'systemctl status gha-runner-cleanup.timer --no-pager'
```

2. Confirm runners report `online` in GitHub:

```bash
gh api repos/<owner>/<name>/actions/runners \
  --jq '.runners[] | [.name, .status, (.busy|tostring)] | @tsv'
```

3. Update the operational docs:
   - Private runbook: `bots-management/docs/architecture/infra/contabo-runbook.md`
     (add the new host row, IP, spec, SSH alias, and DataOps secret name).
   - Public non-secret inventory: [`inventory/hosts.md`](../../inventory/hosts.md)
     (if tracking the host in this repo).
   - Runner health monitor: add the host to [`monitors/gha-runner-monitor.sh`](../../monitors/gha-runner-monitor.sh)
     if it should be covered by the 5-minute Hetzner health check.
