#!/usr/bin/env bash
# The Vibe Auth check: which half failed, and what to do about it.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=preflight/identity.sh
. "$INSTALLER_ROOT/preflight/identity.sh"

# Fake HTTP: SCENARIO picks the answers.
#   ok         - Authentik 200, broker 200
#   nobroker   - Authentik 200, broker 404, behind Cloudflare
#   down       - nothing answers; the name resolves
#   nodns      - nothing answers; the name does not resolve
#   wrongsite  - 404 everywhere
curl() {
  local a url="" server="nginx"
  for a in "$@"; do case "$a" in https://*|http://*) url="$a" ;; esac; done
  case "$SCENARIO" in
    down|nodns) printf '\n000'; return 7 ;;
    nobroker) server="cloudflare" ;;
  esac
  local code=404
  case "$SCENARIO:$url" in
    ok:*/auth/-/health/live/|nobroker:*/auth/-/health/live/) code=204 ;;
    ok:*/vibe-auth/health) code=200 ;;
    ok:*/api/v3/core/users/*) code=200 ;;
  esac
  printf 'HTTP/2 %s\r\nserver: %s\r\n\r\n\n%s' "$code" "$server" "$code"
}
getent() { [ "$SCENARIO" != "nodns" ]; }
host() { [ "$SCENARIO" != "nodns" ]; }
nslookup() { [ "$SCENARIO" != "nodns" ]; }

run_check() { local rc=0; OUT="$(vibe_auth_check "$1" 2>&1)" || rc=$?; RC="$rc"; }

test_both_healthy_passes() {
  SCENARIO=ok run_check https://apps.example-cpa.com
  assert_eq 0 "$RC"
  assert_contains "$OUT" "Vibe Auth is healthy"
}

test_broker_missing_is_named_and_cloudflare_is_called_out() {
  SCENARIO=nobroker run_check https://auth.example-cpa.com
  assert_eq 1 "$RC"
  assert_contains "$OUT" "Authentik answers"
  assert_contains "$OUT" "broker is not installed, or not routed at /vibe-auth/"
  assert_contains "$OUT" "returned 404"
  assert_contains "$OUT" "behind Cloudflare"
  assert_contains "$OUT" "auth.example-cpa.com points to"
}

test_unreachable_says_so() {
  SCENARIO=down run_check https://apps.example-cpa.com
  assert_eq 1 "$RC"
  assert_contains "$OUT" "nothing answered"
}

test_unresolvable_name_says_dns() {
  SCENARIO=nodns run_check https://apps.example-cpa.com
  assert_eq 1 "$RC"
  assert_contains "$OUT" "does not resolve in DNS"
}

test_some_other_site_is_not_vibe_auth() {
  SCENARIO=wrongsite run_check https://www.example-cpa.com
  assert_eq 1 "$RC"
  assert_contains "$OUT" "it is not Vibe Auth"
}

test_url_must_be_https() {
  SCENARIO=ok run_check apps.example-cpa.com
  assert_eq 1 "$RC"
  assert_contains "$OUT" "must start with https://"
}

test_token_instructions_depend_on_mesh() {
  assert_contains "$(authentik_token_instructions 'core mesh ai')" "NetBird's sign-in (OIDC) provider"
  assert_not_contains "$(authentik_token_instructions 'core keys ai')" "NetBird"
  assert_contains "$(authentik_token_instructions 'core')" "Intent = API"
}

test_token_that_reads_the_directory_passes() {
  SCENARIO=ok
  assert_ok vibe_auth_token_check https://apps.example-cpa.com tok
  SCENARIO=nobroker
  assert_fails vibe_auth_token_check https://apps.example-cpa.com tok
}

run_tests
