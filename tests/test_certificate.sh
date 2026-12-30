#!/usr/bin/env bash
# The certificate step: a missing certificate stops the setup only when
# something serves with it, and a running sidecar gets the current script.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/health.sh
. "$INSTALLER_ROOT/lib/health.sh"

export SENTINEL_DATA_DIR="$T_TMP/data"
crt="$SENTINEL_DATA_DIR/certs/live/wildcard.crt"

# Every look at the clock is a minute later; no real waiting.
# shellcheck disable=SC2317
sleep() { :; }
# shellcheck disable=SC2317
date() {
  if [ "$*" != "+%s" ]; then command date "$@"; return; fi
  echo 60 >>"$T_TMP/clock"; awk '{s+=$1} END {print s}' "$T_TMP/clock"
}
# shellcheck disable=SC2317
compose_cmd() {
  echo "$*" >>"$T_TMP/compose"
  case "$1" in logs) echo "lego says no" ;; esac
}

setup() { # modules vault-mode
  export SELECTED_MODULES="$1"
  rm -rf "$SENTINEL_DATA_DIR" "$T_TMP/compose" "$T_TMP/clock"; : >"$SENTINEL_ENV_FILE"
  write_config "{\"firm\":{\"domain\":\"firm.example\"},\"modules\":{\"keys\":{\"vaultwarden_mode\":\"$2\"}}}"
}

test_missing_certificate_only_warns_when_nothing_needs_it() {
  local out rc=0
  setup "core keys pulse" tunnel
  out="$(start_certificate_sidecar 600 2>&1)" || rc=$?
  assert_eq 0 "$rc"
  assert_contains "$out" "lego says no"
  assert_contains "$out" "the setup carries on"
}

test_missing_certificate_stops_a_mesh_only_vault() {
  local out rc=0
  setup "core keys" mesh_only
  out="$(start_certificate_sidecar 600 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "lego says no"
  assert_contains "$out" "Halting"
}

test_status_page_with_its_own_tls_needs_it() {
  setup "core pulse" tunnel
  assert_fails certificate_needed
  echo 'UPTIME_KUMA_SSL_CERT=' >"$SENTINEL_ENV_FILE"
  assert_fails certificate_needed
  echo 'UPTIME_KUMA_SSL_CERT=/certs/live/wildcard.crt' >"$SENTINEL_ENV_FILE"
  assert_ok certificate_needed
}

test_running_sidecar_is_recreated() {
  local out
  setup "core" tunnel
  mkdir -p "$(dirname "$crt")"; echo cert >"$crt"
  out="$(start_certificate_sidecar 600 2>&1)"
  assert_contains "$out" "Step healthy: Wildcard certificate"
  assert_contains "$(cat "$T_TMP/compose")" "--force-recreate sentinel-certs"
}

run_tests
