#!/usr/bin/env bash
# modules/module.sh enable: a module added after the install gets the same setup
# steps as in the install, and time to start before it is judged.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

# The function bodies only: the script itself needs root and an install.
eval "$(sed -n '/^cmd_enable() {/,/^}/p; /^module_setup_before_start() {/,/^}/p' "$INSTALLER_ROOT/modules/module.sh")"

CALLS="$T_TMP/calls"
log() { :; }; log_ok() { :; }; log_warn() { :; }
require_installed() { :; }; require_known_module() { :; }
manifest_field() { :; }; module_selected() { return 0; }; selected_modules() { echo "core keys mesh"; }
write_docker_secrets() { :; }; write_env_file() { :; }; stage_modules() { :; }
validate_env_schema() { :; }; merge_compose() { :; }
module_services() { echo "$1-svc"; }
compose_cmd() { echo "up" >>"$CALLS"; UP="$*"; }
config_get() { echo "$VW"; }
mesh_identity_ready() { return "$IDP"; }
sleep() { :; }
crowdsec_host_setup() { echo host >>"$CALLS"; }
bash() { basename "$1" >>"$CALLS"; }
cmd_health() { echo health >>"$CALLS"; [ "$(grep -c health "$CALLS")" -gt "$UNTIL" ]; }

enable() { : >"$CALLS"; cmd_enable "$1"; }

test_a_public_vault_gets_its_protection_before_it_starts() {
  VW=tunnel IDP=0 UNTIL=0 enable keys
  assert_eq "tunnel-mode-setup.sh up health health" "$(paste -sd' ' "$CALLS")"
  VW=mesh_only IDP=0 UNTIL=0 enable keys
  assert_eq "up health health" "$(paste -sd' ' "$CALLS")"
}

test_edge_prepares_the_host_and_restarts_the_worker() {
  VW=tunnel IDP=0 UNTIL=0 enable edge
  assert_eq "host up cloudflare-worker-bouncer.sh health health" "$(paste -sd' ' "$CALLS")"
  assert_contains "$UP" sentinel-worker "the worker gets its CrowdSec account"
}

test_a_slow_start_is_waited_for() {
  VW=mesh_only IDP=0 UNTIL=3 enable keys
}

test_a_module_that_never_starts_fails() {
  local rc=0
  VW=mesh_only IDP=0 UNTIL=9999 MODULE_HEALTH_TIMEOUT=20 enable keys || rc=$?
  assert_eq 1 "$rc"
}

test_mesh_is_set_up_first_and_not_waited_for_without_its_sign_in_entry() {
  local rc=0
  VW=tunnel IDP=1 UNTIL=9999 enable mesh || rc=$?
  assert_eq 1 "$rc"
  assert_eq "setup-cloudflare.sh setup-identity.sh up health health" "$(paste -sd' ' "$CALLS")"
  assert_contains "$UP" cloudflared "the tunnel gets the mesh's protocol"
  VW=tunnel IDP=0 UNTIL=0 enable keys
  assert_not_contains "$UP" cloudflared
}

run_tests
