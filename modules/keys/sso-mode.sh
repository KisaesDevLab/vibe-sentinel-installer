#!/usr/bin/env bash
# modules/keys/sso-mode.sh — the ONLY supported way to change Vaultwarden's
# single sign-on stage (Decision 28).
#
#   off       default. No SSO_* on the container; master-password login only.
#   mixed     SSO sign-in through the firm's Authentik (served by Vibe Auth,
#             Decision 27) AND master-password login both work.
#   sso_only  SSO is the only way in. Allowed only after a recorded
#             identity-outage drill: the firm has proven it can still reach
#             its vault when the identity provider is down.
#
# The gate, enforced here and nowhere else:
#   * mixed/sso_only need the pinned Vaultwarden tag in versions/manifest.json
#     to be >= 1.34.0 (the first release with OIDC sign-in) AND harness_passed
#     true for it - the harness must have verified the SSO_* behaviour on that
#     exact build, because a break in it is silent (people simply cannot log in,
#     or log in as the wrong account).
#   * sso_only additionally needs /etc/vibe-sentinel/identity-outage-drill.json.
#   * mixed/sso_only need the client secret the operator created in Authentik,
#     supplied as the docker secret file
#     /etc/vibe-sentinel/secrets/vaultwarden_sso_client_secret.
#
# What it does: writes the SSO_* values into /etc/vibe-sentinel/.env (600,
# FIM-monitored), updates VAULTWARDEN_SSO_MODE, writes a change record the same
# way maintenance-mode.sh does (a marker the Sentinel API turns into a change
# record), re-merges the compose and recreates ONLY the vaultwarden service.
#
# Usage:
#   sso-mode.sh off|mixed|sso_only [--reason "..."] [--approver "QI name"]
#   sso-mode.sh --status
set -euo pipefail

SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
INSTALLER_ROOT="${INSTALLER_ROOT:-/opt/vibe-sentinel-installer}"
[ -f "$INSTALLER_ROOT/lib/common.sh" ] || INSTALLER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/vibe-sentinel-installer"
# shellcheck source=../../lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=../../lib/health.sh
. "$INSTALLER_ROOT/lib/health.sh"
# shellcheck source=../../lib/compose-merge.sh
. "$INSTALLER_ROOT/lib/compose-merge.sh"

require_root
require_cmd jq

DATA_DIR="${SENTINEL_DATA_DIR:-/var/lib/vibe-sentinel}"
KEYS_DIR="$DATA_DIR/keys"
MARKER="$KEYS_DIR/sso-mode.json"
HISTORY="$KEYS_DIR/sso-mode.history.jsonl"
SECRETS_DIR="${SECRETS_DIR:-$SENTINEL_ETC/secrets}"
SECRET_FILE="$SECRETS_DIR/vaultwarden_sso_client_secret"
DRILL_FILE="$SENTINEL_ETC/identity-outage-drill.json"
MIN_TAG="1.34.0"

MODE=""
REASON=""
APPROVER=""
SHOW_STATUS=0

while [ $# -gt 0 ]; do
  case "$1" in
    off|mixed|sso_only) [ -z "$MODE" ] || die "Only one mode may be given (got '$MODE' and '$1')." "Run with --help for usage."
                        MODE="$1"; shift ;;
    --status)   SHOW_STATUS=1; shift ;;
    --reason)   REASON="${2:?--reason needs a value}"; shift 2 ;;
    --approver) APPROVER="${2:?--approver needs a value}"; shift 2 ;;
    --help|-h)  sed -n '2,34p' "$0"; exit 0 ;;
    *) die "Unknown argument: $1" "Run with --help for usage." ;;
  esac
done

env_value() { grep -m1 "^$1=" "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2- || true; }
CURRENT_MODE="$(env_value VAULTWARDEN_SSO_MODE)"
CURRENT_MODE="${CURRENT_MODE:-off}"

if [ "$SHOW_STATUS" -eq 1 ] || [ -z "$MODE" ]; then
  [ -n "$MODE" ] && die "Pass either a mode or --status, not both." "Run with --help for usage."
  [ "$SHOW_STATUS" -eq 1 ] || die "Nothing to do." "Pass off, mixed or sso_only, or --status. Run with --help for usage."
  log "Vaultwarden SSO mode: $CURRENT_MODE (Decision 28)"
  if [ -s "$MARKER" ]; then jq . "$MARKER"; else echo "No change record yet - the mode has never been changed from the installed default."; fi
  tag="$(json_get "$MANIFEST_FILE" '.images["vaultwarden"].tag')"
  passed="$(json_get "$MANIFEST_FILE" '.images["vaultwarden"].harness_passed' 'false')"
  echo "Gate: pinned tag $tag (floor $MIN_TAG), harness_passed=$passed, outage drill $( [ -s "$DRILL_FILE" ] && echo recorded || echo 'not recorded'), client secret $( [ -s "$SECRET_FILE" ] && echo present || echo missing)"
  exit 0
fi

SELECTED_MODULES="$(jq -r '.modules.selected | join(" ")' "$SENTINEL_CONFIG")"
export SELECTED_MODULES
module_selected keys || die "The keys module is not part of this install." \
  "Vaultwarden is not deployed here, so there is no SSO mode to set. Enable the module first (re-run install.sh)."

# ---------------------------------------------------------------------------
# The gate
# ---------------------------------------------------------------------------
TAG="$(json_get "$MANIFEST_FILE" '.images["vaultwarden"].tag')"
TAG_VERSION="${TAG%%-*}"             # 1.34.0-alpine -> 1.34.0
PASSED="$(json_get "$MANIFEST_FILE" '.images["vaultwarden"].harness_passed' 'false')"

if [ "$MODE" != "off" ]; then
  version_ge "$TAG_VERSION" "$MIN_TAG" || \
    die "Refused: Vaultwarden SSO needs >= $MIN_TAG and this appliance pins $TAG (versions/manifest.json)." \
        "Decision 28: VAULTWARDEN_SSO_MODE stays 'off' until a release at or above $MIN_TAG is pinned AND has passed the harness. Upgrade the appliance to a tag that pins one (upgrade/upgrade.sh), then re-run."
  [ "$PASSED" = "true" ] || \
    die "Refused: Vaultwarden $TAG has not passed the harness (harness_passed: false)." \
        "Decision 28: the harness must verify the SSO_* behaviour on this exact build (SSO sign-in against the firm's Authentik, SSO_SIGNUPS_MATCH_EMAIL attaching to the invited account, SSO_ONLY refusing master-password login) before the gate opens. Do not edit the manifest on this host to get past this - run the harness and cut a tag that records the pass."
  [ -s "$SECRET_FILE" ] || \
    die "Refused: no client secret at $SECRET_FILE." \
        "Create a confidential OAuth2 provider 'vaultwarden' (client_id vaultwarden, redirect URI $(env_value VAULTWARDEN_DOMAIN)/identity/connect/oidc-signin, scopes openid email profile offline_access) in the firm's Authentik at $(env_value IDENTITY_ISSUER_BASE)/if/admin/, bind an application to it, then: ( umask 077; printf '%s' '<client secret>' > $SECRET_FILE ) and re-run."
  [ -n "$(env_value IDENTITY_ISSUER_BASE)" ] || \
    die "IDENTITY_ISSUER_BASE is missing from $SENTINEL_ENV_FILE." \
        "Decision 27: the SSO authority is the firm's Authentik as served by Vibe Auth. Re-run the installer so the wizard records the Vibe Auth URL."
fi
if [ "$MODE" = "sso_only" ]; then
  if ! { [ -s "$DRILL_FILE" ] && jq -e . "$DRILL_FILE" >/dev/null 2>&1; }; then
    die "Refused: sso_only needs a recorded identity-outage drill at $DRILL_FILE." \
        "Decision 28: before SSO becomes the only way into the vault, the firm must prove it can still reach it with the identity provider down (break-glass sign-in, emergency access, exported recovery). Record the drill as JSON - {\"performed_at\":\"<ISO date>\",\"performed_by\":\"<name>\",\"approver\":\"<QI>\",\"outcome\":\"...\"} - at $DRILL_FILE and re-run."
  fi
fi

[ -n "$REASON" ]   || die "A mode change needs a reason." \
  "Re-run with --reason \"why the SSO stage is changing\". The reason goes into the change record; a change without one is not auditable."
[ -n "$APPROVER" ] || APPROVER="$(config_get '.firm.qi_name')"
[ -n "$APPROVER" ] || die "No approver recorded and no QI name in the config." "Re-run with --approver \"QI name\"."

# ---------------------------------------------------------------------------
# Write .env
# ---------------------------------------------------------------------------
env_unset_sso() {
  sed -i -e '/^SSO_ENABLED=/d' -e '/^SSO_ONLY=/d' -e '/^SSO_AUTHORITY=/d' \
         -e '/^SSO_CLIENT_ID=/d' -e '/^SSO_CLIENT_SECRET=/d' -e '/^SSO_SIGNUPS_MATCH_EMAIL=/d' \
         "$SENTINEL_ENV_FILE"
}

env_set_mode() { # mode
  if grep -q '^VAULTWARDEN_SSO_MODE=' "$SENTINEL_ENV_FILE"; then
    sed -i "s/^VAULTWARDEN_SSO_MODE=.*/VAULTWARDEN_SSO_MODE=$1/" "$SENTINEL_ENV_FILE"
  else
    printf 'VAULTWARDEN_SSO_MODE=%s\n' "$1" >>"$SENTINEL_ENV_FILE"
  fi
}

env_unset_sso
env_set_mode "$MODE"
if [ "$MODE" != "off" ]; then
  AUTHORITY="$(env_value IDENTITY_ISSUER_BASE)/application/o/vaultwarden/"
  SSO_ONLY_VALUE=false
  [ "$MODE" = "sso_only" ] && SSO_ONLY_VALUE=true
  {
    printf 'SSO_ENABLED=true\n'
    printf 'SSO_ONLY=%s\n' "$SSO_ONLY_VALUE"
    printf 'SSO_AUTHORITY=%s\n' "$AUTHORITY"
    printf 'SSO_CLIENT_ID=vaultwarden\n'
    # Single-quoted for the same reason maintenance-mode.sh quotes ADMIN_TOKEN:
    # the compose dotenv parser expands $ inside unquoted values.
    printf "SSO_CLIENT_SECRET='%s'\n" "$(tr -d '\n' <"$SECRET_FILE")"
    printf 'SSO_SIGNUPS_MATCH_EMAIL=true\n'
  } >>"$SENTINEL_ENV_FILE"
fi
chmod 600 "$SENTINEL_ENV_FILE"

# ---------------------------------------------------------------------------
# Recreate ONLY vaultwarden, then prove the container reflects the mode
# ---------------------------------------------------------------------------
merge_compose
compose_cmd up -d --force-recreate --no-deps vaultwarden
wait_healthy "Vaultwarden" 180 \
  "Vaultwarden did not come back healthy after the SSO change. Check: sudo docker compose -p vibe-sentinel logs vaultwarden. Revert with: bash $0 off --reason \"rollback\"" \
  check_container_healthy vaultwarden

cid="$(compose_cmd ps -q vaultwarden 2>/dev/null | head -n1)"
container_env="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null || true)"
if [ "$MODE" = "off" ]; then
  if printf '%s' "$container_env" | grep -q '^SSO_ENABLED='; then
    die "SSO_ENABLED is STILL set on the vaultwarden container after switching to off." \
        "Inspect $SENTINEL_ENV_FILE and $SENTINEL_COMPOSE by hand - the container must not keep an SSO configuration the record says is off."
  fi
else
  printf '%s' "$container_env" | grep -q '^SSO_ENABLED=true' || \
    die "SSO_ENABLED did not reach the vaultwarden container." \
        "Verify the SSO_* lines in $SENTINEL_ENV_FILE and that modules/keys/compose.yml passes them through, then re-run."
  if [ "$MODE" = "sso_only" ]; then
    printf '%s' "$container_env" | grep -q '^SSO_ONLY=true' || \
      die "SSO_ONLY=true did not reach the vaultwarden container." "Verify $SENTINEL_ENV_FILE and re-run."
  fi
fi

# ---------------------------------------------------------------------------
# Change record (same pattern as maintenance-mode.sh: a marker the Sentinel
# API polls and turns into a change record; the full history is appended).
# ---------------------------------------------------------------------------
mkdir -p "$KEYS_DIR"; chmod 700 "$KEYS_DIR"
CHANGED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
( umask 077
  jq -n --arg mode "$MODE" --arg previous "$CURRENT_MODE" --arg changed_at "$CHANGED_AT" \
        --arg reason "$REASON" --arg approver "$APPROVER" --arg by "${SUDO_USER:-root}" \
        --arg tag "$TAG" --arg passed "$PASSED" --arg drill "$DRILL_FILE" \
        --argjson drill_recorded "$( [ -s "$DRILL_FILE" ] && echo true || echo false )" '{
    module: "keys",
    subject: "vaultwarden-sso-mode",
    state: $mode,
    previous_state: $previous,
    changed_at: $changed_at,
    reason: $reason,
    approver: $approver,
    changed_by: $by,
    gate: { vaultwarden_tag: $tag, harness_passed: ($passed == "true"), min_tag: "1.34.0",
            identity_outage_drill: (if $drill_recorded then $drill else null end) },
    change_record: "pending",
    note: "Decision 28. The client secret lives in .env (600, FIM-monitored) and the docker secret file; it is never written here."
  }' >"$MARKER" )
chmod 600 "$MARKER"
( umask 077; jq -c . "$MARKER" >>"$HISTORY" )
chmod 600 "$HISTORY"

hr 2>/dev/null || true
log_ok "Vaultwarden SSO mode: $CURRENT_MODE → $MODE (verified on the container)."
case "$MODE" in
  off)      log "Master-password login only. SSO_* removed from the container." ;;
  mixed)    log "SSO through $(env_value IDENTITY_ISSUER_BASE)/application/o/vaultwarden/ AND master-password login both work." ;;
  sso_only) log "SSO is the only way in. The identity-outage drill on record is $DRILL_FILE - repeat it on the firm's annual cycle." ;;
esac
log "Change record written to $MARKER (history: $HISTORY)."
