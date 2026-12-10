#!/usr/bin/env bash
# wizard/wizard.sh — interactive firm-profile wizard (plain bash read/select;
# no dialog dependency). Collects every §2.6 firm-supplied input plus module
# selection and writes /etc/vibe-sentinel/config.json (600).
#
# One function per section, each writing its own part of the config, so a
# single section can be asked again (install.sh --reconfigure <section>)
# without re-typing the rest. Sections run in the order a person can answer
# them: modules come before Cloudflare and Vibe Auth, because which token
# permissions are needed depends on which modules are on.
#
# Sourced by install.sh; entry points: run_wizard, run_wizard_section
# shellcheck shell=bash

WIZARD_SECTIONS="firm modules cloudflare vibe-auth smtp subnets options"

# The checks the wizard runs at the prompt are the preflight's own.
# shellcheck source=preflight/cloudflare.sh
. "$INSTALLER_ROOT/preflight/cloudflare.sh"
# shellcheck source=preflight/identity.sh
. "$INSTALLER_ROOT/preflight/identity.sh"

# ---------------------------------------------------------------------------
# Prompt helpers
# ---------------------------------------------------------------------------
ask() { # var-name "Prompt" [default]
  local __var="$1" __prompt="$2" __default="${3:-}" __val
  while true; do
    if [ -n "$__default" ]; then
      read -r -p "$__prompt [$__default]: " __val
      __val="${__val:-$__default}"
    else
      read -r -p "$__prompt: " __val
    fi
    [ -n "$__val" ] && break
    echo "  A value is required."
  done
  printf -v "$__var" '%s' "$__val"
}

ask_optional() { # var-name "Prompt" [default]
  local __var="$1" __prompt="$2" __default="${3:-}" __val
  read -r -p "$__prompt${__default:+ [$__default]}: " __val
  printf -v "$__var" '%s' "${__val:-$__default}"
}

ask_secret() { # var-name "Prompt"
  local __var="$1" __val
  while true; do
    read -r -s -p "$2: " __val; echo
    [ -n "$__val" ] && break
    echo "  A value is required."
  done
  printf -v "$__var" '%s' "$__val"
}

ask_secret_optional() { # var-name "Prompt" — hidden input, blank allowed
  local __var="$1" __val
  read -r -s -p "$2: " __val; echo
  printf -v "$__var" '%s' "$__val"
}

ask_yesno() { # "Prompt" default(y|n) -> returns 0 for yes
  local ans default="${2:-n}"
  read -r -p "$1 [$( [ "$default" = y ] && echo Y/n || echo y/N )]: " ans
  ans="${ans:-$default}"
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

ask_choice() { # var-name "Prompt" option1 option2 ...
  local __var="$1" __prompt="$2"; shift 2
  echo "$__prompt"
  local opt
  select opt in "$@"; do
    if [ -n "$opt" ]; then printf -v "$__var" '%s' "$opt"; break; fi
    echo "  Pick a number from the list."
  done
}

ask_choice_default() { # var-name "Prompt" default option1 option2 ...
  local __var="$1" __prompt="$2" __default="$3"; shift 3
  echo "$__prompt"
  local i=1 opt __val
  for opt in "$@"; do
    printf '  %d) %s%s\n' "$i" "$opt" "$( [ "$opt" = "$__default" ] && echo '  (default)')"
    i=$((i + 1))
  done
  while true; do
    read -r -p "Pick a number, or press Enter for $__default: " __val
    if [ -z "$__val" ]; then printf -v "$__var" '%s' "$__default"; return 0; fi
    if [[ "$__val" =~ ^[0-9]+$ ]] && [ "$__val" -ge 1 ] && [ "$__val" -le "$#" ]; then
      printf -v "$__var" '%s' "${!__val}"; return 0
    fi
    echo "  Pick a number from 1 to $#."
  done
}

# ask_subnets var-name "Prompt" default — comma-separated CIDRs, each checked
# as typed. A subnet with host bits set (192.168.1.0/22) is shown as the
# network it belongs to (192.168.0.0/22) and offered; anything that is not a
# CIDR is refused with the reason.
ask_subnets() {
  local __var="$1" __prompt="$2" __default="$3" __raw __cidr __net __rc __out __bad
  while true; do
    ask __raw "$__prompt" "$__default"
    __out=""; __bad=0
    for __cidr in $(printf '%s' "$__raw" | tr ',' ' '); do
      __rc=0; __net="$(cidr_check "$__cidr")" || __rc=$?
      case "$__rc" in
        0) __out="$__out,$__net" ;;
        2) echo "  $__cidr is not a network address: its network is $__net."
           if ask_yesno "  Use $__net instead?" y; then
             __out="$__out,$__net"
           else
             __bad=1; break
           fi ;;
        *) echo "  $__net"; __bad=1; break ;;
      esac
    done
    if [ "$__bad" -eq 0 ] && [ -n "$__out" ]; then break; fi
    [ -n "$__out" ] || [ "$__bad" -eq 1 ] || echo "  At least one subnet is required."
  done
  printf -v "$__var" '%s' "${__out#,}"
}

hr() { printf '%s\n' "--------------------------------------------------------------------"; }

# cfg_update <jq-filter> [jq args...] — apply a filter to the config in place,
# mode 600. Secrets go in through the environment (env.NAME in the filter),
# never as --arg, which every local user can read in `ps`.
cfg_update() {
  local filter="$1"; shift
  local tmp
  tmp="$(mktemp)"
  if jq "$@" "$filter" "$SENTINEL_CONFIG" >"$tmp"; then
    mv "$tmp" "$SENTINEL_CONFIG"
    chmod 600 "$SENTINEL_CONFIG"
  else
    rm -f "$tmp"
    die "Could not update $SENTINEL_CONFIG." "Check that it is valid JSON: jq . $SENTINEL_CONFIG"
  fi
}

# The fields no section asks about. A first run starts from these; a re-run
# keeps every saved answer (they become the prompts' defaults) and only fills
# in what is missing.
wizard_init_config() {
  mkdir -p "$SENTINEL_ETC"
  local base
  base="$(jq -n '{
      schema_version: 1,
      generated_at: (now | todate),
      firm: {},
      cloudflare: {},
      identity: {},
      smtp: {},
      modules: {
        selected: ["core"],
        compensating_controls: {},
        ai:   { mode: "local" },
        keys: { vaultwarden_mode: "tunnel", events_days_retain: 1095 },
        mesh: {
          relay_enabled: false,
          relay_note: "Direct-only by default. Enable only after a failed NAT test with QI consent (Decision 17); enabling is a logged, QI-approved change recorded in the risk assessment."
        }
      },
      external_port_check: {},
      retention: { hot_days: 30, warm_days: 365, archive_years: 3 },
      backup: { restic_repository: "/var/lib/vibe-sentinel/restic-repo" },
      network: { mesh_bind_ip: "127.0.0.1" },
      preflight: { falco_privileged_fallback: false }
    }')"
  if [ -s "$SENTINEL_CONFIG" ] && jq -e . "$SENTINEL_CONFIG" >/dev/null 2>&1; then
    cfg_update '$base * .' --argjson base "$base"
  else
    ( umask 077; printf '%s\n' "$base" >"$SENTINEL_CONFIG" )
    chmod 600 "$SENTINEL_CONFIG"
  fi
}

# ---------------------------------------------------------------------------
# Sections
# ---------------------------------------------------------------------------
wizard_firm() {
  hr
  local firm_name firm_state qi_name qi_email consumer_count agent_count timezone
  ask firm_name      "Firm legal name" "$(config_get '.firm.legal_name')"
  ask firm_state     "Firm home state (2-letter, e.g. MO)" "$(config_get '.firm.state')"
  ask qi_name        "Qualified Individual (QI) full name" "$(config_get '.firm.qi_name')"
  ask qi_email       "QI email address" "$(config_get '.firm.qi_email')"
  ask consumer_count "Estimated number of consumers whose information the firm maintains (drives the 314.6 exemption computation)" "$(config_get '.firm.consumer_count_estimate' 1000)"
  ask agent_count    "How many endpoints (servers + workstations) will run a Sentinel agent? (drives disk sizing)" "$(config_get '.firm.agent_count_estimate' 10)"
  ask_optional timezone "Firm timezone (IANA)" "$(config_get '.firm.timezone' 'America/Chicago')"
  cfg_update '.firm += {legal_name: $n, state: $s, qi_name: $qn, qi_email: $qe,
                        consumer_count_estimate: $cc, agent_count_estimate: $ac, timezone: $tz}' \
    --arg n "$firm_name" --arg s "$firm_state" --arg qn "$qi_name" --arg qe "$qi_email" \
    --argjson cc "$consumer_count" --argjson ac "$agent_count" --arg tz "$timezone"
}

# ask_comp_control <module> — prints the compensating control the firm uses
# instead of a Security Six module it leaves out (plan §2.5).
# The answer goes on the firm record and into the risk assessment, so it is
# checked here, where it was typed: blank, a few letters, or the module's own
# name ("print") is refused with the reason, and the question asked again.
ask_comp_control() {
  local m="$1" cc reason ex
  {
    echo "  '$m' is a Security Six control. Leaving it out requires recording"
    echo "  the compensating control the firm uses instead. It is written to the"
    echo "  firm record and the risk assessment. Examples:"
    while IFS= read -r ex; do echo "    - $ex"; done < <(comp_control_examples "$m")
  } >&2
  while true; do
    read -r -p "  Compensating control for '$m': " cc
    reason="$(comp_control_check "$m" "$cc")" && break
    echo "  $reason" >&2
  done
  printf '%s' "$cc"
}

# wizard_modules — the module list, then a compensating control for every
# Security Six module left out, then the Vaultwarden mode if keys is on.
# With --modules (CLI_MODULES) the list is already decided, so the per-module
# questions are not asked at all: asking and then ignoring the answers is how
# a firm answered yes to mesh, keys and pulse and got an install of core only.
wizard_modules() {
  hr
  local modules comp_controls="{}"
  local m desc default
  if [ -n "${CLI_MODULES:-}" ]; then
    # shellcheck disable=SC2153  # ALL_MODULES comes from lib/common.sh
    modules="$(resolve_modules "$CLI_MODULES" "")" || \
      die "Unknown module '$modules' in --modules." "Valid modules: $ALL_MODULES"
    echo "Modules come from --modules: $modules"
    echo "The per-module questions are skipped."
  else
    echo "Module selection. core is required. runtime/edge/mesh/keys/pulse/print"
    echo "default ON; scan defaults OFF; ai defaults to local inference."
    modules="core"
    for m in runtime edge mesh keys pulse print scan; do
      case "$m" in
        runtime) desc="Falco container runtime detection";        default=y ;;
        edge)    desc="CrowdSec + firewall/Cloudflare bouncers";  default=y ;;
        mesh)    desc="NetBird private network (Security Six #6)"; default=y ;;
        keys)    desc="Vaultwarden password manager (Security Six)"; default=y ;;
        pulse)   desc="Uptime Kuma availability monitoring (Security Six)"; default=y ;;
        print)   desc="Vibe Print gateway (REQ-063 paper controls)"; default=y ;;
        scan)    desc="Greenbone vulnerability scanner (optional, heavy: 2c/4GB)"; default=n ;;
      esac
      if ask_yesno "Enable module '$m' — $desc?" "$default"; then
        modules="$modules $m"
      fi
    done
    modules="$modules ai"
  fi

  # Only modules actually left out need a compensating control; a saved one
  # is offered again rather than asked from scratch.
  local cc saved
  for m in $(excluded_security_six "$modules"); do
    saved="$(config_get ".modules.compensating_controls[\"$m\"]")"
    if [ -n "$saved" ] && ask_yesno "  '$m' is left out. Keep the recorded compensating control: \"$saved\"?" y; then
      cc="$saved"
    else
      cc="$(ask_comp_control "$m")"
    fi
    comp_controls="$(printf '%s' "$comp_controls" | jq --arg m "$m" --arg c "$cc" '. + {($m): $c}')"
  done

  # ---- Vaultwarden mode (only if keys enabled) ----------------------------
  local vw_mode="tunnel"
  if printf '%s' "$modules" | grep -qw keys; then
    hr
    echo "Vaultwarden publishing mode (§2.2 Decision):"
    echo "  tunnel    — published through the Cloudflare Tunnel WITHOUT an Access"
    echo "              login on client paths (Bitwarden apps cannot complete one);"
    echo "              protected by enforced 2FA, Cloudflare WAF + rate limits on"
    echo "              /identity/connect/token and /api/accounts/prelogin,"
    echo "              CrowdSec, and an Access policy on /admin only."
    echo "              This is the normal self-hosted Bitwarden posture — pick it"
    echo "              so phones and home machines work without the mesh client."
    echo "  mesh_only — no public hostname; every device (including phones) runs"
    echo "              the NetBird client."
    if appliance_caddy_present; then
      echo ""
      echo "  This host runs the Vibe Appliance: its Caddy (vibe-caddy) already uses"
      echo "  port 443, and mesh_only needs that port for Vaultwarden. Pick tunnel"
      echo "  here, or run Sentinel on its own host if you need mesh_only."
    fi
    ask_choice_default vw_mode "Choose the Vaultwarden mode (recorded on the firm record and in the risk assessment):" \
      "$(config_get '.modules.keys.vaultwarden_mode' tunnel)" tunnel mesh_only
  fi

  cfg_update '.modules.selected = ($m | split(" ")) | .modules.compensating_controls = $cc
              | .modules.keys.vaultwarden_mode = $vw' \
    --arg m "$modules" --argjson cc "$comp_controls" --arg vw "$vw_mode"
  SELECTED_MODULES="$modules"
  export SELECTED_MODULES
}

wizard_cloudflare() {
  hr
  echo "Sentinel publishes its hostnames under a domain on Cloudflare"
  echo "(the firm's own, or a Kisaes-provided <firm>.vibesentinel.app subzone)."
  local domain cf_token answer vw_mode
  vw_mode="$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')"
  ask domain "Firm domain on Cloudflare (e.g. example-cpa.com)" "$(config_get '.firm.domain')"
  echo ""
  cf_token_instructions "$SELECTED_MODULES" "$vw_mode"
  echo ""
  ask_secret cf_token "Cloudflare API token (input hidden)"

  # Checked now, at the prompt where it was typed. A token missing a
  # permission is fixed in the dashboard and keeps its value, so Enter
  # re-checks the same token.
  while [ "${WIZARD_SKIP_CHECKS:-0}" != "1" ]; do
    echo "Checking the token..."
    if cf_check_scopes "$cf_token" "$domain" "$SELECTED_MODULES" "$vw_mode"; then
      break
    fi
    echo ""
    read -r -s -p "Fix the token, then press Enter to check it again. Or paste a new token, or type skip to go on (the install will stop at preflight): " answer; echo
    case "$answer" in
      skip|SKIP) log_warn "Cloudflare token not verified; preflight will check it again."; break ;;
      "") : ;;
      *) cf_token="$answer" ;;
    esac
  done
  CF_TOKEN="$cf_token" cfg_update '.firm.domain = $d | .cloudflare.api_token = env.CF_TOKEN' --arg d "$domain"
}

wizard_identity() {
  hr
  echo "Sentinel signs staff in through the firm's Vibe Auth single sign-on and"
  echo "deploys no identity provider of its own; Vibe Auth must already be installed."
  local vibe_auth_url authentik_api_token answer
  ask vibe_auth_url "Vibe Auth base URL (the appliance host that serves /auth/ and /vibe-auth/, e.g. https://apps.example-cpa.com)" \
    "$(config_get '.identity.vibe_auth_url')"
  vibe_auth_url="${vibe_auth_url%/}"

  # Checked now, not at the end: Enter re-checks (for a Vibe Auth that is
  # still starting), a new URL replaces it, "skip" goes on.
  while [ "${WIZARD_SKIP_CHECKS:-0}" != "1" ]; do
    echo "Checking Vibe Auth..."
    vibe_auth_check "$vibe_auth_url" && break
    read -r -p "Fix it and press Enter to check again, type a different URL, or type skip to go on (the install will stop at preflight): " answer
    case "$answer" in
      skip|SKIP) log_warn "Vibe Auth not verified; preflight will check it again."; break ;;
      "") : ;;
      *) vibe_auth_url="${answer%/}" ;;
    esac
  done

  echo ""
  authentik_token_instructions "$SELECTED_MODULES"
  while true; do
    ask_secret_optional authentik_api_token "Authentik API token (blank to skip; input hidden)"
    [ -n "$authentik_api_token" ] || break
    [ "${WIZARD_SKIP_CHECKS:-0}" = "1" ] && break
    vibe_auth_token_check "$vibe_auth_url" "$authentik_api_token" && break
    echo "  Paste a corrected token, or press Enter to leave it blank."
  done
  AK_TOKEN="$authentik_api_token" cfg_update '.identity.vibe_auth_url = $u | .identity.authentik_api_token = env.AK_TOKEN' \
    --arg u "$vibe_auth_url"
}

wizard_smtp() {
  hr
  echo "SMTP relay — required for Vaultwarden invites and email alerts."
  echo "A test message will be sent during preflight."
  local smtp_host smtp_port smtp_user smtp_pass smtp_from domain
  domain="$(config_get '.firm.domain')"
  ask smtp_host "SMTP host" "$(config_get '.smtp.host')"
  ask smtp_port "SMTP port" "$(config_get '.smtp.port' 587)"
  ask_optional smtp_user "SMTP username (blank if unauthenticated relay)" "$(config_get '.smtp.username')"
  smtp_pass=""
  [ -n "$smtp_user" ] && ask_secret smtp_pass "SMTP password (input hidden)"
  ask_optional smtp_from "From address" "$(config_get '.smtp.from' "sentinel@$domain")"
  SMTP_PASS="$smtp_pass" cfg_update '.smtp = {host: $h, port: $p, username: $u, password: env.SMTP_PASS, from: $f}' \
    --arg h "$smtp_host" --arg p "$smtp_port" --arg u "$smtp_user" --arg f "$smtp_from"
}

wizard_subnets() {
  hr
  local staff_countries business_hours backup_window maint_window onsite_subnets
  ask staff_countries "Staff countries (comma-separated ISO codes; used for geo alerting)" \
    "$(config_get '.firm.staff_countries | join(",")' US)"
  ask business_hours  "Business hours (local, HH:MM-HH:MM)" "$(config_get '.firm.business_hours' '08:00-18:00')"
  ask backup_window   "Backup window (HH:MM-HH:MM; backup activity inside it is not alerted)" "$(config_get '.firm.backup_window' '01:00-03:00')"
  ask maint_window    "Maintenance window (e.g. Sun 22:00-24:00)" "$(config_get '.firm.maintenance_window' 'Sun 22:00-24:00')"
  echo "Office subnets: the networks your office computers and printers are on."
  echo "Sentinel uses them to mark print jobs as sent from the office or not, and"
  echo "to scope the printer firewall rules."
  local subnet_default
  subnet_default="$(config_get '.firm.onsite_subnets_csv')"
  if [ -z "$subnet_default" ]; then
    subnet_default="$(host_subnets)"
    [ -n "$subnet_default" ] && echo "(The default below is this host's own network.)"
  fi
  ask_subnets onsite_subnets "Firm on-premises subnets (comma-separated CIDRs)" "${subnet_default:-192.168.1.0/24}"
  cfg_update '.firm += {
      staff_countries: ($sc | split(",") | map(gsub("^\\s+|\\s+$";"") | ascii_upcase)),
      business_hours: $bh, backup_window: $bw, maintenance_window: $mw,
      onsite_subnets: ($os | split(",") | map(gsub("^\\s+|\\s+$";""))),
      onsite_subnets_csv: $os }' \
    --arg sc "$staff_countries" --arg bh "$business_hours" --arg bw "$backup_window" \
    --arg mw "$maint_window" --arg os "$onsite_subnets"
}

wizard_options() {
  # ---- AI mode ------------------------------------------------------------
  hr
  local ai_mode="local"
  echo "AI summarization runs locally (vibellm via Vibe AI Router) by default."
  echo "Cloud Anthropic is opt-in, receives alert METADATA only (never raw"
  echo "events), and every call is written to the §7216 disclosure log."
  if ask_yesno "Enable OPTIONAL cloud Anthropic summarization (metadata only, logged as disclosure)?" n; then
    ai_mode="cloud_optin"
  fi

  # ---- External port-check choice (Decision 13) ---------------------------
  hr
  echo "Daily external exposed-port check (SENT-E-005) — choose who probes:"
  echo "  kisaes-prober-optin — Kisaes-hosted prober. Opt-in; your consent is"
  echo "                        logged and Kisaes is recorded as a service"
  echo "                        provider in the firm's §314.4(f) register."
  echo "  self-worker         — a Cloudflare Worker the firm deploys from a"
  echo "                        one-click template into its OWN account."
  local portcheck
  ask_choice portcheck "External port-check method:" kisaes-prober-optin self-worker

  # ---- NetBird relay stance (informational; stays OFF) --------------------
  if module_selected mesh; then
    hr
    echo "NetBird relay: Sentinel ships DIRECT-ONLY — zero inbound ports."
    echo "The relay (one UDP port, 3478) is NOT enabled now. It can be enabled"
    echo "later ONLY after an enrolling peer fails the NAT reachability test"
    echo "AND the QI consents; enabling it is a logged, QI-approved change,"
    echo "recorded in the risk assessment and watched by CrowdSec (Decision 17)."
    echo "No action needed — this is stated here so the choice is informed."
  fi

  # ---- Retention ----------------------------------------------------------
  hr
  local archive_years
  ask archive_years "Cold archive retention in years (3 default; firms may align to 7-year tax retention)" \
    "$(config_get '.retention.archive_years' 3)"

  cfg_update '.modules.ai.mode = $ai
              | .external_port_check = {method: $pc, consented_at: (now | todate)}
              | .retention.archive_years = $ay' \
    --arg ai "$ai_mode" --arg pc "$portcheck" --argjson ay "$archive_years"
}

# ---------------------------------------------------------------------------
# Entry points
# ---------------------------------------------------------------------------
run_wizard() {
  hr
  echo "Vibe Sentinel — Firm Setup Wizard"
  echo "Everything asked here is required for a first-time-right install (§2.6)."
  echo "Nothing is pulled or started until preflight passes on these answers."
  wizard_init_config
  wizard_firm
  wizard_modules
  wizard_cloudflare
  wizard_identity
  wizard_smtp
  wizard_subnets
  wizard_options
  cfg_update '.generated_at = (now | todate)'
  log_ok "Firm configuration written to $SENTINEL_CONFIG (mode 600)"
}

# run_wizard_section <name> — ask one section again against the saved config.
run_wizard_section() {
  [ -f "$SENTINEL_CONFIG" ] || die "No saved configuration at $SENTINEL_CONFIG to change." \
    "Run the full install first: sudo bash install.sh"
  SELECTED_MODULES="$(config_get '.modules.selected | join(" ")')"
  export SELECTED_MODULES
  case "$1" in
    firm)       wizard_firm ;;
    modules)    wizard_modules ;;
    cloudflare) wizard_cloudflare ;;
    vibe-auth)  wizard_identity ;;
    smtp)       wizard_smtp ;;
    subnets)    wizard_subnets ;;
    options)    wizard_options ;;
    *) die "Unknown section '$1'." "Sections you can re-ask: $WIZARD_SECTIONS" ;;
  esac
  log_ok "Saved the '$1' answers to $SENTINEL_CONFIG"
}
