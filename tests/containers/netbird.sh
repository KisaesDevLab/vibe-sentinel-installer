#!/usr/bin/env bash
# tests/containers/netbird.sh - two real computers join a mesh run by the pinned
# NetBird images with this module's own compose file, and reach each other.
# Needs Docker, so tests/run.sh does not run it; CI does.
#
# Stand-ins: Caddy for Cloudflare and its tunnel (it reaches NetBird as
# cloudflared is told to: HTTP/2 over TLS, certificate not verified), and a small
# OIDC server for Vibe Auth's Authentik. Not tested: Cloudflare itself.
# Removes everything it makes. CLIENT_IMAGE picks the NetBird client.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLIENT_IMAGE="${CLIENT_IMAGE:-netbirdio/netbird:0.86.1}"
p="nbtest$$"; work="$(mktemp -d)"; net="$p"
img() { jq -r --arg k "$1" '.images[$k] | .repo + "@" + .digest' "$root/versions/manifest.json" | tr -d '\r'; }

cleanup() {
  docker rm -f "$p-a" "$p-b" "$p-edge" "$p-oidc" >/dev/null 2>&1 || true
  docker compose -p "$p" -f "$work/compose.yml" down -v >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
fail() {
  echo "FAILED: $1"
  docker exec "$p-a" netbird status -d 2>&1 | tail -40 || true
  docker compose -p "$p" -f "$work/compose.yml" logs --tail 25 2>&1 || true
  exit 1
}

# --- the module, staged the way the installer does it
export INSTALLER_ROOT="$root" SENTINEL_ETC="$work/etc" SENTINEL_LOG="$work/log" SELECTED_MODULES=mesh
export SENTINEL_CONFIG="$SENTINEL_ETC/config.json" SENTINEL_ENV_FILE="$SENTINEL_ETC/.env"
mkdir -p "$SENTINEL_ETC"
echo '{"firm":{"domain":"firm.test"}}' >"$SENTINEL_CONFIG"
echo 'IDENTITY_ISSUER_BASE=http://oidc:8000/auth' >"$SENTINEL_ENV_FILE"
# shellcheck source=lib/common.sh
. "$root/lib/common.sh"
# shellcheck source=lib/secrets.sh
. "$root/lib/secrets.sh"
# shellcheck source=lib/compose-merge.sh
. "$root/lib/compose-merge.sh"
stage_modules
sed -e "s#/etc/vibe-sentinel/secrets#$SECRETS_DIR#" -e "s/name: vibe-sentinel/name: $p/" \
  "$SENTINEL_ETC/modules/mesh/compose.yml" >"$work/compose.yml"
IMG_NETBIRD_MANAGEMENT="$(img netbird-management)"; IMG_NETBIRD_SIGNAL="$(img netbird-signal)"; IMG_NETBIRD_DASHBOARD="$(img netbird-dashboard)"
export IMG_NETBIRD_MANAGEMENT IMG_NETBIRD_SIGNAL IMG_NETBIRD_DASHBOARD
export SENTINEL_MODULES_DIR="$SENTINEL_ETC/modules" SENTINEL_DOMAIN=firm.test IDENTITY_ISSUER_BASE=http://oidc:8000/auth
dc() { docker compose -p "$p" -f "$work/compose.yml" "$@"; }

# --- stand-ins
cat >"$work/oidc.js" <<'JS'
const c = require('crypto'), h = require('http');
const { publicKey, privateKey } = c.generateKeyPairSync('rsa', { modulusLength: 2048 });
const base = 'http://oidc:8000/auth/application/o', iss = `${base}/netbird/`;
const b = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
h.createServer((q, r) => {
  r.setHeader('content-type', 'application/json');
  if (q.url.endsWith('/openid-configuration')) return r.end(JSON.stringify({ issuer: iss, jwks_uri: `${iss}jwks/`,
    authorization_endpoint: `${base}/authorize/`, token_endpoint: `${base}/token/`, device_authorization_endpoint: `${base}/device/` }));
  if (q.url.endsWith('/jwks/')) return r.end(JSON.stringify({ keys: [{ ...publicKey.export({ format: 'jwk' }), kid: 'k', use: 'sig', alg: 'RS256' }] }));
  if (q.url === '/mint') { const n = Math.floor(Date.now() / 1000);
    const t = `${b({ alg: 'RS256', kid: 'k', typ: 'JWT' })}.${b({ iss, aud: 'netbird', sub: 'u1', email: 'owner@firm.test', iat: n, exp: n + 3600 })}`;
    return r.end(`${t}.${c.sign('RSA-SHA256', Buffer.from(t), privateKey).toString('base64url')}`); }
  r.statusCode = 404; r.end('{}');
}).listen(8000);
JS
cat >"$work/Caddyfile" <<'C'
{
	local_certs
	skip_install_trust
}
nb.firm.test {
	reverse_proxy https://netbird-management:443 {
		flush_interval -1
		transport http {
			tls_insecure_skip_verify
			versions 2
		}
	}
}
nb-signal.firm.test {
	reverse_proxy https://netbird-signal:443 {
		flush_interval -1
		transport http {
			tls_insecure_skip_verify
			versions 2
		}
	}
}
C
docker network create --label "com.docker.compose.network=sentinel" --label "com.docker.compose.project=$p" "$net" >/dev/null
docker create --name "$p-oidc" --network "$net" --network-alias oidc node:24-alpine node /oidc.js >/dev/null
docker cp "$work/oidc.js" "$p-oidc:/oidc.js" >/dev/null; docker start "$p-oidc" >/dev/null
docker create --name "$p-edge" --network "$net" --network-alias nb.firm.test --network-alias nb-signal.firm.test caddy:2-alpine >/dev/null
docker cp "$work/Caddyfile" "$p-edge:/etc/caddy/Caddyfile" >/dev/null; docker start "$p-edge" >/dev/null
sleep 2
dc up -d --quiet-pull netbird-management netbird-signal

# --- a setup key, made through the published address
api() { docker exec -i "$p-oidc" node -e '
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0"; process.removeAllListeners("warning");
  const [m, u, b] = process.argv.slice(1);
  fetch("http://127.0.0.1:8000/mint").then((r) => r.text()).then((t) => fetch(u, { method: m, body: b || undefined,
    headers: { authorization: `Bearer ${t}`, "content-type": "application/json" } }))
    .then(async (r) => { console.log(await r.text()); process.exit(r.ok ? 0 : 1); }).catch(() => process.exit(1))' "$@" 2>/dev/null; }
ok=0
for _ in $(seq 20); do api GET https://nb.firm.test/api/users >/dev/null && { ok=1; break; }; sleep 2; done
[ "$ok" = 1 ] || fail "NetBird management does not answer at its published address"
key="$(api POST https://nb.firm.test/api/setup-keys '{"name":"t","type":"reusable","expires_in":86400,"auto_groups":[],"usage_limit":0}' | jq -r .key)"
[ -n "$key" ] && [ "$key" != null ] || fail "no setup key"

# --- two computers
docker cp "$p-edge:/data/caddy/pki/authorities/local/root.crt" "$work/ca.crt" >/dev/null
for c in a b; do
  docker create --name "$p-$c" --hostname "pc-$c" --network "$net" --cap-add NET_ADMIN --cap-add SYS_ADMIN --cap-add SYS_RESOURCE \
    --device /dev/net/tun -e NB_SETUP_KEY="$key" -e NB_MANAGEMENT_URL=https://nb.firm.test:443 \
    -e SSL_CERT_FILE=/ca.crt "$CLIENT_IMAGE" >/dev/null
  docker cp "$work/ca.crt" "$p-$c:/ca.crt" >/dev/null
  docker start "$p-$c" >/dev/null
done
ip=""
for _ in $(seq 30); do
  ip="$(docker exec "$p-b" netbird status --ipv4 2>/dev/null | tr -d '\r' || true)"
  if [ -n "$ip" ] && docker exec "$p-a" ping -c1 -W2 "${ip%/*}" >/dev/null 2>&1; then break; fi
  ip=""; sleep 2
done
[ -n "$ip" ] || fail "the two computers did not reach each other"
docker exec "$p-a" netbird status | grep -E '^(Management|Signal|Peers count)'
docker exec "$p-a" netbird status | grep -q '^Management: Connected' || fail "management is not connected"
docker exec "$p-a" netbird status | grep -q '^Signal: Connected' || fail "signal is not connected"
health="$(docker inspect -f '{{.State.Health.Status}}' "$(dc ps -q netbird-management)")"
[ "$health" != unhealthy ] || fail "management reports unhealthy"
echo "netbird: ok ($CLIENT_IMAGE)"
