#!/usr/bin/env bash
# keys/tunnel-mode-setup.sh: the vault's login limits at Cloudflare. A Free
# plan gets the one rule it allows, and the firm's own rules survive.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

# A stand-in curl. PLAN decides what it accepts: pro, free, none (no write
# allowed), unreadable (the rule list cannot be read). Bodies written are kept.
mkdir -p "$T_TMP/bin" "$SENTINEL_ETC/secrets"
cat >"$T_TMP/bin/curl" <<'FAKE'
#!/usr/bin/env bash
method=GET; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    https://*) url="$1" ;;
  esac
  shift
done
no='{"success":false,"errors":[{"message":"exceeded the plan"}]}'
case "$method $url" in
  "GET "*/zones\?name=*) echo '{"success":true,"result":[{"id":"z1","account":{"id":"a1"}}]}' ;;
  "GET "*phase=http_ratelimit) echo '{"success":true,"result":[{"id":"rs1","phase":"http_ratelimit","kind":"zone"}]}' ;;
  "GET "*/rulesets/rs1)
    if [ "$PLAN" = unreadable ]; then echo "$no"; else
      echo '{"success":true,"result":{"rules":[{"id":"own","version":"3","description":"the firm own rule"},{"id":"old","description":"vibe-sentinel: vaultwarden token endpoint"}]}}'
    fi ;;
  "PUT "*/entrypoint)
    body="$(cat)"; printf '%s\n' "$body" >>"$FAKE_DIR/puts"
    case "$PLAN:$(printf '%s' "$body" | grep -c http.host)" in
      pro:*|free:0) echo '{"success":true}' ;;
      *) echo "$no" ;;
    esac ;;
  "GET "*) echo '{"success":true,"result":[]}' ;;
  *) echo '{"success":true,"result":{"id":"x"}}' ;;
esac
FAKE
chmod +x "$T_TMP/bin/curl"
printf t >"$SENTINEL_ETC/secrets/cf_api_token"

run_setup() { # plan
  rm -f "$T_TMP/puts" "$SENTINEL_RISKS"
  write_config '{"firm":{"domain":"firm.example"},"modules":{"keys":{"vaultwarden_mode":"tunnel"}}}'
  PLAN="$1" FAKE_DIR="$T_TMP" PATH="$T_TMP/bin:$PATH" \
    bash "$INSTALLER_ROOT/modules/keys/tunnel-mode-setup.sh" 2>&1
}
last_put() { jq -sc 'last | [.rules[] | .ratelimit.period // .id]' "$T_TMP/puts"; }

test_a_paid_plan_gets_the_full_limits() {
  local out rc=0
  out="$(run_setup pro)" || rc=$?
  assert_eq 0 "$rc" "$out"
  assert_eq '["own",60,60]' "$(last_put)"
  assert_ok test ! -e "$SENTINEL_RISKS"
}

test_the_free_plan_gets_its_one_rule_and_says_so() {
  local out rc=0
  out="$(run_setup free)" || rc=$?
  assert_eq 0 "$rc" "$out"
  assert_eq '["own",10]' "$(last_put)"
  assert_contains "$out" "lighter limit"
  assert_contains "$(cat "$SENTINEL_RISKS")" "SENT-K-RATELIMIT-FREE"
}

test_no_limit_at_all_stops_the_setup() {
  local out rc=0
  out="$(run_setup none)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "already used by something else"
}

test_unreadable_rules_are_never_overwritten() {
  local out rc=0
  out="$(run_setup unreadable)" || rc=$?
  assert_eq 1 "$rc"
  assert_contains "$out" "Nothing was changed"
  assert_ok test ! -e "$T_TMP/puts"
}

run_tests
