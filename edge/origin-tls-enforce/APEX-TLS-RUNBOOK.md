# Apex & www Origin TLS Runbook (Contabo-A)

## Incident summary & root cause

When `datatalks.club` and `www.datatalks.club` aliases were tested on CloudFront
distribution `E1VNMGFFIXBOXX` (`origin.website.datatalks.club`, `https-only`),
CloudFront returned **502 Bad Gateway** and aliases were rolled back (static
apex returned to 200).

Root cause:

1. `E1VNMGFFIXBOXX` uses an `AllViewer` origin request policy, so CloudFront
   forwards both the viewer `Host` header **and** viewer TLS SNI
   (`datatalks.club` / `www.datatalks.club`) to `contabo-a` (`169.58.119.163:443`).
2. `coolify-proxy` (`traefik:v3.7`) on `contabo-a` only has an ACME **HTTP-01**
   resolver (`--certificatesresolvers.letsencrypt.acme.httpchallenge=true`).
   Because `datatalks.club` and `www.datatalks.club` point to the static S3
   CloudFront distribution, HTTP-01 cannot reach `contabo-a`.
3. Raw OpenSSL viewer-SNI probes against `169.58.119.163:443` validated
   `origin.website.datatalks.club` and `prod.datatalks.club`, while
   `datatalks.club` and `www.datatalks.club` selected Traefik's self-signed
   default certificate (`Verify return code: 18`). CloudFront rejects untrusted
   origin certificates with 502.

> **Security invariant:** Never dump `docker logs coolify-proxy` in runbooks,
> tickets, or terminal transcripts (guard credentials may appear in Traefik
> router diagnostics).

---

## Short-term fix: Operator-coordinated DNS-01 issuance + root-safe install

No traffic flip, DNS cutover, or `coolify-proxy` restart is required. All AWS
Route53 changes are coordinated by the operator via Windows.

### 1. Issue a public CA certificate covering `datatalks.club` and `www.datatalks.club`

On the Hetzner operator box (using private `0700` working directories so no
plaintext private key is world-readable):

```sh
umask 077
STAGE="$(mktemp -d /tmp/apex-dns01-XXXXXX)"
certbot certonly --manual --preferred-challenges dns \
  --config-dir "$STAGE/config" \
  --work-dir "$STAGE/work" \
  --logs-dir "$STAGE/logs" \
  --agree-tos --no-eff-email \
  -d datatalks.club -d www.datatalks.club
```

When `certbot` prompts for the two TXT records:

- `_acme-challenge.datatalks.club`
- `_acme-challenge.www.datatalks.club`

1. Operator creates both TXT records in Route53 (AWS main account, via Windows).
2. Confirm propagation before pressing Enter in `certbot`:
   ```sh
   dig +short TXT _acme-challenge.datatalks.club
   dig +short TXT _acme-challenge.www.datatalks.club
   ```
3. Complete `certbot` validation. Operator may then remove the temporary TXT
   records (unless keeping delegated CNAMEs for Option A below).

### 2. Validate locally (fail-closed)

Checks PEM structure, leaf/key public-key match, SAN coverage for both
`datatalks.club` and `www.datatalks.club`, >=14 days remaining validity, and
public CA chain verification via `openssl verify`:

```sh
python3 edge/origin-tls-enforce/install_apex_cert.py --validate-only \
  --cert "$STAGE/config/live/datatalks.club/fullchain.pem" \
  --key "$STAGE/config/live/datatalks.club/privkey.pem"
```

### 3. Root-safe installation and Traefik reload verification

Installs onto `contabo-a` over SSH stdin (never argv or `/tmp`) with:

- `/data/coolify/proxy/website-apex-origin` (`0700 root:root`)
- `/data/coolify/proxy/website-apex-origin/fullchain.pem` (`0600 root:root`)
- `/data/coolify/proxy/website-apex-origin/privkey.pem` (`0600 root:root`)
- `/data/coolify/proxy/dynamic/website-apex-origin-tls.yml` (`0600 root:root`,
  triggers Traefik `providers.file.watch=true` reload without restarting
  `coolify-proxy`)

Automatically verifies remote permissions, raw OpenSSL viewer-SNI trust +
SHA-256 fingerprint match on `datatalks.club` and `www.datatalks.club`,
baseline SNI trust on `origin.website.datatalks.club` and `prod.datatalks.club`,
and full `verify_origin.py` checks (`X-Origin-Verify` 403/200/301 enforcement,
dev isolation, firewall). Rolls back automatically on any failure:

```sh
python3 edge/origin-tls-enforce/install_apex_cert.py --apply \
  --cert "$STAGE/config/live/datatalks.club/fullchain.pem" \
  --key "$STAGE/config/live/datatalks.club/privkey.pem"
```

### 4. Switch apex/www TLS routers to file-provider TLS (stop ACME HTTP-01 retries)

Preserves HTTPS and `X-Origin-Verify` on every route, leaves
`origin-websiteprod-*` and `origin-websitedev-*` untouched, creates a `0600`
backup, and auto-rolls back on failure:

```sh
python3 edge/origin-tls-enforce/ensure_apex_routes.py --tls-mode file --apply
```

### 5. Final release-gate check & cleanup

```sh
python3 edge/origin-tls-enforce/install_apex_cert.py --verify-sni
python3 edge/origin-tls-enforce/verify_origin.py
rm -rf "$STAGE"
```

Only after both commands exit 0 is the Contabo origin TLS gate green for the
operator's CloudFront alias cutover.

### Rollback

- Restore or remove the apex file-provider cert:
  ```sh
  python3 edge/origin-tls-enforce/install_apex_cert.py --rollback <backup_dir_or_remove>
  ```
- Restore `origin-enforce.yml`:
  ```sh
  python3 edge/origin-tls-enforce/ensure_apex_routes.py --rollback /data/coolify/proxy/dynamic/origin-enforce.yml.bak-apex-<TIMESTAMP>
  ```

---

## Independent renewal plan (long-term)

Even **after** `datatalks.club` and `www.datatalks.club` cut over to CloudFront
`E1VNMGFFIXBOXX`, Let's Encrypt HTTP-01 through CloudFront is fragile because
CloudFront enforces viewer HTTPS redirect and `https-only` origin transport.
Renewal must therefore remain **independent of HTTP-01 and independent of
`coolify-proxy` restarts**.

### Recommended renewal architecture

1. **Challenge delegation (Option A — preferred, least privilege):**
   - Operator creates one-time CNAME records in Route53 (`datatalks.club` zone):
     - `_acme-challenge.datatalks.club` → dedicated ACME-only zone or `acme-dns` host
     - `_acme-challenge.www.datatalks.club` → dedicated ACME-only zone or `acme-dns` host
   - Automated renewal on `hetzner-aplexer` only holds credentials for the
     delegated challenge target—**zero write access** to the production
     `datatalks.club` Route53 zone.
2. **Alternative (Option B — scoped Route53 IAM):**
   - Dedicated IAM credentials on `hetzner-aplexer` (never on Contabo) restricted
     to `route53:ChangeResourceRecordSets` on the `datatalks.club` hosted zone,
     used with `certbot-dns-route53` or `lego --dns route53`.
3. **Automated renewal & atomic deploy hook:**
   - Systemd timer on `hetzner-aplexer` runs weekly (`certbot renew` renews at
     <=30 days remaining, 60 days before expiry for 90-day Let's Encrypt certs).
   - Deploy hook invokes:
     ```sh
     python3 /home/alexey/git/machine-management/edge/origin-tls-enforce/install_apex_cert.py \
       --apply \
       --cert "$RENEWED_LINEAGE/fullchain.pem" \
       --key "$RENEWED_LINEAGE/privkey.pem"
     ```
   - `install_apex_cert.py` atomically updates `fullchain.pem`, `privkey.pem`,
     and `website-apex-origin-tls.yml` (with a fresh timestamp/SHA-256 comment to
     trigger Traefik's file watcher), verifies live viewer-SNI fingerprint
     rotation and `X-Origin-Verify` enforcement, and auto-rolls back if
     anything fails.
4. **Independent expiry monitoring & encrypted backup:**
   - Monitor pinned viewer-SNI expiry on `169.58.119.163:443` for
     `datatalks.club` and `www.datatalks.club` independently of the renewer
     (warn at <21 days, critical at <10 days).
   - Extend `edge/acme-backup.sh` (or archive alongside `acme.json` to
     Storagebox with GPG AES-256 `0600`) so a host rebuild restores the apex
     origin certificate without hitting ACME rate limits.
