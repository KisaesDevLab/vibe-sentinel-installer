#!/usr/bin/env bash
# modules/edge/uninstall.sh — removes CrowdSec containers and the Cloudflare
# Worker routes deployed by cloudflare-worker-bouncer.sh.
set -euo pipefail
SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
COMPOSE="${SENTINEL_COMPOSE:-$SENTINEL_ETC/compose.yml}"
ENVF="${SENTINEL_ENV_FILE:-$SENTINEL_ETC/.env}"

docker compose -f "$COMPOSE" --env-file "$ENVF" rm -sf crowdsec cs-firewall-bouncer sentinel-block-log || true

# The line that kept refused connections out of kern.log (lib/crowdsec.sh).
if [ -e /etc/rsyslog.d/10-vibe-sentinel.conf ]; then
  rm -f /etc/rsyslog.d/10-vibe-sentinel.conf
  systemctl try-restart rsyslog 2>/dev/null || true
fi

# Remove the Worker + routes if credentials are still present.
if [ -f "$SENTINEL_ETC/secrets/cf_api_token" ]; then
  TOKEN="$(cat "$SENTINEL_ETC/secrets/cf_api_token")"
  DOMAIN="$(jq -r '.firm.domain' "$SENTINEL_ETC/config.json" 2>/dev/null || true)"
  if [ -n "${DOMAIN:-}" ]; then
    ACCOUNT_ID="$(curl -sS -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") "https://api.cloudflare.com/client/v4/zones?name=$DOMAIN" | jq -r '.result[0].account.id // empty')"
    [ -n "$ACCOUNT_ID" ] && curl -sS -X DELETE \
      -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") \
      "https://api.cloudflare.com/client/v4/accounts/$ACCOUNT_ID/workers/scripts/crowdsec-bouncer-sentinel" >/dev/null || true
  fi
fi
echo "edge module removed."
