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
exit "$ok"
