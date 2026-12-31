#!/usr/bin/env bash
# The edge module end to end, from the installer's own files: a real SSH attack
# is seen, banned, refused by the firewall, and both the ban and the refusal are
# in Sentinel's database. Then Sentinel lifts the ban and the address gets in.
#
# Changes the firewall and writes /etc/vibe-sentinel, so it runs only on a
# throwaway Ubuntu machine as root (CI: sudo CI=1). IMG_SENTINEL_API and
# IMG_SENTINEL_WORKER replace the pinned images; SLOW multiplies the waits.
set -euo pipefail
[ "${CI:-}" ] || { echo "This changes the firewall of the machine it runs on. Set CI=1 on a throwaway machine."; exit 1; }
[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }
[ ! -e /etc/vibe-sentinel/config.json ] || { echo "Sentinel is installed here; this test would overwrite it."; exit 1; }

INSTALLER_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"; export INSTALLER_ROOT
OWN_API="${IMG_SENTINEL_API:-}" OWN_WORKER="${IMG_SENTINEL_WORKER:-}"
for l in common manifests validate health secrets compose-merge crowdsec database; do
  # shellcheck source=/dev/null
  . "$INSTALLER_ROOT/lib/$l.sh"
done
ATTACKER=203.0.113.7 SERVER=203.0.113.1 SLOW="${SLOW:-1}"

dc() { docker compose -p vibe-sentinel -f "$SENTINEL_COMPOSE" "$@"; }
sql() { dc exec -T sentinel-db psql -qtAU sentinel -d sentinel -c "$1"; }
gets_in() { ip netns exec attacker timeout 4 bash -c "exec 3<>/dev/tcp/$SERVER/22" 2>/dev/null; }
refused() { ! gets_in; }
until_ok() { # what seconds command...
  local what="$1" end=$((SECONDS + $2 * SLOW)); shift 2
  until "$@" >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$end" ] || { echo "FAIL $what"; return 1; }
    sleep 2
  done
  echo "ok   $what"
}
finish() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then
    dc ps -a || true
    dc logs --no-color --tail 25 crowdsec cs-firewall-bouncer sentinel-block-log sentinel-worker sentinel-api 2>/dev/null | cut -c1-300 || true
    tail -5 /var/log/auth.log || true
  fi
  ip netns del attacker 2>/dev/null || true
  exit "$rc"
}
trap finish EXIT

mkdir -p /etc/vibe-sentinel/wazuh/clients /var/log/vibe
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test -keyout /dev/null -out /etc/vibe-sentinel/wazuh/clients/root-ca.pem 2>/dev/null
echo '{"firm":{"domain":"example.com","qi_email":"qi@example.com"},"identity":{"vibe_auth_url":"https://auth.example.com"},"modules":{"selected":["core","edge"]}}' >"$SENTINEL_CONFIG"
SELECTED_MODULES="core edge"; export SELECTED_MODULES
write_docker_secrets
write_env_file
[ -z "$OWN_API" ] || sed -i "s|^IMG_SENTINEL_API=.*|IMG_SENTINEL_API=$OWN_API|" "$SENTINEL_ENV_FILE"
[ -z "$OWN_WORKER" ] || sed -i "s|^IMG_SENTINEL_WORKER=.*|IMG_SENTINEL_WORKER=$OWN_WORKER|" "$SENTINEL_ENV_FILE"
stage_modules
validate_env_schema
merge_compose
ensure_app_data_dirs
crowdsec_host_setup
systemctl start ssh rsyslog

dc up -d --no-deps sentinel-db sentinel-redis
until_ok "PostgreSQL answers" 90 sql 'select 1'
prepare_database
dc up -d --no-deps sentinel-api sentinel-worker crowdsec cs-firewall-bouncer sentinel-block-log
until_ok "the edge module is healthy" 180 bash "$SENTINEL_ETC/modules/edge/healthcheck.sh"

ip netns add attacker
ip link add veth-t type veth peer name eth0 netns attacker
ip addr add "$SERVER/24" dev veth-t; ip link set veth-t up
ip netns exec attacker ip addr add "$ATTACKER/24" dev eth0
ip netns exec attacker ip link set eth0 up

blocker() { [ "$(sql "select value->>'status' from setting where key='crowdsec_bouncers'")" = active ]; }
until_ok "Sentinel signs in to CrowdSec and sees the blocker" 150 blocker
gets_in; echo "ok   before the attack, the address gets in"

for i in $(seq 14); do
  ip netns exec attacker ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 "intruder$i@$SERVER" true 2>/dev/null &
done
wait
until_ok "the attacker is refused" 60 refused
in_log() { [ "$(sql "$1")" -gt 0 ]; }
until_ok "the ban is in the log" 120 in_log "select count(*) from block_ban where value='$ATTACKER' and origin='crowdsec' and scenario like '%ssh%' and ended_at is null"
until_ok "the refusal is in the log, with its ban" 120 in_log "select count(*) from block_bounce where ip='$ATTACKER' and port=22 and source='firewall' and host='$(hostname -s)' and ban_id is not null"
sql "select 'ban    ', value, scenario, target_service, target_host, expires_at from block_ban; select 'bounce ', occurred_at, ip, host, port, action from block_bounce order by occurred_at limit 3"
if grep -q 'vibe-block: ' /var/log/kern.log /var/log/syslog 2>/dev/null; then echo "FAIL refused connections also fill the system logs"; exit 1; fi
echo "ok   refused connections stay out of the system logs"

if dc logs --no-color crowdsec | grep -qi 'signals to push'; then echo "FAIL attackers are reported to CrowdSec's cloud"; exit 1; fi
echo "ok   nothing is reported to CrowdSec's cloud"

ban="$(sql "select id from block_ban where value='$ATTACKER' limit 1")"
dc exec -T sentinel-worker node_modules/.bin/tsx -e "import('./apps/worker/src/jobs/blocks.ts').then((m) => m.unban({ banId: '$ban', requestedBy: 'test', reason: 'the test is over' })).then((r) => { console.log(r); process.exit(0); }, (e) => { console.error(e); process.exit(1); })"
until_ok "after an unban, the address gets in again" 60 gets_in
echo "edge module end to end: ok"
