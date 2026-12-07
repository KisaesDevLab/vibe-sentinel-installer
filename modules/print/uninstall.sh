#!/usr/bin/env bash
# modules/print/uninstall.sh — removes the Vibe Print services, the generated
# printer-isolation firewall rules, and (after the top-level uninstall.sh has
# offered a data export) the print volumes.
#
# The gateway keeps all of its state - jobs, printers, templates and the
# hash-chained audit trail - in SQLite in the print-data volume. It is dropped
# only when REMOVE_VOLUMES=1 is set explicitly after the export prompt, and
# then with an overwrite pass first, not a plain volume rm.
set -euo pipefail
SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
COMPOSE="${SENTINEL_COMPOSE:-$SENTINEL_ETC/compose.yml}"
ENVF="${SENTINEL_ENV_FILE:-$SENTINEL_ETC/.env}"
REMOVE_VOLUMES="${REMOVE_VOLUMES:-0}"

# One service: vibe-printer (the retargeted product; see compose.yml).
docker compose -f "$COMPOSE" --env-file "$ENVF" rm -sf vibe-printer || true

# Remove the printer-isolation nftables table this module created.
if command -v nft >/dev/null 2>&1; then
  nft delete table inet vibe_print 2>/dev/null || true
fi
rm -f /etc/nftables.d/vibe-print.nft \
      "$SENTINEL_ETC/modules/print/.printer-policy-applied" \
      "$SENTINEL_ETC/modules/print/netbird-printer-policy.json" 2>/dev/null || true

if [ "$REMOVE_VOLUMES" = "1" ]; then
  # The deployment's own (pinned) Postgres image: busybox shred, no extra pull
  # of an unpinned image.
  img="$(grep -m1 '^IMG_POSTGRES=' "$ENVF" 2>/dev/null | cut -d= -f2- || true)"
  img="${img:-alpine:3.20}"
  # print-data is current; the other names exist only on hosts installed
  # before the 2026-08-28 retarget.
  for v in print-data print-spool print-scanner-inbox print-cups-config; do
    docker volume inspect "vibe-sentinel_${v}" >/dev/null 2>&1 || continue
    docker run --rm --entrypoint sh -v "vibe-sentinel_${v}:/target" "$img" \
      -c 'find /target -type f -exec shred -u -n 1 {} + 2>/dev/null; rm -rf /target/* 2>/dev/null' \
      >/dev/null 2>&1 || echo "WARN: overwrite pass failed for vibe-sentinel_${v}; removing it anyway." >&2
    docker volume rm -f "vibe-sentinel_${v}" >/dev/null 2>&1 || true
  done
fi

echo "print module removed (volumes removed: $REMOVE_VOLUMES)."
echo "Workstations still hold the firm print queues and the 9100/631/515 egress firewall rules from their Lite bundle."
echo "Remove those with lite/print-queue/firewall/uninstall, or workstations will have no working print path."
echo "REQ-063 paper-trail evidence stops accruing from this point."
