#!/usr/bin/env bash
# modules/edge/connect-cloudflare-events.sh — show the requests Cloudflare
# refused on Sentinel's Blocks page. Optional.
#
# Asks for a Cloudflare token that can only READ analytics, checks it against
# your domain, stores it as a Docker secret and restarts sentinel-worker. The
# installer's own Cloudflare token is not used: it can change DNS and sign-in.
#
# Safe to run again: the token is replaced.
# Undo: sudo bash modules/edge/connect-cloudflare-events.sh --disconnect
#   (then delete the token in Cloudflare; events already recorded stay)
#
# Usage: connect-cloudflare-events.sh [--disconnect]
set -euo pipefail

INSTALLER_ROOT="${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}"
[ -f "$INSTALLER_ROOT/lib/common.sh" ] || INSTALLER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export INSTALLER_ROOT
# shellcheck source=../../lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=../../lib/secrets.sh
. "$INSTALLER_ROOT/lib/secrets.sh"
# shellcheck source=../../lib/compose-merge.sh
. "$INSTALLER_ROOT/lib/compose-merge.sh"
# shellcheck source=../../lib/cloudflare.sh
. "$INSTALLER_ROOT/lib/cloudflare.sh"

SELF="sudo bash $INSTALLER_ROOT/modules/edge/connect-cloudflare-events.sh"
DISCONNECT=0
case "${1:-}" in
  "") ;;
  --disconnect) DISCONNECT=1 ;;
  --help|-h) sed -n '2,15p' "$0"; exit 0 ;;
  *) die "Unknown argument: $1" "Run with --help for usage." ;;
esac

require_root
require_cmd jq
require_cmd curl
if [ ! -s "$SENTINEL_COMPOSE" ] || [ ! -s "$SENTINEL_ENV_FILE" ]; then
  die "Sentinel is not installed on this server, so there is nothing to connect. Nothing was changed." \
    "Finish the install first, then: $SELF"
fi
SELECTED_MODULES="$(jq -r '.modules.selected | join(" ")' "$SENTINEL_CONFIG")"
export SELECTED_MODULES
module_selected edge || die "The edge module (CrowdSec) is off, and the Blocks page needs it. Nothing was changed." \
  "Turn it on: sudo bash $INSTALLER_ROOT/modules/module.sh enable edge , then: $SELF"

apply() { # zone-id token
  ( umask 077; printf '%s' "$2" >"$SECRETS_DIR/cloudflare_events_token" )
  chown 10001:10001 "$SECRETS_DIR/cloudflare_events_token"
  sed -i '/^CLOUDFLARE_ZONE_ID=/d' "$SENTINEL_ENV_FILE"
  printf 'CLOUDFLARE_ZONE_ID=%s\n' "$1" >>"$SENTINEL_ENV_FILE"
  merge_compose
  compose_cmd up -d --no-deps --force-recreate sentinel-worker
}

if [ "$DISCONNECT" = 1 ]; then
  apply "" ""
  log_ok "Cloudflare's refused requests are no longer read. Delete the token in Cloudflare too (My Profile > API Tokens)."
  exit 0
fi

DOMAIN="$(config_get '.firm.domain')"
cat <<EOF

Make a read-only token in Cloudflare:
  1. dash.cloudflare.com > My Profile > API Tokens > Create Token > Create Custom Token
  2. Permissions:    Zone  |  Analytics  |  Read
  3. Zone Resources: Include  |  Specific zone  |  $DOMAIN
  4. Continue to summary > Create Token, and copy it

EOF
printf 'Paste the token (it will not be shown), then press Enter: '
IFS= read -rs TOKEN </dev/tty || TOKEN=""
echo
TOKEN="$(printf '%s' "$TOKEN" | tr -d '[:space:]')"
[ -n "$TOKEN" ] || die "No token was entered. Nothing was changed." "Run it again: $SELF"

# The zone's id comes from the installer's token; the new one cannot list zones.
CF_API_TOKEN="$(cat "$SECRETS_DIR/cf_api_token" 2>/dev/null || true)"; export CF_API_TOKEN
cf_discover_zone "$DOMAIN"

QUERY='query ($z: string!, $s: Time!) { viewer { zones(filter: {zoneTag: $z}) { e: firewallEventsAdaptive(filter: {datetime_geq: $s}, limit: 1, orderBy: [datetime_DESC]) { datetime } } } }'
RESP="$(jq -nc --arg q "$QUERY" --arg z "$CF_ZONE_ID" --arg s "$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)" '{query: $q, variables: {z: $z, s: $s}}' \
  | curl -sS --max-time 30 -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") -H 'Content-Type: application/json' -d @- \
      https://api.cloudflare.com/client/v4/graphql || true)"
if ! printf '%s' "$RESP" | jq -e '(.errors // []) == [] and (.data.viewer.zones | length) == 1' >/dev/null 2>&1; then
  WHY="$(printf '%s' "$RESP" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null | head -c 300 || true)"
  die "Cloudflare did not accept that token for $DOMAIN: ${WHY:-no usable answer}. Nothing was changed." \
    "Check the token has Zone > Analytics > Read and that $DOMAIN is the chosen zone. If Cloudflare still refuses it, make one with Account > Account Analytics > Read instead. Then: $SELF"
fi

apply "$CF_ZONE_ID" "$TOKEN"
log_ok "Connected. Requests Cloudflare refuses appear on the Blocks page within two minutes."
