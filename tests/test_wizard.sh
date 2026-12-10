#!/usr/bin/env bash
# The wizard end to end, with typed answers piped in.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/validate.sh
. "$INSTALLER_ROOT/lib/validate.sh"
# shellcheck source=wizard/wizard.sh
. "$INSTALLER_ROOT/wizard/wizard.sh"

docker() { :; }   # no vibe-caddy on this "host"
export WIZARD_SKIP_CHECKS=1   # no network: the prompt-time checks have their own tests

# Answers in the order the wizard asks. Callers may override pieces.
firm_answers() { printf '%s\n' "Example CPA LLC" "MO" "Pat Quinn" "pat@example-cpa.com" "" "" ""; }
module_answers() { printf '%s\n' y y y y y y n ""; }
cloudflare_answers() { printf '%s\n' "example-cpa.com" "cf-token-123"; }
identity_answers() { printf '%s\n' "https://apps.example-cpa.com/" ""; }
smtp_answers() { printf '%s\n' "smtp.example-cpa.com" "" "" ""; }
subnet_answers() { printf '%s\n' "" "" "" "" ""; }
option_answers() { printf '%s\n' n 2 ""; }

all_answers() {
  firm_answers; module_answers; cloudflare_answers; identity_answers
  smtp_answers; subnet_answers; option_answers
}

test_full_wizard_writes_the_config_shape() {
  rm -f "$SENTINEL_CONFIG"
  all_answers | run_wizard >/dev/null 2>&1
  assert_eq "Example CPA LLC" "$(jq -r .firm.legal_name "$SENTINEL_CONFIG")"
  assert_eq 1000 "$(jq -r .firm.consumer_count_estimate "$SENTINEL_CONFIG")"
  assert_eq "core runtime edge mesh keys pulse print ai" "$(jq -r '.modules.selected | join(" ")' "$SENTINEL_CONFIG")"
  assert_eq tunnel "$(jq -r .modules.keys.vaultwarden_mode "$SENTINEL_CONFIG")"
  assert_eq cf-token-123 "$(jq -r .cloudflare.api_token "$SENTINEL_CONFIG")"
  assert_eq "https://apps.example-cpa.com" "$(jq -r .identity.vibe_auth_url "$SENTINEL_CONFIG")"
  assert_eq "sentinel@example-cpa.com" "$(jq -r .smtp.from "$SENTINEL_CONFIG")"
  assert_eq self-worker "$(jq -r .external_port_check.method "$SENTINEL_CONFIG")"
  assert_eq 3 "$(jq -r .retention.archive_years "$SENTINEL_CONFIG")"
  assert_eq false "$(jq -r .modules.mesh.relay_enabled "$SENTINEL_CONFIG")"
}

test_rerun_keeps_saved_answers_as_defaults() {
  rm -f "$SENTINEL_CONFIG"
  all_answers | run_wizard >/dev/null 2>&1
  # Second run: press Enter everywhere except where a value has no default.
  { printf '\n%.0s' 1 2 3 4 5 6 7; module_answers; printf '%s\n' "" "cf-token-456"; printf '\n\n'
    printf '\n\n\n\n'; subnet_answers; option_answers; } | run_wizard >/dev/null 2>&1
  assert_eq "Example CPA LLC" "$(jq -r .firm.legal_name "$SENTINEL_CONFIG")"
  assert_eq "example-cpa.com" "$(jq -r .firm.domain "$SENTINEL_CONFIG")"
  assert_eq cf-token-456 "$(jq -r .cloudflare.api_token "$SENTINEL_CONFIG")"
  assert_eq "smtp.example-cpa.com" "$(jq -r .smtp.host "$SENTINEL_CONFIG")"
}

test_secrets_never_reach_the_jq_command_line() {
  local body
  body="$(declare -f wizard_cloudflare wizard_identity wizard_smtp)"
  assert_not_contains "$body" '--arg t'
  assert_contains "$body" 'env.CF_TOKEN'
  assert_contains "$body" 'env.SMTP_PASS'
}

run_tests
