#!/usr/bin/env bash
# lib/mesh.sh - what the installer does through the firm's own NetBird: ask it for
# groups and one-time keys, and make this server a member of the mesh.
# Needs lib/common.sh. mesh_rebind also needs secrets.sh, compose-merge.sh,
# health.sh and cloudflare.sh.
# shellcheck shell=bash

NB_TOKEN_FILE="${NB_TOKEN_FILE:-${SECRETS_DIR:-$SENTINEL_ETC/secrets}/netbird_api_token}"
MESH_SYSCTL="${MESH_SYSCTL:-/etc/sysctl.d/60-vibe-sentinel-mesh.conf}"
nb_url() { printf 'https://nb.%s' "$(config_get '.firm.domain')"; }

# Prints the answer; fails on anything but success, with NB_STATUS set in the
# caller's shell only when called without $( ). The token goes through stdin, never
# through the process list.
nb_api() { # METHOD path [json-body]
  local out code
  [ -s "$NB_TOKEN_FILE" ] || return 1
  out="$(printf 'header = "Authorization: Token %s"\n' "$(tr -d '\r\n' <"$NB_TOKEN_FILE")" \
    | curl -sS --max-time 30 -K - -X "$1" -H 'Content-Type: application/json' ${3:+--data "$3"} \
        -w '\n%{http_code}' "$(nb_url)$2" 2>/dev/null)" || return 1
  code="${out##*$'\n'}"
  printf '%s' "${out%$'\n'*}"
  case "$code" in 2??) return 0 ;; *) return 1 ;; esac
}

nb_token_works() { nb_api GET /api/groups 2>/dev/null | jq -e 'type == "array"' >/dev/null 2>&1; }

# NetBird has no way to make the first token by itself, so a person makes it once.
nb_ask_token() {
  local domain t tries=0
  domain="$(config_get '.firm.domain')"
  cat >&2 <<EOF

  Sentinel needs a key to your NetBird, once, so that it can make join codes.

    1. Open https://nb-admin.$domain and sign in. The first person to sign in
       becomes the owner; that should be you.
    2. Team (or Users) > Service Users > Create Service User.
       Name: sentinel    Role: Admin
    3. Open that user > Create Access Token. Name: sentinel    Expires in: 365 days
    4. Copy the token (it starts with nbp_ and is shown once) and paste it below.
       Nothing appears while you paste.

EOF
  while [ "$tries" -lt 3 ]; do
    tries=$((tries + 1))
    printf '  Token: ' >&2
    IFS= read -rs t || { printf '\n' >&2; return 1; }
    printf '\n' >&2
    t="$(printf '%s' "$t" | tr -d '[:space:]')"
    if ! printf '%s' "$t" | grep -Eq '^nbp_[A-Za-z0-9]{36}$'; then
      log_warn "That is not a NetBird access token. It starts with nbp_ and is 40 characters long."
      continue
    fi
    ( umask 077; printf '%s' "$t" >"$NB_TOKEN_FILE.new" )
    if NB_TOKEN_FILE="$NB_TOKEN_FILE.new" nb_token_works; then
      mv "$NB_TOKEN_FILE.new" "$NB_TOKEN_FILE"
      log_ok "NetBird accepted the token; it is kept in $NB_TOKEN_FILE"
      return 0
    fi
    rm -f "$NB_TOKEN_FILE.new"
    log_warn "NetBird at $(nb_url) did not accept that token. Was it copied whole, and is the user's role Admin?"
  done
  return 1
}

nb_group_id() { # name -> id; made when missing
  local id
  id="$(nb_api GET /api/groups | jq -r --arg n "$1" '[.[] | select(.name == $n)][0].id // empty')" || return 1
  [ -n "$id" ] || id="$(nb_api POST /api/groups "$(jq -nc --arg n "$1" '{name: $n}')" | jq -r '.id // empty')"
  [ -n "$id" ] && printf '%s' "$id"
}

# NetBird takes 1 to 365 days, and group ids rather than names.
nb_setup_key() { # name group hours uses -> the key
  local gid hours="$3" key
  gid="$(nb_group_id "$2")" || return 1
  [ "$hours" -ge 24 ] || hours=24
  key="$(nb_api POST /api/setup-keys "$(jq -nc --arg n "$1" --arg g "$gid" --argjson s "$((hours * 3600))" --argjson u "$4" '{
    name: $n, type: (if $u == 1 then "one-off" else "reusable" end), expires_in: $s,
    usage_limit: $u, auto_groups: [$g], ephemeral: false }')" | jq -r '.key // empty')" || return 1
  [ -n "$key" ] && printf '%s' "$key"
}

# NetBird's own first policy lets everyone reach everyone. A firm that narrowed it
# would otherwise pair a server that can report to nobody.
nb_ensure_reporting_policy() {
  local name="Servers report to Sentinel" from to
  ! nb_api GET /api/policies | jq -e --arg n "$name" 'any(.[]; .name == $n)' >/dev/null || return 0
  from="$(nb_group_id vibe-appliances)" && to="$(nb_group_id sentinel)" || return 1
  nb_api POST /api/policies "$(jq -nc --arg n "$name" --arg f "$from" --arg t "$to" '{
    name: $n, description: "Made by the Vibe Sentinel installer", enabled: true,
    rules: [{ name: $n, enabled: true, action: "accept", bidirectional: false, protocol: "tcp",
              ports: ["1514", "1515"], sources: [$f], destinations: [$t] }] }')" >/dev/null
}

# `ip` fails while there is no wt0.
mesh_ip() { ip -4 addr show wt0 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}' || true; }

# Docker starts before NetBird at boot. Publishing a port on an address that does
# not exist yet fails, and Docker does not try such a container again: after a
# restart the monitoring, ntfy and Uptime Kuma would have stayed down.
mesh_allow_early_bind() {
  printf '# Vibe Sentinel: let services publish on the mesh address before NetBird is up.\nnet.ipv4.ip_nonlocal_bind = 1\n' >"$MESH_SYSCTL"
  sysctl -q -p "$MESH_SYSCTL"
}

mesh_join_host() {
  local key waited=0
  if [ -n "$(mesh_ip)" ]; then
    netbird status -d 2>/dev/null | grep "Management: Connected to $(nb_url)" >/dev/null || die \
      "This server's NetBird is not connected to the firm's own NetBird at $(nb_url)." \
      "It may belong to another NetBird network, or the connection may be down. Look: sudo netbird status -d
If it belongs elsewhere and you want to move it: sudo netbird down, then run this again."
    log_ok "This server is already on the mesh as $(mesh_ip)"
    return 0
  fi
  if ! command -v netbird >/dev/null 2>&1; then
    log "Installing the NetBird client on this server (pkgs.netbird.io)"
    curl -fsSL https://pkgs.netbird.io/install.sh | sh >>"$SENTINEL_LOG" 2>&1 || die \
      "The NetBird client could not be installed." \
      "Usual cause: no way out to pkgs.netbird.io over HTTPS. Look: sudo tail -30 $SENTINEL_LOG
Then run this again; it carries on from here."
  fi
  key="$(nb_setup_key "sentinel server" sentinel 24 1)" || die \
    "NetBird did not make a key for this server." \
    "Is the token's user an Admin? Look: sudo docker compose -p vibe-sentinel logs --tail 30 netbird-management"
  log "Joining this server to the mesh"
  netbird up --management-url "$(nb_url)" --setup-key "$key" >>"$SENTINEL_LOG" 2>&1 || die \
    "This server could not join its own mesh at $(nb_url)." \
    "Usual causes: the gRPC switch in Cloudflare (Network > gRPC) is off, or outbound TCP 7844 is closed.
Look: sudo netbird status -d; sudo tail -30 $SENTINEL_LOG
Then run this again; it makes a new key."
  until [ -n "$(mesh_ip)" ]; do
    [ "$waited" -lt 60 ] || die "The mesh did not come up on this server within a minute." \
      "Look: sudo netbird status -d. Then run this again."
    sleep 2; waited=$((waited + 2))
  done
  log_ok "This server is on the mesh as $(mesh_ip)"
}

# Move the mesh-only listeners from 127.0.0.1 to the mesh address, and the DNS
# names that point at it. Does nothing when that is done already.
mesh_rebind() { # tunnel-id vaultwarden-mode
  local ip tmp
  ip="$(mesh_ip)"
  [ -n "$ip" ] || return 1
  mesh_allow_early_bind
  tmp="$(mktemp)"
  jq --arg ip "$ip" '.network.mesh_bind_ip = $ip' "$SENTINEL_CONFIG" >"$tmp" && mv "$tmp" "$SENTINEL_CONFIG"
  chmod 600 "$SENTINEL_CONFIG"
  sed -i "s/^MESH_BIND_IP=.*/MESH_BIND_IP=$ip/" "$SENTINEL_ENV_FILE"
  merge_compose
  compose_cmd up -d
  cf_provision_hostnames "$1" "$ip" "$2"
  log_ok "Mesh-bound services rebound to mesh IP $ip"
}
