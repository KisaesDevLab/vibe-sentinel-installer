#!/usr/bin/env bash
# The end of a failed preflight: a numbered list, one "Do this:" line each.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"

test_summary_numbers_each_fail_with_its_step() {
  pf_reset
  pf_fail "auditd is not installed." "sudo apt-get install -y auditd" >/dev/null || true
  pf_pass "Docker is fine." >/dev/null
  pf_fail "Missing permission: Zone > Zone WAF > Edit." "Edit the token and add it." >/dev/null || true
  local out
  out="$(pf_summary)"
  assert_contains "$out" "Preflight found 2 problem(s):"
  assert_contains "$out" "  1. auditd is not installed."
  assert_contains "$out" "     Do this: sudo apt-get install -y auditd"
  assert_contains "$out" "  2. Missing permission: Zone > Zone WAF > Edit."
  assert_contains "$out" "     Do this: Edit the token and add it."
  assert_not_contains "$out" "Docker is fine"
}

test_reset_forgets_earlier_fails() {
  pf_reset
  pf_fail "from the wizard" "x" >/dev/null || true
  pf_reset
  assert_eq "" "$(pf_summary)"
}

test_fail_prints_its_step_right_under_it() {
  local out
  out="$(pf_fail "Port 443/tcp is in use." "Switch Vaultwarden to tunnel mode." || true)"
  assert_contains "$out" "FAIL  Port 443/tcp is in use."
  assert_contains "$out" "      Do this: Switch Vaultwarden to tunnel mode."
}

test_every_preflight_fail_has_a_step() {
  # A pf_fail call whose line does not continue onto a second argument.
  local missing
  missing="$(grep -n 'pf_fail "' "$INSTALLER_ROOT"/preflight/*.sh "$INSTALLER_ROOT/install.sh" | grep -v '\\$' || true)"
  assert_eq "" "$missing" "pf_fail without a Do this step"
}

test_a_real_preflight_failure_reaches_the_summary() {
  # The way install.sh's run_preflight calls a check: sourced, then called
  # in this shell, so its FAILs land in PF_FAILURES.
  # shellcheck source=preflight/dns.sh
  . "$INSTALLER_ROOT/preflight/dns.sh"
  write_config '{"firm":{}}'
  pf_reset
  preflight_dns >/dev/null 2>&1 || true
  local out
  out="$(pf_summary)"
  assert_contains "$out" "Preflight found 1 problem(s):"
  assert_contains "$out" "  1. No firm domain in the saved answers"
  assert_contains "$out" "--reconfigure cloudflare"
}

run_tests
