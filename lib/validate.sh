#!/usr/bin/env bash
# lib/validate.sh - pure checks on what a person typed into the wizard (or put
# in a --config file). No root, no Docker, no network: each function reads its
# arguments and prints a result, so tests/ can run them anywhere and the wizard
# can re-ask at the prompt where the bad value was typed.
#
# Idempotency: pure functions, no side effects.
# Reverse operation: none needed.
# shellcheck shell=bash

# ---------------------------------------------------------------------------
# Modules
# ---------------------------------------------------------------------------

# resolve_modules <cli-list> <wizard-list>
# The module list the install will use. --modules, when given, wins and the
# wizard must not have asked per-module questions at all (it skips them when
# CLI_MODULES is set); otherwise the wizard's answers are used. core is always
# included and ai is always appended, matching the wizard. Prints the
# space-separated list; returns 1 (and prints the bad id) on an unknown module.
resolve_modules() {
  local cli="$1" wizard="$2" raw m out="" known="${ALL_MODULES:-core runtime edge mesh keys pulse print scan ai}"
  if [ -n "$cli" ]; then raw="$cli"; else raw="$wizard"; fi
  raw="$(printf '%s' "$raw" | tr ',' ' ')"
  for m in $raw; do
    case " $known " in
      *" $m "*) : ;;
      *) printf '%s' "$m"; return 1 ;;
    esac
    case " $out " in *" $m "*) : ;; *) out="$out $m" ;; esac
  done
  case " $out " in *" core "*) : ;; *) out=" core$out" ;; esac
  printf '%s' "${out# }"
}

# excluded_security_six <module-list> - the Security Six modules NOT in the
# list, space separated. Each needs a recorded compensating control.
excluded_security_six() {
  local list=" $1 " m out=""
  for m in ${SECURITY_SIX_MODULES:-mesh keys pulse print}; do
    case "$list" in *" $m "*) : ;; *) out="$out $m" ;; esac
  done
  printf '%s' "${out# }"
}

# ---------------------------------------------------------------------------
# Compensating controls (plan §2.5)
# ---------------------------------------------------------------------------
COMP_CONTROL_MIN_LEN=15

# comp_control_examples <module> - realistic answers, one per line.
comp_control_examples() {
  case "$1" in
    mesh)  printf '%s\n' \
             "Staff reach the office network through Tailscale with SSO and MFA" \
             "Remote access is only through the firm's Meraki client VPN with MFA" \
             "No remote access: all client data is worked on in the office only" ;;
    keys)  printf '%s\n' \
             "Firm uses 1Password Business with enforced MFA for all staff" \
             "Firm uses Bitwarden cloud (Teams plan) with 2FA required" \
             "Keeper Business, managed by the IT provider, MFA enforced" ;;
    pulse) printf '%s\n' \
             "IT provider monitors uptime with Datto RMM and alerts the QI" \
             "UptimeRobot checks every public service and emails the QI" \
             "Managed service provider's NOC watches availability 24x7" ;;
    print) printf '%s\n' \
             "Printers are on an isolated VLAN with no internet access" \
             "Firm uses PaperCut with secure release and audit logging" \
             "Only one locked office printer; print logs reviewed monthly" ;;
    *)     printf '%s\n' "Describe the product or process the firm uses instead, and who runs it" ;;
  esac
}

# comp_control_check <module> <text>
# Returns 0 when the answer could stand on the firm record. Otherwise prints
# the reason and returns 1. Rejects blank, too short to describe anything, and
# answers that are only the module's own name or slug ("print", "sentinel-keys").
comp_control_check() {
  local m="$1" text="$2" norm
  norm="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  if [ -z "$norm" ]; then
    printf 'An answer is required: the scorecard needs to say what covers this control.'
    return 1
  fi
  case "$norm" in
    "$m"|"sentinel-$m"|"$m module"|"none"|"n/a"|"na"|"no"|"nothing"|"tbd"|"todo")
      printf '"%s" does not say what the firm uses instead. Name the product or process.' "$text"
      return 1 ;;
  esac
  if [ "${#norm}" -lt "$COMP_CONTROL_MIN_LEN" ]; then
    printf 'That is too short to describe a control (%d characters; at least %d). Say what the firm uses and how.' \
      "${#norm}" "$COMP_CONTROL_MIN_LEN"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Subnets
# ---------------------------------------------------------------------------

# cidr_check <cidr>
# 0: valid network address; prints it back.
# 2: valid address and prefix but host bits are set; prints the network it
#    belongs to (192.168.1.0/22 -> 192.168.0.0/22).
# 1: not an IPv4 CIDR at all; prints why.
cidr_check() {
  local cidr="$1" ip prefix a b c d n mask net
  if ! [[ "$cidr" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]{1,2})$ ]]; then
    printf '"%s" is not a subnet in CIDR form (for example 192.168.1.0/24).' "$cidr"
    return 1
  fi
  a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"; c="${BASH_REMATCH[3]}"; d="${BASH_REMATCH[4]}"; prefix="${BASH_REMATCH[5]}"
  for n in "$a" "$b" "$c" "$d"; do
    if [ "$((10#$n))" -gt 255 ]; then
      printf '"%s" has a number above 255.' "$cidr"
      return 1
    fi
  done
  prefix=$((10#$prefix))
  if [ "$prefix" -gt 32 ]; then
    printf '"%s" has a prefix above /32.' "$cidr"
    return 1
  fi
  ip=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
  if [ "$prefix" -eq 0 ]; then mask=0; else mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF )); fi
  net=$(( ip & mask ))
  printf '%d.%d.%d.%d/%d' $(( (net >> 24) & 255 )) $(( (net >> 16) & 255 )) $(( (net >> 8) & 255 )) $(( net & 255 )) "$prefix"
  [ "$net" -eq "$ip" ] && return 0
  return 2
}

# subnets_problems <csv> - one line per subnet that is not a network address,
# saying what to use instead; nothing when every one is fine.
subnets_problems() {
  local cidr net rc
  for cidr in $(printf '%s' "$1" | tr ',' ' '); do
    rc=0; net="$(cidr_check "$cidr")" || rc=$?
    case "$rc" in
      0) : ;;
      2) printf '%s is not a network address; use %s\n' "$cidr" "$net" ;;
      *) printf '%s\n' "$net" ;;
    esac
  done
}

# host_subnets - this host's private IPv4 networks, comma separated, from
# `ip -o -4 addr` (or the text in $1, for tests). Skips loopback, Docker and
# mesh interfaces, which are not the office network.
host_subnets() {
  local text="${1:-}" line iface cidr net out=""
  [ -n "$text" ] || text="$(ip -o -4 addr show 2>/dev/null || true)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    iface="$(printf '%s' "$line" | awk '{print $2}')"
    cidr="$(printf '%s' "$line" | awk '{print $4}')"
    case "$iface" in lo|docker*|br-*|veth*|wt*|tailscale*|cni*|flannel*|virbr*) continue ;; esac
    case "$cidr" in 10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) : ;; *) continue ;; esac
    net="$(cidr_check "$cidr")" || [ $? -eq 2 ] || continue
    case ",$out," in *",$net,"*) : ;; *) out="$out,$net" ;; esac
  done <<<"$text"
  printf '%s' "${out#,}"
}

# ---------------------------------------------------------------------------
# Cloudflare token scopes
# ---------------------------------------------------------------------------
CF_SCOPES_FILE="${CF_SCOPES_FILE:-${INSTALLER_ROOT:-.}/preflight/cloudflare-scopes.json}"

# cf_required_scopes <module-list> <vaultwarden-mode>
# One line per permission the token needs for this install:
#   <id>|<required|recommended>|<Group> > <Permission> > <Level>|<why>
# from preflight/cloudflare-scopes.json, the one list the wizard, the
# preflight and the Vibe Appliance console all read.
cf_required_scopes() {
  local modules="$1" vw_mode="${2:-tunnel}"
  jq -r --arg modules " $modules " --arg vw "$vw_mode" '
    .scopes[]
    | select(
        (.when == null)
        or ((.when.module // null) as $m | ($m == null) or ($modules | contains(" " + $m + " ")))
           and ((.when.vaultwarden_mode // null) as $v | ($v == null) or ($v == $vw))
      )
    | [.id, (if .required then "required" else "recommended" end),
       "\(.group) > \(.permission) > \(.level)", .why] | join("|")
  ' "$CF_SCOPES_FILE"
}
