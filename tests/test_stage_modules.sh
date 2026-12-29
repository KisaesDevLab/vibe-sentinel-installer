#!/usr/bin/env bash
# stage_modules: the copies are bind-mounted into containers that do not run as
# root, so another user must be able to read them (and must not write them).
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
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

run_tests
