#!/usr/bin/env bash
# lib/health.sh — per-step health gate for the §2.6 first-boot ordering.
# Every startup step loops on its health condition with a timeout; on failure
# it prints the step name plus remediation text and HALTS — the installer never
# leaves a half-built stack silently (plan §2.6 "Ordering on first boot").
# shellcheck shell=bash

# wait_healthy "Step name" timeout_seconds "remediation text" check_fn [args...]
# check_fn must return 0 when healthy.
wait_healthy() {
  local step="$1" timeout="$2" remediation="$3"; shift 3
  local start now
  start="$(date +%s)"
  log "Health gate: ${step} (timeout ${timeout}s)"
  while true; do
    if "$@" >/dev/null 2>&1; then
      log_ok "Step healthy: ${step}"
      return 0
    fi
    now="$(date +%s)"
    if [ $(( now - start )) -ge "$timeout" ]; then
      log_err "First-boot step FAILED its health gate: ${step}"
      die "Halting so you are not left with a half-built stack. Failed step: ${step}" \
          "${remediation}
After fixing the cause, re-run the installer — it is idempotent and resumes from the failed step.
Inspect logs with: sudo docker compose -f ${SENTINEL_COMPOSE} --env-file ${SENTINEL_ENV_FILE} logs --tail 100"
    fi
    sleep 5
  done
}

# --- Wildcard certificate -----------------------------------------------------

# Who serves TLS with it: Vaultwarden in mesh_only mode, and Uptime Kuma when
# it was pointed at the file by hand. Everything Cloudflare publishes uses
# Cloudflare's certificate, and print and ntfy speak plain HTTP on the mesh.
certificate_needed() {
  if module_selected keys && [ "$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')" = "mesh_only" ]; then return 0; fi
  module_selected pulse && grep -qE '^UPTIME_KUMA_SSL_CERT=.+' "$SENTINEL_ENV_FILE" 2>/dev/null
}

# Starts the sidecar and waits for its certificate. Not getting one stops the
# install only when something would serve with it; otherwise it is a warning,
# and the sidecar keeps trying every 5 minutes.
start_certificate_sidecar() { # timeout-seconds-when-needed
  local timeout="$1" crt="${SENTINEL_DATA_DIR:-/var/lib/vibe-sentinel}/certs/live/wildcard.crt" domain needed=0 start
  domain="$(config_get '.firm.domain')"
  # Recreated every time: compose sees no change when only the mounted script
  # did, so a running sidecar would keep the old one. It also tries again at
  # once instead of finishing its pause.
  compose_cmd up -d --no-deps --force-recreate sentinel-certs
  if certificate_needed; then needed=1; else timeout=180; fi
  log "Health gate: Wildcard certificate (*.${domain} via ACME DNS-01) (timeout ${timeout}s)"
  start="$(date +%s)"
  until check_file_exists "$crt"; do
    if [ $(( $(date +%s) - start )) -ge "$timeout" ]; then
      log_warn "No wildcard certificate for *.${domain} yet. The certificate service's last lines:"
      compose_cmd logs --no-color --no-log-prefix --tail 15 sentinel-certs 2>&1 || true
      [ "$needed" -eq 0 ] || die "Halting: the password vault or status page serves its own TLS with this certificate." \
        "Usual causes: the Cloudflare token lost Zone > DNS > Edit, or this server cannot reach Let's Encrypt on 443. Fix what the lines above say, then run the setup again; it resumes from here.
Logs: sudo docker compose -p vibe-sentinel logs sentinel-certs"
      log_warn "Nothing in this setup needs it, so the setup carries on. It is tried again every 5 minutes; look later with: sudo docker compose -p vibe-sentinel logs --tail 20 sentinel-certs"
      return 0
    fi
    sleep 5
  done
  log_ok "Step healthy: Wildcard certificate (*.${domain})"
}

# --- Reusable check functions -------------------------------------------------

compose_cmd() {
  docker compose -f "$SENTINEL_COMPOSE" --env-file "$SENTINEL_ENV_FILE" "$@"
}

# Container reports healthy (or running when it defines no healthcheck)
check_container_healthy() { # service-name
  local cid state health
  cid="$(compose_cmd ps -q "$1" 2>/dev/null | head -n1)"
  [ -n "$cid" ] || return 1
  state="$(docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null)" || return 1
  [ "$state" = "running" ] || return 1
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid" 2>/dev/null)"
  [ "$health" = "healthy" ] && return 0
  [ "$health" = "none" ] && ! container_restart_looping "$cid"
}

# Without a health check, "running" is also true between two crashes: a
# container that has restarted by itself must stay up for a while to count.
container_restart_looping() { # container-id
  local n started
  n="$(docker inspect -f '{{.RestartCount}}' "$1" 2>/dev/null)" || return 1
  [ "${n:-0}" -gt 0 ] || return 1
  started="$(date -d "$(docker inspect -f '{{.State.StartedAt}}' "$1" 2>/dev/null)" +%s 2>/dev/null)" || return 1
  [ $(( $(date +%s) - started )) -lt 75 ]
}

# NetBird's management service exits at once unless its sign-in entry exists in
# the firm's Authentik (modules/mesh/setup-identity.sh, or its manual steps).
mesh_identity_ready() {
  local base
  base="$(grep -m1 '^IDENTITY_ISSUER_BASE=' "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2-)"
  [ -n "$base" ] && check_http_ok "${base%/}/application/o/netbird/.well-known/openid-configuration" 2>/dev/null
}

check_all_healthy() { # service... — all must pass check_container_healthy
  local s
  for s in "$@"; do check_container_healthy "$s" || return 1; done
  return 0
}

check_http_ok() { # url [insecure]
  local flags=(-fsS -o /dev/null --max-time 10)
  [ "${2:-}" = "insecure" ] && flags+=(-k)
  curl "${flags[@]}" "$1"
}

check_tcp_open() { # host port
  (exec 3<>"/dev/tcp/$1/$2") 2>/dev/null && exec 3>&- 3<&-
}

check_file_exists() { [ -s "$1" ]; }

check_pg_ready() { # service dbuser
  compose_cmd exec -T "$1" pg_isready -U "${2:-sentinel}" -q
}

check_redis_ready() { # service
  compose_cmd exec -T "$1" redis-cli ping | grep -q PONG
}
