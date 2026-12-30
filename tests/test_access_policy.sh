#!/usr/bin/env bash
# Who Cloudflare Access lets through to the dashboards.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/cloudflare.sh
. "$INSTALLER_ROOT/lib/cloudflare.sh"

CF_ACCOUNT_ID=a1; export CF_ACCOUNT_ID
POLICIES='{"success":true,"result":[]}'

# Answers with $POLICIES for the policy list, keeps what is written.
# shellcheck disable=SC2317
cf_api_call() { # METHOD path [body]
  case "$1 $2" in
    "GET "*/policies) printf '%s' "$POLICIES" ;;
    "GET "*) echo '{"success":true,"result":[]}' ;;
    *) printf '%s\n' "$3" >"$T_TMP/body"; echo '{"success":true,"result":{"id":"x"}}' ;;
  esac
}
includes() { jq -c '[.include[] | .email_domain.domain // .email.email]' "$T_TMP/body"; }

test_the_qi_is_let_in_from_another_mail_domain() {
  write_config '{"firm":{"domain":"server.example","qi_email":"qi@mail.example"}}'
  POLICIES='{"success":true,"result":[]}'
  cf_protect_dashboard d sentinel.server.example server.example >/dev/null
  assert_eq '["server.example","qi@mail.example"]' "$(includes)"
}

test_no_qi_address_leaves_the_domain_only() {
  write_config '{"firm":{"domain":"server.example"}}'
  POLICIES='{"success":true,"result":[]}'
  cf_protect_dashboard d sentinel.server.example server.example >/dev/null
  assert_eq '["server.example"]' "$(includes)"
}

test_people_and_conditions_added_by_hand_are_kept() {
  write_config '{"firm":{"domain":"server.example","qi_email":"qi@mail.example"}}'
  POLICIES='{"success":true,"result":[{"id":"p1","name":"firm-staff-allow","require":[{"auth_method":{"auth_method":"mfa"}}],"exclude":[],
    "include":[{"email_domain":{"domain":"server.example"}},{"email":{"email":"staff@mail.example"}}]}]}'
  cf_protect_dashboard d sentinel.server.example server.example >/dev/null
  assert_eq '["server.example","qi@mail.example","staff@mail.example"]' "$(includes)"
  assert_eq mfa "$(jq -r '.require[0].auth_method.auth_method' "$T_TMP/body")"
  assert_eq false "$(jq 'has("exclude")' "$T_TMP/body")"
}

test_an_unreadable_policy_is_not_overwritten() {
  local rc=0
  write_config '{"firm":{"domain":"server.example"}}'
  POLICIES='{"success":false,"errors":[{"message":"try later"}]}'
  rm -f "$T_TMP/body"
  (cf_ensure_access_policy app1 firm-staff-allow allow '[]') >/dev/null 2>&1 || rc=$?
  assert_eq 1 "$rc"
  assert_ok test ! -e "$T_TMP/body"
}

test_every_page_staff_open_is_protected() {
  write_config '{"firm":{"domain":"server.example"}}'
  local names
  names="$(cf_protect_dashboard() { echo "$2"; }; cf_protect_dashboards server.example | grep '\.server\.example$' | sort | tr '\n' ' ')"
  assert_eq 'nb-admin.server.example sentinel.server.example status.server.example wazuh.server.example ' "$names"
}

run_tests
