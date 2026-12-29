#!/usr/bin/env bash
# modules/mesh/healthcheck.sh
set -uo pipefail
COMPOSE="${SENTINEL_COMPOSE:-/etc/vibe-sentinel/compose.yml}"
ENVF="${SENTINEL_ENV_FILE:-/etc/vibe-sentinel/.env}"
ok=0
# shellcheck source=../../lib/health.sh
. "${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}/lib/health.sh"
for svc in netbird-management netbird-signal netbird-dashboard; do
  cid="$(docker compose -f "$COMPOSE" --env-file "$ENVF" ps -q "$svc" 2>/dev/null | head -n1)"
  if [ -z "$cid" ] || [ "$(docker inspect -f '{{.State.Status}}' "$cid")" != "running" ]; then
    echo "FAIL $svc"; ok=1
  elif container_restart_looping "$cid"; then
    echo "FAIL $svc (keeps restarting)"; ok=1
  elif health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$cid")"; [ "${health:-healthy}" != "healthy" ]; then
    echo "FAIL $svc ($health)"; ok=1
  else
    echo "OK   $svc"
  fi
done
if [ "$ok" -ne 0 ] && ! SENTINEL_ENV_FILE="$ENVF" mesh_identity_ready; then
  echo "     NetBird cannot start until its sign-in entry exists in Vibe Auth's Authentik."
  echo "     Its steps: sudo bash /etc/vibe-sentinel/modules/mesh/setup-identity.sh"
  echo "     Then: sudo bash ${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}/modules/module.sh enable mesh"
fi
# Relay only if enabled
if jq -e '.modules.mesh.relay_enabled == true' /etc/vibe-sentinel/config.json >/dev/null 2>&1; then
  if docker ps --format '{{.Names}}' | grep -q netbird-relay; then
    echo "OK   netbird-relay (opt-in enabled)"
  else
    echo "FAIL netbird-relay (enabled but not running)"; ok=1
  fi
fi
exit "$ok"
