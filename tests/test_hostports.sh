#!/usr/bin/env bash
# hostPorts `when` filtering: Vaultwarden's :443 is published (and checked)
# only in mesh_only mode.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/manifests.sh
. "$INSTALLER_ROOT/lib/manifests.sh"
# shellcheck source=preflight/ports.sh
. "$INSTALLER_ROOT/preflight/ports.sh"

keys_443_state() {
  manifest_host_ports keys | awk '$1 == 443 {print $4}'
}

test_443_inactive_in_tunnel_mode() {
  write_config '{"modules":{"keys":{"vaultwarden_mode":"tunnel"}}}'
  assert_eq inactive "$(keys_443_state)"
}

test_443_required_in_mesh_only_mode() {
  write_config '{"modules":{"keys":{"vaultwarden_mode":"mesh_only"}}}'
  assert_eq required "$(keys_443_state)"
}

test_443_inactive_when_mode_missing() {
  write_config '{"modules":{}}'
  assert_eq inactive "$(keys_443_state)"
}

test_ports_without_when_are_unaffected() {
  write_config '{"modules":{"keys":{"vaultwarden_mode":"tunnel"}}}'
  local states
  states="$(manifest_host_ports core | awk '{print $4}' | sort -u | tr '\n' ' ')"
  assert_eq "required " "$states"
}

# --- preflight_ports against a host whose :443 is held by the appliance ----
# Stubs: `ss` reports a listener on 443 only; Docker knows of no Sentinel
# container; a fake appliance directory makes _appliance_port_owner name Caddy.
ss() {
  case "$*" in
    *"sport = :443"*) printf 'State Recv-Q Send-Q Local Peer Process\nLISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("caddy",pid=1,fd=3))\n' ;;
    *) printf 'State Recv-Q Send-Q Local Peer Process\n' ;;
  esac
}
docker() { :; }
export VIBE_APPLIANCE_DIR="$T_TMP/appliance"
mkdir -p "$VIBE_APPLIANCE_DIR/console/manifests"

test_tunnel_mode_passes_with_caddy_on_443() {
  write_config '{"modules":{"keys":{"vaultwarden_mode":"tunnel"},"mesh":{"relay_enabled":false}}}'
  local out rc=0
  out="$(SELECTED_MODULES="core keys" preflight_ports 2>&1)" || rc=$?
  assert_eq 0 "$rc" "port check should pass in tunnel mode"
  assert_contains "$out" "PASS"
  assert_contains "$out" "Not checked: 443/tcp"
}

test_mesh_only_mode_fails_with_caddy_on_443() {
  write_config '{"modules":{"keys":{"vaultwarden_mode":"mesh_only"},"mesh":{"relay_enabled":false}}}'
  local out rc=0
  out="$(SELECTED_MODULES="core keys" preflight_ports 2>&1)" || rc=$?
  assert_eq 1 "$rc" "port check should fail in mesh_only mode"
  assert_contains "$out" "Port 443/tcp"
  assert_contains "$out" "Vibe Appliance"
}

# --- A second run, with Wazuh already up: 1514 and 1515 are Sentinel's own ---
# `ps` shows the ports the way Docker does, joined into a range.
second_run() { # container-ids-of-ours
  mkdir -p "$T_TMP/bin"
  cat >"$T_TMP/bin/docker" <<FAKE
#!/usr/bin/env bash
case "\$1 \$*" in
  ps*Ports*) echo '127.0.0.1:1514-1515->1514-1515/tcp' ;;
  ps*) printf '%s' '$1' ;;
  inspect*) printf '\n1514\n1515\n\n' ;;
esac
FAKE
  chmod +x "$T_TMP/bin/docker"
  printf '{"slug":"sentinel-core","runtime":"sentinel","hostPorts":[{"port":1514,"label":"Wazuh agent events"}]}' \
    >"$VIBE_APPLIANCE_DIR/console/manifests/sentinel-core.json"
  write_config '{"modules":{}}'
  (
    unset -f docker
    ss() {
      echo 'State Recv-Q Send-Q Local Peer Process'
      case "$*" in *":1514"|*":1515") echo 'LISTEN 0 4096 127.0.0.1:1514 0.0.0.0:* users:(("docker-proxy",pid=1,fd=3))' ;; esac
    }
    PATH="$T_TMP/bin:$PATH" SELECTED_MODULES=core preflight_ports 2>&1
  )
}

test_our_own_port_range_is_not_a_conflict() {
  local out rc=0
  out="$(second_run abc)" || rc=$?
  assert_eq 0 "$rc" "$out"
}

test_someone_elses_1514_is_named_by_process_not_as_sentinel() {
  local out rc=0
  out="$(second_run '')" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "already in use by 'docker-proxy'"
  assert_not_contains "$out" "sentinel-core"
}

run_tests
