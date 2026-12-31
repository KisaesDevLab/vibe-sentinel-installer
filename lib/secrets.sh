#!/usr/bin/env bash
# lib/secrets.sh — .env (600) writer, Docker secrets, and image-ref resolution
# from versions/manifest.json. All secrets live either in Docker secrets or in
# the 600-permission .env, which is FIM-monitored once Wazuh is up (plan §2.2).
# shellcheck shell=bash

SECRETS_DIR="${SECRETS_DIR:-$SENTINEL_ETC/secrets}"

# ---------------------------------------------------------------------------
# Image resolution: prefer digest pin; fall back to tag while digest is the
# Phase 0 placeholder ("sha256:TODO-pin-during-phase0").
# ---------------------------------------------------------------------------
resolve_image() { # manifest-key -> echoes full image ref
  local repo tag digest
  repo="$(json_get "$MANIFEST_FILE" ".images[\"$1\"].repo")"
  tag="$(json_get "$MANIFEST_FILE" ".images[\"$1\"].tag")"
  digest="$(json_get "$MANIFEST_FILE" ".images[\"$1\"].digest")"
  [ -n "$repo" ] || die "Image '$1' missing from versions/manifest.json" \
    "The manifest must list every image the selected modules reference."
  if [ -n "$digest" ] && [ "${digest#sha256:TODO}" = "$digest" ]; then
    printf '%s@%s' "$repo" "$digest"
  else
    printf '%s:%s' "$repo" "$tag"
  fi
}

# A module switch re-renders .env and the compose file from this checkout. After
# a `git pull` that brought a new Sentinel version, that would start new
# containers on a database the upgrade has not changed yet. Stop before anything
# is written; upgrade.sh and install.sh are the ways to a new version.
require_deployed_version() {
  local want have version
  have="$(grep -m1 '^IMG_SENTINEL_API=' "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
  want="$(resolve_image sentinel-api)"
  [ -n "$have" ] && [ "$have" != "$want" ] || return 0
  version="$(json_get "$MANIFEST_FILE" '.sentinel_version')"
  die "Sentinel has to be upgraded to $version before a module can be switched. Nothing was changed." \
    "This server's installer files are newer than the Sentinel that is running. Upgrade first (it makes a backup, and Sentinel is off for some minutes), then switch the module:
     sudo bash $INSTALLER_ROOT/upgrade/upgrade.sh $version"
}

# A tag that names a moving target rather than one build: latest/stable/edge,
# or a bare major (with or without a variant suffix) such as 2, 16-alpine.
image_tag_floats() { # tag
  case "$1" in
    latest|stable|edge|main|nightly) return 0 ;;
  esac
  printf '%s' "$1" | grep -Eq '^v?[0-9]+(-[A-Za-z0-9]+)?$'
}

# Loud report of every image the selected modules run that is not pinned by
# digest (plan §2.2: every third-party image pinned by digest). The digests
# are deliberately Phase 0 placeholders (QUESTIONS Q-S2) - this does not
# invent them, it makes sure nobody mistakes "installable" for "pinned".
# REQUIRE_PINNED_IMAGES=1 turns the warning into a refusal (fail closed).
check_image_pins() {
  local key repo tag digest used m hit unpinned="" floating="" n=0
  for key in $(jq -r '.images | keys[]' "$MANIFEST_FILE"); do
    used="$(jq -r --arg k "$key" '.images[$k].used_by // [] | join(" ")' "$MANIFEST_FILE")"
    hit=0
    for m in $used; do module_selected "$m" && hit=1; done
    [ "$hit" -eq 1 ] || continue
    # Built on the host from a checksum-pinned source (its Dockerfile holds the pin).
    [ "$(jq -r --arg k "$key" '.images[$k].build // empty' "$MANIFEST_FILE")" = "" ] || continue
    repo="$(json_get "$MANIFEST_FILE" ".images[\"$key\"].repo")"
    tag="$(json_get "$MANIFEST_FILE" ".images[\"$key\"].tag")"
    digest="$(json_get "$MANIFEST_FILE" ".images[\"$key\"].digest")"
    if [ -z "$digest" ] || [ "${digest#sha256:TODO}" != "$digest" ]; then
      unpinned="$unpinned
    $repo:$tag"
      n=$((n + 1))
      image_tag_floats "$tag" && floating="$floating $repo:$tag"
    fi
  done
  [ "$n" -gt 0 ] || { log_ok "Every image for the selected modules is pinned by digest."; return 0; }
  log_warn "================================================================"
  log_warn "$n image(s) are NOT pinned by digest and will run by tag:$unpinned"
  [ -z "$floating" ] || log_warn "Of these, these tags FLOAT (a new upstream build lands on the next pull):$floating"
  log_warn "An upstream retag can change what runs on this host without anyone noticing."
  log_warn "Digests are pinned at the end of Phase 0 (versions/manifest.json, QUESTIONS Q-S2)."
  log_warn "Set REQUIRE_PINNED_IMAGES=1 to refuse to install or upgrade until they are."
  log_warn "================================================================"
  if [ "${REQUIRE_PINNED_IMAGES:-0}" = "1" ]; then
    die "REQUIRE_PINNED_IMAGES=1 and $n image(s) are not pinned by digest." \
      "Pin each listed image's digest in versions/manifest.json (cut a tagged release), or unset REQUIRE_PINNED_IMAGES to accept running by tag."
  fi
}

# Emit IMG_<KEY>=ref lines for every image in the manifest (keys upper-cased,
# hyphens → underscores) so module compose files can use ${IMG_...} everywhere.
emit_image_env() {
  local key
  for key in $(jq -r '.images | keys[]' "$MANIFEST_FILE"); do
    printf 'IMG_%s=%s\n' \
      "$(printf '%s' "$key" | tr 'a-z-' 'A-Z_')" \
      "$(resolve_image "$key")"
  done
}

# ---------------------------------------------------------------------------
# Secret material — generated once, then reused on re-runs (idempotent).
# ---------------------------------------------------------------------------
ensure_secret_file() { # name generator-command...
  local f="$SECRETS_DIR/$1"; shift
  mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
  if [ ! -s "$f" ]; then
    ( umask 077; "$@" >"$f" )
  fi
  chmod 600 "$f"
  printf '%s' "$f"
}

# Fails loudly on a missing or empty secret. It is called inside
# `echo "KEY=$(secret_value x)"`, where a bare cat would quietly render an empty
# value - and the API refuses to boot in production on an empty SESSION_SECRET,
# INGEST_TOKEN or SENTINEL_DATA_KEY, which an upgrade only finds out after the
# stack has been stopped.
secret_value() {
  if [ ! -s "$SECRETS_DIR/$1" ]; then
    die "Secret '$1' is missing or empty in $SECRETS_DIR." \
      "Re-run the installer (it generates missing secrets and never rotates existing ones). If this host was restored from backup, restore $SECRETS_DIR as well."
  fi
  cat "$SECRETS_DIR/$1"
}

# ---------------------------------------------------------------------------
# Wazuh API password policy: 8-64 characters with an upper-case letter, a
# lower-case letter, a digit and a symbol. create_user.py rejects anything
# else and the manager container then terminates. '.' and '-' are the only
# symbols used: both are in Wazuh's accepted set and neither needs quoting in
# .env, YAML or a shell.
# ---------------------------------------------------------------------------
gen_wazuh_api_password() {
  local body
  body="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | head -c 28)"
  printf 'Wz%s.7-k' "$body"
}

wazuh_password_compliant() { # password
  local p="$1" n=${#1}
  [ "$n" -ge 8 ] && [ "$n" -le 64 ] || return 1
  case "$p" in *[A-Z]*) ;; *) return 1 ;; esac
  case "$p" in *[a-z]*) ;; *) return 1 ;; esac
  case "$p" in *[0-9]*) ;; *) return 1 ;; esac
  case "$p" in *[!A-Za-z0-9]*) ;; *) return 1 ;; esac
  # Characters that break .env/YAML or the entrypoint's heredoc.
  case "$p" in *[\'\"\$\`\\\ ]*) return 1 ;; esac
  return 0
}

# Earlier installers generated `openssl rand -base64 18`, which often has no
# symbol (and sometimes no digit) and can contain '/' or '+'. Such a password
# was never accepted by the manager, so nothing depends on it: replace it.
ensure_wazuh_api_password() {
  local f="$SECRETS_DIR/wazuh_api_password"
  mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
  if [ -s "$f" ] && wazuh_password_compliant "$(cat "$f")"; then return 0; fi
  [ -s "$f" ] && log_warn "The stored Wazuh API password does not meet Wazuh's policy; generating a compliant one."
  ( umask 077; gen_wazuh_api_password >"$f" )
  chmod 600 "$f"
}

# 32 random bytes, base64 - the exact shape the API's AES-256-GCM field
# encryption demands of SENTINEL_DATA_KEY.
gen_data_key() { openssl rand -base64 32 | tr -d '\n'; }


generate_core_secrets() {
  ensure_secret_file pg_password             openssl rand -hex 24 >/dev/null
  # Wazuh's API password policy needs upper, lower, digit and symbol;
  # ensure_wazuh_api_password (above) generates one and replaces an
  # older non-compliant value, which the manager never accepted.
  ensure_wazuh_api_password
  ensure_secret_file wazuh_enrollment_pw     openssl rand -hex 16 >/dev/null
  ensure_secret_file restic_password         openssl rand -hex 24 >/dev/null
  # Sentinel API (production refuses to start without all three; see
  # Vibe-Sentinel apps/api/src/config.ts). Generated once and NEVER rotated by a
  # re-run or upgrade:
  #   session_secret     signs the session cookie (rotating signs everyone out)
  #   ingest_token       shared by every ingest sender (falcosidekick, Wazuh,
  #                      Kuma, print); rotating cuts every one of them off
  #   sentinel_data_key  AES-256-GCM key for field-level encryption (EIN, TOTP
  #                      secrets). Rotating it makes that data unreadable - it
  #                      is backed up with /etc/vibe-sentinel, keep it that way.
  ensure_secret_file session_secret          openssl rand -hex 32 >/dev/null
  ensure_secret_file ingest_token            openssl rand -hex 32 >/dev/null
  ensure_secret_file sentinel_data_key       gen_data_key >/dev/null
  local key_bytes
  key_bytes="$(base64 -d <"$SECRETS_DIR/sentinel_data_key" 2>/dev/null | wc -c | tr -d ' ')"
  [ "$key_bytes" = "32" ] || die "SENTINEL_DATA_KEY in $SECRETS_DIR/sentinel_data_key is not base64 of 32 bytes (got $key_bytes bytes)." \
    "Do NOT regenerate it if this install has ever run: encrypted EIN and TOTP data depend on it. Restore the original file from backup; only on a brand-new install is it safe to delete it and re-run."
  # The application's own Postgres login (sentinel_app): non-superuser, DML
  # only, audit_log INSERT/SELECT only. The owner (POSTGRES_USER) runs
  # migrations and nothing else.
  ensure_secret_file app_db_password         openssl rand -hex 24 >/dev/null
  # Wazuh indexer (OpenSearch) admin password, separate from the Wazuh API
  # password it used to share.
  ensure_secret_file wazuh_indexer_password  openssl rand -hex 24 >/dev/null
  # The Wazuh dashboard's own indexer user (kibanaserver). Without it the
  # rendered internal_users.yml would need the image's published default.
  ensure_secret_file wazuh_dashboard_password openssl rand -hex 24 >/dev/null
  # Vibe Print's ONLY credential: one shared bearer secret gating /admin and
  # every /v1 call. There is no user model behind it and the gateway refuses
  # to boot when it is empty. Generated once and reused on every re-run -
  # rotating it cuts off every caller and every signed-in admin at once.
  ensure_secret_file vibe_print_secret       openssl rand -hex 32 >/dev/null
  # The nftables bouncer's LAPI key (edge module). CrowdSec registers it at
  # start from BOUNCER_KEY_firewall; without it the bouncer never connects.
  ensure_secret_file crowdsec_bouncer_key_firewall openssl rand -hex 32 >/dev/null
  # Sentinel's CrowdSec account, and the optional read-only Cloudflare token.
  # sentinel-worker runs as uid 10001 and Compose keeps a secret file's owner.
  ensure_secret_file crowdsec_machine_password openssl rand -hex 32 >/dev/null
  [ -f "$SECRETS_DIR/cloudflare_events_token" ] || ( umask 077; : >"$SECRETS_DIR/cloudflare_events_token" )
  chmod 600 "$SECRETS_DIR/cloudflare_events_token"
  chown 10001:10001 "$SECRETS_DIR/crowdsec_machine_password" "$SECRETS_DIR/cloudflare_events_token"
  # Cloudflare token arrives from the wizard; store it as a file-backed secret.
  local cf_token
  cf_token="$(config_get '.cloudflare.api_token')"
  if [ -n "$cf_token" ]; then
    ( umask 077; printf '%s' "$cf_token" >"$SECRETS_DIR/cf_api_token" )
    chmod 600 "$SECRETS_DIR/cf_api_token"
  fi
  local smtp_pass
  smtp_pass="$(config_get '.smtp.password')"
  if [ -n "$smtp_pass" ]; then
    ( umask 077; printf '%s' "$smtp_pass" >"$SECRETS_DIR/smtp_password" )
  fi
  # The keys module declares smtp_password as a file-backed secret, so Compose
  # refuses to start when the file is missing. A relay that needs no password is
  # a legitimate configuration, so create it empty rather than failing the stack.
  [ -f "$SECRETS_DIR/smtp_password" ] || ( umask 077; : >"$SECRETS_DIR/smtp_password" )
  chmod 600 "$SECRETS_DIR/smtp_password"

  # Authentik API token (Decision 27): a view-only service-account token in the
  # firm's Vibe Auth Authentik, used by the worker's identity-reconciliation
  # check and by modules/mesh/setup-identity.sh. Optional - empty means the
  # check reports "not configured" and NetBird's provider is created by hand.
  # Kept as a file like the other wizard-supplied credentials; a value given on
  # this run replaces the file, a blank one leaves an earlier token in place.
  local ak_token
  ak_token="$(config_get '.identity.authentik_api_token')"
  if [ -n "$ak_token" ]; then
    ( umask 077; printf '%s' "$ak_token" >"$SECRETS_DIR/authentik_api_token" )
  fi
  [ -f "$SECRETS_DIR/authentik_api_token" ] || ( umask 077; : >"$SECRETS_DIR/authentik_api_token" )
  chmod 600 "$SECRETS_DIR/authentik_api_token"

  # Greenbone (scan module, off by default) generates its own credentials so the
  # operator never has to paste them; harmless when the module is not selected.
  ensure_secret_file greenbone_db_password    openssl rand -hex 24 >/dev/null
  ensure_secret_file greenbone_admin_password openssl rand -base64 18 >/dev/null
}

# ---------------------------------------------------------------------------
# .env writer — one merged env for the generated compose. 600 perms, root-owned.
# ---------------------------------------------------------------------------

# Keys that other tools write into .env AFTER install must survive a wizard
# re-run or an upgrade, both of which regenerate the file from scratch: the
# Vibe Appliance console's identity.sh writes VIBE_AUTH_MODE and VIBE_OIDC_*
# (Decision 27), and modules/keys/sso-mode.sh writes VAULTWARDEN_SSO_MODE and
# SSO_* (Decision 28). Read the current value back from the file being replaced.
env_keep() { # KEY [default] -> current value from the existing .env, or default
  local v
  v="$(grep -m1 "^$1=" "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
  if [ -n "$v" ]; then printf '%s' "$v"; else printf '%s' "${2:-}"; fi
}

# smtp(s)://user:pass@host:port for the app's SMTP_URL, with user and password
# percent-encoded. Values reach jq through the environment, not argv.
smtp_url() { # host port user (password read from the smtp_password secret)
  local host="$1" port="$2" user="$3" pass scheme auth=""
  [ -n "$host" ] || return 0
  pass="$(cat "$SECRETS_DIR/smtp_password" 2>/dev/null || true)"
  scheme=smtp; [ "$port" = "465" ] && scheme=smtps
  if [ -n "$user" ]; then
    auth="$(V="$user" jq -rn 'env.V|@uri')"
    [ -n "$pass" ] && auth="$auth:$(V="$pass" jq -rn 'env.V|@uri')"
    auth="$auth@"
  fi
  printf '%s://%s%s:%s' "$scheme" "$auth" "$host" "$port"
}

# gid of the host's `adm` group (4 on Debian/Ubuntu), which owns /var/log/vibe.
host_adm_gid() {
  local g
  g="$(getent group adm 2>/dev/null | cut -d: -f3)"
  printf '%s' "${g:-4}"
}

# How cloudflared talks to Cloudflare. NetBird's gRPC needs http2: over quic the
# end of each gRPC reply (its trailers) is lost and no computer can join. http2
# needs outbound TCP 7844; without it cloudflared would have no way out and every
# page would go down, so then the choice stays with cloudflared.
tunnel_protocol() {
  local r
  module_selected mesh || { printf auto; return 0; }
  for r in region1 region2; do
    if timeout 5 bash -c ": </dev/tcp/$r.v2.argotunnel.com/7844" 2>/dev/null; then printf http2; return 0; fi
  done
  log_warn "Outbound TCP port 7844 to Cloudflare did not answer, so computers cannot join the mesh (NetBird). The rest of Sentinel is not affected. Allow outbound TCP 7844 in the firewall, then: sudo bash $INSTALLER_ROOT/modules/module.sh enable mesh"
  printf auto
}

write_env_file() {
  mkdir -p "$SENTINEL_ETC"
  local domain mesh_bind smtp_host smtp_port smtp_user smtp_from vw_mode vw_domain vibe_auth_url old_umask
  domain="$(config_get '.firm.domain')"
  vibe_auth_url="$(config_get '.identity.vibe_auth_url')"
  vibe_auth_url="${vibe_auth_url%/}"
  mesh_bind="$(config_get '.network.mesh_bind_ip' '127.0.0.1')"
  smtp_host="$(config_get '.smtp.host')"
  smtp_port="$(config_get '.smtp.port' '587')"
  smtp_user="$(config_get '.smtp.username')"
  smtp_from="$(config_get '.smtp.from' "sentinel@${domain}")"
  vw_mode="$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')"
  # DOMAIN follows the published mode (plan §2.2): both modes use vault.<domain>;
  # what differs is how the hostname is published (tunnel vs mesh-only DNS).
  vw_domain="https://vault.${domain}"

  # secret_value runs inside $(...) below, where its die cannot stop the
  # writer - so every secret the file needs is checked here first.
  local s
  for s in pg_password app_db_password wazuh_api_password wazuh_enrollment_pw \
           wazuh_indexer_password wazuh_dashboard_password            session_secret ingest_token sentinel_data_key \
           restic_password vibe_print_secret \
           greenbone_db_password greenbone_admin_password; do
    secret_value "$s" >/dev/null
  done

  # The file holds every credential: create it 600 from the first byte.
  old_umask="$(umask)"
  umask 077
  rm -f "$SENTINEL_ENV_FILE.tmp"
  {
    echo "# Generated by vibe-sentinel-installer $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "# chmod 600 — FIM-monitored (SENT-H-001). Do not hand-edit; re-run the wizard."
    echo "SENTINEL_MODULES_DIR=$SENTINEL_ETC/modules"
    echo "SENTINEL_DATA_DIR=/var/lib/vibe-sentinel"
    echo "SENTINEL_DOMAIN=$domain"
    echo "MESH_BIND_IP=$mesh_bind"
    echo "TZ=$(config_get '.firm.timezone' 'America/Chicago')"
    echo ""
    echo "# --- Postgres (single instance; databases sentinel/vaultwarden) ---"
    echo "POSTGRES_USER=sentinel"
    echo "POSTGRES_PASSWORD=$(secret_value pg_password)"
    echo "# sentinel-api and sentinel-worker connect as this non-superuser role."
    echo "SENTINEL_APP_DB_PASSWORD=$(secret_value app_db_password)"
    echo ""
    echo "# --- Identity (Decision 27: Vibe Auth owns the one Authentik; Sentinel deploys none) ---"
    echo "VIBE_AUTH_URL=$vibe_auth_url"
    # Rendered literally rather than as a VIBE_AUTH_URL reference: the compose
    # dotenv parser would expand one, but sso-mode.sh and the mesh renderer
    # read this file with grep and need the finished value.
    echo "IDENTITY_ISSUER_BASE=${vibe_auth_url}/auth"
    echo "AUTHENTIK_API_URL=${vibe_auth_url}/auth"
    # Optional: empty means "not configured".
    echo "AUTHENTIK_API_TOKEN=$(cat "$SECRETS_DIR/authentik_api_token" 2>/dev/null || true)"
    echo "# NetBird, for the Firm network page. Empty until modules/mesh/pair-appliance.sh has a token."
    echo "NETBIRD_API_URL=https://nb.${domain}"
    echo "NETBIRD_API_TOKEN=$(cat "$SECRETS_DIR/netbird_api_token" 2>/dev/null || true)"
    echo "# Written by the Appliance console (identity.sh register) or by hand — see Vibe-Sentinel docs/sso.md"
    echo "VIBE_AUTH_MODE=$(env_keep VIBE_AUTH_MODE)"
    echo "VIBE_OIDC_ISSUER=$(env_keep VIBE_OIDC_ISSUER)"
    echo "VIBE_OIDC_CLIENT_ID=$(env_keep VIBE_OIDC_CLIENT_ID)"
    echo "VIBE_OIDC_CLIENT_SECRET=$(env_keep VIBE_OIDC_CLIENT_SECRET)"
    echo "VIBE_OIDC_PUBLIC_URL=$(env_keep VIBE_OIDC_PUBLIC_URL "https://sentinel.${domain}")"
    echo "VIBE_OIDC_INTERNAL_BASE=$(env_keep VIBE_OIDC_INTERNAL_BASE)"
    echo "VAULTWARDEN_SSO_MODE=$(env_keep VAULTWARDEN_SSO_MODE off)"
    echo ""
    echo "# --- SMTP relay (wizard-collected; preflight-verified) ---"
    echo "SMTP_HOST=$smtp_host"
    echo "SMTP_PORT=$smtp_port"
    echo "SMTP_USERNAME=$smtp_user"
    echo "SMTP_FROM=$smtp_from"
    echo "# The Sentinel app reads one URL (Vaultwarden reads the parts above)."
    echo "SMTP_URL=$(smtp_url "$smtp_host" "$smtp_port" "$smtp_user")"
    echo "ALERT_EMAIL_TO=$(config_get '.notifications.alert_email_to' "$(config_get '.firm.qi_email')")"
    echo ""
    echo "# --- Wazuh ---"
    echo "WAZUH_API_USER=wazuh-wui"
    echo "WAZUH_API_PASSWORD=$(secret_value wazuh_api_password)"
    echo "WAZUH_ENROLLMENT_PASSWORD=$(secret_value wazuh_enrollment_pw)"
    echo "INDEXER_PASSWORD=$(secret_value wazuh_indexer_password)"
    echo "DASHBOARD_PASSWORD=$(secret_value wazuh_dashboard_password)"
    echo ""
    echo "# --- Sentinel app (the API refuses to start in production without these) ---"
    echo "SESSION_SECRET=$(secret_value session_secret)"
    echo "INGEST_TOKEN=$(secret_value ingest_token)"
    echo "SENTINEL_DATA_KEY=$(secret_value sentinel_data_key)"
    echo "SENTINEL_AI_MODE=$(config_get '.modules.ai.mode' 'local')"
    echo "# The host's adm group: sentinel-api joins it to write /var/log/vibe/sentinel-auth.log."
    echo "HOST_ADM_GID=$(host_adm_gid)"
    echo ""
    echo "# --- CrowdSec (edge module) ---"
    echo "CROWDSEC_BOUNCER_KEY_FIREWALL=$(secret_value crowdsec_bouncer_key_firewall)"
    echo "# Shown as the host of a refused connection; the zone is set by connect-cloudflare-events.sh."
    echo "SENTINEL_HOST_NAME=$(hostname -s 2>/dev/null || echo server)"
    echo "CLOUDFLARE_ZONE_ID=$(env_keep CLOUDFLARE_ZONE_ID)"
    echo ""
    echo "# --- ntfy (publish-only token for sentinel-worker; empty until install.sh provisions it) ---"
    echo "NTFY_TOKEN=$(cat "$SECRETS_DIR/ntfy_token" 2>/dev/null || true)"
    echo ""
    echo "# --- Cloudflare Tunnel connector (empty until install.sh provisions the tunnel) ---"
    echo "TUNNEL_TRANSPORT_PROTOCOL=$(tunnel_protocol)"
    echo "TUNNEL_TOKEN=$(cat "$SECRETS_DIR/tunnel_token" 2>/dev/null || true)"
    echo ""
    echo "# --- Vaultwarden (keys module) ---"
    echo "VAULTWARDEN_MODE=$vw_mode"
    echo "VAULTWARDEN_DOMAIN=$vw_domain"
    echo "EVENTS_DAYS_RETAIN=$(config_get '.modules.keys.events_days_retain' '1095')"
    # SSO_* lines exist only while VAULTWARDEN_SSO_MODE is mixed/sso_only; they
    # are owned by modules/keys/sso-mode.sh and carried over verbatim.
    grep -E '^SSO_[A-Z_]+=' "$SENTINEL_ENV_FILE" 2>/dev/null || true
    echo ""
    echo "# --- Backups (core built-in restic, profile no-vault) ---"
    echo "RESTIC_PASSWORD=$(secret_value restic_password)"
    echo "RESTIC_REPOSITORY=$(config_get '.backup.restic_repository' '/var/lib/vibe-sentinel/restic-repo')"
    echo "BACKUP_WINDOW=$(config_get '.firm.backup_window' '01:00-03:00')"
    echo ""
    echo "# --- Print module (ghcr.io/kisaesdevlab/vibe-printer) ---"
    echo "VIBE_PRINT_SECRET=$(secret_value vibe_print_secret)"
    echo "PRINT_JOB_RETENTION_DAYS=$(config_get '.modules.print.job_retention_days' '30')"
    echo "PRINT_AUDIT_RETENTION_DAYS=$(config_get '.modules.print.audit_retention_days' '365')"
    # Labels each print job as on-premises or not in the audit log, and scopes
    # printer-network-policy.sh. It does not gate anything: every job prints on
    # submission (held/PIN release withdrawn, build plan v1.7 §11 R26).
    echo "ONSITE_SUBNETS=$(config_get '.firm.onsite_subnets_csv')"
    echo ""
    echo "# --- Scan module (Greenbone; off by default, loopback only) ---"
    echo "GREENBONE_DB_PASSWORD=$(secret_value greenbone_db_password)"
    echo "GREENBONE_ADMIN_PASSWORD=$(secret_value greenbone_admin_password)"
    echo "GREENBONE_SCAN_TARGETS=$(config_get '.modules.scan.targets_csv')"
    echo "GREENBONE_SCAN_SCHEDULE=$(config_get '.modules.scan.schedule')"
    echo ""
    echo "# --- Falco (preflight kernel/BTF result) ---"
    echo "FALCO_PRIVILEGED_FALLBACK=$(config_get '.preflight.falco_privileged_fallback' 'false')"
    echo ""
    echo "# --- Image pins from versions/manifest.json (digest-pinned once Phase 0 pins land) ---"
    emit_image_env
  } >"$SENTINEL_ENV_FILE.tmp"
  umask "$old_umask"
  chmod 600 "$SENTINEL_ENV_FILE.tmp"
  mv "$SENTINEL_ENV_FILE.tmp" "$SENTINEL_ENV_FILE"
  chown root:root "$SENTINEL_ENV_FILE"
  log_ok ".env written to $SENTINEL_ENV_FILE (mode 600)"
}

# ---------------------------------------------------------------------------
# Docker secrets. Compose (non-swarm) consumes file-backed secrets; the
# generated compose maps these under the top-level `secrets:` key.
# ---------------------------------------------------------------------------
write_docker_secrets() {
  generate_core_secrets
  log_ok "Docker secrets materialized under $SECRETS_DIR (mode 600, dir 700)"
}
