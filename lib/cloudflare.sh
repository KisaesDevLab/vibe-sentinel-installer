#!/usr/bin/env bash
# lib/cloudflare.sh — Cloudflare provisioning: DNS records per §2.6, tunnel
# creation + ingress (http2Origin for NetBird gRPC), Access applications and
# machine-endpoint BYPASS policies per §2.2, and the zone gRPC setting.
# shellcheck shell=bash

CF_API="https://api.cloudflare.com/client/v4"

cf_token() { secret_value cf_api_token; }

# The API token never appears on a command line (visible to every local user
# in `ps`): the header reaches curl through a process-substitution file
# (`-H @file`, printf is a builtin), and request bodies — the tunnel-create
# body carries the tunnel secret — go on stdin.
cf_api_call() { # METHOD path [json-body]
  local method="$1" path="$2" body="${3:-}" token
  token="$(cf_token)"
  local args=(-sS --max-time 30 -X "$method" "$CF_API$path"
              -H "Content-Type: application/json")
  if [ -n "$body" ]; then
    printf '%s' "$body" | curl "${args[@]}" --data-binary @- \
      -H @<(printf 'Authorization: Bearer %s\n' "$token")
  else
    curl "${args[@]}" -H @<(printf 'Authorization: Bearer %s\n' "$token")
  fi
}

cf_ok() { jq -e '.success == true' >/dev/null 2>&1; }

# ---------------------------------------------------------------------------
# Zone / account discovery
# ---------------------------------------------------------------------------
cf_discover_zone() { # domain -> exports CF_ZONE_ID CF_ACCOUNT_ID
  local domain="$1" resp
  resp="$(cf_api_call GET "/zones?name=${domain}&status=active")"
  CF_ZONE_ID="$(printf '%s' "$resp" | jq -r '.result[0].id // empty')"
  CF_ACCOUNT_ID="$(printf '%s' "$resp" | jq -r '.result[0].account.id // empty')"
  [ -n "$CF_ZONE_ID" ] || die "Cloudflare zone for '$domain' not found or not active." \
    "Add the domain to Cloudflare (or use a Kisaes-provided <firm>.vibesentinel.app subzone) and re-run."
  export CF_ZONE_ID CF_ACCOUNT_ID
}

# ---------------------------------------------------------------------------
# DNS records
# ---------------------------------------------------------------------------
CF_RECORD_MARK="managed by vibe-sentinel-installer"

# Creates or updates one record. A record of that name WITHOUT our mark belongs
# to something else (Vibe Print on another appliance, the firm's own site):
# never replaced, always a stop. preflight_hostnames finds these before
# anything is changed; this is the last line of defence.
cf_ensure_dns_record() { # name(fqdn) type content proxied(true|false)
  local name="$1" type="$2" content="$3" proxied="$4" existing id foreign old resp body
  existing="$(cf_api_call GET "/zones/$CF_ZONE_ID/dns_records?name=${name}&per_page=100")"
  printf '%s' "$existing" | cf_ok || die "Could not read the DNS records for $name." \
    "Check the API token has Zone:DNS:Edit on this zone. Response: $(printf '%s' "$existing" | jq -c '.errors' 2>/dev/null)"
  foreign="$(printf '%s' "$existing" | cf_foreign_records)"
  [ -z "$foreign" ] || die "$name is already used by something else ($foreign). It was left as it is." \
    "If nothing uses it any more, delete that record in Cloudflare (the domain > DNS > Records), then run the setup again. If it is in use, move that service to another name first."
  body="$(jq -n --arg n "$name" --arg t "$type" --arg c "$content" --argjson p "$proxied" --arg m "$CF_RECORD_MARK" \
          '{name:$n, type:$t, content:$c, proxied:$p, ttl:1, comment:$m}')"
  # Our own record of another type (vault. after a mode change) would block the
  # new one: a CNAME cannot share its name.
  while IFS= read -r old; do
    [ -n "$old" ] || continue
    resp="$(cf_api_call DELETE "/zones/$CF_ZONE_ID/dns_records/$old")"
    printf '%s' "$resp" | cf_ok || die "Failed to replace Sentinel's old DNS record for $name." \
      "Delete it in Cloudflare (the domain > DNS > Records), then run the setup again. Response: $(printf '%s' "$resp" | jq -c '.errors' 2>/dev/null)"
  done < <(printf '%s' "$existing" | jq -r --arg t "$type" '.result[]? | select(.type != $t and (.type | IN("A","AAAA","CNAME"))) | .id')
  id="$(printf '%s' "$existing" | jq -r --arg t "$type" '[.result[]? | select(.type == $t)][0].id // empty')"
  if [ -n "$id" ]; then
    resp="$(cf_api_call PUT "/zones/$CF_ZONE_ID/dns_records/$id" "$body")"
  else
    resp="$(cf_api_call POST "/zones/$CF_ZONE_ID/dns_records" "$body")"
  fi
  printf '%s' "$resp" | cf_ok || die "Failed to create DNS record $name ($type)." \
    "Check the API token has Zone:DNS:Edit on this zone. Response: $(printf '%s' "$resp" | jq -c '.errors')"
  log_ok "DNS: $name $type → $content (proxied=$proxied)"
}

# Every hostname goes through cf_hostnames (lib/common.sh), the list the
# preflight checks too. Tunnel-published names → proxied CNAME to the tunnel;
# mesh-only names (sentinel-print., ntfy., vault. in mesh_only mode) →
# unproxied A records pointing at the mesh IP (private IPs in public DNS are
# allowed).
cf_provision_hostnames() { # tunnel-id mesh-ip vaultwarden-mode(tunnel|mesh_only)
  local tunnel_id="$1" mesh_ip="$2" vw_mode="$3" domain h via
  domain="$(config_get '.firm.domain')"
  while read -r h via; do
    if [ "$via" = "mesh" ]; then
      cf_ensure_dns_record "$h.$domain" A "$mesh_ip" false
    else
      cf_ensure_dns_record "$h.$domain" CNAME "${tunnel_id}.cfargotunnel.com" true
    fi
  done < <(cf_hostnames "$vw_mode")
}

# ---------------------------------------------------------------------------
# Tunnel
# ---------------------------------------------------------------------------
cf_ensure_tunnel() { # name -> echoes tunnel id; stores credentials secret
  local name="$1" resp id secret
  resp="$(cf_api_call GET "/accounts/$CF_ACCOUNT_ID/cfd_tunnel?name=${name}&is_deleted=false")"
  id="$(printf '%s' "$resp" | jq -r '.result[0].id // empty')"
  if [ -z "$id" ]; then
    secret="$(openssl rand -base64 32)"
    resp="$(cf_api_call POST "/accounts/$CF_ACCOUNT_ID/cfd_tunnel" \
      "$(jq -n --arg n "$name" --arg s "$secret" '{name:$n, tunnel_secret:$s, config_src:"cloudflare"}')")"
    printf '%s' "$resp" | cf_ok || die "Failed to create Cloudflare tunnel '$name'." \
      "Check the API token has Cloudflare Tunnel:Edit. Response: $(printf '%s' "$resp" | jq -c '.errors')"
    id="$(printf '%s' "$resp" | jq -r '.result.id')"
    ( umask 077; printf '%s' "$secret" >"$SECRETS_DIR/tunnel_secret" )
    log_ok "Tunnel created: $name ($id)" >&2
  else
    log_ok "Tunnel already exists: $name ($id)" >&2
  fi
  # Token for cloudflared. Checked before it is written: an error response's
  # `.result` is null, which used to land in the secret as the literal "null".
  local token
  resp="$(cf_api_call GET "/accounts/$CF_ACCOUNT_ID/cfd_tunnel/$id/token")"
  printf '%s' "$resp" | cf_ok || die "Could not fetch the connector token for tunnel '$name' ($id)." \
    "Check the API token has Cloudflare Tunnel:Read/Edit on this account. Response: $(printf '%s' "$resp" | jq -c '.errors' 2>/dev/null)"
  token="$(printf '%s' "$resp" | jq -r '.result // empty | strings')"
  [ -n "$token" ] && [ "$token" != "null" ] || die "Cloudflare returned no connector token for tunnel '$name' ($id)." \
    "Re-run; if it persists, check the tunnel in the Cloudflare dashboard (Zero Trust > Networks > Tunnels)."
  ( umask 077; printf '%s' "$token" >"$SECRETS_DIR/tunnel_token" )
  chmod 600 "$SECRETS_DIR/tunnel_token"
  printf '%s' "$id"
}

# Push the remote-managed tunnel ingress. NetBird management/signal are gRPC:
# their ingress entries set originRequest.http2Origin=true (plan §2.2 item 1).
# cloudflared speaks HTTP/2 to an origin only over TLS, so both serve TLS with a
# certificate of their own (ensure_mesh_certificate). It is not verified: the
# hop is on this host's private Docker network.
cf_configure_tunnel_ingress() { # tunnel-id vaultwarden-mode
  local tunnel_id="$1" vw_mode="$2" domain body resp
  domain="$(config_get '.firm.domain')"
  body="$(jq -n --arg d "$domain" --arg vw "$vw_mode" '{
    config: { ingress: (
      [
        {hostname:("sentinel." + $d),  service:"http://sentinel-web:8080"},
        {hostname:("wazuh." + $d),     service:"https://wazuh-dashboard:5601", originRequest:{noTLSVerify:true}},
        {hostname:("nb." + $d),        service:"https://netbird-management:443", originRequest:{http2Origin:true, noTLSVerify:true}},
        {hostname:("nb-signal." + $d), service:"https://netbird-signal:443",     originRequest:{http2Origin:true, noTLSVerify:true}},
        {hostname:("nb-admin." + $d),  service:"http://netbird-dashboard:80"},
        {hostname:("status." + $d),    service:"http://uptime-kuma:3001"}
      ]
      + (if $vw == "tunnel" then [{hostname:("vault." + $d), service:"http://vaultwarden:80"}] else [] end)
      + [{service:"http_status:404"}]
    )}
  }')"
  resp="$(cf_api_call PUT "/accounts/$CF_ACCOUNT_ID/cfd_tunnel/$tunnel_id/configurations" "$body")"
  printf '%s' "$resp" | cf_ok || die "Failed to push tunnel ingress configuration." \
    "Response: $(printf '%s' "$resp" | jq -c '.errors')"
  log_ok "Tunnel ingress configured (http2Origin=true on nb./nb-signal. for gRPC)"
}

# ---------------------------------------------------------------------------
# Zone gRPC setting — required for NetBird management/signal through the proxy.
# Cloudflare documents this switch in the dashboard only, so a refused API call
# is a step for a person, not a reason to abandon the install halfway: warn
# with the exact clicks and carry on. Always returns 0.
# ---------------------------------------------------------------------------
cf_enable_grpc() {
  local resp
  resp="$(cf_api_call PATCH "/zones/$CF_ZONE_ID/settings/grpc" '{"value":"on"}' || true)"
  if printf '%s' "$resp" | cf_ok; then
    log_ok "Zone gRPC proxying: on"
    return 0
  fi
  log_warn "gRPC could not be switched on through Cloudflare's API ($(printf '%s' "$resp" | jq -r '[.errors[]?.message] | join("; ") | if . == "" then "no reason given" else . end' 2>/dev/null || echo "no readable answer"))."
  log_warn "Check it by hand, once: dash.cloudflare.com > ${DOMAIN:-the domain} > Network > gRPC > On. If it is already on, nothing is needed. Until it is on, computers cannot join the mesh (NetBird); the rest of Sentinel is not affected."
}

# ---------------------------------------------------------------------------
# Access applications and policies
# ---------------------------------------------------------------------------
cf_find_access_app() { # domain-pattern -> id or empty
  cf_api_call GET "/accounts/$CF_ACCOUNT_ID/access/apps?per_page=100" \
    | jq -r --arg d "$1" '.result[]? | select(.domain == $d) | .id' | head -n1
}

cf_ensure_access_app() { # name domain-pattern session-duration -> echoes app id
  local name="$1" pattern="$2" session="${3:-24h}" id body resp
  id="$(cf_find_access_app "$pattern")"
  body="$(jq -n --arg n "$name" --arg d "$pattern" --arg s "$session" \
    '{name:$n, domain:$d, type:"self_hosted", session_duration:$s, app_launcher_visible:false}')"
  if [ -n "$id" ]; then
    resp="$(cf_api_call PUT "/accounts/$CF_ACCOUNT_ID/access/apps/$id" "$body")"
  else
    resp="$(cf_api_call POST "/accounts/$CF_ACCOUNT_ID/access/apps" "$body")"
    id="$(printf '%s' "$resp" | jq -r '.result.id // empty')"
  fi
  printf '%s' "$resp" | cf_ok || die "Failed to create Access application '$name' for $pattern." \
    "The API token needs Access: Apps and Policies:Edit. Response: $(printf '%s' "$resp" | jq -c '.errors')"
  printf '%s' "$id"
}

cf_ensure_access_policy() { # app-id name decision(allow|bypass) include-json
  local app_id="$1" name="$2" decision="$3" include="$4" resp body existing pid
  existing="$(cf_api_call GET "/accounts/$CF_ACCOUNT_ID/access/apps/$app_id/policies")"
  printf '%s' "$existing" | cf_ok || die "Could not read the Access policies already there. Nothing was changed." \
    "Run the setup again. Response: $(printf '%s' "$existing" | jq -c '.errors' 2>/dev/null)"
  pid="$(printf '%s' "$existing" | jq -r --arg n "$name" '.result[]? | select(.name == $n) | .id' | head -n1)"
  # An update replaces the whole policy. People and conditions the firm added
  # to it in Cloudflare (more staff, a second factor) are carried over.
  body="$(printf '%s' "$existing" | jq --arg n "$name" --arg d "$decision" --argjson inc "$include" \
    '([.result[]? | select(.name == $n)][0] // {}) as $old
     | {name:$n, decision:$d, include:($inc + (($old.include // []) - $inc)), precedence:1}
     + (if ($old.require // []) == [] then {} else {require:$old.require} end)
     + (if ($old.exclude // []) == [] then {} else {exclude:$old.exclude} end)')"
  if [ -n "$pid" ]; then
    resp="$(cf_api_call PUT "/accounts/$CF_ACCOUNT_ID/access/apps/$app_id/policies/$pid" "$body")"
  else
    resp="$(cf_api_call POST "/accounts/$CF_ACCOUNT_ID/access/apps/$app_id/policies" "$body")"
  fi
  printf '%s' "$resp" | cf_ok || die "Failed to set Access policy '$name'." \
    "Response: $(printf '%s' "$resp" | jq -c '.errors')"
  log_ok "Access policy: $name ($decision)"
}

# Human-facing apps: Access ALLOW policy restricted to firm emails (MFA is
# enforced in the Cloudflare Access identity provider configuration). The
# server's domain is often not the firm's mail domain, so the QI is let in by
# address: otherwise nobody could reach the dashboard. Only the address, not
# its whole domain, which may be a public mail service.
cf_protect_dashboard() { # name hostname email-domain
  local app_id
  app_id="$(cf_ensure_access_app "$1" "$2")"
  cf_ensure_access_policy "$app_id" "firm-staff-allow" "allow" \
    "$(jq -n --arg d "$3" --arg e "$(config_get '.firm.qi_email')" \
      '[{email_domain:{domain:$d}}] + (if $e == "" then [] else [{email:{email:$e}}] end)')"
}

# Everything staff open in a browser (§2.2). Safe to run by itself.
cf_protect_dashboards() { # domain
  cf_protect_dashboard "Sentinel Dashboard" "sentinel.$1" "$1"
  cf_protect_dashboard "Wazuh Dashboard"    "wazuh.$1"    "$1"
  cf_protect_dashboard "NetBird Admin"      "nb-admin.$1" "$1"
  # Uptime Kuma: whoever opens it first creates its administrator.
  cf_protect_dashboard "Status page"        "status.$1"   "$1"
  local qi
  qi="$(config_get '.firm.qi_email')"
  log "Cloudflare lets these through to the dashboards: @$1 addresses${qi:+ and $qi}. Add other people to the policy firm-staff-allow in Cloudflare Zero Trust; they are kept."
}

# Machine-facing endpoints get BYPASS (everyone) per §2.2 — peers and clients
# must reach them before they are on the mesh, and NetBird/Bitwarden clients
# cannot complete an interactive Access login. CrowdSec + WAF rate limiting
# stand in front of them. Changing this list raises SENT-V-SENT-001.
cf_bypass_machine_endpoint() { # name pattern
  local app_id
  app_id="$(cf_ensure_access_app "$1" "$2")"
  cf_ensure_access_policy "$app_id" "machine-endpoint-bypass" "bypass" \
    "$(jq -n '[{everyone:{}}]')"
}
