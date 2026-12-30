#!/usr/bin/env bash
# modules/core/connect-vibe-auth.sh against a stand-in Vibe Auth on another
# server. Nothing real is called.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

SCRIPT="$INSTALLER_ROOT/modules/core/connect-vibe-auth.sh"
BIN="$T_TMP/bin"; mkdir -p "$BIN"
export SENTINEL_COMPOSE="$SENTINEL_ETC/compose.yml"
export APPLY_IDENTITY="$T_TMP/apply.sh" APPLIANCE_IDENTITY="$T_TMP/none"
export CALLS="$T_TMP/calls" REQUEST="$T_TMP/request" AUTH="$T_TMP/auth" ROOT_SERVED="" POST_CODE=201 ANSWER="$T_TMP/answer"

cat >"$BIN/id" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "-u" ] && { echo 0; exit 0; }
exec /usr/bin/id "$@"
SH
cat >"$BIN/curl" <<'SH'
#!/usr/bin/env bash
echo "curl $*" >>"$CALLS"
url="${!#}"; post=0; prev=""
for a in "$@"; do
  [ "$a" = POST ] && post=1
  case "$prev $a" in "-H @"*) cat "${a#@}" >"$AUTH" ;; esac
  prev="$a"
done
if [ "$post" = 1 ]; then cat >"$REQUEST"; cat "$ANSWER"; printf '\n%s' "$POST_CODE"; exit 0; fi
case "$url" in
  */vibe-auth/registrations) [ -n "$ROOT_SERVED" ] && printf 404 || printf 401 ;;
  */registrations) [ "$ROOT_SERVED" = yes ] && printf 401 || printf 404 ;;
esac
SH
echo 'echo applied >>"$CALLS"' >"$APPLY_IDENTITY"
chmod +x "$BIN/id" "$BIN/curl"

setup() { # mode
  write_config '{"identity":{"vibe_auth_url":"https://auth.firm.example/"}}'
  printf 'A=1\nVIBE_AUTH_MODE=%s\nVIBE_OIDC_ISSUER=\nVIBE_OIDC_CLIENT_ID=\nVIBE_OIDC_CLIENT_SECRET=\nVIBE_OIDC_PUBLIC_URL=https://sentinel.firm.example\nVIBE_OIDC_INTERNAL_BASE=http://old:9000\nZ=a=b\n' "$1" >"$SENTINEL_ENV_FILE"
  echo x >"$SENTINEL_COMPOSE"; : >"$CALLS"; rm -f "$REQUEST" "$AUTH"
  printf '%s\n' '{"env":{"VIBE_OIDC_ISSUER":"https://auth.firm.example/auth/application/o/sentinel-core/","VIBE_OIDC_INTERNAL_BASE":"http://vibe-auth-authentik-server:9000","VIBE_OIDC_CLIENT_ID":"vibe-1","VIBE_OIDC_CLIENT_SECRET":"s3&\\cr3t"}}' >"$ANSWER"
}
connect() { printf '%s\n' "$1" | PATH="$BIN:$PATH" bash "$SCRIPT" "${@:2}" 2>&1; }
val() { grep "^$1=" "$SENTINEL_ENV_FILE" | cut -d= -f2-; }

test_connects_and_applies() {
  setup ''
  local out; out="$(connect 'VIBE_AUTH_CONSOLE_TOKEN=tok123')" || fail_test "failed: $out"
  assert_eq 'https://auth.firm.example/auth/application/o/sentinel-core/' "$(val VIBE_OIDC_ISSUER)"
  assert_eq 's3&\cr3t' "$(val VIBE_OIDC_CLIENT_SECRET)"
  assert_eq '' "$(val VIBE_OIDC_INTERNAL_BASE)" "a container name on another server is not kept"
  assert_eq both "$(val VIBE_AUTH_MODE)"
  assert_eq 'a=b' "$(val Z)" "other settings are kept"
  assert_eq 8 "$(wc -l <"$SENTINEL_ENV_FILE" | tr -d ' ')" "no key is duplicated or lost"
  assert_eq 600 "$(stat -c %a "$SENTINEL_ENV_FILE")"
  assert_eq 'Authorization: Bearer tok123' "$(cat "$AUTH")"
  assert_eq 'sentinel-core https://sentinel.firm.example null' "$(jq -r '[.slug, .baseUrl, (.internalUrl|tostring)] | join(" ")' "$REQUEST")"
  assert_eq '["/auth/oidc/callback"]' "$(jq -c .redirectPaths "$REQUEST")"
  assert_contains "$(cat "$CALLS")" applied
}

test_no_secret_is_shown_or_put_on_a_command_line() {
  setup ''
  local out; out="$(connect tok123)"
  assert_not_contains "$out$(cat "$CALLS" "$SENTINEL_LOG")" tok123
  assert_not_contains "$out$(cat "$CALLS" "$SENTINEL_LOG")" 's3&'
}

test_vibe_auth_with_its_own_host_name() {
  setup ''
  local out; out="$(ROOT_SERVED=yes connect tok123)" || fail_test "failed: $out"
  assert_contains "$(cat "$CALLS")" '@- https://auth.firm.example/registrations'
}

test_the_firms_mode_is_kept_only_when_it_uses_vibe_auth() {
  setup oidc_only; connect t >/dev/null; assert_eq oidc_only "$(val VIBE_AUTH_MODE)"
  setup local; connect t >/dev/null; assert_eq both "$(val VIBE_AUTH_MODE)"
}

test_every_refusal_changes_nothing() {
  local before out
  refuse() { # expected-text token
    before="$(cat "$SENTINEL_ENV_FILE")"
    if out="$(connect "$2")"; then fail_test "accepted: $1"; fi
    assert_contains "$out" "$1"
    assert_contains "$out" "What to do:"
    assert_eq "$before" "$(cat "$SENTINEL_ENV_FILE")" "$1: settings changed"
    assert_not_contains "$(cat "$CALLS")" applied
  }
  setup ''; refuse 'No token was entered' ''
  setup ''; POST_CODE=401 refuse 'refused the token' bad
  setup ''; POST_CODE=503 refuse 'still starting' t
  setup ''; echo '{"error":"boom"}' >"$ANSWER"; POST_CODE=500 refuse 'HTTP 500: boom' t
  setup ''; echo '{"env":{"VIBE_OIDC_ISSUER":"x"}}' >"$ANSWER"; refuse 'answer was incomplete' t
  setup ''; printf '%s\n' '{"env":{"VIBE_OIDC_ISSUER":"x","VIBE_OIDC_CLIENT_ID":"a\nB=1","VIBE_OIDC_CLIENT_SECRET":"y"}}' >"$ANSWER"; refuse 'answer was incomplete' t
  setup ''; ROOT_SERVED=no refuse 'did not answer as expected' t
  setup ''; write_config '{"identity":{"vibe_auth_url":"http://10.0.0.4"}}'; refuse 'is not https' t
  setup ''; rm "$SENTINEL_COMPOSE"; refuse 'not installed on this server' t
}

test_disconnect_clears_the_settings() {
  setup ''; connect t >/dev/null
  connect '' --disconnect >/dev/null || fail_test "disconnect failed"
  assert_eq local "$(val VIBE_AUTH_MODE)"
  assert_eq '' "$(val VIBE_OIDC_CLIENT_ID)$(val VIBE_OIDC_CLIENT_SECRET)$(val VIBE_OIDC_ISSUER)"
  assert_eq https://sentinel.firm.example "$(val VIBE_OIDC_PUBLIC_URL)"
}

run_tests
