#!/usr/bin/env bash
# The second half of install.sh (from the mesh to the finished mark), run as
# written on a first install: no mesh address yet, no Vibe Vault. Containers
# and Cloudflare are stand-ins; the module scripts are the real ones.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

mkdir -p "$T_TMP/bin" "$SENTINEL_ETC/secrets"
printf t >"$SENTINEL_ETC/secrets/cf_api_token"
cp -r "$INSTALLER_ROOT/modules" "$SENTINEL_ETC/modules"
printf 'IDENTITY_ISSUER_BASE=https://auth.firm.example/auth\n' >"$SENTINEL_ENV_FILE"
write_config '{"firm":{"domain":"firm.example"},"identity":{"vibe_auth_url":"https://auth.firm.example"},
  "modules":{"selected":["core","mesh","keys","pulse","print","ai"],"keys":{"vaultwarden_mode":"tunnel"}}}'

cat >"$T_TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  *api.cloudflare.com*/zones\?name=*) echo '{"success":true,"result":[{"id":"z1","account":{"id":"a1"}}]}' ;;
  *"-X GET"*|*healthz*) echo '{"success":true,"result":[]}' ;;
  *) cat >/dev/null 2>&1; echo '{"success":true,"result":{"id":"x"}}' ;;
esac
FAKE
printf '#!/bin/sh\necho "$*" >>"%s/docker"\n' "$T_TMP" >"$T_TMP/bin/docker"
# No wt0: what the real `ip` does.
printf '#!/bin/sh\necho "Device \\"wt0\\" does not exist." >&2\nexit 1\n' >"$T_TMP/bin/ip"
chmod +x "$T_TMP/bin/"*

run_finish() {
  {
    # The head of install.sh up to its last library, then the second half.
    sed -n '/^set -euo pipefail/p' "$INSTALLER_ROOT/install.sh"
    grep -E '^\. "\$INSTALLER_ROOT/lib/' "$INSTALLER_ROOT/install.sh"
    grep "^trap .* ERR$" "$INSTALLER_ROOT/install.sh"
    cat <<'STUBS'
SELECTED_MODULES="core mesh keys pulse print ai"; export SELECTED_MODULES
DOMAIN=firm.example; VW_MODE=tunnel; TUNNEL_ID=t1; export DOMAIN
up() { echo "up $*"; }
wait_healthy() { echo "healthy $1"; }
STUBS
    sed -n '/^# 10\. Mesh/,$p' "$INSTALLER_ROOT/install.sh"
  } >"$T_TMP/finish.sh"
  SENTINEL_DATA_DIR="$T_TMP/data" PATH="$T_TMP/bin:$PATH" bash "$T_TMP/finish.sh" </dev/null 2>&1
}

test_a_first_install_runs_to_the_end() {
  local out rc=0
  mkdir -p "$T_TMP/appl/lib"
  printf '[ -s "%s/.install-complete" ] && echo "$VIBE_SENTINEL_ACTION" >"%s/told"\n' "$SENTINEL_ETC" "$T_TMP" >"$T_TMP/appl/lib/sentinel-module.sh"
  out="$(VIBE_APPLIANCE_DIR="$T_TMP/appl" run_finish)" || rc=$?
  assert_eq 0 "$rc" "$out"
  assert_eq refresh "$(cat "$T_TMP/told")" "the console is told, after the finished mark"
  assert_contains "$out" "No NetBird interface (wt0) on this host yet"
  assert_contains "$out" "healthy Vaultwarden"
  assert_contains "$out" "healthy Uptime Kuma"
  assert_contains "$out" "healthy Vibe Print gateway"
  assert_contains "$out" "Vibe Sentinel is up"
  assert_ok test -s "$SENTINEL_ETC/.install-complete"
  assert_ok cmp "$INSTALLER_ROOT/versions/manifest.json" "$SENTINEL_ETC/versions/manifest.json"
}

test_an_unexpected_stop_says_where() {
  local out rc=0
  printf '#!/bin/sh\nexit 1\n' >"$T_TMP/bin/date"; chmod +x "$T_TMP/bin/date"
  out="$(run_finish)" || rc=$?
  rm "$T_TMP/bin/date"
  assert_eq 1 "$rc"
  assert_contains "$out" "stopped unexpectedly at install.sh line"
}

run_tests
