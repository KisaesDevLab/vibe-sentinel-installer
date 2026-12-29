#!/usr/bin/env bash
# preflight/images.sh: an image this host cannot download stops the install
# before Cloudflare is touched, and says which of the three causes it is.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/secrets.sh
. "$INSTALLER_ROOT/lib/secrets.sh"
# shellcheck source=preflight/images.sh
. "$INSTALLER_ROOT/preflight/images.sh"

export SELECTED_MODULES="core edge"
timeout() { shift; "$@"; }
# shellcheck disable=SC2032  # timeout is the function above, so it does call this one
docker() {
  [ "$1 $2" = "image inspect" ] && return 1
  echo "$3" >>"$T_TMP/asked"
  case "$MODE:$3" in
    private:*vibe-sentinel*) echo "unauthorized: authentication required" >&2; return 1 ;;
    gone:*crowdsec*)         echo "no such manifest: $3" >&2; return 1 ;;
    offline:*)               echo "dial tcp: i/o timeout" >&2; return 1 ;;
  esac
  echo '{}'
}

test_all_available_passes_and_asks_only_for_selected_modules() {
  : >"$T_TMP/asked"; local out rc=0
  out="$(MODE=ok preflight_images 2>&1)" || rc=$?
  assert_eq 0 "$rc"
  assert_contains "$out" "Every image can be downloaded"
  assert_contains "$(cat "$T_TMP/asked")" "vibe-sentinel-api@sha256:"
  assert_not_contains "$(cat "$T_TMP/asked")" "greenbone"
  assert_not_contains "$(cat "$T_TMP/asked")" "firewall-bouncer"
}

test_private_images_name_the_sign_in() {
  local out rc=0
  out="$(MODE=private preflight_images 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "ghcr.io/kisaesdevlab/vibe-sentinel-api"
  assert_contains "$out" "GitHub access"
  assert_not_contains "$out" "no longer has"
}

test_a_removed_build_says_update_the_installer() {
  local out rc=0
  out="$(MODE=gone preflight_images 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "no longer has the pinned build of: crowdsec"
}

test_no_network_is_not_called_private() {
  local out rc=0
  out="$(MODE=offline preflight_images 2>&1)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "Could not ask the registry"
  assert_not_contains "$out" "refused"
}

test_the_appliance_token_is_used_unless_root_is_signed_in() {
  local v="$T_TMP/vibe" h="$T_TMP/home"
  mkdir -p "$v/docker" "$h/.docker"; echo '{"auths":{"ghcr.io":{}}}' >"$v/docker/config.json"
  local ask='. "$INSTALLER_ROOT/lib/common.sh"; echo "[${DOCKER_CONFIG:-}]"'
  assert_eq "[$v/docker]" "$(env -u DOCKER_CONFIG VIBE_DIR="$v" HOME="$h" bash -c "$ask")"
  assert_eq "[/mine]" "$(DOCKER_CONFIG=/mine VIBE_DIR="$v" HOME="$h" bash -c "$ask")"
  assert_eq "[]" "$(env -u DOCKER_CONFIG VIBE_DIR="$T_TMP/none" HOME="$h" bash -c "$ask")"
  echo '{"auths":{"ghcr.io":{"auth":"x"}}}' >"$h/.docker/config.json"
  assert_eq "[]" "$(env -u DOCKER_CONFIG VIBE_DIR="$v" HOME="$h" bash -c "$ask")"
}

run_tests
