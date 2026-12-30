#!/usr/bin/env bash
# lib/crowdsec.sh — host-side preparation for CrowdSec and the Blocks log.
# Safe to run again. Undo: crowdsec_host_remove (modules/edge/uninstall.sh and
# `module.sh disable edge` do the same).
# shellcheck shell=bash

RSYSLOG_DROPIN="${RSYSLOG_DROPIN:-/etc/rsyslog.d/10-vibe-sentinel.conf}"
AUTH_LOG="${AUTH_LOG:-/var/log/auth.log}"

crowdsec_host_setup() {
  local src="$INSTALLER_ROOT/modules/edge/rsyslog.conf"
  if [ -d "$(dirname "$RSYSLOG_DROPIN")" ] && ! cmp -s "$src" "$RSYSLOG_DROPIN"; then
    install -m 0644 "$src" "$RSYSLOG_DROPIN"
    systemctl try-restart rsyslog 2>/dev/null || \
      log_warn "rsyslog could not be restarted, so blocked connections are also written to /var/log/kern.log until the next reboot. To fix it now: sudo systemctl restart rsyslog"
  fi
  # Minimal Ubuntu images have no rsyslog, and then no auth.log.
  [ -e "$AUTH_LOG" ] || \
    log_warn "$AUTH_LOG does not exist, so CrowdSec cannot see failed sign-ins and will ban nobody. To fix: sudo apt-get install -y rsyslog , then: sudo bash $INSTALLER_ROOT/modules/module.sh enable edge"
}

crowdsec_host_remove() {
  [ -e "$RSYSLOG_DROPIN" ] || return 0
  rm -f "$RSYSLOG_DROPIN"
  systemctl try-restart rsyslog 2>/dev/null || true
}
