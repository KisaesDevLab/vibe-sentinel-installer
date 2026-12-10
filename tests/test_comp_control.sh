#!/usr/bin/env bash
# Compensating-control answers: what is refused, and the re-prompt.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/validate.sh
. "$INSTALLER_ROOT/lib/validate.sh"
# shellcheck source=wizard/wizard.sh
. "$INSTALLER_ROOT/wizard/wizard.sh"

test_blank_is_refused() {
  assert_fails comp_control_check keys ""
  assert_fails comp_control_check keys "   "
}

test_module_name_and_slug_are_refused() {
  assert_fails comp_control_check print "print"
  assert_fails comp_control_check print "Print"
  assert_fails comp_control_check keys "sentinel-keys"
  assert_fails comp_control_check mesh "none"
}

test_short_answer_is_refused_with_reason() {
  local reason rc=0
  reason="$(comp_control_check pulse "we watch it")" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$reason" "too short"
}

test_real_answer_is_accepted() {
  assert_ok comp_control_check keys "Firm uses 1Password Business with MFA"
  assert_ok comp_control_check mesh "Tailscale with SSO and MFA"
}

test_every_security_six_module_has_examples() {
  local m n
  for m in mesh keys pulse print; do
    n="$(comp_control_examples "$m" | grep -c .)"
    [ "$n" -ge 2 ] || fail_test "$m has $n examples"
    while IFS= read -r ex; do
      comp_control_check "$m" "$ex" >/dev/null || fail_test "example for $m fails its own check: $ex"
    done < <(comp_control_examples "$m")
  done
}

test_prompt_reasks_until_the_answer_stands() {
  local out err
  out="$(printf '%s\n' "" "print" "printers" "Printers on an isolated VLAN" | ask_comp_control print 2>"$T_TMP/err")"
  err="$(cat "$T_TMP/err")"
  assert_eq "Printers on an isolated VLAN" "$out"
  assert_contains "$err" "An answer is required"
  assert_contains "$err" "does not say what the firm uses"
  assert_contains "$err" "too short"
  assert_contains "$err" "Examples:"
}

run_tests
