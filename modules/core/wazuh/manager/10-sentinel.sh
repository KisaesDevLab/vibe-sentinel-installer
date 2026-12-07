#!/bin/bash
# Vibe Sentinel hook for the wazuh-manager image. Mounted at
# /entrypoint-scripts/10-sentinel.sh; /etc/cont-init.d/2-manager runs it as
# root after the permanent-data volumes are populated and before
# `wazuh-control start`.
#
# Files are installed here, not bind-mounted into /var/ossec/{etc,integrations,
# api/configuration}: those are permanent-data volumes, and the image only
# seeds a volume that is EMPTY - a bind mount inside one makes a fresh volume
# look populated and the manager boots with no default configuration.
#
# The source tree /var/ossec/sentinel is a read-only bind of
# /etc/vibe-sentinel/wazuh/manager/sentinel, rendered by lib/wazuh.sh.

S=/var/ossec/sentinel
fail=0
say() { echo "[vibe-sentinel] $*" >&2; }

# wazuh-integratord runs as wazuh and executes /var/ossec/integrations/<name>.
if ! install -o root -g wazuh -m 0750 "$S/integrations/custom-sentinel" /var/ossec/integrations/custom-sentinel; then
  say "ERROR: could not install the custom-sentinel integration; alerts will NOT reach Sentinel."
  fail=1
fi

# Manager API certificate from the appliance's internal CA, so sentinel-api and
# sentinel-worker verify it (NODE_EXTRA_CA_CERTS) instead of skipping
# verification. The API only self-signs when these files are absent.
install -d -o root -g wazuh -m 0770 /var/ossec/api/configuration/ssl
if ! { install -o root -g wazuh -m 0640 "$S/tls/wazuh-manager.pem"     /var/ossec/api/configuration/ssl/server.crt &&
       install -o root -g wazuh -m 0640 "$S/tls/wazuh-manager-key.pem" /var/ossec/api/configuration/ssl/server.key; }; then
  say "ERROR: could not install the manager API certificate."
  fail=1
fi

# Agent enrollment requires the password baked into the Lite bundles
# (ossec.conf <use_password>yes</use_password>). Without the file authd would
# invent a random one and no agent could enroll - closed, but useless.
if [ -n "${WAZUH_ENROLLMENT_PASSWORD:-}" ]; then
  ( umask 027; printf '%s\n' "$WAZUH_ENROLLMENT_PASSWORD" >/var/ossec/etc/authd.pass )
  chown root:wazuh /var/ossec/etc/authd.pass
  chmod 0640 /var/ossec/etc/authd.pass
else
  say "ERROR: WAZUH_ENROLLMENT_PASSWORD is empty; agents cannot enroll."
  fail=1
fi

[ "$fail" -eq 0 ] && say "Sentinel integration, API certificate and enrollment password installed."
exit "$fail"
