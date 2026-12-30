#!/usr/bin/env bash
# modules/edge/healthcheck.sh
set -uo pipefail
ok=0
if curl -fsS -o /dev/null --max-time 5 http://127.0.0.1:8080/health; then
  echo "OK   crowdsec LAPI (loopback :8080)"
else
  echo "FAIL crowdsec LAPI"; ok=1
fi
if docker ps --format '{{.Names}}' | grep -q cs-firewall-bouncer; then
  echo "OK   cs-firewall-bouncer"
else
  echo "FAIL cs-firewall-bouncer"; ok=1
fi
if docker ps --filter status=running --format '{{.Names}}' | grep -q sentinel-block-log; then
  echo "OK   sentinel-block-log (refused connections reach the Blocks page)"
else
  echo "FAIL sentinel-block-log"; ok=1
fi
# Not a failure of the module: on a server without rsyslog there is no log to read.
[ -e /var/log/auth.log ] || echo "WARN /var/log/auth.log is missing, so CrowdSec sees no failed sign-ins: sudo apt-get install -y rsyslog"
exit "$ok"
