#!/usr/bin/env bash
# preflight/auditd.sh — auditd installed and no other process is consuming the
# kernel audit netlink socket (only one consumer can own it — plan §2.6).
#
# A missing auditd is installed rather than failed: at a terminal after a
# Y/n question, and without one (the Vibe Appliance console's host action,
# which runs with no TTY) automatically, logged. PREFLIGHT_READ_ONLY=1
# (install.sh --preflight-only) installs and starts nothing; it fails with
# the command to run instead.
# shellcheck shell=bash

AUDITD_PACKAGES=(auditd audispd-plugins)

_auditd_install() {
  log "Installing auditd: apt-get install -y ${AUDITD_PACKAGES[*]}"
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${AUDITD_PACKAGES[@]}" >>"$SENTINEL_LOG" 2>&1; then
    # The package index may be stale on a fresh host.
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >>"$SENTINEL_LOG" 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${AUDITD_PACKAGES[@]}" >>"$SENTINEL_LOG" 2>&1 || return 1
  fi
  systemctl enable --now auditd >>"$SENTINEL_LOG" 2>&1 || return 1
  log_ok "Installed and started auditd (it was missing)."
}

preflight_auditd() {
  local fix="sudo apt-get install -y ${AUDITD_PACKAGES[*]} && sudo systemctl enable --now auditd"
  if ! command -v auditctl >/dev/null 2>&1; then
    if [ "${PREFLIGHT_READ_ONLY:-0}" = "1" ]; then
      pf_fail "auditd is not installed. Sentinel's host-integrity monitoring (privileged commands, identity file changes) depends on it. Install it with: $fix"
      return 1
    fi
    if [ -t 0 ] && [ "${UNATTENDED:-0}" != "1" ]; then
      echo "auditd is not installed. Sentinel's host-integrity monitoring (privileged"
      echo "commands, changes to identity files) depends on it."
      if ! ask_yesno "Install it now (${AUDITD_PACKAGES[*]})?" y; then
        pf_fail "auditd is not installed. Install it with: $fix, then re-run."
        return 1
      fi
    else
      log "auditd is not installed and there is no terminal to ask at; installing it (the Vibe Appliance normally does this first)."
    fi
    if ! _auditd_install; then
      pf_fail "auditd could not be installed (see $SENTINEL_LOG). Run by hand: $fix"
      return 1
    fi
  fi

  if ! systemctl is-active --quiet auditd; then
    if [ "${PREFLIGHT_READ_ONLY:-0}" = "1" ]; then
      pf_fail "auditd is installed but not running. Start it with: sudo systemctl enable --now auditd"
      return 1
    fi
    log "auditd installed but not running — starting it."
    if ! systemctl enable --now auditd >/dev/null 2>&1; then
      pf_fail "auditd is installed but could not be started. Check: sudo journalctl -u auditd"
      return 1
    fi
  fi

  # The audit netlink socket has exactly one consumer. If the registered PID
  # is not auditd, another agent (go-audit, laurel, another EDR) owns it and
  # Wazuh would receive nothing.
  local audit_pid auditd_pid
  audit_pid="$(auditctl -s 2>/dev/null | awk '/^pid/ {print $2}')"
  auditd_pid="$(systemctl show -p MainPID --value auditd 2>/dev/null)"
  if [ -n "$audit_pid" ] && [ "$audit_pid" != "0" ] && [ "$audit_pid" != "$auditd_pid" ]; then
    local owner
    owner="$(ps -o comm= -p "$audit_pid" 2>/dev/null || echo "pid $audit_pid")"
    pf_fail "Another audit consumer ('$owner', pid $audit_pid) owns the kernel audit socket instead of auditd. Only one consumer is possible — remove or reconfigure that agent (common culprits: go-audit, laurel, another EDR), then re-run."
    return 1
  fi

  pf_pass "auditd is installed, running, and is the sole kernel audit consumer."
  return 0
}
