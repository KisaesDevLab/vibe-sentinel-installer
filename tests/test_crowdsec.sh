#!/usr/bin/env bash
# CrowdSec's log source, Sentinel's account with it, and switching edge on and off.
# The stand-ins below are called by the function under test.
# shellcheck disable=SC2317,SC2329
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
export RSYSLOG_DROPIN="$T_TMP/rsyslog.d/10-vibe-sentinel.conf" AUTH_LOG="$T_TMP/auth.log"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/crowdsec.sh
. "$INSTALLER_ROOT/lib/crowdsec.sh"
CALLS="$T_TMP/calls"
systemctl() { echo "systemctl $*" >>"$CALLS"; }
log_warn() { echo "$*"; }
EDGE="$INSTALLER_ROOT/modules/edge"

test_crowdsec_reads_the_hosts_log_where_it_is_mounted() {
  assert_contains "$(cat "$EDGE/compose.yml")" "- /var/log:/var/log/host:ro"
  assert_contains "$(cat "$EDGE/acquis/host.yaml")" "- /var/log/host/auth.log"
  assert_contains "$(cat "$EDGE/compose.yml")" "/edge/acquis/host.yaml:/etc/crowdsec/acquis.d/host.yaml:ro"
}

test_the_firewall_and_the_reader_agree_on_the_prefix() {
  assert_contains "$(cat "$EDGE/firewall-bouncer.yaml")" 'deny_log_prefix: "vibe-block: "'
  assert_contains "$(cat "$EDGE/rsyslog.conf")" '"vibe-block: " stop'
}

test_the_log_filter_is_installed_once_and_removed() {
  mkdir -p "$(dirname "$RSYSLOG_DROPIN")"; : >"$CALLS"; : >"$AUTH_LOG"
  assert_eq "" "$(crowdsec_host_setup)"
  crowdsec_host_setup
  assert_eq 1 "$(wc -l <"$CALLS" | tr -d ' ')" "rsyslog is restarted only when the file changed"
  crowdsec_host_remove
  crowdsec_host_remove
  assert_eq 2 "$(wc -l <"$CALLS" | tr -d ' ')"
  assert_fails test -e "$RSYSLOG_DROPIN"
}

test_a_server_without_a_sign_in_log_is_told() {
  rm -rf "$AUTH_LOG" "$(dirname "$RSYSLOG_DROPIN")"
  assert_contains "$(crowdsec_host_setup)" "apt-get install -y rsyslog"
}

test_nothing_is_reported_to_crowdsecs_cloud() {
  assert_contains "$(cat "$EDGE/compose.yml")" 'DISABLE_ONLINE_API: "true"'
}

test_passwords_are_files_not_environment_values() {
  assert_not_contains "$(cat "$EDGE/compose.yml")" 'AGENT_PASSWORD: '
  assert_contains "$(cat "$EDGE/compose.yml")" "CROWDSEC_PASSWORD_FILE: /run/secrets/crowdsec_machine_password"
}

test_switching_edge_off_restarts_the_worker_and_never_stops_it() {
  eval "$(sed -n '/^cmd_disable() {/,/^}/p' "$INSTALLER_ROOT/modules/module.sh")"
  : >"$CALLS"
  log() { :; }; log_ok() { :; }
  require_installed() { :; }; require_known_module() { :; }; manifest_disable_requires() { :; }
  selected_modules() { echo "core edge"; }; module_selected() { return 0; }; manifest_field() { :; }
  module_services() { echo crowdsec; }; set_selected_modules() { :; }; stage_modules() { :; }; merge_compose() { :; }
  compose_cmd() { echo "$*" >>"$CALLS"; }
  cmd_disable edge "" ""
  assert_eq "stop crowdsec|rm -f crowdsec|up -d --no-deps sentinel-worker" "$(paste -sd'|' "$CALLS")"
}

run_tests
