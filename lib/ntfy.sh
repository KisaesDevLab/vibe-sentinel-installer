#!/usr/bin/env bash
# lib/ntfy.sh — the publish-only ntfy identity sentinel-worker posts alerts as.
#
# ntfy runs with auth-default-access deny-all, so an anonymous publish is
# refused. The worker authenticates with an access token (NTFY_TOKEN) of a
# user that can WRITE to the alert topic and read nothing. The pinned ntfy
# (v2.11) has no declarative user provisioning and its CLI refuses to run
# until the server has created the auth database, so ntfy is started first
# (it depends on nothing else) and the CLI runs inside it. Verified against
# binwiederhier/ntfy:v2.11.0: the token publishes, anonymous gets 403.
# shellcheck shell=bash

NTFY_PUBLISHER_USER="${NTFY_PUBLISHER_USER:-sentinel-publisher}"
NTFY_ALERT_TOPIC="${NTFY_ALERT_TOPIC:-sentinel-alerts}"

_ntfy() { compose_cmd exec -T ntfy ntfy "$@"; }

# Ensures the user, its write-only grant and a live token, and keeps the token
# in $SECRETS_DIR/ntfy_token. Returns 0 if the stored token is unchanged, 10 if
# a new one was written (the caller re-renders .env and compose so the worker
# receives it). The password is random and never used again - the token is the
# credential - and it reaches the CLI through the environment, not argv.
provision_ntfy_publisher() {
  local u="$NTFY_PUBLISHER_USER" tok="" listed
  compose_cmd up -d --no-deps ntfy
  wait_healthy "ntfy push notifications" 120 \
    "ntfy failed to start — sudo docker compose -p vibe-sentinel logs ntfy" \
    check_container_healthy ntfy
  if ! _ntfy user list 2>&1 | grep -Eq "^user $u( |$)"; then
    NTFY_PASSWORD="$(openssl rand -hex 24)" \
      compose_cmd exec -T -e NTFY_PASSWORD ntfy ntfy user add --role=user "$u" >/dev/null 2>&1 \
      || die "Could not create the ntfy user $u." "Check: sudo docker compose -p vibe-sentinel exec ntfy ntfy user list"
  fi
  _ntfy access "$u" "$NTFY_ALERT_TOPIC" write-only >/dev/null 2>&1 \
    || die "Could not grant $u write-only access to the ntfy topic $NTFY_ALERT_TOPIC."

  [ -s "$SECRETS_DIR/ntfy_token" ] && tok="$(cat "$SECRETS_DIR/ntfy_token")"
  if [ -n "$tok" ]; then
    listed="$(_ntfy token list "$u" 2>&1 || true)"
    if printf '%s' "$listed" | grep -qF -- "$tok"; then
      log_ok "ntfy publisher $u and its token are in place."
      return 0
    fi
    log_warn "The stored ntfy token is no longer valid; issuing a new one."
  fi
  tok="$(_ntfy token add --label=sentinel-worker "$u" 2>&1 | grep -oE 'tk_[A-Za-z0-9]+' | head -n1)"
  [ -n "$tok" ] || die "ntfy did not issue a token for $u." "Logs: sudo docker compose -p vibe-sentinel logs ntfy"
  ( umask 077; printf '%s' "$tok" >"$SECRETS_DIR/ntfy_token" )
  chmod 600 "$SECRETS_DIR/ntfy_token"
  log_ok "ntfy publisher $u provisioned (write-only on $NTFY_ALERT_TOPIC)."
  return 10
}

# The account a phone signs in with to receive the alert pushes: read-only on
# the alert topic, nothing else. ntfy is mesh-only (ntfy.<domain>), so a phone
# also needs the NetBird client. The password is generated once, kept in
# $SECRETS_DIR/ntfy_subscriber_password and reused on re-runs and upgrades.
NTFY_SUBSCRIBER_USER="${NTFY_SUBSCRIBER_USER:-sentinel-phone}"

provision_ntfy_subscriber() {
  local u="$NTFY_SUBSCRIBER_USER" f="$SECRETS_DIR/ntfy_subscriber_password"
  ensure_secret_file ntfy_subscriber_password openssl rand -hex 16 >/dev/null
  if ! _ntfy user list 2>&1 | grep -Eq "^user $u( |$)"; then
    NTFY_PASSWORD="$(cat "$f")" \
      compose_cmd exec -T -e NTFY_PASSWORD ntfy ntfy user add --role=user "$u" >/dev/null 2>&1 \
      || die "Could not create the ntfy user $u." "Check: sudo docker compose -p vibe-sentinel exec ntfy ntfy user list"
  fi
  _ntfy access "$u" "$NTFY_ALERT_TOPIC" read-only >/dev/null 2>&1 \
    || die "Could not grant $u read-only access to the ntfy topic $NTFY_ALERT_TOPIC."
  log_ok "ntfy subscriber $u ready (read-only on $NTFY_ALERT_TOPIC)."
}
