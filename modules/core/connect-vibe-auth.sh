#!/usr/bin/env bash
# modules/core/connect-vibe-auth.sh — sign in to Sentinel with a Vibe Auth that
# runs on ANOTHER server.
#
# When Vibe Auth is on this server, use the Appliance console's Single sign-on
# panel instead. That panel only reaches the Vibe Auth beside it.
#
# Registers Sentinel with the Vibe Auth recorded at install (its address is
# .identity.vibe_auth_url), writes VIBE_OIDC_* into /etc/vibe-sentinel/.env and
# runs apply-identity.sh. It asks for Vibe Auth's console token, which is used
# once and neither stored nor printed.
#
# Safe to run again: the registration is updated, not duplicated.
# Undo: sudo bash modules/core/connect-vibe-auth.sh --disconnect
#   (Sentinel keeps the emergency sign-in; the entry left in Vibe Auth is
#   harmless and is reused by the next connect).
#
# Usage: connect-vibe-auth.sh [--disconnect]
set -euo pipefail

SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
INSTALLER_ROOT="${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}"
[ -f "$INSTALLER_ROOT/lib/common.sh" ] || INSTALLER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export INSTALLER_ROOT
# shellcheck source=../../lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"

SELF="sudo bash $INSTALLER_ROOT/modules/core/connect-vibe-auth.sh"
APPLY="${APPLY_IDENTITY:-$INSTALLER_ROOT/modules/core/apply-identity.sh}"
APPLIANCE_IDENTITY="${APPLIANCE_IDENTITY:-/opt/vibe/appliance/lib/identity.sh}"

DISCONNECT=0
case "${1:-}" in
  "") ;;
  --disconnect) DISCONNECT=1 ;;
  --help|-h) sed -n '2,21p' "$0"; exit 0 ;;
  *) die "Unknown argument: $1" "Run with --help for usage." ;;
esac

require_root
require_cmd jq
require_cmd curl
if [ ! -s "$SENTINEL_COMPOSE" ] || [ ! -s "$SENTINEL_ENV_FILE" ]; then
  die "Sentinel is not installed on this server, so there is nothing to connect. Nothing was changed." \
    "Finish the install first (Set up Sentinel in the Appliance console, or: sudo bash $INSTALLER_ROOT/install.sh), then: $SELF"
fi

env_value() { grep -m1 "^$1=" "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2- || true; }

# Reads KEY=value lines and replaces those keys in .env in one step, mode 600.
# A value never reaches a command line.
env_replace() {
  local new tmp
  new="$(cat)"
  tmp="$(mktemp "$SENTINEL_ENV_FILE.XXXXXX")"
  chmod 600 "$tmp"
  awk -F= 'NR == FNR { if ($1 != "") { n[++c] = $1; v[$1] = $0 } next }
           ($1 in v) { if (!done[$1]++) print v[$1]; next }
           { print }
           END { for (i = 1; i <= c; i++) if (!done[n[i]]++) print v[n[i]] }' \
    <(printf '%s\n' "$new") "$SENTINEL_ENV_FILE" >"$tmp"
  mv -f "$tmp" "$SENTINEL_ENV_FILE"
}

finish() {
  bash "$APPLY"
  # The Appliance console cannot see .env; let it record the new state.
  if [ -f "$APPLIANCE_IDENTITY" ]; then
    bash "$APPLIANCE_IDENTITY" report-sentinel >/dev/null 2>&1 </dev/null || true
  fi
}

if [ "$DISCONNECT" -eq 1 ]; then
  printf '%s\n' VIBE_AUTH_MODE=local VIBE_OIDC_ISSUER= VIBE_OIDC_CLIENT_ID= \
    VIBE_OIDC_CLIENT_SECRET= VIBE_OIDC_INTERNAL_BASE= | env_replace
  finish
  log_ok "Sentinel no longer uses Vibe Auth. Only the emergency sign-in works now. To connect again: $SELF"
  exit 0
fi

URL="$(config_get '.identity.vibe_auth_url')"; URL="${URL%/}"
PUBLIC_URL="$(env_value VIBE_OIDC_PUBLIC_URL)"; PUBLIC_URL="${PUBLIC_URL%/}"
case "$URL" in
  https://*) ;;
  "") die "No Vibe Auth address is recorded. Nothing was changed." \
        "Record it: sudo bash $INSTALLER_ROOT/install.sh --reconfigure vibe-auth" ;;
  *) die "The Vibe Auth address ($URL) is not https, so its token would cross the network unprotected. Nothing was changed." \
       "Give its https address: sudo bash $INSTALLER_ROOT/install.sh --reconfigure vibe-auth" ;;
esac
[ -n "$PUBLIC_URL" ] || die "VIBE_OIDC_PUBLIC_URL is missing from $SENTINEL_ENV_FILE. Nothing was changed." \
  "Re-run the installer, which writes it: sudo bash $INSTALLER_ROOT/install.sh"

# The broker is at /vibe-auth/, or at the root when Vibe Auth has a host name
# of its own. Without a token the right one answers 401.
API=""; SEEN=""
for base in "$URL/vibe-auth" "$URL"; do
  code="$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' "$base/registrations" 2>/dev/null || true)"
  SEEN="$SEEN $base/registrations: ${code:-no answer};"
  if [ "$code" = 401 ]; then API="$base/registrations"; break; fi
done
[ -n "$API" ] || die "Vibe Auth did not answer as expected at $URL ($SEEN). Nothing was changed. Common causes: Vibe Auth is stopped or still starting, or the address is another server's." \
  "Check it answers 200: curl -I $URL/vibe-auth/health . To change the address: sudo bash $INSTALLER_ROOT/install.sh --reconfigure vibe-auth . Then: $SELF"

cat <<TXT

Sentinel ($PUBLIC_URL) will be connected to Vibe Auth ($URL).

On the server that runs Vibe Auth, show its console token with:

    sudo grep ^VIBE_AUTH_CONSOLE_TOKEN= /opt/vibe/env/vibe-auth.env

Paste that line here and press Enter. Nothing appears while you paste.
Treat the token like a password: do not send it to anyone.

TXT
printf 'Token: '
TOKEN=""
IFS= read -rs TOKEN || true
printf '\n'
TOKEN="$(printf '%s' "$TOKEN" | tr -d "[:space:]\"'")"
TOKEN="${TOKEN#VIBE_AUTH_CONSOLE_TOKEN=}"
[ -n "$TOKEN" ] || die "No token was entered. Nothing was changed." "Run it again and paste the token: $SELF"

# No internalUrl: that is a container name, which another server cannot reach.
BODY="$(jq -c --arg u "$PUBLIC_URL" '{slug, displayName, baseUrl: $u,
  redirectPaths: .sso.redirectPaths, logoutPaths: .sso.logoutPaths, publicPaths: .sso.publicPaths,
  edgeGate: false}' "$INSTALLER_ROOT/modules/core/manifest.json")"
RESP="$(printf '%s' "$BODY" | curl -sS --max-time 90 -X POST -w '\n%{http_code}' \
  -H 'Content-Type: application/json' -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") \
  --data-binary @- "$API" 2>/dev/null || true)"
unset TOKEN
CODE="${RESP##*$'\n'}"; RESP="${RESP%$'\n'*}"
case "$CODE" in
  200|201) ;;
  401) die "Vibe Auth refused the token. Nothing was changed." \
         "Copy the whole line again on the server that runs Vibe Auth, then: $SELF" ;;
  503) die "Vibe Auth is still starting. Nothing was changed." "Wait two minutes, then: $SELF" ;;
  *) die "Vibe Auth could not register Sentinel (HTTP ${CODE:-none}: $(printf '%s' "$RESP" | jq -r '.error // empty' 2>/dev/null | head -c 200)). Sentinel was not changed." \
       "On the server that runs Vibe Auth: sudo docker logs vibe-auth --tail 50 . Then: $SELF" ;;
esac

# Blank internal base: Sentinel reaches Vibe Auth at its public address.
SETTINGS="$(printf '%s' "$RESP" | jq -r '.env
  | [.VIBE_OIDC_ISSUER, .VIBE_OIDC_CLIENT_ID, .VIBE_OIDC_CLIENT_SECRET] as $v
  | if ($v | all(type == "string" and test("^[!-~]+$"))) then
      "VIBE_OIDC_ISSUER=\($v[0])\nVIBE_OIDC_CLIENT_ID=\($v[1])\nVIBE_OIDC_CLIENT_SECRET=\($v[2])\nVIBE_OIDC_INTERNAL_BASE="
    else empty end' 2>/dev/null || true)"
[ -n "$SETTINGS" ] || die "Vibe Auth accepted the registration but its answer was incomplete. Sentinel was not changed." \
  "Update Vibe Auth from the console of the server that runs it, then: $SELF"

# "local" would leave only the emergency sign-in; oidc_only is the firm's choice.
case "$(env_value VIBE_AUTH_MODE)" in
  oidc_only) ;;
  *) SETTINGS="$SETTINGS"$'\n'"VIBE_AUTH_MODE=both" ;;
esac
printf '%s\n' "$SETTINGS" | env_replace
log_ok "Sentinel is registered with Vibe Auth."

finish

log_ok "Connected. Open $PUBLIC_URL and sign in with Vibe Auth."
log "Who can do what follows the Vibe Auth groups: vibe-partner is owner, vibe-admin and vibe-it are admin, vibe-manager is analyst, vibe-staff is read-only."
log "Signing out of Vibe Auth may not sign people out of Sentinel at once; a Sentinel session lasts up to 12 hours."
