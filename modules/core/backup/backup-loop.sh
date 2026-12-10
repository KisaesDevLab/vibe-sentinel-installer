#!/bin/sh
# Minimal built-in restic backup job (§2.4, profile "no-vault").
# For firms WITHOUT Vibe Vault, so Sentinel is never unbacked. Backs up, with
# a per-dataset restic tag: all Postgres databases (sentinel, vaultwarden) as
# dumped by the sentinel-pgdump sidecar, the Sentinel data dir (certs, module
# state, generated reports and evidence) and the print gateway's SQLite. Runs
# once daily inside the firm's backup window.
#
# The dumps come from sentinel-pgdump (pgdump-loop.sh), which runs in the
# pinned Postgres image: this restic image has no pg_dump. This loop will not
# mark a day done until that day's dumps exist - a backup without the
# compliance database in it is not a backup.
#
# The print gateway keeps ALL of its state - jobs, printers, templates, and the
# tamper-evident audit chain - in SQLite inside the print-data volume, so it is
# backed up as a directory rather than a pg_dump. It was a Postgres database
# until the module was retargeted onto the real product on 2026-08-28; without
# the mount below it would have become the one dataset nothing covered.
# Vibe Vault, when present, replaces this job entirely (install.sh detects it).
set -eu

: "${RESTIC_REPOSITORY:?}"
WINDOW="${BACKUP_WINDOW:-01:00-03:00}"
DATA=/data/sentinel
DUMPS="$DATA/pgdump"

in_window() {
  now=$(date +%H%M)
  start=$(echo "$WINDOW" | cut -d- -f1 | tr -d ':')
  end=$(echo "$WINDOW" | cut -d- -f2 | tr -d ':')
  if [ "$start" -le "$end" ]; then
    [ "$now" -ge "$start" ] && [ "$now" -le "$end" ]
  else
    [ "$now" -ge "$start" ] || [ "$now" -le "$end" ]
  fi
}

restic snapshots >/dev/null 2>&1 || restic init

LAST_RUN_DAY=""
WAITING_DAY=""
while true; do
  today=$(date +%Y-%m-%d)
  if [ "$today" != "$LAST_RUN_DAY" ] && in_window; then
    dumped=$(cat "$DUMPS/.complete" 2>/dev/null || true)
    if [ "$dumped" != "$today" ]; then
      # Not marked done: retried every 5 minutes for the rest of the window.
      if [ "$WAITING_DAY" != "$today" ]; then
        echo "[backup] waiting for today's database dumps from sentinel-pgdump ($DUMPS/.complete says '${dumped:-nothing}')" >&2
        WAITING_DAY="$today"
      fi
    else
      echo "[backup] starting daily restic run ($today, window $WINDOW)"
      restic backup --tag sentinel-postgres "$DUMPS"
      # The repository itself may live under the data dir (the default), so
      # it is excluded - backing a repo up into itself grows without bound.
      restic backup --tag sentinel-data \
        --exclude "$DATA/restic-repo" --exclude "$DUMPS" --exclude "$DATA/exports" \
        "$DATA"
      # Present only when the print module is enabled; skip quietly otherwise.
      # An `if` rather than `test && cmd`: under `set -e` a trailing test that
      # evaluates false aborts the loop.
      if [ -d /data/print ]; then
        restic backup --tag sentinel-print /data/print
      fi
      restic forget --keep-daily 14 --keep-weekly 8 --keep-monthly 12 --prune
      restic check --read-data-subset=5% || echo "[backup] WARN: restic check failed (SENT-B-003)" >&2
      LAST_RUN_DAY="$today"
      echo "[backup] daily run complete"
    fi
  elif [ "$today" != "$LAST_RUN_DAY" ] && [ "$WAITING_DAY" = "$today" ] && ! in_window; then
    echo "[backup] ERROR: the backup window closed with no database dump for $today - NO backup was taken today (SENT-B-003). Check: sudo docker compose -p vibe-sentinel logs sentinel-pgdump" >&2
    WAITING_DAY=""
  fi
  sleep 300
done
