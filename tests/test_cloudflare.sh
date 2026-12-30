#!/usr/bin/env bash
# Cloudflare token permissions: the list for the chosen modules, and the check
# the wizard runs right after the token is typed.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/validate.sh
. "$INSTALLER_ROOT/lib/validate.sh"
# shellcheck source=wizard/wizard.sh
. "$INSTALLER_ROOT/wizard/wizard.sh"

docker() { :; }

# Fake Cloudflare API. The token decides what it may do:
#   good   - every permission
#   nowaf  - everything except Zone WAF (rulesets)
#   nozset - everything except Zone Settings
#   bad    - not a valid token
# settings/grpc is refused for EVERY token: Cloudflare does not document it.
curl() {
  local a token="" method=GET url=""
  for a in "$@"; do
    case "$a" in
      @*) token="$(sed -n 's/^Authorization: Bearer //p' "${a#@}")" ;;
      https://*) url="$a" ;;
      GET|POST|DELETE|PUT|PATCH) method="$a" ;;
    esac
  done
  printf '%s %s\n' "$method" "${url#https://api.cloudflare.com/client/v4}" >>"$T_TMP/calls"
  if [ "$token" = "bad" ]; then echo '{"success":false}'; return 0; fi
  case "$url" in
    */user/tokens/verify) echo '{"success":true}' ;;
    */zones\?name=*) echo '{"success":true,"result":[{"id":"z1","account":{"id":"a1"}}]}' ;;
    */rulesets) if [ "$token" = "nowaf" ]; then echo '{"success":false}'; else echo '{"success":true}'; fi ;;
    */settings/grpc) echo '{"success":false,"errors":[{"message":"Undefined zone setting: grpc"}]}' ;;
    */settings/*) if [ "$token" = "nozset" ]; then echo '{"success":false}'; else echo '{"success":true}'; fi ;;
    */dns_records) echo '{"success":true,"result":{"id":"r1"}}' ;;
    *) echo '{"success":true,"result":[]}' ;;
  esac
}

scope_ids() { cf_required_scopes "$1" "$2" | cut -d'|' -f1 | tr '\n' ' '; }

test_core_only_needs_the_three_always_scopes() {
  assert_eq "dns tunnel access " "$(scope_ids core tunnel)"
}

test_keys_in_tunnel_mode_needs_waf() {
  assert_eq "dns tunnel access waf " "$(scope_ids 'core keys' tunnel)"
  assert_eq "dns tunnel access " "$(scope_ids 'core keys' mesh_only)"
}

test_mesh_needs_zone_settings_and_edge_recommends_workers() {
  assert_contains "$(cf_required_scopes 'core mesh' tunnel)" "settings|recommended"
  assert_contains "$(cf_required_scopes 'core edge' tunnel)" "workers_scripts|recommended"
}

test_instructions_name_the_dashboard_path_and_permissions() {
  local out
  out="$(cf_token_instructions 'core keys mesh' tunnel)"
  assert_contains "$out" "My Profile > API Tokens"
  assert_contains "$out" "Zone > Zone WAF > Edit"
  assert_contains "$out" "Zone > Zone Settings > Edit"
  assert_not_contains "$out" "Workers"
}

test_check_passes_a_complete_token() {
  assert_ok cf_check_scopes good example-cpa.com "core keys mesh" tunnel
}

test_check_names_the_missing_permission() {
  local out rc=0
  out="$(cf_check_scopes nowaf example-cpa.com "core keys" tunnel 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "Missing permission: Zone > Zone WAF > Edit"
  assert_contains "$out" "The token value stays the same"
}

test_zone_settings_is_not_judged_by_the_grpc_setting() {
  local out rc=0
  out="$(cf_check_scopes good example-cpa.com "core mesh" tunnel 2>&1)" || rc=$?
  assert_eq 0 "$rc" "a complete token was refused"
  assert_contains "$out" "Permission OK: Zone > Zone Settings > Edit"
}

test_missing_zone_settings_warns_and_does_not_stop() {
  local out rc=0
  out="$(cf_check_scopes nozset example-cpa.com "core mesh" tunnel 2>&1)" || rc=$?
  assert_eq 0 "$rc" "a recommended permission stopped the check"
  assert_contains "$out" "Missing recommended permission: Zone > Zone Settings > Edit"
}

test_enable_grpc_never_stops_the_install() {
  # shellcheck source=lib/cloudflare.sh
  . "$INSTALLER_ROOT/lib/cloudflare.sh"
  local out answer
  # shellcheck disable=SC2034  # read by cf_enable_grpc
  CF_ZONE_ID=z1 DOMAIN=example-cpa.com
  for answer in '{"success":false,"errors":[{"message":"Undefined zone setting: grpc"}]}' 'not json' ''; do
    out="$(cf_api_call() { printf '%s' "$answer"; [ -n "$answer" ]; }; set -euo pipefail; cf_enable_grpc 2>&1; echo "went on")"
    assert_contains "$out" "example-cpa.com > Network > gRPC > On"
    assert_contains "$out" "went on"
    assert_not_contains "$out" "gRPC proxying: on"
  done
  out="$(cf_api_call() { echo '{"success":true}'; }; cf_enable_grpc 2>&1)"
  assert_contains "$out" "Zone gRPC proxying: on"
  assert_not_contains "$out" "by hand"
}

test_missing_permission_for_an_unused_module_is_not_checked() {
  assert_ok cf_check_scopes nowaf example-cpa.com "core keys" mesh_only
}

# cloudflared speaks HTTP/2 only to an https origin; NetBird is gRPC.
test_netbird_is_published_over_http2() {
  write_config '{"firm":{"domain":"example-cpa.com"}}'
  local b
  # shellcheck disable=SC2317,SC2329
  b="$(cf_api_call() { printf '%s' "$3" >"$T_TMP/ingress"; echo '{"success":true}'; }
       cf_configure_tunnel_ingress t1 tunnel >/dev/null; cat "$T_TMP/ingress")"
  assert_eq '["https://netbird-management:443","https://netbird-signal:443"]' \
    "$(printf '%s' "$b" | jq -c '[.config.ingress[] | select(.originRequest.http2Origin and .originRequest.noTLSVerify) | .service]')"
}

test_read_only_mode_changes_nothing() {
  : >"$T_TMP/calls"
  CF_PROBE_READ_ONLY=1 cf_check_scopes good example-cpa.com core tunnel >/dev/null 2>&1
  assert_not_contains "$(cat "$T_TMP/calls")" "POST"
  assert_not_contains "$(cat "$T_TMP/calls")" "DELETE"
}

test_wizard_reasks_until_the_token_has_the_permissions() {
  rm -f "$SENTINEL_CONFIG"; wizard_init_config
  SELECTED_MODULES="core keys ai"
  cfg_update '.modules.keys.vaultwarden_mode = "tunnel"'
  printf '%s\n' "example-cpa.com" "nowaf" "good" | wizard_cloudflare >"$T_TMP/o" 2>&1
  assert_eq good "$(jq -r .cloudflare.api_token "$SENTINEL_CONFIG")"
  assert_contains "$(cat "$T_TMP/o")" "Zone > Zone WAF > Edit  (adds the rate limits"
  assert_contains "$(cat "$T_TMP/o")" "Missing permission: Zone > Zone WAF > Edit"
}

test_wizard_enter_rechecks_the_same_token() {
  rm -f "$SENTINEL_CONFIG"; wizard_init_config
  SELECTED_MODULES="core keys ai"
  printf '%s\n' "example-cpa.com" "nowaf" "" "skip" | wizard_cloudflare >"$T_TMP/o" 2>&1
  assert_eq nowaf "$(jq -r .cloudflare.api_token "$SENTINEL_CONFIG")"
  assert_eq 2 "$(grep -c 'Missing permission: Zone > Zone WAF' "$T_TMP/o")"
}

# --- DNS names ---------------------------------------------------------------
# A stand-in zone: $T_TMP/dns.json holds the records.
dns_api() { # METHOD path [body]
  printf '%s %s\n' "$1" "$2" >>"$T_TMP/dnscalls"
  local n; n="$(printf '%s' "$2" | sed -n 's/.*name=\([^&]*\).*/\1/p')"
  case "$1 $2" in
    "GET /zones?name="*) echo '{"success":true,"result":[{"id":"z1"}]}' ;;
    GET*) jq -c --arg n "$n" '{success:true, result:[.[] | select(.name == $n)]}' "$T_TMP/dns.json" ;;
    *) echo '{"success":true,"result":{"id":"new"}}' ;;
  esac
}
dns_setup() { # records-json
  . "$INSTALLER_ROOT/lib/cloudflare.sh"
  printf '%s' "$1" >"$T_TMP/dns.json"; : >"$T_TMP/dnscalls"
  printf '{"firm":{"domain":"example-cpa.com"}}' >"$SENTINEL_CONFIG"
  # shellcheck disable=SC2034  # read by lib/cloudflare.sh
  CF_ZONE_ID=z1
  # shellcheck disable=SC2317,SC2329  # called by the code under test
  cf_api_call() { dns_api "$@"; }
  _cfp_call() { dns_api "$@"; }
}
OURS='"comment":"managed by vibe-sentinel-installer"'

test_another_appliances_print_name_is_left_alone() { (
  dns_setup '[{"id":"p","name":"print.example-cpa.com","type":"CNAME","content":"other.cfargotunnel.com"}]'
  out="$(preflight_hostnames good example-cpa.com tunnel 2>&1)"; assert_eq 0 "$?" "$out"
  cf_provision_hostnames t1 127.0.0.1 tunnel >/dev/null 2>&1; assert_eq 0 "$?"
  assert_eq 9 "$(grep -c '^POST' "$T_TMP/dnscalls")"
  assert_not_contains "$(cat "$T_TMP/dnscalls")" "name=print.example-cpa.com"
exit "$_t_failed" ) || _t_failed=1; }

test_a_name_in_use_is_named_before_anything_changes() { (
  dns_setup '[{"id":"s","name":"status.example-cpa.com","type":"CNAME","content":"stats.example.net","comment":null}]'
  rc=0; out="$(preflight_hostnames good example-cpa.com tunnel 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "status.example-cpa.com is already used by something else (CNAME → stats.example.net)"
  assert_eq "" "$(grep -v '^GET' "$T_TMP/dnscalls")"
exit "$_t_failed" ) || _t_failed=1; }

test_a_record_we_did_not_make_is_never_replaced() { (
  dns_setup '[{"id":"s","name":"status.example-cpa.com","type":"CNAME","content":"stats.example.net"}]'
  rc=0; out="$( (cf_ensure_dns_record status.example-cpa.com CNAME t1.cfargotunnel.com true) 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "It was left as it is"
  assert_eq "" "$(grep -v '^GET' "$T_TMP/dnscalls")"
exit "$_t_failed" ) || _t_failed=1; }

test_our_own_records_are_updated_on_a_rerun() { (
  dns_setup "[{\"id\":\"s\",\"name\":\"sentinel.example-cpa.com\",\"type\":\"CNAME\",\"content\":\"old.cfargotunnel.com\",$OURS}]"
  assert_ok preflight_hostnames good example-cpa.com tunnel
  cf_ensure_dns_record sentinel.example-cpa.com CNAME t1.cfargotunnel.com true >/dev/null 2>&1
  assert_contains "$(cat "$T_TMP/dnscalls")" "PUT /zones/z1/dns_records/s"
exit "$_t_failed" ) || _t_failed=1; }

test_our_record_of_another_type_is_replaced() { (
  dns_setup "[{\"id\":\"v\",\"name\":\"vault.example-cpa.com\",\"type\":\"A\",\"content\":\"100.64.0.1\",$OURS}]"
  cf_ensure_dns_record vault.example-cpa.com CNAME t1.cfargotunnel.com true >/dev/null 2>&1
  assert_contains "$(cat "$T_TMP/dnscalls")" "DELETE /zones/z1/dns_records/v"
  assert_contains "$(cat "$T_TMP/dnscalls")" "POST /zones/z1/dns_records"
exit "$_t_failed" ) || _t_failed=1; }

run_tests
