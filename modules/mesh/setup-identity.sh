#!/usr/bin/env bash
# modules/mesh/setup-identity.sh — NetBird's OIDC client in the firm's Authentik.
#
# Decision 29: NetBird authenticates DIRECTLY against the Authentik that Vibe
# Auth deploys and owns (Decision 27), not through the broker. That Authentik
# lives on the Vibe Appliance host at IDENTITY_ISSUER_BASE; its REST API is
# ${AUTHENTIK_API_URL}/api/v3/. This script makes sure it holds:
#
#   * an OAuth2 provider named `netbird`: PUBLIC client (so PKCE, which
#     authentik enforces for public clients), client_id `netbird`, redirect
#     URIs for the dashboard (https://nb-admin.<domain>/auth and /silent-auth)
#     and the desktop/CLI client (http://localhost:53000), the standard
#     openid/email/profile/offline_access scope mappings, RS256 signing key,
#     per-provider issuer so the issuer is .../application/o/netbird/ exactly
#     as management.json expects, and - where this authentik release gates
#     grants per provider - the device-code grant for headless peers;
#   * an application `netbird` bound to that provider;
#   * the device code flow enabled on the default brand (authentik enables
#     device authorization per brand, not per provider), set only when it is
#     currently empty - an existing choice is reported, never overwritten.
#
# Conservative by design: fetch-then-create, PATCH only the fields it owns,
# never delete. Idempotent: safe on every install and upgrade.
#
# Without AUTHENTIK_API_TOKEN it prints the manual steps and exits 0.
# netbird-management does not start until the entry exists.
set -euo pipefail

SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
INSTALLER_ROOT="${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}"
[ -f "$INSTALLER_ROOT/lib/common.sh" ] || INSTALLER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/vibe-sentinel-installer"
# shellcheck source=../../lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"

require_cmd jq
require_cmd curl

env_value() { grep -m1 "^$1=" "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2- || true; }

DOMAIN="$(config_get '.firm.domain')"
ISSUER_BASE="$(env_value IDENTITY_ISSUER_BASE)"
API_URL="$(env_value AUTHENTIK_API_URL)"
TOKEN="$(env_value AUTHENTIK_API_TOKEN)"
# The .env value is the source of truth; the secret file is a fallback for a
# hand-edited .env that dropped the line.
[ -n "$TOKEN" ] || TOKEN="$(cat "${SECRETS_DIR:-$SENTINEL_ETC/secrets}/authentik_api_token" 2>/dev/null || true)"
[ -n "$API_URL" ] || API_URL="$ISSUER_BASE"
[ -n "$ISSUER_BASE" ] || die "IDENTITY_ISSUER_BASE is missing from $SENTINEL_ENV_FILE." \
  "Decision 27: NetBird authenticates against the firm's Authentik, served by Vibe Auth. Re-run the installer so the wizard records the Vibe Auth URL."

API="${API_URL%/}/api/v3"
ISSUER="${ISSUER_BASE%/}/application/o/netbird/"
LAUNCH_URL="https://nb-admin.$DOMAIN/"
REDIRECTS=("https://nb-admin.$DOMAIN/auth" "https://nb-admin.$DOMAIN/silent-auth" "http://localhost:53000")

print_manual_steps() {
  cat <<EOF

  NetBird needs an OIDC client in the firm's Authentik (Decision 29). No
  Authentik API token was given, so create it by hand in the Authentik admin
  at ${ISSUER_BASE%/}/if/admin/ :

   1. Applications → Providers → Create → OAuth2/OpenID Provider
        Name:                 netbird
        Authorization flow:   default-provider-authorization-implicit-consent
        Client type:          Public        (PKCE is enforced for public clients)
        Client ID:            netbird
        Redirect URIs (strict):
          ${REDIRECTS[0]}
          ${REDIRECTS[1]}
          ${REDIRECTS[2]}
        Signing key:          authentik Self-signed Certificate (RS256)
        Scopes:               openid, email, profile, offline_access
        Issuer mode:          Each provider has a different issuer
        Grant types (if the release lists them): authorization code, refresh token, device code
   2. Applications → Applications → Create
        Name: NetBird   Slug: netbird   Provider: netbird   Launch URL: $LAUNCH_URL
   3. System → Brands → (default brand) → Flow settings
        Device code flow: default-provider-authorization-implicit-consent
   4. Confirm ${ISSUER}.well-known/openid-configuration lists a
      device_authorization_endpoint, then restart netbird-management.

  Or give the installer an API token that may change providers, applications
  and brands (install.sh --reconfigure vibe-auth) and re-run this script: bash $SENTINEL_ETC/modules/mesh/setup-identity.sh

EOF
}

if [ -z "$TOKEN" ]; then
  log_warn "No AUTHENTIK_API_TOKEN — NetBird's OIDC provider will not be created automatically."
  print_manual_steps
  exit 0
fi

# ---------------------------------------------------------------------------
# authentik REST helper: prints the body. Callers read it with $(ak ...), a
# subshell, so the status goes through a file; ak_ok puts it in AK_HTTP.
# ---------------------------------------------------------------------------
AK_HTTP=""
AK_STATUS="$(mktemp)"; trap 'rm -f "$AK_STATUS"' EXIT
ak() { # METHOD path [json-body]
  local method="$1" path="$2" body="${3:-}" tmp
  tmp="$(mktemp)"
  local args=(-sS --max-time 30 -o "$tmp" -w '%{http_code}' -X "$method" "$API/$path"
              -H "Accept: application/json")
  [ -n "$body" ] && args+=(-H "Content-Type: application/json" --data-binary @-)
  # curl prints the code even when the connection fails (000); only an empty
  # capture needs the fallback. The token (header file via process
  # substitution) and the body (stdin) stay off the command line.
  AK_HTTP="$(printf '%s' "$body" | curl "${args[@]}" -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") 2>/dev/null)" || true
  printf '%s' "${AK_HTTP:-000}" >"$AK_STATUS"
  cat "$tmp"; rm -f "$tmp"
}

ak_ok() { AK_HTTP="$(cat "$AK_STATUS")"; case "$AK_HTTP" in 2*) return 0;; *) return 1;; esac; }

ak_die() { # what body
  die "Authentik API: $1 failed (HTTP $AK_HTTP)." \
      "Response: $(printf '%s' "$2" | head -c 400). The token needs to be a service-account token with permission to view and change OAuth2 providers, applications and brands in Authentik at ${ISSUER_BASE%/}. Fix the token (or leave it blank and follow the manual steps) and re-run: bash $SENTINEL_ETC/modules/mesh/setup-identity.sh"
}

# ---------------------------------------------------------------------------
# 0. Token works at all
# ---------------------------------------------------------------------------
resp="$(ak GET "core/users/?page_size=1")"
ak_ok || ak_die "token check (GET core/users/)" "$resp"
log "Authentik at ${ISSUER_BASE%/}: API token accepted."

# ---------------------------------------------------------------------------
# 1. Flows the provider is bound to (authentik's defaults; never created here)
# ---------------------------------------------------------------------------
flow_pk() { # slug
  local r
  r="$(ak GET "flows/instances/?slug=$1")"
  ak_ok || ak_die "flow lookup ($1)" "$r"
  printf '%s' "$r" | jq -r --arg s "$1" '.results[]? | select(.slug == $s) | .pk' | head -n1
}
AUTHZ_FLOW="$(flow_pk default-provider-authorization-implicit-consent)"
INVAL_FLOW="$(flow_pk default-provider-invalidation-flow)"
[ -n "$AUTHZ_FLOW" ] && [ -n "$INVAL_FLOW" ] || \
  die "Authentik's default provider flows are missing (authorization-implicit-consent / invalidation)." \
      "Vibe Auth's Authentik ships them; if they were removed, recreate them in the Authentik admin or let Vibe Auth re-apply its blueprints, then re-run."

# ---------------------------------------------------------------------------
# 2. Standard scope mappings (managed by authentik) and an RS256 signing key
# ---------------------------------------------------------------------------
resp="$(ak GET "propertymappings/provider/scope/?page_size=200")"
ak_ok || ak_die "scope mapping lookup" "$resp"
SCOPE_PKS="$(printf '%s' "$resp" | jq -c '[.results[]? | select((.managed // "") | test("goauthentik.io/providers/oauth2/scope-(openid|email|profile|offline_access)$")) | .pk]')"
[ "$(printf '%s' "$SCOPE_PKS" | jq 'length')" -ge 3 ] || \
  die "Authentik's standard openid/email/profile scope mappings were not found." \
      "They are applied by authentik's own blueprints shortly after first boot; wait a minute and re-run."

resp="$(ak GET "crypto/certificatekeypairs/?has_key=true&ordering=name&page_size=50")"
ak_ok || ak_die "signing key lookup" "$resp"
SIGNING_KEY="$(printf '%s' "$resp" | jq -r '
  (.results // []) as $r
  | ([$r[] | select(.name == "authentik Self-signed Certificate")] + $r)[0].pk // empty')"
[ -n "$SIGNING_KEY" ] || log_warn "No certificate-key pair with a private key in Authentik — the provider will sign tokens with HS256, which NetBird does not accept. Create one (System → Certificates → Generate) and re-run."

# ---------------------------------------------------------------------------
# 3. Provider `netbird` — fetch, then create or patch the fields we own
# ---------------------------------------------------------------------------
REDIRECT_JSON="$(printf '%s\n' "${REDIRECTS[@]}" | jq -R . | jq -sc '[.[] | {matching_mode:"strict", url:., redirect_uri_type:"authorization"}]')"
PROVIDER_BODY="$(jq -n --arg authz "$AUTHZ_FLOW" --arg inval "$INVAL_FLOW" --argjson redirects "$REDIRECT_JSON" \
                      --argjson scopes "$SCOPE_PKS" --arg key "$SIGNING_KEY" '{
  name: "netbird",
  client_type: "public",
  client_id: "netbird",
  authorization_flow: $authz,
  invalidation_flow: $inval,
  redirect_uris: $redirects,
  property_mappings: $scopes,
  sub_mode: "user_uuid",
  issuer_mode: "per_provider",
  access_token_validity: "hours=1",
  refresh_token_validity: "days=30",
  include_claims_in_id_token: true
} + (if $key != "" then {signing_key: $key} else {} end)')"

resp="$(ak GET "providers/oauth2/?name=netbird")"
ak_ok || ak_die "provider lookup" "$resp"
PROVIDER_PK="$(printf '%s' "$resp" | jq -r '.results[]? | select(.name == "netbird") | .pk' | head -n1)"
if [ -n "$PROVIDER_PK" ]; then
  resp="$(ak PATCH "providers/oauth2/$PROVIDER_PK/" "$PROVIDER_BODY")"
  ak_ok || ak_die "provider update" "$resp"
  log_ok "OAuth2 provider 'netbird' updated (pk $PROVIDER_PK)."
else
  resp="$(ak POST "providers/oauth2/" "$PROVIDER_BODY")"
  ak_ok || ak_die "provider create" "$resp"
  PROVIDER_PK="$(printf '%s' "$resp" | jq -r '.pk')"
  log_ok "OAuth2 provider 'netbird' created (pk $PROVIDER_PK)."
fi

# authentik releases that gate grants per provider expose `grant_types`; on
# those an empty list refuses every grant, and headless peers need the device
# code grant. Older releases have no such field and allow it implicitly.
if printf '%s' "$resp" | jq -e 'has("grant_types")' >/dev/null 2>&1; then
  r2="$(ak PATCH "providers/oauth2/$PROVIDER_PK/" \
        '{"grant_types":["authorization_code","refresh_token","urn:ietf:params:oauth:grant-type:device_code"]}')"
  ak_ok || ak_die "provider grant types" "$r2"
  log_ok "Provider grants: authorization_code, refresh_token, device_code."
fi

# ---------------------------------------------------------------------------
# 4. Application `netbird` bound to the provider
# ---------------------------------------------------------------------------
resp="$(ak GET "core/applications/netbird/")"
if ak_ok; then
  CURRENT_PROVIDER="$(printf '%s' "$resp" | jq -r '.provider // empty')"
  if [ "$CURRENT_PROVIDER" != "$PROVIDER_PK" ]; then
    r2="$(ak PATCH "core/applications/netbird/" "$(jq -n --argjson p "$PROVIDER_PK" '{provider: $p}')")"
    ak_ok || ak_die "application rebind" "$r2"
    log_ok "Application 'netbird' rebound to provider $PROVIDER_PK."
  else
    log_ok "Application 'netbird' already bound to provider $PROVIDER_PK."
  fi
elif [ "$AK_HTTP" = "404" ]; then
  resp="$(ak POST "core/applications/" "$(jq -n --argjson p "$PROVIDER_PK" --arg url "$LAUNCH_URL" \
          '{name:"NetBird", slug:"netbird", provider:$p, meta_launch_url:$url, open_in_new_tab:true,
            meta_description:"Firm private network (Vibe Sentinel mesh)"}')")"
  ak_ok || ak_die "application create" "$resp"
  log_ok "Application 'netbird' created."
else
  ak_die "application lookup" "$resp"
fi

# ---------------------------------------------------------------------------
# 5. Device code flow on the default brand (set only when empty)
# ---------------------------------------------------------------------------
resp="$(ak GET "core/brands/?default=true&page_size=5")"
if ak_ok; then
  BRAND_UUID="$(printf '%s' "$resp" | jq -r '.results[]? | select(.default == true) | .brand_uuid' | head -n1)"
  BRAND_DEVICE_FLOW="$(printf '%s' "$resp" | jq -r '.results[]? | select(.default == true) | .flow_device_code // empty' | head -n1)"
  if [ -z "$BRAND_UUID" ]; then
    log_warn "No default brand visible to this token — set System → Brands → Flow settings → Device code flow by hand."
  elif [ -n "$BRAND_DEVICE_FLOW" ]; then
    log_ok "Default brand already has a device code flow (left as is)."
  else
    r2="$(ak PATCH "core/brands/$BRAND_UUID/" "$(jq -n --arg f "$AUTHZ_FLOW" '{flow_device_code: $f}')")"
    if ak_ok; then
      log_ok "Default brand: device code flow enabled (headless peers can enroll)."
    else
      log_warn "Could not set the device code flow on the default brand (HTTP $AK_HTTP) — set System → Brands → Flow settings → Device code flow to default-provider-authorization-implicit-consent by hand."
    fi
  fi
else
  log_warn "Could not read brands (HTTP $AK_HTTP) — set the device code flow by hand (System → Brands → Flow settings)."
fi

# ---------------------------------------------------------------------------
# 6. Verify discovery from here, the way a peer would see it
# ---------------------------------------------------------------------------
if disc="$(curl -fsS --max-time 15 "${ISSUER}.well-known/openid-configuration" 2>/dev/null)"; then
  if printf '%s' "$disc" | jq -e '.device_authorization_endpoint' >/dev/null 2>&1; then
    log_ok "OIDC discovery OK at ${ISSUER}.well-known/openid-configuration (device flow advertised)."
  else
    log_warn "OIDC discovery answers but advertises no device_authorization_endpoint — headless peers cannot enroll until the brand's device code flow is set."
  fi
else
  log_warn "OIDC discovery at ${ISSUER}.well-known/openid-configuration is not reachable from this host yet. NetBird clients need it; check the Appliance host serves /auth/ without an Access login."
fi

log_ok "NetBird identity: provider 'netbird' in the firm's Authentik, issuer $ISSUER"
log    "If netbird-management was already running, restart it to pick up management.json: sudo docker compose -f $SENTINEL_COMPOSE --env-file $SENTINEL_ENV_FILE restart netbird-management"
