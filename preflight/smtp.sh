#!/usr/bin/env bash
# preflight/smtp.sh — sends a real test message through the firm's SMTP relay
# via curl smtp:// (plan §2.6: Vaultwarden invites and email alerts depend on
# it, so it is verified before anything is pulled).
# shellcheck shell=bash

preflight_smtp() {
  local host port user pass from rcpt
  host="$(config_get '.smtp.host')"
  port="$(config_get '.smtp.port' '587')"
  user="$(config_get '.smtp.username')"
  pass="$(config_get '.smtp.password')"
  from="$(config_get '.smtp.from')"
  rcpt="$(config_get '.firm.qi_email')"

  if [ -z "$host" ] || [ -z "$rcpt" ]; then
    pf_fail "The SMTP host or the QI email is missing from the saved answers." \
      "sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure smtp"
    return 1
  fi
  [ -n "$from" ] || from="$user"

  if [ "${PREFLIGHT_READ_ONLY:-0}" = "1" ]; then
    local -a ro=(-sS --max-time 30 -X NOOP)
    [ -n "$user" ] && ro+=(--user "$user:$pass")
    local ro_url="smtp://$host:$port"
    if [ "$port" = "465" ]; then ro_url="smtps://$host:$port"; else ro+=(--ssl-reqd); fi
    if curl "${ro[@]}" "$ro_url" >/dev/null 2>&1; then
      pf_pass "SMTP relay $host:$port accepted the connection and login (read-only check: no test message sent)."
      return 0
    fi
    pf_fail "Could not connect and log in to $host:$port." \
      "Check the host, port (587 STARTTLS or 465 TLS), username and password, then: sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure smtp"
    return 1
  fi

  local msg
  msg="$(mktemp)"
  {
    printf 'From: Vibe Sentinel Installer <%s>\r\n' "$from"
    printf 'To: %s\r\n' "$rcpt"
    printf 'Subject: Vibe Sentinel SMTP preflight test\r\n'
    printf 'Date: %s\r\n' "$(date -R)"
    printf '\r\n'
    printf 'This is the Vibe Sentinel installer verifying the SMTP relay before install.\r\n'
    printf 'If you received this, alert email and Vaultwarden invites will work.\r\n'
  } >"$msg"

  local -a args=(-sS --max-time 30 --mail-from "$from" --mail-rcpt "$rcpt" --upload-file "$msg")
  [ -n "$user" ] && args+=(--user "$user:$pass")
  local url
  if [ "$port" = "465" ]; then
    url="smtps://$host:$port"
  else
    url="smtp://$host:$port"
    args+=(--ssl-reqd)   # require STARTTLS — credentials never cross plaintext
  fi

  if curl "${args[@]}" "$url" >/dev/null 2>&1; then
    rm -f "$msg"
    pf_pass "SMTP relay $host:$port accepted a test message to $rcpt (check the inbox to be sure it was delivered, not just accepted)."
    return 0
  fi
  rm -f "$msg"
  pf_fail "Could not send a test message through $host:$port. Vaultwarden invites and alert email will not work until this passes." \
      "Check the host, port (587 STARTTLS or 465 TLS), username and password with your email provider, then: sudo bash ${INSTALLER_ROOT:-.}/install.sh --reconfigure smtp"
  return 1
}
