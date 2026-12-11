#!/usr/bin/env bash
# modules/core/apply-identity.sh: re-merge, recreate only sentinel-api, and
# refuse when the identity settings did not reach the container. A stand-in
# docker records every call; nothing real runs.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

SCRIPT="$INSTALLER_ROOT/modules/core/apply-identity.sh"
BIN="$T_TMP/bin"
mkdir -p "$BIN"
export SENTINEL_COMPOSE="$SENTINEL_ETC/compose.yml"
export SENTINEL_LOG="$T_TMP/install.log"
export DOCKER_CALLS="$T_TMP/docker.calls" CONTAINER_ENV="$T_TMP/container.env"

# Root, as far as the script can tell.
cat >"$BIN/id" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "-u" ] && { echo 0; exit 0; }
exec /usr/bin/id "$@"
SH
cat >"$BIN/docker" <<'SH'
#!/usr/bin/env bash
echo "docker $*" >>"$DOCKER_CALLS"
args=" $* "
case "$args" in
  *" config "*)
    out=""; prev=""
    for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
    [ -n "$out" ] && echo "services: {}" >"$out"
    exit 0 ;;
  *" ps -q "*) echo cid123; exit 0 ;;
  *" up "*) exit 0 ;;
esac
if [ "$1" = inspect ]; then
  case "$3" in
    *State.Status*) echo running ;;
    *State.Health*) echo healthy ;;
    *Config.Env*) cat "$CONTAINER_ENV" ;;
  esac
  exit 0
fi
exit 0
SH
chmod +x "$BIN/id" "$BIN/docker"

setup_install() { # mode
  write_config '{"modules":{"selected":["core","keys"]}}'
  printf 'DOMAIN=firm.example\nVIBE_AUTH_MODE=%s\nVIBE_OIDC_ISSUER=https://firm.example/auth/application/o/sentinel-core/\nVIBE_OIDC_CLIENT_ID=abc\nVIBE_OIDC_CLIENT_SECRET=s3cr3t\nVIBE_OIDC_PUBLIC_URL=https://sentinel.firm.example\nVIBE_OIDC_INTERNAL_BASE=\n' "$1" >"$SENTINEL_ENV_FILE"
  grep '^VIBE_' "$SENTINEL_ENV_FILE" >"$CONTAINER_ENV"
  : >"$DOCKER_CALLS"
  echo "old" >"$SENTINEL_COMPOSE"
}

run_apply() { PATH="$BIN:$PATH" bash "$SCRIPT" "$@" 2>&1; }

test_applies_and_recreates_only_the_api() {
  setup_install both
  local out; out="$(run_apply)" || fail_test "apply failed: $out"
  assert_contains "$out" "Single sign-on settings applied to sentinel-api (mode: both)"
  local calls; calls="$(cat "$DOCKER_CALLS")"
  assert_contains "$calls" " config -o "
  assert_contains "$calls" "up -d --force-recreate --no-deps sentinel-api"
  assert_eq "services: {}" "$(cat "$SENTINEL_COMPOSE")" "the compose file is re-merged"
}

test_never_prints_a_value() {
  setup_install both
  local out; out="$(run_apply)"
  assert_not_contains "$out" "s3cr3t"
  assert_not_contains "$out" "=abc"
}

test_refuses_when_a_value_did_not_reach_the_container() {
  setup_install both
  sed -i 's/^VIBE_OIDC_CLIENT_ID=.*/VIBE_OIDC_CLIENT_ID=old/' "$CONTAINER_ENV"
  local out rc=0; out="$(run_apply)" || rc=$?
  [ "$rc" -ne 0 ] || fail_test "a stale container was accepted"
  assert_contains "$out" "VIBE_OIDC_CLIENT_ID did not reach the sentinel-api container"
  assert_not_contains "$out" "old"
}

test_refuses_an_unknown_mode() {
  setup_install sometimes
  local out rc=0; out="$(run_apply)" || rc=$?
  [ "$rc" -ne 0 ] || fail_test "an unknown mode was applied"
  assert_contains "$out" "must be local, both or oidc_only"
  assert_not_contains "$(cat "$DOCKER_CALLS")" " up "
}

test_container_prints_the_api_container() {
  setup_install both
  assert_eq "cid123" "$(run_apply --container)"
}

run_tests
