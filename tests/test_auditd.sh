#!/usr/bin/env bash
# A missing auditd: installed after a Y/n at a terminal, automatically without
# one, and never in a read-only preflight.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=wizard/wizard.sh
. "$INSTALLER_ROOT/wizard/wizard.sh"
# shellcheck source=preflight/auditd.sh
. "$INSTALLER_ROOT/preflight/auditd.sh"

# Fakes: auditctl appears once apt-get "installs" it.
FAKE_BIN="$T_TMP/bin"; mkdir -p "$FAKE_BIN"
PATH="$FAKE_BIN:/usr/bin:/bin"; export PATH
apt-get() { echo "apt-get $*" >>"$T_TMP/apt"; printf '#!/bin/sh\necho "pid 0"\n' >"$FAKE_BIN/auditctl"; chmod +x "$FAKE_BIN/auditctl"; }
systemctl() {
  case "$1" in
    is-active) [ -x "$FAKE_BIN/auditctl" ] ;;
    show) echo 0 ;;
    *) echo "systemctl $*" >>"$T_TMP/apt" ;;
  esac
}
reset() { rm -f "$FAKE_BIN/auditctl" "$T_TMP/apt"; }

test_read_only_installs_nothing() {
  reset
  local out rc=0
  out="$(PREFLIGHT_READ_ONLY=1 preflight_auditd </dev/null 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "apt-get install -y auditd audispd-plugins"
  [ ! -e "$T_TMP/apt" ] || fail_test "apt-get ran in read-only mode"
}

test_no_terminal_installs_automatically_and_logs_it() {
  reset
  local out rc=0
  out="$(preflight_auditd </dev/null 2>&1)" || rc=$?
  assert_eq 0 "$rc"
  assert_contains "$out" "no terminal to ask at; installing it"
  assert_contains "$out" "Installed and started auditd"
  assert_contains "$(cat "$T_TMP/apt")" "install -y -qq auditd audispd-plugins"
  assert_contains "$(cat "$T_TMP/apt")" "systemctl enable --now auditd"
}

test_installed_auditd_needs_nothing() {
  reset
  printf '#!/bin/sh\necho "pid 0"\n' >"$FAKE_BIN/auditctl"; chmod +x "$FAKE_BIN/auditctl"
  local out
  out="$(preflight_auditd </dev/null 2>&1)"
  assert_contains "$out" "PASS"
  [ ! -e "$T_TMP/apt" ] || fail_test "apt-get ran although auditd was there"
}

run_tests
