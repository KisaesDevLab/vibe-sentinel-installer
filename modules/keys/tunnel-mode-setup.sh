#!/usr/bin/env bash
# modules/keys/tunnel-mode-setup.sh — the §2.2 Vaultwarden TUNNEL-mode posture.
#
# In tunnel mode vault.<domain> is published through the Cloudflare Tunnel
# WITHOUT an Access login on the client paths: the Bitwarden desktop, browser
# extension, and mobile apps cannot complete an interactive Access login. What
# stands in for it, and what this script creates:
#
#   1. Cloudflare rate-limit rules on the two endpoints an attacker actually
#      hammers — /identity/connect/token (credential stuffing) and
#      /api/accounts/prelogin (account enumeration / KDF probing).
#   2. A Cloudflare Access policy on the /admin path ONLY. The rest of the
#      hostname stays open to the clients; /admin is staff-only and is in any
#      case disabled at rest (ADMIN_TOKEN unset — see maintenance-mode.sh).
#
# The remaining layers are configured elsewhere and are named here so the
# posture is legible in one place: Vaultwarden's own auth with enforced 2FA
# (org policy, Phase 7K bootstrap), Cloudflare WAF managed rules (zone-level),
# and CrowdSec parsing the Vaultwarden logs with the Cloudflare bouncer
# (modules/edge). The harness verifies that an unauthenticated request to
# /admin is challenged.
#
# Idempotent: safe to re-run on every install and upgrade.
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
VW_MODE="$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')"
VW_HOST="vault.$DOMAIN"

if [ "$VW_MODE" != "tunnel" ]; then
  log "Vaultwarden is in '$VW_MODE' mode — no Cloudflare edge rules needed (no public hostname). Nothing to do."
  exit 0
fi

cf_discover_zone "$DOMAIN"

# ---------------------------------------------------------------------------
# 1. Rate limiting on the two client-auth endpoints.
#
# Written into the zone's http_ratelimit ruleset entrypoint. Existing rules the
# firm added are preserved; ours are identified by their description prefix so
# a re-run replaces rather than duplicates them, and uninstall.sh can find them.
# ---------------------------------------------------------------------------
RULE_PREFIX="vibe-sentinel: vaultwarden"

# The full limits need Cloudflare Pro (two rules, matching on the host name, a
# minute's window). The Free plan allows one rule, matching on the path only,
# with a 10-second window and a 10-second block; vw_free_plan_rule is that one.
# ---------------------------------------------------------------------------
vw_rule() { # description expression requests period mitigation
  jq -n --arg d "$1" --arg e "$2" --argjson req "$3" --argjson period "$4" --argjson timeout "$5" '{
    description: $d,
    expression: $e,
    action: "block",
    ratelimit: {
      characteristics: ["ip.src", "cf.colo.id"],
      period: $period,
      requests_per_period: $req,
      mitigation_timeout: $timeout
    },
    enabled: true
  }'
}

vw_ratelimit_rule() { # description path requests period mitigation
  vw_rule "$1" "(http.host eq \"$VW_HOST\" and http.request.uri.path eq \"$2\")" "$3" "$4" "$5"
}

# Only Bitwarden-type servers have these paths, so matching every host in the
# zone touches nothing else.
vw_free_plan_rule() {
  vw_rule "$RULE_PREFIX login endpoints (free plan)" \
    '(http.request.uri.path eq "/identity/connect/token") or (http.request.uri.path eq "/api/accounts/prelogin")' 5 10 10
}

# Replaces our rules, keeps the firm's own. Prints Cloudflare's answer.
vw_put_rules() { # json-array-of-rules
  cf_api_call PUT "/zones/$CF_ZONE_ID/rulesets/phases/http_ratelimit/entrypoint" \
    "$(jq -n --argjson keep "$EXISTING" --argjson ours "$1" '{rules: ($keep + $ours)}')"
}

# Token endpoint: a legitimate client logs in a handful of times a minute; 10
# per minute per IP is generous and still stops credential stuffing cold.
TOKEN_RULE="$(vw_ratelimit_rule "$RULE_PREFIX token endpoint (credential stuffing)" \
  "/identity/connect/token" 10 60 600)"
# Prelogin leaks whether an address is a user and what KDF it uses; 20/min is
# more than any real client needs.
PRELOGIN_RULE="$(vw_ratelimit_rule "$RULE_PREFIX prelogin endpoint (account enumeration)" \
  "/api/accounts/prelogin" 20 60 600)"

# Writing replaces the whole list, so an unreadable list must stop here: taken
# for an empty one, it would delete the firm's own rules.
vw_unreadable() { # response
  die "Could not read the rate limiting rules $DOMAIN already has. Nothing was changed." \
      "Usual causes: Cloudflare did not answer, or the API token lacks Zone > Zone WAF > Edit. Run the setup again. Response: $(printf '%s' "$1" | jq -c '.errors' 2>/dev/null)"
}
RS_RESP="$(cf_api_call GET "/zones/$CF_ZONE_ID/rulesets?phase=http_ratelimit" || true)"
printf '%s' "$RS_RESP" | cf_ok || vw_unreadable "$RS_RESP"
RS_ID="$(printf '%s' "$RS_RESP" | jq -r '.result[]? | select(.phase=="http_ratelimit" and .kind=="zone") | .id' | head -n1)"

if [ -n "${RS_ID:-}" ]; then
  RS_RESP="$(cf_api_call GET "/zones/$CF_ZONE_ID/rulesets/$RS_ID" || true)"
  printf '%s' "$RS_RESP" | cf_ok || vw_unreadable "$RS_RESP"
  EXISTING="$(printf '%s' "$RS_RESP" \
    | jq --arg p "$RULE_PREFIX" '[.result.rules[]? | select((.description // "") | startswith($p) | not) | del(.version, .last_updated)]')"
else
  EXISTING='[]'
fi

RESP="$(vw_put_rules "$(jq -n --argjson a "$TOKEN_RULE" --argjson b "$PRELOGIN_RULE" '[$a, $b]')")"
if printf '%s' "$RESP" | cf_ok; then
  log_ok "Cloudflare rate limiting on $VW_HOST: /identity/connect/token 10/min, /api/accounts/prelogin 20/min (10-minute block)"
else
  FULL_ERR="$(printf '%s' "$RESP" | jq -c '.errors' 2>/dev/null || true)"
  RESP="$(vw_put_rules "$(jq -n --argjson a "$(vw_free_plan_rule)" '[$a]')")"
  if printf '%s' "$RESP" | cf_ok; then
    log_ok "Cloudflare rate limiting on the vault's login: 5 requests in 10 seconds (10-second block)"
    log_warn "That is the lighter limit Cloudflare's Free plan allows; the full one needs Pro. Turn on two-step login for every vault user. After an upgrade, run the setup again to get the full limits."
    record_risk "SENT-K-RATELIMIT-FREE" \
      "Vault login limits at Cloudflare are the lighter Free-plan ones" \
      "Cloudflare refused the full limits for $VW_HOST ($FULL_ERR). One rule blocks an address for 10 seconds after 5 login requests in 10 seconds. Vaultwarden's own per-address login limit and two-step login carry the rest."
  else
    die "Failed to create the Vaultwarden rate-limit rules on $VW_HOST." \
        "Without them the vault's login is open to password guessing. Usual causes: the API token lacks Zone > Zone WAF > Edit, or ${DOMAIN} is on Cloudflare's Free plan and its one rate limiting rule is already used by something else (dash.cloudflare.com > ${DOMAIN} > Security > Security rules). Remove that rule, or move the domain to Pro, then run the setup again. Cloudflare said: $(printf '%s' "$RESP" | jq -c '.errors' 2>/dev/null); for the full limits: $FULL_ERR"
  fi
fi

# ---------------------------------------------------------------------------
# 2. Access policy on the /admin path ONLY.
#
# Deliberately NOT on vault.<domain> itself — an Access login there would lock
# out every Bitwarden client. If an operator ever adds one, this is the place
# it would show up, so we check and refuse to leave it silently in place.
# ---------------------------------------------------------------------------
cf_protect_dashboard "Vaultwarden Admin (/admin only)" "$VW_HOST/admin*" "$DOMAIN"
log_ok "Access policy applied to $VW_HOST/admin* only; client paths stay open to Bitwarden apps."

ROOT_APP="$(cf_find_access_app "$VW_HOST")"
if [ -n "${ROOT_APP:-}" ]; then
  record_risk "SENT-K-ACCESS-ROOT" \
    "Cloudflare Access application covers the whole Vaultwarden hostname" \
    "An Access application exists for $VW_HOST (id $ROOT_APP). Bitwarden desktop, browser, and mobile clients cannot complete an interactive Access login, so this will break every client. Access belongs on $VW_HOST/admin* only (§2.2)."
  log_warn "An Access application covers all of $VW_HOST — Bitwarden clients will break. Remove it; only /admin* should be protected."
fi

log_ok "Vaultwarden tunnel-mode edge posture configured for $VW_HOST."
log    "Remaining layers (configured elsewhere): enforced 2FA org policy, CF WAF managed rules, CrowdSec on the Vaultwarden logs."
log    "/admin stays disabled at rest — ADMIN_TOKEN is unset. Use maintenance-mode.sh for the 30-minute auto-reverting window."
