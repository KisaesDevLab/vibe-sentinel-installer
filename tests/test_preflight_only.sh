#!/usr/bin/env bash
# --preflight-only: the flags, and every preflight that would otherwise
# install, start, set, record or send something.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
for f in sysctl timesync kernel smtp; do
  # shellcheck disable=SC1090
  . "$INSTALLER_ROOT/preflight/$f.sh"
done

export PREFLIGHT_READ_ONLY=1
: >"$T_TMP/calls"
sysctl() { echo "sysctl $*" >>"$T_TMP/calls"; [ "$1" = "-n" ] && echo 65530; }
systemctl() { echo "systemctl $*" >>"$T_TMP/calls"; return 1; }
timedatectl() { echo "timedatectl $*" >>"$T_TMP/calls"; [ "$1" = show ] && echo no; }
chronyc() { return 1; }
curl() { echo "curl $*" >>"$T_TMP/calls"; return 0; }
uname() { echo "5.4.0-1-generic"; }

test_help_lists_the_new_flags() {
  local out
  out="$(bash "$INSTALLER_ROOT/install.sh" --help)"
  assert_contains "$out" "--preflight-only"
  assert_contains "$out" "--reconfigure <list>"
  assert_contains "$out" "cloudflare vibe-auth smtp subnets"
}

test_unknown_reconfigure_section_is_refused_before_anything_runs() {
  local out rc=0
  out="$(bash "$INSTALLER_ROOT/install.sh" --reconfigure firewall 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "Unknown section 'firewall'"
  assert_not_contains "$out" "must run as root"
}

test_sysctl_is_not_set() {
  : >"$T_TMP/calls"
  local out rc=0
  out="$(preflight_sysctl 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "A normal install sets it"
  assert_not_contains "$(cat "$T_TMP/calls")" "sysctl -w"
}

test_timesync_is_not_enabled() {
  : >"$T_TMP/calls"
  local out rc=0
  out="$(preflight_timesync 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_not_contains "$(cat "$T_TMP/calls")" "enable"
  assert_not_contains "$(cat "$T_TMP/calls")" "set-ntp"
}

test_kernel_records_no_risk_item() {
  preflight_kernel >/dev/null 2>&1
  [ ! -e "$SENTINEL_RISKS" ] || fail_test "a risk item was written"
}

test_smtp_logs_in_but_sends_nothing() {
  write_config '{"smtp":{"host":"smtp.example-cpa.com","port":"587","username":"u","password":"p","from":"s@example-cpa.com"},"firm":{"qi_email":"qi@example-cpa.com"}}'
  : >"$T_TMP/calls"
  local out
  out="$(preflight_smtp 2>&1)"
  assert_contains "$out" "no test message sent"
  assert_contains "$(cat "$T_TMP/calls")" "-X NOOP"
  assert_not_contains "$(cat "$T_TMP/calls")" "--upload-file"
  assert_not_contains "$(cat "$T_TMP/calls")" "--mail-rcpt"
}

run_tests
