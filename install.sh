#!/usr/bin/env bash
# install.sh — Vibe Sentinel standalone appliance installer (plan §2.5/§2.6).
#
#   curl -fsSL https://raw.githubusercontent.com/KisaesDevLab/vibe-sentinel-installer/main/install.sh | sudo bash
#   # or, from a checkout:
#   sudo bash install.sh [--modules core,runtime,edge,...] [--unattended --config firm.json]
#   sudo bash install.sh --preflight-only          # check the saved answers; change nothing
#   sudo bash install.sh --reconfigure cloudflare  # re-ask one section, then continue
#
# Flow: parse args → require root → host preflight → wizard (or config file)
# → credential preflight (Cloudflare scopes, SMTP, DNS, Vibe Auth reachability)
# → image-pin check → secrets → Cloudflare provisioning (tunnel token) →
# .env(600) + merged compose → DB role/migrations/seed → §2.6
# first-boot ordering with a health gate on every step. A failed gate halts
# with the step name and remediation text; the installer never leaves a
# half-built stack silently.
#
# Identity (Decision 27): Sentinel deploys NO identity provider. The firm's one
# Authentik is deployed and owned by Vibe Auth, which is installed BEFORE
# Sentinel; preflight/identity.sh gates on its reachability. Registering
# Sentinel with the broker is the Vibe Appliance console's job (identity.sh
# register) or a by-hand step per Vibe-Sentinel docs/sso.md.

set -euo pipefail

ORIG_ARGS="$*"
REPO_URL="${SENTINEL_REPO_URL:-https://github.com/KisaesDevLab/vibe-sentinel-installer.git}"

# --- curl|bash bootstrap: fetch the full repo if we are running bare ---------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo /)"
if [ ! -f "$SCRIPT_DIR/lib/common.sh" ]; then
  echo "[sentinel] Bootstrap: fetching installer repo to /opt/vibe-sentinel-installer"
  command -v git >/dev/null 2>&1 || { apt-get update -qq && apt-get install -y -qq git; }
  if [ -d /opt/vibe-sentinel-installer/.git ]; then
    git -C /opt/vibe-sentinel-installer pull --ff-only
  else
    git clone --depth 1 "$REPO_URL" /opt/vibe-sentinel-installer
  fi
  exec bash /opt/vibe-sentinel-installer/install.sh "$@"
fi

INSTALLER_ROOT="$SCRIPT_DIR"
# shellcheck source=lib/common.sh
. "$INSTALLER_ROOT/lib/common.sh"
# shellcheck source=lib/manifests.sh
. "$INSTALLER_ROOT/lib/manifests.sh"
# shellcheck source=lib/validate.sh
. "$INSTALLER_ROOT/lib/validate.sh"
# shellcheck source=lib/health.sh
. "$INSTALLER_ROOT/lib/health.sh"
# shellcheck source=lib/secrets.sh
. "$INSTALLER_ROOT/lib/secrets.sh"
# shellcheck source=lib/compose-merge.sh
. "$INSTALLER_ROOT/lib/compose-merge.sh"
# shellcheck source=lib/database.sh
. "$INSTALLER_ROOT/lib/database.sh"
# shellcheck source=lib/wazuh.sh
. "$INSTALLER_ROOT/lib/wazuh.sh"
# shellcheck source=lib/ntfy.sh
. "$INSTALLER_ROOT/lib/ntfy.sh"
# shellcheck source=lib/cloudflare.sh
. "$INSTALLER_ROOT/lib/cloudflare.sh"

# `die` explains itself. Anything else that ends the run under `set -e` must
# not do it silently.
trap 'log_err "The setup stopped unexpectedly at install.sh line $LINENO. What is already running stays as it is; the setup can be run again and carries on. Please report this line number."' ERR
# shellcheck source=wizard/wizard.sh
. "$INSTALLER_ROOT/wizard/wizard.sh"

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
UNATTENDED=0
CONFIG_FILE=""
CLI_MODULES=""
PREFLIGHT_ONLY=0
RECONFIGURE=""

usage() {
  cat <<'EOF'
Vibe Sentinel installer

Options:
  --modules <list>        Comma-separated module list (core is always included).
                          Modules: core runtime edge mesh keys pulse print scan ai
                          With it, the wizard asks no per-module questions.
  --unattended            No prompts; requires --config.
  --config <file>         Pre-answered firm config JSON (same shape the wizard writes).
  --preflight-only        Run every check against the saved answers
                          (/etc/vibe-sentinel/config.json, or --config) and stop.
                          Installs, starts, sends and writes nothing.
  --reconfigure <list>    Ask one or more wizard sections again, keep the other
                          saved answers, then continue. Sections:
                          firm modules cloudflare vibe-auth smtp subnets options
  --help                  This text.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --modules)        CLI_MODULES="${2:?--modules needs a value}"; shift 2 ;;
    --modules=*)      CLI_MODULES="${1#*=}"; shift ;;
    --unattended)     UNATTENDED=1; shift ;;
    --config)         CONFIG_FILE="${2:?--config needs a value}"; shift 2 ;;
    --config=*)       CONFIG_FILE="${1#*=}"; shift ;;
    --preflight-only) PREFLIGHT_ONLY=1; shift ;;
    --reconfigure)    RECONFIGURE="${2:?--reconfigure needs a section}"; shift 2 ;;
    --reconfigure=*)  RECONFIGURE="${1#*=}"; shift ;;
    --help|-h)        usage; exit 0 ;;
    *) die "Unknown argument: $1" "Run with --help for usage." ;;
  esac
done

for section in $(printf '%s' "$RECONFIGURE" | tr ',' ' '); do
  case " $WIZARD_SECTIONS " in
    *" $section "*) : ;;
    *) die "Unknown section '$section' for --reconfigure." "Sections: $WIZARD_SECTIONS" ;;
  esac
done

require_root

# --preflight-only changes nothing on this host or elsewhere: every preflight
# that would install, start, set or send something checks this instead.
if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
  export PREFLIGHT_READ_ONLY=1 CF_PROBE_READ_ONLY=1
  log "Preflight only: checking the saved answers. Nothing is installed, started, sent or written."
else
  mkdir -p "$SENTINEL_ETC"
fi

# The one command to run after fixing what a failed preflight named.
rerun_command() {
  local cmd="sudo bash $INSTALLER_ROOT/install.sh"
  if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
    printf '%s --preflight-only%s' "$cmd" "${CONFIG_FILE:+ --config $CONFIG_FILE}"
  elif [ "$UNATTENDED" -eq 1 ]; then
    # The console's Set up Sentinel button (or a scripted run): check the
    # fix against the saved answers first, then press the button again.
    printf '%s --preflight-only' "$cmd"
  else
    printf '%s%s' "$cmd" "${CLI_MODULES:+ --modules $CLI_MODULES}"
  fi
}

# preflight_stop <phase-name> — end a failed preflight with the next step.
preflight_stop() {
  pf_summary >&2
  die "Preflight did not pass ($1). Nothing was installed." \
      "Do the steps above, then run: $(rerun_command)"
}

# ---------------------------------------------------------------------------
# Preflight — phase A (host facts; no firm inputs needed)
# ---------------------------------------------------------------------------
run_preflight() { # script-basename function-name
  # shellcheck disable=SC1090
  . "$INSTALLER_ROOT/preflight/$1"
  "$2"
}

log "Preflight (host) — every check prints PASS or FAIL with a plain-English reason."
PREFLIGHT_A_FAILED=0
pf_reset
run_preflight os.sh        preflight_os        || PREFLIGHT_A_FAILED=1
run_preflight docker.sh    preflight_docker    || PREFLIGHT_A_FAILED=1
run_preflight kernel.sh    preflight_kernel    || PREFLIGHT_A_FAILED=1
run_preflight sysctl.sh    preflight_sysctl    || PREFLIGHT_A_FAILED=1
run_preflight auditd.sh    preflight_auditd    || PREFLIGHT_A_FAILED=1
run_preflight timesync.sh  preflight_timesync  || PREFLIGHT_A_FAILED=1
if [ "$PREFLIGHT_A_FAILED" -ne 0 ] && [ "$PREFLIGHT_ONLY" -ne 1 ]; then
  preflight_stop "host"
fi

# ---------------------------------------------------------------------------
# Wizard or config file
# ---------------------------------------------------------------------------
if [ -n "$CONFIG_FILE" ]; then
  [ -f "$CONFIG_FILE" ] || die "Config file not found: $CONFIG_FILE" "Pass a JSON file with the shape the wizard writes (see README)."
  jq -e . "$CONFIG_FILE" >/dev/null || die "Config file is not valid JSON: $CONFIG_FILE"
  if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
    SENTINEL_CONFIG="$CONFIG_FILE"     # read it where it is; copy nothing
  elif [ "$(realpath "$CONFIG_FILE")" != "$(realpath -m "$SENTINEL_CONFIG")" ]; then
    install -m 600 "$CONFIG_FILE" "$SENTINEL_CONFIG"
  fi
  log_ok "Using supplied config: $CONFIG_FILE"
elif [ "$PREFLIGHT_ONLY" -eq 1 ] || [ -n "$RECONFIGURE" ]; then
  [ -s "$SENTINEL_CONFIG" ] || die "There are no saved answers at $SENTINEL_CONFIG yet." \
    "Run the install once first: sudo bash $INSTALLER_ROOT/install.sh"
elif [ "$UNATTENDED" -eq 1 ]; then
  die "--unattended requires --config <file>." "Run once interactively to produce /etc/vibe-sentinel/config.json, then reuse it."
elif [ -s "$SENTINEL_CONFIG" ] && jq -e . "$SENTINEL_CONFIG" >/dev/null 2>&1 && \
     ask_yesno "Saved answers from $(config_get '.generated_at' 'an earlier run') found in $SENTINEL_CONFIG. Use them without asking again? (n = go through the wizard; your answers are the defaults)" y; then
  log_ok "Using the saved answers in $SENTINEL_CONFIG"
else
  run_wizard
fi

if [ -n "$RECONFIGURE" ]; then
  for section in $(printf '%s' "$RECONFIGURE" | tr ',' ' '); do
    run_wizard_section "$section"
  done
fi
SELECTED_MODULES="$(config_get '.modules.selected | join(" ")')"

# --modules decides the module list. The wizard already used it (and asked no
# per-module question); a --config file's own list is replaced by it here.
if [ -n "$CLI_MODULES" ]; then
  SELECTED_MODULES="$(resolve_modules "$CLI_MODULES" "")" || \
    die "Unknown module '$SELECTED_MODULES' in --modules." "Valid modules: $ALL_MODULES"
  [ "$PREFLIGHT_ONLY" -eq 1 ] || cfg_update '.modules.selected = ($m | split(" "))' --arg m "$SELECTED_MODULES"
fi
SELECTED_MODULES="$(validate_module_list "${SELECTED_MODULES:-$DEFAULT_MODULES}")"
export SELECTED_MODULES

# Guard: leaving out a Security Six module without a recorded compensating
# control is refused (plan §2.5). The wizard has asked already; this catches a
# --config file, with or without --modules. At a terminal it asks now, for the
# modules actually left out; unattended it stops and names the config key.
for m in $(excluded_security_six "$SELECTED_MODULES"); do
  cc="$(config_get ".modules.compensating_controls[\"$m\"]")"
  cc_reason="No compensating control is recorded."
  if [ -n "$cc" ] && cc_reason="$(comp_control_check "$m" "$cc")"; then
    continue
  fi
  if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
    pf_fail "Module '$m' is left out, and its compensating control cannot stand on the firm record: $cc_reason" \
      "sudo bash $INSTALLER_ROOT/install.sh --reconfigure modules"
    PREFLIGHT_A_FAILED=1
  elif [ "$UNATTENDED" -ne 1 ] && [ -t 0 ]; then
    [ -z "$cc" ] || log_warn "The recorded compensating control for '$m' cannot stand on the firm record: $cc_reason"
    cc="$(ask_comp_control "$m")"
    cfg_update '.modules.compensating_controls[$m] = $c' --arg m "$m" --arg c "$cc"
  elif [ -z "$cc" ]; then
    die "Module '$m' is left out (modules: $SELECTED_MODULES) but no compensating control is recorded." \
      "Security Six controls need an answer. Either add $m to --modules, or add .modules.compensating_controls.$m to the config, for example \"$(comp_control_examples "$m" | head -1)\"."
  else
    die "The compensating control recorded for '$m' cannot stand on the firm record: $cc_reason" \
      "Replace .modules.compensating_controls.$m in the config with what the firm uses instead, for example \"$(comp_control_examples "$m" | head -1)\"."
  fi
done

# Office subnets from a --config file get the same check the wizard makes.
# Without a terminal (the console's Set up Sentinel button), a subnet written
# with host bits set (192.168.1.5/24) has one meaning; use its network
# address and say so, instead of stopping the install over it.
if [ "$PREFLIGHT_ONLY" -ne 1 ] && { [ "$UNATTENDED" -eq 1 ] || [ ! -t 0 ]; }; then
  fixed_subnets=""; subnets_changed=0
  for cidr in $(config_get '.firm.onsite_subnets | join(" ")'); do
    rc=0; net="$(cidr_check "$cidr")" || rc=$?
    if [ "$rc" -eq 2 ]; then
      log_warn "Office subnet $cidr has host bits set; using its network address $net."
      cidr="$net"; subnets_changed=1
    fi
    fixed_subnets="$fixed_subnets,$cidr"
  done
  if [ "$subnets_changed" -eq 1 ]; then
    cfg_update '.firm.onsite_subnets = ($s | split(",")) | .firm.onsite_subnets_csv = $s' --arg s "${fixed_subnets#,}"
  fi
fi
subnet_problems="$(subnets_problems "$(config_get '.firm.onsite_subnets | join(",")')")"
if [ -n "$subnet_problems" ]; then
  if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
    pf_fail "The office subnets are not valid: $(printf '%s' "$subnet_problems" | paste -sd ';' -)." \
      "sudo bash $INSTALLER_ROOT/install.sh --reconfigure subnets"
    PREFLIGHT_A_FAILED=1
  elif [ "$UNATTENDED" -ne 1 ] && [ -t 0 ]; then
    printf '%s\n' "$subnet_problems" >&2
    wizard_subnets
  else
    die "The office subnets in the config are not valid: $(printf '%s' "$subnet_problems" | paste -sd ';' -)" \
      "Fix .firm.onsite_subnets (and .firm.onsite_subnets_csv) in the config, then re-run."
  fi
fi

hr
log "Modules for this install: $SELECTED_MODULES"
hr

# Persist the kernel preflight's Falco verdict into the config.
if [ "$PREFLIGHT_ONLY" -ne 1 ]; then
  cfg_update '.preflight.falco_privileged_fallback = $v' --arg v "${FALCO_PRIVILEGED_FALLBACK:-false}"
fi

# ---------------------------------------------------------------------------
# Preflight — phase B (needs wizard answers: resources, ports, DNS, CF, SMTP,
# Vibe Auth)
# ---------------------------------------------------------------------------
log "Preflight (firm inputs)"
PREFLIGHT_B_FAILED=0
# The wizard's own checks also print FAILs; only this run's belong in the list.
[ "$PREFLIGHT_ONLY" -eq 1 ] || pf_reset
run_preflight resources.sh  preflight_resources  || PREFLIGHT_B_FAILED=1
run_preflight ports.sh      preflight_ports      || PREFLIGHT_B_FAILED=1
run_preflight dns.sh        preflight_dns        || PREFLIGHT_B_FAILED=1
run_preflight cloudflare.sh preflight_cloudflare || PREFLIGHT_B_FAILED=1
run_preflight smtp.sh       preflight_smtp       || PREFLIGHT_B_FAILED=1
run_preflight identity.sh   preflight_identity   || PREFLIGHT_B_FAILED=1
run_preflight images.sh     preflight_images     || PREFLIGHT_B_FAILED=1

# Image pins: loud warning for every unpinned image; REQUIRE_PINNED_IMAGES=1
# refuses here, before anything is generated or provisioned.
if [ "$PREFLIGHT_ONLY" -eq 1 ]; then
  ( check_image_pins ) || PREFLIGHT_B_FAILED=1
  if [ "$PREFLIGHT_A_FAILED" -ne 0 ] || [ "$PREFLIGHT_B_FAILED" -ne 0 ]; then
    preflight_stop "preflight only"
  fi
  log_ok "Every preflight check passed. Nothing was changed. To install: sudo bash $INSTALLER_ROOT/install.sh"
  exit 0
fi
[ "$PREFLIGHT_B_FAILED" -eq 0 ] || preflight_stop "firm inputs"
check_image_pins

# ---------------------------------------------------------------------------
# Secrets first: the Cloudflare steps below read the API token from them, and
# the tunnel token they fetch must exist before .env is rendered (merge_compose
# inlines every ${VAR}, including cloudflared's TUNNEL_TOKEN).
# ---------------------------------------------------------------------------
write_docker_secrets

# ---------------------------------------------------------------------------
# Cloudflare provisioning: tunnel, ingress (http2Origin for NetBird gRPC),
# gRPC zone setting, DNS records per §2.6, Access apps + bypass policies.
# ---------------------------------------------------------------------------
DOMAIN="$(config_get '.firm.domain')"
VW_MODE="$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')"
cf_discover_zone "$DOMAIN"
TUNNEL_ID="$(cf_ensure_tunnel "vibe-sentinel-$(printf '%s' "$DOMAIN" | tr '.' '-')")"
cf_configure_tunnel_ingress "$TUNNEL_ID" "$VW_MODE"
# Only NetBird needs the zone's gRPC setting, and only then does the token
# carry Zone Settings (preflight/cloudflare-scopes.json). Never fatal.
if module_selected mesh; then
  cf_enable_grpc
fi
# Mesh IP is unknown until NetBird is up — mesh-only records start at the
# loopback placeholder and are corrected after the mesh step below.
cf_provision_hostnames "$TUNNEL_ID" "$(config_get '.network.mesh_bind_ip' '127.0.0.1')" "$VW_MODE"

# Dashboards behind Access; machine-facing endpoints bypassed (§2.2).
EMAIL_DOMAIN="${DOMAIN}"
cf_protect_dashboard "Sentinel Dashboard"  "sentinel.$DOMAIN" "$EMAIL_DOMAIN"
cf_protect_dashboard "Wazuh Dashboard"     "wazuh.$DOMAIN"    "$EMAIL_DOMAIN"
cf_protect_dashboard "NetBird Admin"       "nb-admin.$DOMAIN" "$EMAIL_DOMAIN"

# ---------------------------------------------------------------------------
# Render: .env (600), staged modules, merged compose
# ---------------------------------------------------------------------------
write_env_file
stage_modules
validate_env_schema
merge_compose

# Wazuh: internal CA + certs, indexer users, dashboard config, and the
# Sentinel rule pack + custom-sentinel integration copied out of the pinned
# sentinel-api image (lib/wazuh.sh). Before anything that mounts them starts.
prepare_wazuh

# ntfy runs deny-all: sentinel-worker publishes as a write-only user with an
# access token. A newly issued token has to reach the worker's environment,
# which merge_compose inlines, so re-render when it changes.
ntfy_rc=0
provision_ntfy_publisher || ntfy_rc=$?
if [ "$ntfy_rc" -eq 10 ]; then
  write_env_file
  merge_compose
elif [ "$ntfy_rc" -ne 0 ]; then
  die "ntfy publisher provisioning failed."
fi
provision_ntfy_subscriber

# ---------------------------------------------------------------------------
# First-boot ordering (§2.6) — every step gated on health, halt on failure:
# Postgres/Redis → certs wildcard → Sentinel API/web → Wazuh indexer →
# manager → dashboard → ntfy → CrowdSec → Falco → mesh → keys → pulse →
# print → scan. (No identity step: Vibe Auth is already up — Decision 27.)
# ntfy is already running: provision_ntfy_publisher started it above.
# ---------------------------------------------------------------------------
up() { compose_cmd up -d --no-deps "$@"; }

log "First boot — §2.6 ordering with a health gate on every step."

# 1. Postgres + Redis
up sentinel-db sentinel-redis
wait_healthy "Postgres (sentinel-db)" 180 \
  "Postgres failed to become ready. Check volume permissions under /var/lib/vibe-sentinel and the db-init logs." \
  check_pg_ready sentinel-db sentinel
wait_healthy "Redis (sentinel-redis)" 60 \
  "Redis failed to start — check container logs." \
  check_redis_ready sentinel-redis

# 2. Certs sidecar — ACME DNS-01 wildcard, before the mesh-only TLS services that use it
start_certificate_sidecar 600

# 3. Database role + migrations + seed, then Sentinel API / web / worker.
# Nothing migrates on API boot: the schema is applied here, as the database
# owner, in a one-off container, before the API (which connects as the
# non-superuser sentinel_app) starts.
# Host directories the sentinel-api container mounts are created first, so
# the one-off migration container does not make Docker create them root-owned.
ensure_app_data_dirs
prepare_database
up sentinel-api sentinel-worker sentinel-web
# sentinel-api publishes no host port; its container healthcheck probes
# http://127.0.0.1:4600/api/healthz from inside.
wait_healthy "Sentinel API" 300 \
  "sentinel-api failed its /api/healthz. In production it refuses to start without SESSION_SECRET, INGEST_TOKEN and SENTINEL_DATA_KEY; logs: sudo docker compose -p vibe-sentinel logs sentinel-api" \
  check_container_healthy sentinel-api
wait_healthy "Sentinel web (nginx)" 120 \
  "sentinel-web did not answer on :8080 — sudo docker compose -p vibe-sentinel logs sentinel-web" \
  check_container_healthy sentinel-web

# 3b. Cloudflare Tunnel connector: publishes sentinel.<domain> and the other
# §2.6 tunnel hostnames. The image is distroless with no healthcheck, so the
# gate is "running" — a bad token makes it exit and restart-loop.
up cloudflared
wait_healthy "Cloudflare Tunnel connector" 60 \
  "cloudflared is not running. Usually the tunnel token is wrong or was revoked; logs: sudo docker compose -p vibe-sentinel logs cloudflared" \
  check_container_healthy cloudflared

# 3a. Break-glass Owner (plan §2.3). This is the only credential that does not
# depend on Vibe Auth, which is the whole point of it — so it is displayed once,
# here, and never again. Only an argon2 hash and an encrypted TOTP secret are
# stored; a re-run rotates rather than reveals. Any use raises SENT-V-SENT-001.
#
# INVARIANT: the credential goes to the terminal and nowhere else. Only explicit
# log_* calls reach $SENTINEL_LOG, and none of them carry it. Do not wrap this
# installer in `tee`, `script`, or a redirect to a file without excluding this
# block — doing so writes the recovery credential to disk in the clear.
provision_break_glass() {
  local qi_email
  qi_email="$(config_get '.firm.qi_email')"
  [ -n "$qi_email" ] || die "No QI email on the firm record — re-run the wizard before provisioning break-glass."
  compose_cmd exec -T sentinel-api node_modules/.bin/tsx \
    apps/api/src/ops/provision-break-glass.ts --email "$qi_email"
}
if provision_break_glass; then
  # Pause so the credential is not scrolled off by the remaining install output.
  if [ "$UNATTENDED" -ne 1 ] && [ -t 0 ]; then
    printf '\nWrite the credential above down now — it cannot be shown again.\nPress Enter to continue the install: '
    read -r _
  else
    log_warn "Unattended install: the break-glass credential is above in this transcript. Capture it and clear the transcript."
  fi
else
  die "Break-glass provisioning failed. The stack is up but has no recovery account; fix this before handing the system over: pnpm break-glass --email <qi-email>"
fi

# 4-6. Wazuh: indexer → manager → dashboard
up wazuh-indexer
# Container health, not a host curl: the indexer answers a request without
# credentials with 401, so a credential-less probe could never pass.
wait_healthy "Wazuh indexer (OpenSearch)" 600 \
  "OpenSearch did not go green. Verify vm.max_map_count=262144 (preflight set it) and free RAM; logs: sudo docker compose -p vibe-sentinel logs wazuh-indexer" \
  check_container_healthy wazuh-indexer
wazuh_apply_security
up wazuh-manager
wait_healthy "Wazuh manager" 420 \
  "The Wazuh manager did not become healthy — check sudo docker compose -p vibe-sentinel logs wazuh-manager" \
  check_container_healthy wazuh-manager
up wazuh-dashboard
wait_healthy "Wazuh dashboard" 420 \
  "The Wazuh dashboard did not come up — it needs the indexer green first; logs: sudo docker compose -p vibe-sentinel logs wazuh-dashboard" \
  check_container_healthy wazuh-dashboard

# 7. ntfy
up ntfy
wait_healthy "ntfy push notifications" 120 \
  "ntfy failed to start — sudo docker compose -p vibe-sentinel logs ntfy" \
  check_container_healthy ntfy

# 8. CrowdSec (edge)
if module_selected edge; then
  up crowdsec cs-firewall-bouncer
  wait_healthy "CrowdSec LAPI" 180 \
    "CrowdSec LAPI not answering on loopback :8080 — sudo docker compose -p vibe-sentinel logs crowdsec" \
    check_http_ok "http://127.0.0.1:8080/health"
  bash "$SENTINEL_ETC/modules/edge/cloudflare-worker-bouncer.sh" || \
    log_warn "Cloudflare Worker bouncer deployment reported an issue — see modules/edge/NOTES.md; CrowdSec local blocking is active regardless."
fi

# 9. Falco (runtime)
if module_selected runtime; then
  up falco falcosidekick
  wait_healthy "Falco runtime detection" 240 \
    "Falco failed to load its eBPF probe. If the kernel lacks BTF the installer already fell back to privileged mode; check sudo docker compose -p vibe-sentinel logs falco" \
    check_container_healthy falco
fi

# 10. Mesh (NetBird + Access bypass policies + DNS + OIDC client in Vibe Auth)
if module_selected mesh; then
  bash "$SENTINEL_ETC/modules/mesh/setup-cloudflare.sh"
  # NetBird authenticates directly against the firm's Authentik (Decision 29).
  # With an API token this creates the provider; without one it prints the
  # manual steps. Before the start: management exits while it is missing.
  bash "$SENTINEL_ETC/modules/mesh/setup-identity.sh" || \
    log_warn "NetBird's OIDC client in Authentik could not be set up automatically — follow the manual steps printed above (modules/mesh/setup-identity.sh)."
  up netbird-management netbird-signal netbird-dashboard
  if mesh_identity_ready; then
    wait_healthy "NetBird management/signal" 300 \
      "NetBird management or signal failed to start — sudo docker compose -p vibe-sentinel logs netbird-management netbird-signal" \
      check_all_healthy netbird-management netbird-signal
  else
    log_warn "The mesh is NOT running yet: NetBird cannot start until its sign-in entry exists in Vibe Auth's Authentik. The rest of Sentinel continues without it. Do the steps printed above, then: sudo bash $INSTALLER_ROOT/modules/module.sh enable mesh"
  fi
  # Rebind mesh-only listeners to the real mesh IP now that the mesh exists.
  # `ip` fails while there is no wt0, which is every first install: without the
  # `|| true` that ended the setup here, without a word.
  MESH_IP="$(ip -4 addr show wt0 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}' || true)"
  if [ -n "${MESH_IP:-}" ]; then
    tmp="$(mktemp)"; jq --arg ip "$MESH_IP" '.network.mesh_bind_ip = $ip' "$SENTINEL_CONFIG" >"$tmp" && mv "$tmp" "$SENTINEL_CONFIG"; chmod 600 "$SENTINEL_CONFIG"
    sed -i "s/^MESH_BIND_IP=.*/MESH_BIND_IP=$MESH_IP/" "$SENTINEL_ENV_FILE"
    merge_compose
    compose_cmd up -d
    cf_provision_hostnames "$TUNNEL_ID" "$MESH_IP" "$VW_MODE"
    log_ok "Mesh-bound services rebound to mesh IP $MESH_IP"
  else
    log_warn "No NetBird interface (wt0) on this host yet — mesh-bound services stay on 127.0.0.1 until the Sentinel host peer enrolls. Re-run the installer after enrolling to rebind."
  fi
fi

# 11. Keys (Vaultwarden)
if module_selected keys; then
  up vaultwarden
  wait_healthy "Vaultwarden" 240 \
    "Vaultwarden failed to start. Check DATABASE_URL and that the vaultwarden database exists; sudo docker compose -p vibe-sentinel logs vaultwarden" \
    check_container_healthy vaultwarden
  if [ "$VW_MODE" = "tunnel" ]; then
    bash "$SENTINEL_ETC/modules/keys/tunnel-mode-setup.sh"
  fi
fi

# 12. Pulse (Uptime Kuma)
if module_selected pulse; then
  up uptime-kuma
  wait_healthy "Uptime Kuma" 240 \
    "Uptime Kuma failed to start — sudo docker compose -p vibe-sentinel logs uptime-kuma" \
    check_container_healthy uptime-kuma
fi

# 13. Print (Vibe Print)
if module_selected print; then
  up vibe-printer
  wait_healthy "Vibe Print gateway" 300 \
    "The Vibe Print gateway failed to start. The most likely cause is an empty VIBE_PRINT_SECRET - it is the app's only credential and it refuses to boot without one. Logs: sudo docker compose -p vibe-sentinel logs vibe-printer" \
    check_container_healthy vibe-printer
fi

# 14. Scan (Greenbone)
if module_selected scan; then
  up gb-pg gb-redis gb-mqtt gvmd ospd-openvas gsa
  wait_healthy "Greenbone (gvmd + web UI)" 900 \
    "Greenbone takes a while on first boot (feed sync). If it never comes healthy: sudo docker compose -p vibe-sentinel logs gvmd gsa" \
    check_container_healthy gsa
fi

# Backup: firms without Vibe Vault get the built-in restic job (§2.4).
if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -q 'vibe-vault'; then
  log "No Vibe Vault detected on this host — enabling the built-in restic backup job (profile no-vault)."
  install -d -m 0700 "${SENTINEL_DATA_DIR:-/var/lib/vibe-sentinel}/pgdump"
  compose_cmd --profile no-vault up -d sentinel-pgdump sentinel-backup
fi

# AI module: config only, no container.
if module_selected ai; then
  bash "$SENTINEL_ETC/modules/ai/setup.sh"
fi

# Every step above passed. The Vibe Appliance console reads this: without it, a
# setup that failed part-way may be run again from there.
date -u +%Y-%m-%dT%H:%M:%SZ >"$SENTINEL_ETC/.install-complete"

hr 2>/dev/null || true
log_ok "Vibe Sentinel is up. Dashboard: https://sentinel.$DOMAIN (behind Cloudflare Access)"
VIBE_AUTH_URL="$(config_get '.identity.vibe_auth_url')"
log    "Identity: Vibe Auth at $VIBE_AUTH_URL. Register Sentinel from the Appliance console (Single sign-on panel) or by hand per Vibe-Sentinel docs/sso.md; until then only the break-glass accounts can sign in."
log    "Next: generate endpoint bundles with lite/generate-lite.sh and enroll workstations."
log    "Phone alerts: in the ntfy app add server https://ntfy.$DOMAIN (reachable over the NetBird mesh), sign in as $NTFY_SUBSCRIBER_USER with the password in $SECRETS_DIR/ntfy_subscriber_password, and subscribe to $NTFY_ALERT_TOPIC."
