#!/usr/bin/env bash
# modules/core/healthcheck.sh — module-level health probe used by install.sh
# re-runs, upgrade.sh, and operators. Exit 0 = healthy.
set -uo pipefail
COMPOSE="${SENTINEL_COMPOSE:-/etc/vibe-sentinel/compose.yml}"
ENVF="${SENTINEL_ENV_FILE:-/etc/vibe-sentinel/.env}"

ok=0
for svc in sentinel-db sentinel-redis sentinel-api sentinel-web \
           sentinel-certs cloudflared ntfy wazuh-indexer wazuh-manager wazuh-dashboard; do
  cid="$(docker compose -f "$COMPOSE" --env-file "$ENVF" ps -q "$svc" 2>/dev/null | head -n1)"
  if [ -z "$cid" ]; then echo "FAIL $svc: not running"; ok=1; continue; fi
  state="$(docker inspect -f '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid")"
  case "$state" in
    running/healthy|running/none) echo "OK   $svc ($state)" ;;
    *) echo "FAIL $svc ($state)"; ok=1 ;;
  esac
done
if [ -s /var/lib/vibe-sentinel/certs/live/wildcard.crt ]; then
  echo "OK   wildcard certificate present"
elif [ "$(jq -r '.modules.keys.vaultwarden_mode // "tunnel"' "${SENTINEL_CONFIG:-/etc/vibe-sentinel/config.json}" 2>/dev/null)" = "mesh_only" ] \
     || grep -qE '^UPTIME_KUMA_SSL_CERT=.+' "$ENVF" 2>/dev/null; then
  echo "FAIL wildcard certificate missing (sentinel-certs)"; ok=1
else
  echo "WARN no wildcard certificate yet; nothing in this setup needs it (sentinel-certs keeps trying)"
fi
exit "$ok"
