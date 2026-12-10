#!/usr/bin/env bash
# --modules versus the wizard's module questions.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/validate.sh
. "$INSTALLER_ROOT/lib/validate.sh"
# shellcheck source=wizard/wizard.sh
. "$INSTALLER_ROOT/wizard/wizard.sh"

docker() { :; }

fresh_config() { rm -f "$SENTINEL_CONFIG"; wizard_init_config; }

selected() { jq -r '.modules.selected | join(" ")' "$SENTINEL_CONFIG"; }
control() { jq -r --arg m "$1" '.modules.compensating_controls[$m] // ""' "$SENTINEL_CONFIG"; }

test_resolve_prefers_cli_over_wizard() {
  assert_eq "core" "$(resolve_modules core 'core runtime mesh ai')"
  assert_eq "core keys" "$(resolve_modules core,keys 'core mesh ai')"
}

test_resolve_uses_wizard_without_cli() {
  assert_eq "core runtime mesh ai" "$(resolve_modules '' 'core runtime mesh ai')"
}

test_resolve_adds_core_and_drops_duplicates() {
  assert_eq "core keys" "$(resolve_modules 'keys,keys' '')"
}

test_resolve_rejects_unknown_module() {
  local out rc=0
  out="$(resolve_modules 'core,vault' '')" || rc=$?
  assert_eq 1 "$rc"
  assert_eq vault "$out"
}

test_excluded_security_six() {
  assert_eq "mesh keys pulse print" "$(excluded_security_six 'core ai')"
  assert_eq "pulse print" "$(excluded_security_six 'core mesh keys ai')"
  assert_eq "" "$(excluded_security_six 'core mesh keys pulse print')"
}

test_cli_core_asks_no_module_questions() {
  fresh_config
  # Only the four compensating controls are typed. Had the wizard asked its
  # seven yes/no questions first, they would swallow these lines.
  printf '%s\n' "Tailscale with SSO and MFA" "1Password Business, MFA on" \
                "Datto RMM watched by the IT provider" "Printers on an isolated VLAN" \
    | CLI_MODULES=core wizard_modules >/dev/null 2>&1
  assert_eq "core" "$(selected)"
  assert_eq "Tailscale with SSO and MFA" "$(control mesh)"
  assert_eq "1Password Business, MFA on" "$(control keys)"
  assert_eq "Datto RMM watched by the IT provider" "$(control pulse)"
  assert_eq "Printers on an isolated VLAN" "$(control print)"
}

test_cli_with_keys_asks_only_for_excluded_modules() {
  fresh_config
  printf '%s\n' "Tailscale with SSO and MFA" "Datto RMM watched by the IT provider" \
                "Printers on an isolated VLAN" "" \
    | CLI_MODULES=core,keys wizard_modules >/dev/null 2>&1
  assert_eq "core keys" "$(selected)"
  assert_eq "" "$(control keys)" "keys is included, so no control is asked for it"
  assert_eq "Printers on an isolated VLAN" "$(control print)"
  assert_eq tunnel "$(jq -r .modules.keys.vaultwarden_mode "$SENTINEL_CONFIG")"
}

test_wizard_answers_used_without_cli() {
  fresh_config
  # yes to everything except mesh and scan; then mesh's control; then the
  # Vaultwarden mode (Enter = default).
  printf '%s\n' y y n y y y n "Tailscale with SSO and MFA" "" \
    | CLI_MODULES="" wizard_modules >/dev/null 2>&1
  assert_eq "core runtime edge keys pulse print ai" "$(selected)"
  assert_eq "Tailscale with SSO and MFA" "$(control mesh)"
}

run_tests
