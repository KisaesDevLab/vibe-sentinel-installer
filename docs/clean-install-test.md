# Clean-machine install test (v0.2.0)

`install.sh` has been checked piece by piece but has never run end to end on a
real host. Run this once on a throwaway VM before installing on the Kisaes box,
and again on the Kisaes box itself. Each step says what passing looks like.
Anything that doesn't match is a bug: note the step and the exact output.

## 0. Prerequisites

Do these in order. Don't start the VM test until all four are done.

1. Merge the Vibe-Sentinel PR (`release/readiness-hardening`).
2. Tag the merge commit `v0.2.0` and wait for CI to finish green. The build job
   pushes `ghcr.io/kisaesdevlab/vibe-sentinel-{api,web,worker}:0.2.0`, signs
   them and scans them.
3. Merge this repo's PR (`fix/release-readiness`). The curl bootstrap clones
   `main`, so the fixes only reach a host after this merge.
4. Have everything in the README's "Before you start" list ready:
   - a Cloudflare domain and a scoped API token
   - Vibe Auth installed and reachable from the VM
   - an SMTP relay
   - the firm answers
   - a host that meets the resource floor

## 1. The VM

- Ubuntu 24.04 (or 22.04 / Debian 12), stock kernel, at or above the
  README's resource floor, with nothing else installed.
- The Sentinel images are private packages. Before installing, log in once
  with a GitHub token that has `read:packages` only:
  `echo <token> | sudo docker login ghcr.io -u <github-user> --password-stdin`.
  If a pull fails with `denied`, this is why.

## 2. Install

```bash
git clone https://github.com/KisaesDevLab/vibe-sentinel-installer.git
cd vibe-sentinel-installer
sudo bash install.sh --modules core,runtime,edge
```

Start with `core,runtime,edge`, which is the event path. Add the other modules
on a second run once this one passes.

**Expect these to pass:**

- Both preflight rounds end with no FAIL lines, and the image check prints
  "Every image for the selected modules is pinned by digest". An unpinned-image
  warning is a failure: note which images it lists.
- The database step creates `sentinel_app`, runs migrations and seed, and
  prints that the grant check passed.
- Every first-boot step passes its health gate, including `sentinel-api`,
  `sentinel-worker`, `sentinel-web`, `cloudflared` and the Wazuh indexer and
  manager. The first `edge` run builds the CrowdSec firewall-bouncer image on
  the host (it downloads the release binary from GitHub and checks its SHA-256).
- Break-glass provisioning prints a password and a TOTP secret. **Store both
  in the Kisaes vault now, then clear the terminal scrollback.**

## 3. After install: on the host

The stack lives in `/etc/vibe-sentinel` (`compose.yml` and `.env`). Set up a shorthand:

```bash
alias dc='sudo docker compose -p vibe-sentinel --project-directory /etc/vibe-sentinel -f /etc/vibe-sentinel/compose.yml --env-file /etc/vibe-sentinel/.env'
dc ps
```

- [ ] Every service shows `running`/`healthy`, and none is restarting.
- [ ] Production refuses default secrets:
      `dc exec sentinel-api env | grep -c dev-` prints `0`.
- [ ] The audit log is append-only for the app role:
      `dc exec sentinel-db psql -U sentinel_app -d sentinel -c "delete from audit_log"`
      fails with *permission denied*.
- [ ] `.env` is mode `600`: `sudo stat -c %a /etc/vibe-sentinel/.env`.
- [ ] The Wazuh manager loaded the Sentinel rules:
      `dc exec wazuh-manager /var/ossec/bin/wazuh-analysisd -t`
      reports no errors.
- [ ] The firewall bouncer is connected to CrowdSec:
      `dc exec crowdsec cscli bouncers list` shows `firewall` with a recent
      *Last API pull*, and `sudo nft list tables` includes `crowdsec`.
- [ ] The integration is present:
      `dc exec wazuh-manager ls -l /var/ossec/integrations/custom-sentinel`
      is executable, owned `root:wazuh`.

## 4. After install: in a browser

- [ ] `https://sentinel.<domain>` loads the dashboard through the tunnel.
- [ ] Break-glass sign-in (QI email + password + TOTP) works. A wrong TOTP is
      refused, and five bad attempts lock the address for a while.
- [ ] Alerts shows **SENT-V-SENT-001** (break-glass used) as critical.
- [ ] Sign out, then press Back and refresh: you're signed out.

## 5. Event path

- [ ] **Wazuh.** Enroll one test endpoint with a Sentinel Lite bundle, then on
      it create a local user (`sudo useradd sentinel-test`). Within a few
      minutes Alerts shows **SENT-I-001** with a plain-English summary and no
      `<placeholder>` text. Delete the user afterwards.
- [ ] **Falco.** On the host:
      `sudo docker run --rm -it alpine sh -c 'cat /etc/shadow'`.
      A SENT-C-* alert appears naming the container.
- [ ] **Notifications.** The SENT-V-SENT-001 alert arrived by email. For
      push: on a phone with the NetBird client, add the server
      `https://ntfy.<domain>` in the ntfy app, sign in as `sentinel-phone`
      with the password from
      `sudo cat /etc/vibe-sentinel/secrets/ntfy_subscriber_password`, and
      subscribe to `sentinel-alerts`. The next alert arrives as a push.
- [ ] **Suppression.** On the SENT-C-* alert, choose *Stop alerting*. The date
      picker won't go past 90 days, and an empty reason is rejected.

## 6. Upgrade and backup

- [ ] `sudo bash upgrade/upgrade.sh` to the same version completes. It takes a
      `pg_dump` first and aborts if the dump fails.
- [ ] The next backup window produces a database dump and a restic snapshot
      (`dc logs sentinel-pgdump sentinel-backup`).

## 7. Known gaps (expected, not failures)

- Every image is digest-pinned, but the harness-gated families (Wazuh,
  NetBird, Vaultwarden, Uptime Kuma) still have `harness_passed: false` until
  Phase 0 runs the harness (QUESTIONS Q-S2). That blocks upgrading them, not
  installing them.
- The breach-law dataset is the 4-state sample, so notices carry the
  "verify with counsel" banner (Q-S1).
- CrowdSec reads host logs only. The Vaultwarden container-log acquisition
  (SENT-K-002) is not deployed yet.
- Wazuh agent profiles in `packages/rules/wazuh/ossec-conf/` are not pushed to
  agents automatically.
- Until Sentinel is registered with the broker (`docs/sso.md`), only the
  break-glass accounts can sign in.

Report the results back as the step number plus the exact output of anything
that failed.
