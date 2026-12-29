#!/usr/bin/env bash
# modules/mesh/setup-identity.sh against a stand-in Authentik: a good answer is
# a good answer (the status code was once lost in a subshell), and a refused
# token is reported with its code.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

printf '{"firm":{"domain":"firm.example"}}' >"$SENTINEL_CONFIG"
printf 'IDENTITY_ISSUER_BASE=https://auth.firm.example/auth\nAUTHENTIK_API_TOKEN=tok\n' >"$SENTINEL_ENV_FILE"
export CALLS="$T_TMP/calls" INSTALLER_ROOT
mkdir -p "$T_TMP/bin"
cat >"$T_TMP/bin/curl" <<'EOS'
#!/usr/bin/env bash
out="" method=GET url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; -X) method="$2"; shift ;; http*) url="$1" ;; -w|-H|--max-time|--data-binary) shift ;; esac
  shift
done
[ -n "$out" ] || { echo '{"device_authorization_endpoint":"x"}'; exit 0; }
code=200; body='{"results":[]}'
case "$method ${url#*api/v3/}" in
  "GET core/users/"*)          code="$TOKEN_CODE" ;;
  "GET flows/instances/"*)     body="{\"results\":[{\"slug\":\"${url#*slug=}\",\"pk\":\"f1\"}]}" ;;
  "GET propertymappings/"*)    body='{"results":[{"managed":"goauthentik.io/providers/oauth2/scope-openid","pk":"1"},{"managed":"goauthentik.io/providers/oauth2/scope-email","pk":"2"},{"managed":"goauthentik.io/providers/oauth2/scope-profile","pk":"3"}]}' ;;
  "GET crypto/"*)              body='{"results":[{"name":"authentik Self-signed Certificate","pk":"k1"}]}' ;;
  "POST providers/oauth2/")    code=201; body='{"pk":7}' ;;
  "GET core/applications/"*)   code=404; body='{}' ;;
  "POST core/applications/")   code=201; body='{}' ;;
  "GET core/brands/"*)         body='{"results":[{"default":true,"brand_uuid":"b1","flow_device_code":null}]}' ;;
esac
echo "$method ${url#*api/v3/}" >>"$CALLS"
printf '%s' "$body" >"$out"; printf '%s' "$code"
EOS
chmod +x "$T_TMP/bin/curl"; export PATH="$T_TMP/bin:$PATH"

setup() { : >"$CALLS"; TOKEN_CODE="$1" bash "$INSTALLER_ROOT/modules/mesh/setup-identity.sh" 2>&1; }

test_provider_application_and_brand_are_set() {
  local out rc=0
  out="$(setup 200)" || rc=$?
  assert_eq 0 "$rc"
  assert_contains "$out" "OAuth2 provider 'netbird' created (pk 7)"
  assert_contains "$(cat "$CALLS")" "POST core/applications/"
  assert_contains "$(cat "$CALLS")" "PATCH core/brands/b1/"
}

test_a_refused_token_is_reported_with_its_code() {
  local out rc=0
  out="$(setup 403)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "(HTTP 403)"
  assert_not_contains "$(cat "$CALLS")" "POST"
}

run_tests
