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
#   bad    - not a valid token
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
  assert_contains "$(scope_ids 'core mesh' tunnel)" "settings"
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

test_missing_permission_for_an_unused_module_is_not_checked() {
  assert_ok cf_check_scopes nowaf example-cpa.com "core keys" mesh_only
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

run_tests
