#!/usr/bin/env bash
# tests/containers/certs.sh - run the certificate sidecar's own script in the
# pinned image against Pebble, Let's Encrypt's test server, on a private
# network. Needs Docker, so tests/run.sh does not run it; CI does.
#
# Only two things differ from an install: the server, and the DNS provider
# (`exec` with a no-op instead of Cloudflare; Pebble accepts every challenge).
# Removes everything it makes.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
lego="$(jq -r '.images.lego | .repo + "@" + .digest' "$root/versions/manifest.json" | tr -d '\r')"
pebble="ghcr.io/letsencrypt/pebble:2.6.0"
n="sentinel-certs-test-$$"

cleanup() {
  docker rm -f "$n-pebble" "$n-certs" >/dev/null 2>&1 || true
  docker volume rm "$n" >/dev/null 2>&1 || true
  docker network rm "$n" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$n" >/dev/null
docker volume create "$n" >/dev/null
docker run -d --name "$n-pebble" --network "$n" --network-alias pebble \
  -e PEBBLE_VA_ALWAYS_VALID=1 -e PEBBLE_VA_NOSLEEP=1 "$pebble" >/dev/null

# Pebble's own server certificate is self-signed.
docker create --name "$n-certs" --network "$n" -v "$n:/certs" \
  -e SENTINEL_DOMAIN=example.com -e ACME_EMAIL=sentinel@example.com \
  -e LEGO_SERVER=https://pebble:14000/dir -e LEGO_CA_CERTIFICATES=/pebble.minica.pem \
  -e EXEC_PATH=/bin/true --entrypoint /bin/sh "$lego" /certs-loop.sh >/dev/null
docker cp "$n-pebble:/test/certs/pebble.minica.pem" - | docker cp - "$n-certs:/"
sed 's/--dns cloudflare/--dns exec --dns.propagation-disable-ans/' \
  "$root/modules/core/certs/certs-loop.sh" >"${TMPDIR:-/tmp}/$n.sh"
docker cp "${TMPDIR:-/tmp}/$n.sh" "$n-certs:/certs-loop.sh"; rm -f "${TMPDIR:-/tmp}/$n.sh"
docker start "$n-certs" >/dev/null

for _ in $(seq 30); do
  docker logs "$n-certs" 2>&1 | grep -qE 'published wildcard|FAILED|not found' && break
  sleep 2
done
docker logs "$n-certs" 2>&1 | tail -20
docker logs "$n-certs" 2>&1 | grep -q 'published wildcard cert for \*.example.com'
docker exec "$n-certs" sh -c 'test -s /certs/live/wildcard.crt && test -s /certs/live/wildcard.key'

# A second start finds the certificate and takes the renewal path.
docker restart -t 1 "$n-certs" >/dev/null
sleep 5
out="$(docker logs "$n-certs" 2>&1 | sed '1,/published wildcard/d')"
printf '%s\n' "$out"
printf '%s' "$out" | grep -q 'renewal check'
if printf '%s' "$out" | grep -qE 'not found|renewal attempt failed'; then exit 1; fi
echo "certificate sidecar: ok"
