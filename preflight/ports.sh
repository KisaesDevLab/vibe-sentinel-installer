#!/usr/bin/env bash
# preflight/ports.sh — §2.6 host port map conflict check, including against
# other Vibe appliances sharing the host.
#
# THE PORT MAP IS NOT IN THIS FILE ANY MORE. It is read from each selected
# module's manifest.json (`hostPorts`), which is the same file the appliance's
# console reads. The hand-maintained copy that used to live here had already
# drifted from reality in both directions: it was missing 443 (Vaultwarden) and
# 3001 (Uptime Kuma) entirely, and it still listed 631 and 9100 for a print
# module that no longer publishes them. Neither gap was visible from this file.
#
# Two further defects fixed 2026-08-28:
#
#   1. 443 was never checked, so the one guaranteed collision on a host shared
#      with the Vibe Appliance — its Caddy on 0.0.0.0:443 against Vaultwarden's
#      <mesh-ip>:443 in mesh_only mode — was walked straight past.
#   2. `grep docker-proxy` treated EVERY docker-published port on the host as
#      "ours on a re-run". docker-proxy is the process behind every container
#      publish from any project, so the one conflict class this check exists to
#      find was precisely the one it ignored. Ownership now comes from asking
#      Docker which compose project publishes the port.
# shellcheck shell=bash

# Ports published by containers in OUR compose project. Anything listening on a
# port that is not in this set belongs to somebody else, including another Vibe
# appliance's container — which is exactly what needs catching.
# From `inspect`, not `docker ps`: that joins neighbours into a range
# ("1514-1515->1514-1515/tcp"), and Wazuh's two ports then looked like someone
# else's on every run after the first.
_sentinel_published_ports() {
  local ids
  ids="$(docker ps -q --filter 'label=com.docker.compose.project=vibe-sentinel' 2>/dev/null)" || return 0
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086  # one argument per container
  docker inspect -f '{{range .NetworkSettings.Ports}}{{range .}}{{println .HostPort}}{{end}}{{end}}' $ids 2>/dev/null \
    | grep . | sort -u || true
}

# Name the other appliance when it is the thing in the way, so the operator is
# told WHO owns the port rather than being handed a pid. The appliance's fixed
# publishes are not in any manifest (its Caddy and emergency proxy are core
# services, not apps), so they are listed here; manifest-declared hostPorts are
# read too, for units that grow one later.
_appliance_port_owner() { # port
  local port="$1"
  local dir="${VIBE_APPLIANCE_DIR:-/opt/vibe/appliance}"
  [ -d "$dir" ] || return 1
  case "$port" in
    80|443) printf 'the Vibe Appliance (Caddy, which fronts every Vibe app)'; return 0 ;;
    517[1-9]|518[0-9]|519[0-9])
      printf 'the Vibe Appliance (emergency access proxy, ports 5171-5198)'; return 0 ;;
  esac
  local hit
  hit="$(python3 - "$dir/console/manifests" "$port" <<'PYEOF' 2>/dev/null || true
import json, os, sys
d, port = sys.argv[1], int(sys.argv[2])
try:
    names = sorted(os.listdir(d))
except OSError:
    sys.exit(0)
for f in names:
    if not f.endswith('.json') or f.startswith('_'):
        continue
    try:
        m = json.load(open(os.path.join(d, f), encoding='utf-8'))
    except Exception:
        continue
    # Sentinel's own units are in the appliance's catalog too.
    if m.get('runtime') == 'sentinel':
        continue
    for p in (m.get('hostPorts') or []):
        lo = p.get('port')
        hi = p.get('portEnd', lo)
        if lo is not None and lo <= port <= hi:
            print("the Vibe Appliance's %s (%s)" % (m.get('slug', f), p.get('label', '')))
            sys.exit(0)
PYEOF
)"
  [ -n "$hit" ] || return 1
  printf '%s' "$hit"
}

preflight_ports() {
  # shellcheck source=../lib/manifests.sh
  [ -n "${MANIFESTS_ROOT:-}" ] || . "$INSTALLER_ROOT/lib/manifests.sh"

  local -a checks=() skipped=()
  local port proto bind req label

  # Every host port the selected modules publish for THIS config. `optional`
  # marks a publish that only happens behind a per-module opt-in (NetBird's
  # relay is the only one today), so it is checked below rather than here - a
  # firm without the relay must not be told 3478 is in use by something else.
  # `inactive` is an entry whose manifest `when` does not hold: Vaultwarden's
  # :443 exists only in mesh_only mode, and in tunnel mode the Vibe
  # Appliance's Caddy may own :443 without any conflict.
  # shellcheck disable=SC2086  # one argument per module
  while read -r port proto bind req label; do
    [ -n "$port" ] || continue
    case "$req" in
      optional) continue ;;
      inactive) skipped+=("$port/$proto ($label)"); continue ;;
    esac
    checks+=("$port/$proto $label ($bind)")
  done <<EOF
$(manifest_host_ports ${SELECTED_MODULES:-core})
EOF

  # The relay is the ONE possible inbound port on the whole appliance and stays
  # off until a failed NAT test plus QI consent. Its manifest entry is marked
  # optional; this is the opt-in that turns it on.
  if [ "$(config_get '.modules.mesh.relay_enabled' 'false')" = "true" ]; then
    checks+=("3478/udp NetBird relay (opt-in)")
  fi

  if [ ${#checks[@]} -eq 0 ]; then
    pf_fail "No host ports could be read for the selected modules ($SELECTED_MODULES) from modules/<id>/manifest.json, so nothing was checked." \
      "This is an installer packaging problem: update the installer (cd ${INSTALLER_ROOT:-.} && sudo git pull) and run it again."
    return 1
  fi

  local ours
  ours="$(_sentinel_published_ports)"

  local entry conflict=0 listeners proc owner
  for entry in "${checks[@]}"; do
    port="${entry%%/*}"
    proto="$(printf '%s' "$entry" | cut -d/ -f2 | cut -d' ' -f1)"
    label="${entry#* }"
    if [ "$proto" = "udp" ]; then
      listeners="$(ss -lnup "sport = :$port" 2>/dev/null | tail -n +2)"
    else
      listeners="$(ss -lntp "sport = :$port" 2>/dev/null | tail -n +2)"
    fi
    [ -n "$listeners" ] || continue

    # Already ours, from a previous run of this installer.
    if printf '%s\n' "$ours" | grep -qx "$port"; then
      continue
    fi

    proc="$(printf '%s' "$listeners" | grep -o 'users:(("[^"]*"' | head -1 | cut -d'"' -f2)"
    if owner="$(_appliance_port_owner "$port")"; then
      pf_fail "Port $port/$proto ($label) is already used by $owner." \
      "$( [ "$port" = 443 ] && echo "Switch Vaultwarden to tunnel mode: sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure modules" || echo "Run Sentinel on its own host.")"
    else
      pf_fail "Port $port/$proto ($label) is already in use by '${proc:-unknown process}'." \
      "Find the owner with: sudo ss -lntup sport = :$port  — then stop or move that service, or run Sentinel on its own host."
    fi
    conflict=1
  done

  if [ "$conflict" -eq 0 ]; then
    pf_pass "No conflicts on the Sentinel host port map (${#checks[@]} ports checked for: $SELECTED_MODULES)."
    local s
    for s in "${skipped[@]}"; do
      log "  Not checked: $s - this install's settings do not publish it."
    done
    return 0
  fi
  return 1
}
