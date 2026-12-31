#!/usr/bin/env bash
# modules/mesh/pair-appliance.sh - make a code that connects another Vibe
# Appliance to this Sentinel.
#
#   sudo bash /opt/vibe-sentinel-installer/modules/mesh/pair-appliance.sh [--name <label>]
#
# The first run also joins this server to its own mesh and moves the services that
# listen there. After that it only makes a code: one appliance, one day.
#
# Idempotency: every step looks first. Run it again after a failure, or for another
#   code. A code that was never used stops working after a day by itself.
# Reverse: remove the appliance under Peers in https://nb-admin.<domain>. This
#   server leaves the mesh with `sudo netbird down`.
# The code holds the key and the enrolment password. It is printed on the screen
#   and written nowhere.
set -euo pipefail

INSTALLER_ROOT="${INSTALLER_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
[ -f "$INSTALLER_ROOT/lib/common.sh" ] || INSTALLER_ROOT=/opt/vibe-sentinel-installer
# shellcheck source=../../lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=../../lib/health.sh
. "$INSTALLER_ROOT/lib/health.sh"
# shellcheck source=../../lib/secrets.sh
. "$INSTALLER_ROOT/lib/secrets.sh"
# shellcheck source=../../lib/compose-merge.sh
. "$INSTALLER_ROOT/lib/compose-merge.sh"
# shellcheck source=../../lib/cloudflare.sh
. "$INSTALLER_ROOT/lib/cloudflare.sh"
# shellcheck source=../../lib/mesh.sh
. "$INSTALLER_ROOT/lib/mesh.sh"

pairing_code() { # setup-key wazuh-host wazuh-password
  # Values reach jq through the environment, not argv.
  printf 'VSP1-'
  K="$1" W="$2" P="$3" jq -nc --arg m "$(nb_url)" '{m: $m, k: env.K, w: env.W, p: env.P}' | base64 -w0 | tr '+/' '-_' | tr -d '='
}

main() {
  local name="appliance" domain tunnel key password code
  while [ $# -gt 0 ]; do
    case "$1" in
      --name) name="${2:?--name needs a value}"; shift 2 ;;
      *) die "Unknown argument: $1" "Usage: sudo bash modules/mesh/pair-appliance.sh [--name <label>]" ;;
    esac
  done
  require_root
  require_cmd jq
  [ -f "$SENTINEL_CONFIG" ] || die "Sentinel is not installed on this server." \
    "Run this on the Sentinel server, not on the appliance you want to connect."
  SELECTED_MODULES="$(jq -r '.modules.selected | join(" ")' "$SENTINEL_CONFIG")"; export SELECTED_MODULES
  module_selected mesh || die "The private network (NetBird) is off, and other servers can only reach Sentinel through it." \
    "Turn it on: sudo bash $INSTALLER_ROOT/modules/module.sh enable mesh"
  check_container_healthy netbird-management || die "NetBird is not running on this server." \
    "Look, then start it: sudo bash $INSTALLER_ROOT/modules/module.sh enable mesh"
  password="$(grep -m1 '^WAZUH_ENROLLMENT_PASSWORD=' "$SENTINEL_ENV_FILE" | cut -d= -f2- || true)"
  [ -n "$password" ] || die "There is no WAZUH_ENROLLMENT_PASSWORD in $SENTINEL_ENV_FILE." \
    "Run the Sentinel setup again; it writes that file anew."

  nb_token_works || nb_ask_token || die "Without a working NetBird token there is no code." \
    "Run this again when you have one."
  mesh_join_host
  if [ "$(config_get '.network.mesh_bind_ip')" != "$(mesh_ip)" ] || [ ! -f "$MESH_SYSCTL" ]; then
    domain="$(config_get '.firm.domain')"
    cf_discover_zone "$domain"
    tunnel="$(cf_ensure_tunnel "vibe-sentinel-$(printf '%s' "$domain" | tr '.' '-')")"
    mesh_rebind "$tunnel" "$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')"
  fi
  # Sentinel's Firm network page reads NetBird with the same token.
  if ! grep -q "^NETBIRD_API_TOKEN=nbp_" "$SENTINEL_ENV_FILE"; then
    write_env_file
    compose_cmd up -d --no-deps sentinel-worker
  fi
  wait_healthy "Monitoring answers on the mesh" 180 \
    "The monitoring manager is not listening on $(mesh_ip):1515. Look: sudo docker compose -p vibe-sentinel logs --tail 30 wazuh-manager" \
    check_tcp_open "$(mesh_ip)" 1515
  nb_ensure_reporting_policy || log_warn "NetBird's rule for ports 1514 and 1515 could not be made. It is only needed if you removed NetBird's Default policy."
  key="$(nb_setup_key "$name" vibe-appliances 24 1)" || die "NetBird did not make a key." \
    "Is the token's user an Admin? Look: sudo docker compose -p vibe-sentinel logs --tail 30 netbird-management"
  code="$(pairing_code "$key" "$(mesh_ip)" "$password")"
  log_ok "Code made for '$name'"
  cat <<EOF

  Pairing code, for one appliance, for one day:

$code

  On the other appliance: its console > Apps > Security & Compliance >
  "Connect this box to the firm's Sentinel", paste the code, Connect.

  Treat it like a password: do not e-mail it.

EOF
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
