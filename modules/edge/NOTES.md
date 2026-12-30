# edge — Cloudflare bouncer deployment note

The Cloudflare half of the edge module is **not a container**. The legacy
CrowdSec Cloudflare IP-list bouncer is deprecated; the current bouncer is
**Workers-based** (Decision R22, plan Phase 5). It is deployed by
`cloudflare-worker-bouncer.sh`, which:

1. registers a bouncer API key against the local CrowdSec LAPI
   (`cscli bouncers add cloudflare-worker`),
2. uploads the Worker script into the **firm's own** Cloudflare account via
   the API, and
3. adds Worker routes on the tunnel-published hostnames
   (`sentinel.`, `id.`, `nb.`, `nb-signal.`, `vault.`).

Requirements beyond the §2.6 token scopes: **Account → Workers Scripts →
Edit** on the same API token. The preflight does not hard-require this scope
because the local nftables bouncer provides blocking regardless; if the
Worker deploy fails, install.sh logs a warning and continues.

The Worker script body in this repo is a **pass-through placeholder**; the
pinned upstream `cs-cloudflare-worker-bouncer` build replaces it in Phase 5
after Phase 0 verifies the pinned version. The placeholder never blocks
traffic, so a partial deploy cannot lock a firm out of its own dashboards.

Until that script lands, **a CrowdSec ban is enforced only by this server's own
firewall** (cs-firewall-bouncer, host network, active from first boot). Visitors
who come through the tunnel arrive from Cloudflare's address, so a ban does not
stop them.

## What CrowdSec reads

`acquis/host.yaml` points it at the server's sign-in log, `/var/log/auth.log`,
which rsyslog writes (standard on Ubuntu Server, absent from minimal images; the
health check warns). Private addresses are exempt through CrowdSec's own
safelist, so a mistyped password in the office bans nobody.

CrowdSec's link to its own cloud is off (`DISABLE_ONLINE_API` in `compose.yml`;
operator decision, 2026-12-29). With it on, every attacker's address, the kind of
attack and the time are reported to CrowdSec, in exchange for a list of known
attackers. This version offers both or neither. Bans made here do not need it.

## The Blocks page

| Piece | What it does |
|---|---|
| `sentinel` account in CrowdSec | Sentinel reads and lifts bans with it. The password is `secrets/crowdsec_machine_password`, registered at each start of `crowdsec` |
| `deny_log` in `firewall-bouncer.yaml` | Each refused connection becomes a kernel log line starting `vibe-block: ` |
| `sentinel-block-log` | Reads those lines from `/dev/kmsg` and posts them to `sentinel-api` |
| `rsyslog.conf` | Keeps the lines out of kern.log and syslog, which have no size limit within a day. The system journal keeps them and limits its own size |
| `connect-cloudflare-events.sh` | Optional. Adds the requests Cloudflare refused, with a read-only token of its own |

Test a ban by hand (never with an address you need):

```
sudo docker compose -p vibe-sentinel exec crowdsec cscli decisions add --ip 203.0.113.7 --duration 10m --reason test
```
