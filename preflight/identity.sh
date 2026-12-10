#!/usr/bin/env bash
# preflight/identity.sh — verifies the firm's Vibe Auth is installed and
# reachable BEFORE anything is pulled (Decision 27: Sentinel deploys no
# identity provider; the one Authentik is deployed and owned by Vibe Auth,
# which serves it at {host}/auth/* and the broker at {host}/vibe-auth/*).
#
# The wizard runs vibe_auth_check right after the URL is typed, and the
# message says WHICH half failed: a URL that does not answer at all, an
# Authentik that answers while the broker does not (the broker is not
# installed, or not routed at /vibe-auth/ on the host serving this URL), or
# both. The broker's health path is /vibe-auth/health — the path Vibe-Auth's
# own CI waits on and its manifest declares.
#
# With an Authentik API token the check also proves the token can read the
# directory, which the worker's identity-reconciliation check and
# modules/mesh/setup-identity.sh need. Without one, both degrade: the check
# reports "not configured" and NetBird's OIDC provider is a by-hand step.
# shellcheck shell=bash

# _idp_probe <url> [bearer-token] -> "<http-code> <server-header>"
# ("000 -" when nothing answered). A token goes in via a process-substitution
# header file, never argv.
_idp_probe() {
  local url="$1" token="${2:-}" out code server
  local args=(-sS --max-time 15 -o /dev/null -D - -w '\n%{http_code}' -H "Accept: application/json")
  if [ -n "$token" ]; then
    out="$(curl "${args[@]}" -H @<(printf 'Authorization: Bearer %s\n' "$token") "$url" 2>/dev/null)" || true
  else
    out="$(curl "${args[@]}" "$url" 2>/dev/null)" || true
  fi
  code="$(printf '%s' "$out" | tail -n 1 | tr -dc '0-9')"
  server="$(printf '%s' "$out" | tr -d '\r' | awk -F': *' 'tolower($1)=="server" {print tolower($2); exit}')"
  printf '%s %s' "${code:-000}" "${server:--}"
}

_idp_host() { printf '%s' "$1" | sed -E 's#^[a-z]+://##; s#[/:].*$##'; }

_idp_resolves() { # host
  getent hosts "$1" >/dev/null 2>&1 || host "$1" >/dev/null 2>&1 || nslookup "$1" >/dev/null 2>&1
}

# vibe_auth_check <url> — PASS/FAIL for Vibe Auth at this URL; 1 on FAIL.
vibe_auth_check() {
  local url="${1%/}" host ak broker ak_code ak_server br_code br_server
  case "$url" in
    https://*) : ;;
    http://*)  pf_warn "Vibe Auth URL is plain http ($url). Sign-in tokens will cross the network unencrypted unless this is a lab." ;;
    "") pf_fail "No Vibe Auth URL was given. Sentinel uses the firm's Vibe Auth to sign staff in and deploys no identity provider of its own." \
      "Install Vibe Auth from the Vibe Appliance console, then: sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure vibe-auth"
        return 1 ;;
    *) pf_fail "The Vibe Auth URL must start with https:// (got '$url')." \
      "sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure vibe-auth  (e.g. https://apps.example-cpa.com)"
       return 1 ;;
  esac
  host="$(_idp_host "$url")"

  ak="$(_idp_probe "$url/auth/-/health/live/")";  ak_code="${ak%% *}"; ak_server="${ak#* }"
  broker="$(_idp_probe "$url/vibe-auth/health")"; br_code="${broker%% *}"; br_server="${broker#* }"

  local behind_cf=""
  if [ "$ak_server" = "cloudflare" ] || [ "$br_server" = "cloudflare" ]; then
    behind_cf=" This URL is behind Cloudflare (server: cloudflare): check which host the DNS record or Cloudflare Tunnel for $host points to - it must be the appliance that runs Vibe Auth."
  fi

  # (a) nothing answers
  if [ "$ak_code" = "000" ] && [ "$br_code" = "000" ]; then
    if ! _idp_resolves "$host"; then
      pf_fail "Vibe Auth: $host does not resolve in DNS." \
      "Check the spelling (sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure vibe-auth), or add the DNS record for $host."
    else
      pf_fail "Vibe Auth: nothing answered at $url (connection refused or timed out)." \
      "Check the appliance running Vibe Auth is up, and test from here: curl -I $url/vibe-auth/health"
    fi
    return 1
  fi

  # (c) both healthy
  if [[ "$ak_code" == 2* ]] && [ "$br_code" = "200" ]; then
    pf_pass "Vibe Auth is healthy at $url (Authentik at /auth/, broker at /vibe-auth/health)."
    return 0
  fi

  # (b) Authentik up, broker not
  if [[ "$ak_code" == 2* ]]; then
    pf_fail "Vibe Auth: Authentik answers at $url/auth/, but the Vibe Auth broker does not ($url/vibe-auth/health returned $br_code). The broker is not installed, or not routed at /vibe-auth/ on the host serving this URL.$behind_cf" \
      "On the appliance that serves $host, install (or repair) Vibe Auth from its console, then: curl -I $url/vibe-auth/health"
    return 1
  fi

  # broker up, Authentik not
  if [ "$br_code" = "200" ]; then
    pf_fail "Vibe Auth: the broker answers, but Authentik does not ($url/auth/-/health/live/ returned $ak_code). It may still be starting, or its /auth/ route is missing.$behind_cf" \
      "Wait a few minutes and check again: curl -I $url/auth/-/health/live/"
    return 1
  fi

  # something answers, but neither is Vibe Auth
  pf_fail "Vibe Auth: something answers at $url, but it is not Vibe Auth (/auth/-/health/live/ returned $ak_code, /vibe-auth/health returned $br_code).$behind_cf" \
      "Give the URL of the appliance that serves /auth/ and /vibe-auth/: sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure vibe-auth"
  return 1
}

# vibe_auth_token_check <url> <token> — the API token can read the directory.
vibe_auth_token_check() {
  local url="${1%/}" token="$2" probe code
  probe="$(_idp_probe "$url/auth/api/v3/core/users/?page_size=1" "$token")"; code="${probe%% *}"
  if [ "$code" = "200" ]; then
    pf_pass "Authentik API token can read the directory (GET /api/v3/core/users/ → 200)."
    return 0
  fi
  pf_fail "The Authentik API token cannot read the directory (GET $url/auth/api/v3/core/users/ → $code)." \
      "Give the token's service account a group with 'Can view User' and 'Can view Group', or make a new token: sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure vibe-auth"
  return 1
}

# What the Authentik API token is for and how to make one, for these modules.
authentik_token_instructions() { # modules
  local mesh=0
  case " $1 " in *" mesh "*) mesh=1 ;; esac
  echo "Authentik API token (optional). Sentinel uses it to read the staff directory"
  echo "for the daily offboarding check (SENT-I-014)."
  [ "$mesh" -eq 1 ] && echo "With mesh on, it also creates NetBird's sign-in (OIDC) provider in Authentik."
  echo "To create one, in Authentik's admin (https://<vibe-auth-host>/auth/if/admin/):"
  echo "  1. Directory > Users > Create Service account, e.g. sentinel-reader."
  echo "  2. Directory > Groups: put it in a group with 'Can view User' and 'Can view Group'."
  [ "$mesh" -eq 1 ] && echo "     For mesh, the group also needs to add OAuth2 providers and applications."
  echo "  3. Directory > Tokens and App passwords > Create: User = that service account,"
  echo "     Intent = API. Copy the key and paste it below."
  echo "If you leave it blank, the offboarding check reports 'not configured'."
  [ "$mesh" -eq 1 ] && echo "With mesh on, NetBird's provider must then be created by hand (the install prints the steps)."
  return 0
}

preflight_identity() { # uses config: .identity.vibe_auth_url, .identity.authentik_api_token
  local url token failed=0
  url="$(config_get '.identity.vibe_auth_url')"
  url="${url%/}"
  token="$(config_get '.identity.authentik_api_token')"

  vibe_auth_check "$url" || return 1

  if [ -n "$token" ]; then
    vibe_auth_token_check "$url" "$token" || failed=1
  else
    pf_warn "no Authentik API token: the identity-reconciliation check will report 'not configured'$(module_selected mesh && echo " and NetBird's OIDC provider must be created by hand")."
  fi
  [ "$failed" -eq 0 ]
}
