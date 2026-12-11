#!/usr/bin/env bash
# modules/core/apply-identity.sh — apply the single sign-on settings that the
# Vibe Appliance wrote into /etc/vibe-sentinel/.env (Decision 27).
#
# The Appliance registers Sentinel with the Vibe Auth broker and writes
# VIBE_AUTH_MODE and the VIBE_OIDC_* block into .env (lib/secrets.sh keeps
# them across wizard re-runs and upgrades). .env alone changes nothing: the
# merged compose file has every value interpolated in. This re-merges it,
# recreates ONLY sentinel-api, waits for it to be healthy, and checks the
# values reached the container. It never prints a value.
#
# Usage:
#   apply-identity.sh               apply .env's identity settings
#   apply-identity.sh --container   print the sentinel-api container id
#                                   (the Appliance runs the break-glass CLI in it)
set -euo pipefail

SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
INSTALLER_ROOT="${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}"
[ -f "$INSTALLER_ROOT/lib/common.sh" ] || INSTALLER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=../../lib/health.sh
. "$INSTALLER_ROOT/lib/health.sh"
# shellcheck source=../../lib/compose-merge.sh
. "$INSTALLER_ROOT/lib/compose-merge.sh"

SERVICE="sentinel-api"
KEYS="VIBE_AUTH_MODE VIBE_OIDC_ISSUER VIBE_OIDC_CLIENT_ID VIBE_OIDC_CLIENT_SECRET VIBE_OIDC_PUBLIC_URL VIBE_OIDC_INTERNAL_BASE"

case "${1:-}" in
  --container)
    [ -s "$SENTINEL_COMPOSE" ] || die "Sentinel is not installed here ($SENTINEL_COMPOSE is missing)." \
      "Install Sentinel first (Set up Sentinel in the Appliance console, or: sudo bash $INSTALLER_ROOT/install.sh)."
    compose_cmd ps -q "$SERVICE" 2>/dev/null | head -n1
    exit 0 ;;
  "") ;;
  --help|-h) sed -n '2,15p' "$0"; exit 0 ;;
  *) die "Unknown argument: $1" "Run with --help for usage." ;;
esac

require_root
require_cmd jq
[ -s "$SENTINEL_CONFIG" ] || die "No Sentinel config at $SENTINEL_CONFIG." \
  "Sentinel is not installed on this host. Install it first, then register it for single sign-on."
[ -s "$SENTINEL_ENV_FILE" ] || die "No $SENTINEL_ENV_FILE." "Re-run the installer: sudo bash $INSTALLER_ROOT/install.sh"

mode="$(grep -m1 '^VIBE_AUTH_MODE=' "$SENTINEL_ENV_FILE" | cut -d= -f2- || true)"
case "$mode" in
  ""|local|both|oidc_only) ;;
  *) die "VIBE_AUTH_MODE in $SENTINEL_ENV_FILE is '$mode'." \
       "It must be local, both or oidc_only (or empty, which Sentinel treats as both). Set it from the Appliance console's Single sign-on panel." ;;
esac

SELECTED_MODULES="$(jq -r '.modules.selected | join(" ")' "$SENTINEL_CONFIG")"
export SELECTED_MODULES

merge_compose
compose_cmd up -d --force-recreate --no-deps "$SERVICE"
wait_healthy "Sentinel API" 180 \
  "The Sentinel API did not come back healthy after the single sign-on change. Check: sudo docker compose -p vibe-sentinel logs $SERVICE --tail 100. To go back to local sign-in: sudo vibe identity disable sentinel-core" \
  check_container_healthy "$SERVICE"

# The values in .env must be the ones the container runs with. Compared,
# never printed: the client id is not secret, but the same code path would
# be one edit away from printing one that is.
cid="$(compose_cmd ps -q "$SERVICE" 2>/dev/null | head -n1)"
container_env="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null || true)"
for k in $KEYS; do
  want="$(grep -m1 "^$k=" "$SENTINEL_ENV_FILE" | cut -d= -f2- || true)"
  have="$(printf '%s\n' "$container_env" | grep -m1 "^$k=" | cut -d= -f2- || true)"
  [ "$want" = "$have" ] || die "$k did not reach the $SERVICE container." \
    "Compare $SENTINEL_ENV_FILE with: sudo docker inspect $cid (Config.Env). modules/core/compose.yml must pass $k through; re-run this script."
done
log_ok "Single sign-on settings applied to $SERVICE (mode: ${mode:-both})."
