#!/usr/bin/env bash
# Every helper the scripts call by name exists. install.sh once called `warn`
# (there is only log_warn): with `set -e` that ended every unattended install
# right after the break-glass step. shellcheck does not report it.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

test_log_and_check_helpers_are_defined() {
  local f name defs missing=""
  local -a files=()
  while IFS= read -r f; do files+=("$f"); done < <(find "$INSTALLER_ROOT" -name '*.sh' -not -path '*/tests/*' -not -path '*/.git/*')
  defs=" $(grep -hoE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)' "${files[@]}" | tr -d ' ()\t' | sort -u | tr '\n' ' ') "
  while IFS= read -r name; do
    case "$defs" in *" $name "*) : ;; *) missing="$missing $name" ;; esac
  done < <(sed -E 's/(^|[[:space:]])#.*//' "${files[@]}" |
    grep -oE '^[[:space:]]*(warn|info|error|fail|log|die|(log|pf|check|wait|cf|preflight|provision|prepare|wazuh|write|stage|validate|merge|ensure|compose|run|record|require)_[a-z0-9_]+)([[:space:]]|$)' |
    tr -d ' \t' | grep -v '_password$' | sort -u)   # names in a secrets list
  assert_eq "" "$missing" "called but not defined anywhere"
}

run_tests
