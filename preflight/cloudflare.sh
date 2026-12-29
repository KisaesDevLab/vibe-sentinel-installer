#!/usr/bin/env bash
# preflight/cloudflare.sh — verifies the firm's Cloudflare API token carries
# every permission THIS install needs (plan §2.6). Which permissions those are
# depends on the modules and the Vaultwarden mode, and lives in ONE file,
# preflight/cloudflare-scopes.json, which the wizard prints before asking for
# the token and the Vibe Appliance console shows in its prerequisites.
#
# The wizard runs cf_check_scopes right after the token is typed, so a missing
# permission is fixed at that prompt instead of at the end of the wizard.
#
# Probes: DNS edit is proven with a create+delete of a throwaway TXT record, so
# a read-only token cannot slip through - except when CF_PROBE_READ_ONLY=1
# (install.sh --preflight-only), which only reads and says so. The others are
# read probes; the edit itself is exercised when the installer provisions.
# shellcheck shell=bash

_cfp_call() { # METHOD path [body] — uses CFP_TOKEN
  local method="$1" path="$2" body="${3:-}"
  # Token via a process-substitution header file, not argv (visible in `ps`).
  local args=(-sS --max-time 20 -X "$method" "https://api.cloudflare.com/client/v4$path"
              -H "Content-Type: application/json")
  [ -n "$body" ] && args+=(--data "$body")
  curl "${args[@]}" -H @<(printf 'Authorization: Bearer %s\n' "$CFP_TOKEN") 2>/dev/null
}

_cfp_success() { jq -e '.success == true' >/dev/null 2>&1; }

# The dashboard steps for creating (or fixing) the token, for these modules.
cf_token_instructions() { # modules vaultwarden-mode
  local file="${CF_SCOPES_FILE:-$INSTALLER_ROOT/preflight/cloudflare-scopes.json}"
  local id need perm why
  echo "The Cloudflare API token needs these permissions for the modules you chose:"
  while IFS='|' read -r id need perm why; do
    [ -n "$id" ] || continue
    if [ "$need" = "required" ]; then
      printf '  - %s  (%s)\n' "$perm" "$why"
    else
      printf '  - %s  (recommended: %s)\n' "$perm" "$why"
    fi
  done < <(cf_required_scopes "$1" "$2")
  echo "Create it at: $(jq -r .create_path "$file")"
  echo "  Add each permission above as its own row (Group > Permission > Level)."
  echo "  $(jq -r .resources_note "$file")"
}

_cf_scope_probe() { # probe-id zone-id account-id domain -> 0 ok
  local probe="$1" zone_id="$2" account_id="$3" domain="$4" resp rec_id
  case "$probe" in
    dns)
      if [ "${CF_PROBE_READ_ONLY:-0}" = "1" ]; then
        _cfp_call GET "/zones/$zone_id/dns_records?per_page=1" | _cfp_success
        return
      fi
      resp="$(_cfp_call POST "/zones/$zone_id/dns_records" \
        "$(jq -n --arg n "_vibe-sentinel-preflight.${domain}" '{type:"TXT", name:$n, content:"vibe-sentinel scope probe", ttl:60}')")"
      printf '%s' "$resp" | _cfp_success || return 1
      rec_id="$(printf '%s' "$resp" | jq -r '.result.id')"
      _cfp_call DELETE "/zones/$zone_id/dns_records/$rec_id" >/dev/null
      ;;
    tunnel)          _cfp_call GET "/accounts/$account_id/cfd_tunnel?is_deleted=false&per_page=1" | _cfp_success ;;
    access)          _cfp_call GET "/accounts/$account_id/access/apps?per_page=1" | _cfp_success ;;
    waf)             _cfp_call GET "/zones/$zone_id/rulesets" | _cfp_success ;;
    # Read a documented setting, never settings/grpc: Cloudflare documents the
    # gRPC switch only in its dashboard, so an error there says nothing about
    # the token (it failed tokens that do have Zone Settings:Edit).
    settings)        _cfp_call GET "/zones/$zone_id/settings/ssl" | _cfp_success ;;
    workers_scripts) _cfp_call GET "/accounts/$account_id/workers/scripts" | _cfp_success ;;
    workers_routes)  _cfp_call GET "/zones/$zone_id/workers/routes" | _cfp_success ;;
    *) return 1 ;;
  esac
}

# cf_check_scopes <token> <domain> <modules> <vaultwarden-mode>
# PASS/FAIL per permission this install needs. Returns 1 when the token is
# invalid, cannot see the zone, or lacks a required permission; a missing
# recommended one is a WARN.
cf_check_scopes() {
  CFP_TOKEN="$1"
  local domain="$2" modules="$3" vw_mode="$4"
  local file="${CF_SCOPES_FILE:-$INSTALLER_ROOT/preflight/cloudflare-scopes.json}"

  if ! _cfp_call GET "/user/tokens/verify" | _cfp_success; then
    pf_fail "The Cloudflare API token is invalid or expired (or this host cannot reach api.cloudflare.com)." \
      "Create a new token ($(jq -r .create_path "$file")), then: sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure cloudflare"
    return 1
  fi
  pf_pass "Cloudflare token is valid."

  local zresp zone_id account_id
  zresp="$(_cfp_call GET "/zones?name=${domain}")"
  zone_id="$(printf '%s' "$zresp" | jq -r '.result[0].id // empty')"
  account_id="$(printf '%s' "$zresp" | jq -r '.result[0].account.id // empty')"
  if [ -z "$zone_id" ]; then
    pf_fail "The token cannot see a Cloudflare zone named '$domain': the domain is not on Cloudflare, or the token's Zone Resources leave it out." \
      "Edit the token: $(jq -r .resources_note "$file")"
    return 1
  fi
  pf_pass "Zone '$domain' visible to the token."

  local failed=0 id need perm why probe
  while IFS='|' read -r id need perm why; do
    [ -n "$id" ] || continue
    probe="$(jq -r --arg id "$id" '.scopes[] | select(.id == $id) | .probe' "$file")"
    if _cf_scope_probe "$probe" "$zone_id" "$account_id" "$domain"; then
      if [ "$id" = "dns" ] && [ "${CF_PROBE_READ_ONLY:-0}" = "1" ]; then
        pf_pass "Permission OK: $perm (read checked; edit not tested, nothing was changed)."
      else
        pf_pass "Permission OK: $perm."
      fi
    elif [ "$need" = "required" ]; then
      pf_fail "Missing permission: $perm. It $why." \
      "Edit the token and add $perm (the token value stays the same)."
      failed=1
    else
      pf_warn "Missing recommended permission: $perm. It $why."
    fi
  done < <(cf_required_scopes "$modules" "$vw_mode")

  if [ "$failed" -ne 0 ]; then
    echo "  $(jq -r .edit_note "$file")"
    return 1
  fi
  return 0
}

# preflight_hostnames <token> <domain> <vaultwarden-mode>
# Every name Sentinel needs is free or already Sentinel's. Read-only.
preflight_hostnames() {
  CFP_TOKEN="$1"
  local domain="$2" vw_mode="$3" zone_id h _via resp foreign failed=0
  zone_id="$(_cfp_call GET "/zones?name=${domain}" | jq -r '.result[0].id // empty' 2>/dev/null)"
  while read -r h _via; do
    resp="$(_cfp_call GET "/zones/$zone_id/dns_records?name=$h.$domain&per_page=100")"
    if ! printf '%s' "$resp" | _cfp_success; then
      pf_fail "Could not check whether $h.$domain is free in Cloudflare DNS." \
        "Run the check again in a minute; if it stays, check the token's Zone > DNS > Edit permission."
      failed=1; continue
    fi
    foreign="$(printf '%s' "$resp" | cf_foreign_records)"
    [ -n "$foreign" ] || continue
    pf_fail "$h.$domain is already used by something else ($foreign). Sentinel needs that name and will not replace it." \
      "If nothing uses it any more, delete that record in Cloudflare ($domain > DNS > Records). If it is in use, move that service to another name first."
    failed=1
  done < <(cf_hostnames "$vw_mode")
  [ "$failed" -eq 0 ] || return 1
  pf_pass "Every hostname Sentinel needs under $domain is free or already Sentinel's."
}

preflight_cloudflare() { # uses config: .firm.domain, .cloudflare.api_token, modules
  local token domain
  token="$(config_get '.cloudflare.api_token')"
  domain="$(config_get '.firm.domain')"
  if [ -z "$token" ] || [ -z "$domain" ]; then
    pf_fail "The Cloudflare token or domain is missing from the saved answers." \
      "sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure cloudflare"
    return 1
  fi
  local vw_mode
  vw_mode="$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')"
  cf_check_scopes "$token" "$domain" "${SELECTED_MODULES:-core}" "$vw_mode" || return 1
  preflight_hostnames "$token" "$domain" "$vw_mode"
}
