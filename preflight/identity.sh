#!/usr/bin/env bash
# preflight/identity.sh — verifies the firm's Vibe Auth is installed and
# reachable BEFORE anything is pulled (Decision 27: Sentinel deploys no
# identity provider; the one Authentik is deployed and owned by Vibe Auth,
# which serves it at {host}/auth/* and the broker at {host}/vibe-auth/*).
# Reachability is a preflight gate, not a boot step.
#
# With an Authentik API token the check also proves the token can read the
# directory, which is what the worker's identity-reconciliation check and
# modules/mesh/setup-identity.sh need. Without one, both degrade: the check
# reports "not configured" and NetBird's OIDC provider is a by-hand step.
# shellcheck shell=bash

_idp_http_code() { # url [bearer-token] -> prints HTTP status code ("000" on no answer)
  local url="$1" token="${2:-}"
  local args=(-sS --max-time 15 -o /dev/null -w '%{http_code}' -H "Accept: application/json")
  # curl prints the code even when the connection fails (000); only an empty
  # capture (curl missing or killed) needs the fallback. A token goes in via a
  # process-substitution header file, never argv.
  local code
  if [ -n "$token" ]; then
    code="$(curl "${args[@]}" -H @<(printf 'Authorization: Bearer %s\n' "$token") "$url" 2>/dev/null)" || true
  else
    code="$(curl "${args[@]}" "$url" 2>/dev/null)" || true
  fi
  printf '%s' "${code:-000}"
}

preflight_identity() { # uses config: .identity.vibe_auth_url, .identity.authentik_api_token
  local url token
  url="$(config_get '.identity.vibe_auth_url')"
  url="${url%/}"
  token="$(config_get '.identity.authentik_api_token')"

  if [ -z "$url" ]; then
    pf_fail "Vibe Auth is not installed or its URL was not given. Decision 27: Sentinel deploys no identity provider — install Vibe Auth first, then re-run."
    return 1
  fi
  case "$url" in
    https://*) : ;;
    http://*)  pf_warn "Vibe Auth URL is plain http ($url). Sign-in tokens will cross the network unencrypted unless this is a lab." ;;
    *) pf_fail "Vibe Auth URL must start with https:// (got '$url'). It is the appliance host that serves /auth/ and /vibe-auth/, e.g. https://apps.example-cpa.com."
       return 1 ;;
  esac

  local failed=0 code

  # 1. Broker health — the Vibe Auth service itself.
  if curl -fsS --max-time 15 -o /dev/null "$url/vibe-auth/health" 2>/dev/null; then
    pf_pass "Vibe Auth broker answers at $url/vibe-auth/health."
  else
    code="$(_idp_http_code "$url/vibe-auth/health")"
    pf_fail "Vibe Auth broker did not return 200 at $url/vibe-auth/health (got $code). Vibe Auth must be installed and healthy before Sentinel (Decision 27). Check the URL, DNS and that the appliance is up, then re-run."
    failed=1
  fi

  # 2. Authentik liveness — the identity provider Vibe Auth serves under /auth/.
  code="$(_idp_http_code "$url/auth/-/health/live/")"
  case "$code" in
    2*) pf_pass "Authentik (served by Vibe Auth) is live at $url/auth/-/health/live/." ;;
    *)  pf_fail "Authentik did not answer 2xx at $url/auth/-/health/live/ (got $code). NetBird and Sentinel sign-in both depend on it; wait for Vibe Auth to finish starting or fix its /auth/ route, then re-run."
        failed=1 ;;
  esac

  # 3. Optional API token — must be able to read the directory.
  if [ -n "$token" ]; then
    code="$(_idp_http_code "$url/auth/api/v3/core/users/?page_size=1" "$token")"
    if [ "$code" = "200" ]; then
      pf_pass "Authentik API token can read the directory (GET /api/v3/core/users/ → 200)."
    else
      pf_fail "Authentik API token cannot read the directory (GET $url/auth/api/v3/core/users/ → $code). It needs to be a service-account token with view permission on users and groups (Authentik: Directory → Tokens, or an API token on a service account in a group with 'Can view User' and 'Can view Group'). Fix the token or leave it blank to skip."
      failed=1
    fi
  else
    pf_warn "no Authentik API token: the identity-reconciliation check will report 'not configured' and NetBird's OIDC provider must be created by hand."
  fi

  [ "$failed" -eq 0 ] && return 0
  return 1
}
