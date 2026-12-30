#!/usr/bin/env bash
# modules/mesh/setup-cloudflare.sh — the §2.2 NetBird bootstrap path.
#
# Two things must be true or the mesh will not work, and both are installer
# responsibilities (plan §2.2):
#   1. Zone gRPC proxying enabled AND tunnel ingress for nb./nb-signal. sets
#      http2Origin: true and an https origin → done by lib/cloudflare.sh at install
#      (re-verified here).
#   2. Cloudflare Access BYPASS policies on the machine-facing endpoints —
#      peers and clients must reach them BEFORE they are on the mesh, and
#      NetBird clients cannot complete an interactive Access login:
#        nb.<domain>            (management gRPC/API)
#        nb-signal.<domain>     (signal gRPC)
#      Dashboards (nb-admin., wazuh., sentinel.) STAY behind Access. CrowdSec
#      + Cloudflare WAF rate-limit the bypassed endpoints; the bypass list
#      itself is watched by SENT-V-SENT-001.
#
# The OIDC endpoints NetBird uses (/application/o/*, /.well-known/*) are NOT
# on this list any more: they live on the Vibe Appliance host under
# IDENTITY_ISSUER_BASE (Decisions 27/29), which serves them without Access,
# so there is no Sentinel-side bypass to create. setup-identity.sh creates
# the provider itself.
set -euo pipefail

SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
INSTALLER_ROOT="${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}"
[ -f "$INSTALLER_ROOT/lib/common.sh" ] || INSTALLER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/vibe-sentinel-installer"
# shellcheck source=../../lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=../../lib/secrets.sh
. "$INSTALLER_ROOT/lib/secrets.sh"
# shellcheck source=../../lib/cloudflare.sh
. "$INSTALLER_ROOT/lib/cloudflare.sh"

DOMAIN="$(config_get '.firm.domain')"
cf_discover_zone "$DOMAIN"

# 1. Re-verify gRPC + ingress (idempotent; created at install). The ingress is
#    sent again so that an install made with older settings gets the current ones.
#    install.sh has just sent it, and passes TUNNEL_ID to say so.
cf_enable_grpc
if [ -z "${TUNNEL_ID:-}" ]; then
  TUNNEL_ID="$(cf_ensure_tunnel "vibe-sentinel-$(printf '%s' "$DOMAIN" | tr '.' '-')")"
  cf_configure_tunnel_ingress "$TUNNEL_ID" "$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')"
fi

# 2. Access BYPASS policies for machine-facing endpoints only
cf_bypass_machine_endpoint "NetBird Management (machine)" "nb.$DOMAIN"
cf_bypass_machine_endpoint "NetBird Signal (machine)"     "nb-signal.$DOMAIN"

# Dashboards remain behind Access (created at install by install.sh):
#   sentinel.$DOMAIN, wazuh.$DOMAIN, nb-admin.$DOMAIN
log_ok "Mesh bootstrap path configured: http2Origin ingress, Access bypass on machine endpoints only."
log    "The bypass list is monitored — any change raises SENT-V-SENT-001."

# 3. Render management.json placeholders (idempotent): the firm domain and
#    the issuer base of the firm's Authentik, read from the generated .env.
MGMT_JSON="$SENTINEL_ETC/modules/mesh/management.json"
ISSUER_BASE="$(grep -m1 '^IDENTITY_ISSUER_BASE=' "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
[ -n "$ISSUER_BASE" ] || die "IDENTITY_ISSUER_BASE is missing from $SENTINEL_ENV_FILE." \
  "Decision 27: NetBird authenticates against the firm's Authentik, served by Vibe Auth. Re-run the installer so the wizard records the Vibe Auth URL."
RENDERED=0
if grep -q '__SENTINEL_DOMAIN__' "$MGMT_JSON" 2>/dev/null; then
  sed -i "s/__SENTINEL_DOMAIN__/$DOMAIN/g" "$MGMT_JSON"; RENDERED=1
fi
if grep -q '__IDENTITY_ISSUER_BASE__' "$MGMT_JSON" 2>/dev/null; then
  sed -i "s|__IDENTITY_ISSUER_BASE__|$ISSUER_BASE|g" "$MGMT_JSON"; RENDERED=1
fi
[ "$RENDERED" -eq 0 ] || \
  log_ok "management.json rendered for $DOMAIN with issuer $ISSUER_BASE/application/o/netbird/ (restart netbird-management to pick it up)"
