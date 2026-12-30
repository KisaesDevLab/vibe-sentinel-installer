#!/usr/bin/env bash
# stage_modules: the copies are bind-mounted into containers that do not run as
# root, so another user must be able to read them (and must not write them).
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/secrets.sh
. "$INSTALLER_ROOT/lib/secrets.sh"
# shellcheck source=lib/compose-merge.sh
. "$INSTALLER_ROOT/lib/compose-merge.sh"

test_staged_modules_are_readable_but_not_writable_by_others() {
  local bad
  export SELECTED_MODULES="core edge"
  ( umask 077; stage_modules )
  [ -f "$SENTINEL_ETC/modules/core/db-init/10-create-databases.sh" ]
  bad="$(find "$SENTINEL_ETC/modules" \( -type f ! -perm -044 \) -o \( -type d ! -perm -055 \) -o -perm /022)"
  assert_eq "" "$bad"
}

test_mesh_config_is_rendered_on_every_staging() {
  local f="$SENTINEL_ETC/modules/mesh/management.json"
  export SELECTED_MODULES="core mesh"
  printf '{"firm":{"domain":"firm.example"}}' >"$SENTINEL_CONFIG"
  printf 'IDENTITY_ISSUER_BASE=https://auth.firm.example/auth\n' >"$SENTINEL_ENV_FILE"
  stage_modules; local key; key="$(jq -r .DataStoreEncryptionKey "$f")"; stage_modules
  # NetBird cannot write its key itself (read-only mount), and must keep it.
  assert_eq 32 "$(printf '%s' "$key" | base64 -d | wc -c | tr -d ' ')"
  assert_eq "$key" "$(jq -r .DataStoreEncryptionKey "$f")"
  assert_eq 600 "$(stat -c %a "$f")"
  assert_eq 0 "$(grep -c '__SENTINEL_DOMAIN__\|__IDENTITY_ISSUER_BASE__' "$f")"
  assert_contains "$(cat "$f")" "https://auth.firm.example/auth/application/o/netbird/"
}

# Falco reads every file in rules.d as rules and exits on one that is not YAML.
test_falco_rules_folder_holds_only_rules() {
  assert_eq "" "$(find "$INSTALLER_ROOT/modules/runtime/falco-rules" -type f ! -name '*.yaml')"
}

run_tests
