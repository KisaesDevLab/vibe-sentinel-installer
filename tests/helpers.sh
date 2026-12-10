#!/usr/bin/env bash
# tests/helpers.sh - tiny assertion helpers for the installer's shell tests.
# No bats: these run with plain bash on a CI runner or a dev box, without root,
# Docker or network. Each test file sources this, defines test_* functions and
# ends with `run_tests`.
# shellcheck shell=bash

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER_ROOT="$(cd "$TESTS_DIR/.." && pwd)"
export INSTALLER_ROOT

T_TMP="$(mktemp -d)"
trap 'rm -rf "$T_TMP"' EXIT

# Point every path the libraries write to at the scratch folder.
export SENTINEL_ETC="$T_TMP/etc"
export SENTINEL_CONFIG="$SENTINEL_ETC/config.json"
export SENTINEL_ENV_FILE="$SENTINEL_ETC/.env"
export SENTINEL_RISKS="$SENTINEL_ETC/preflight-risks.json"
export SENTINEL_LOG="$T_TMP/install.log"
mkdir -p "$SENTINEL_ETC"

_t_failed=0
_t_current=""

fail_test() {
  printf '  FAIL %s: %s\n' "$_t_current" "$*"
  _t_failed=1
}

assert_eq() { # expected actual [message]
  [ "$1" = "$2" ] || fail_test "${3:-values differ}: expected [$1], got [$2]"
}

assert_contains() { # haystack needle [message]
  case "$1" in
    *"$2"*) : ;;
    *) fail_test "${3:-missing text}: [$2] not in [$1]" ;;
  esac
}

assert_not_contains() { # haystack needle [message]
  case "$1" in
    *"$2"*) fail_test "${3:-unexpected text}: [$2] found in [$1]" ;;
    *) : ;;
  esac
}

assert_ok() { # command... - succeeds
  "$@" >/dev/null 2>&1 || fail_test "expected success: $*"
}

assert_fails() { # command... - fails
  if "$@" >/dev/null 2>&1; then fail_test "expected failure: $*"; fi
}

write_config() { # json
  printf '%s\n' "$1" >"$SENTINEL_CONFIG"
}

run_tests() {
  local fn rc=0
  for fn in $(declare -F | awk '{print $3}' | grep '^test_'); do
    _t_current="$fn"
    _t_failed=0
    "$fn"
    if [ "$_t_failed" -eq 0 ]; then
      printf '  ok   %s\n' "$fn"
    else
      rc=1
    fi
  done
  return "$rc"
}
