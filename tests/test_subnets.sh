#!/usr/bin/env bash
# CIDR validation and correction, and the host-interface default.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/validate.sh
. "$INSTALLER_ROOT/lib/validate.sh"
# shellcheck source=wizard/wizard.sh
. "$INSTALLER_ROOT/wizard/wizard.sh"

check() { local rc=0 out; out="$(cidr_check "$1")" || rc=$?; printf '%s %s' "$rc" "$out"; }

test_aligned_networks_pass() {
  assert_eq "0 192.168.1.0/24" "$(check 192.168.1.0/24)"
  assert_eq "0 10.0.0.0/8" "$(check 10.0.0.0/8)"
  assert_eq "0 192.168.0.0/22" "$(check 192.168.0.0/22)"
  assert_eq "0 10.1.2.3/32" "$(check 10.1.2.3/32)"
}

test_host_bits_are_corrected() {
  assert_eq "2 192.168.0.0/22" "$(check 192.168.1.0/22)"
  assert_eq "2 192.168.1.0/24" "$(check 192.168.1.77/24)"
  assert_eq "2 172.16.0.0/12" "$(check 172.20.5.1/12)"
}

test_garbage_is_refused() {
  assert_contains "$(check 192.168.1.0)" "1 "
  assert_contains "$(check 300.1.1.0/24)" "above 255"
  assert_contains "$(check 192.168.1.0/40)" "above /32"
  assert_contains "$(check office)" "not a subnet"
}

test_problems_list_names_the_fix() {
  assert_eq "" "$(subnets_problems '192.168.1.0/24,10.0.0.0/8')"
  assert_contains "$(subnets_problems '192.168.1.0/24,192.168.1.0/22')" "use 192.168.0.0/22"
}

test_default_comes_from_host_interfaces() {
  local ipout
  ipout="$(printf '%s\n' \
    "1: lo    inet 127.0.0.1/8 scope host lo" \
    "2: eth0    inet 192.168.10.37/24 brd 192.168.10.255 scope global eth0" \
    "3: docker0    inet 172.17.0.1/16 scope global docker0" \
    "4: br-1a2b    inet 172.18.0.1/16 scope global br-1a2b" \
    "5: wt0    inet 100.64.0.5/16 scope global wt0" \
    "6: eth1    inet 10.20.30.4/23 scope global eth1" \
    "7: eth2    inet 203.0.113.9/24 scope global eth2")"
  assert_eq "192.168.10.0/24,10.20.30.0/23" "$(host_subnets "$ipout")"
}

test_prompt_offers_the_corrected_network() {
  local out
  ask_subnets out "Subnets" "x" < <(printf '%s\n' "192.168.1.0/22" "y") >"$T_TMP/o" 2>&1
  assert_eq "192.168.0.0/22" "$out"
  assert_contains "$(cat "$T_TMP/o")" "its network is 192.168.0.0/22"
}

test_prompt_reasks_after_refused_correction_or_garbage() {
  local out
  ask_subnets out "Subnets" "x" < <(printf '%s\n' "192.168.1.0/22" "n" "office lan" "10.0.0.0/8,192.168.5.0/24") >"$T_TMP/o" 2>&1
  assert_eq "10.0.0.0/8,192.168.5.0/24" "$out"
  assert_contains "$(cat "$T_TMP/o")" "not a subnet"
}

run_tests
