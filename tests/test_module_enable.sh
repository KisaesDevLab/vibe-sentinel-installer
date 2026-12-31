#!/usr/bin/env bash
# modules/module.sh enable: a module added after the install gets the same setup
# steps as in the install, and time to start before it is judged.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

# The function bodies only: the script itself needs root and an install.
eval "$(sed -n '/^cmd_enable() {/,/^}/p; /^module_setup_before_start() {/,/^}/p' "$INSTALLER_ROOT/modules/module.sh")"

CALLS="$T_TMP/calls"
log() { :; }; log_ok() { :; }; log_warn() { :; }
require_installed() { :; }; require_known_module() { :; }; require_deployed_version() { :; }
manifest_field() { :; }; module_selected() { return 0; }; selected_modules() { echo "core keys mesh"; }
write_docker_secrets() { :; }; write_env_file() { :; }; stage_modules() { :; }
validate_env_schema() { :; }; merge_compose() { :; }
module_services() { echo "$1-svc"; }
compose_cmd() { if [ "$1" = restart ]; then echo "restart-$2" >>"$CALLS"; else echo "up" >>"$CALLS"; UP="$*"; fi; }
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

# Falco reads its rules when it starts: re-staged rules alone would sit unused.
test_changed_falco_rules_are_put_to_use() {
  VW=tunnel IDP=0 UNTIL=0 enable runtime
  assert_eq "up restart-falco health health" "$(paste -sd' ' "$CALLS")"
}

# New installer files, old Sentinel: a switch would start the new worker on a
# database that has not been upgraded.
test_a_switch_waits_for_the_upgrade() {
  local out rc=0 v
  export INSTALLER_ROOT SENTINEL_ETC
  v="$(jq -r .sentinel_version "$INSTALLER_ROOT/versions/manifest.json")"
  echo '. "$INSTALLER_ROOT/lib/common.sh"; . "$INSTALLER_ROOT/lib/secrets.sh"; "$@"' >"$T_TMP/lib-call.sh"
  lib() { command bash "$T_TMP/lib-call.sh" "$@" 2>&1; }
  check() { lib require_deployed_version; }
  echo "IMG_SENTINEL_API=ghcr.io/kisaesdevlab/vibe-sentinel-api@sha256:old" >"$SENTINEL_ENV_FILE"
  out="$(check)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "upgrade/upgrade.sh $v"
  echo "IMG_SENTINEL_API=$(lib resolve_image sentinel-api)" >"$SENTINEL_ENV_FILE"
  assert_eq "" "$(check)"
  rm "$SENTINEL_ENV_FILE"; assert_eq "" "$(check)"
}

# The real script: the console is told after a switch, also one that fails, and
# with the exit code left as it was. Not after a mere look.
test_the_appliance_console_is_told() {
  local rc=0 run="$T_TMP/module.sh"
  mkdir -p "$T_TMP/appl/lib"
  echo 'echo "$VIBE_SENTINEL_ACTION" >>"$TOLD"; exit "${TELL_RC:-0}"' >"$T_TMP/appl/lib/sentinel-module.sh"
  { echo 'set -euo pipefail; . "$INSTALLER_ROOT/lib/common.sh"'
    echo 'usage() { :; }; cmd_enable() { return "$RC"; }; cmd_disable() { :; }; cmd_status() { :; }; cmd_health() { :; }'
    sed -n '/^# --- dispatch/,$p' "$INSTALLER_ROOT/modules/module.sh"; } >"$run"
  export TOLD="$T_TMP/told" INSTALLER_ROOT VIBE_APPLIANCE_DIR="$T_TMP/appl"; : >"$TOLD"
  RC=0 command bash "$run" status; RC=0 command bash "$run" health keys
  assert_eq "" "$(cat "$TOLD")"
  RC=0 command bash "$run" enable keys; RC=0 command bash "$run" disable edge
  RC=3 command bash "$run" enable keys || rc=$?
  assert_eq 3 "$rc"
  assert_eq "refresh refresh refresh" "$(paste -sd' ' "$TOLD")"
  RC=0 TELL_RC=1 command bash "$run" enable keys >"$T_TMP/out" 2>&1
  assert_contains "$(cat "$T_TMP/out")" "doctor.sh"
}

run_tests
