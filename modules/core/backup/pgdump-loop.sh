#!/bin/sh
# Database half of the built-in backup (§2.4, profile "no-vault").
#
# Runs in the pinned Postgres image (${IMG_POSTGRES}), so pg_dump always
# matches the server - the restic image has no pg_dump at all, which is why
# the dumps used to fail every night with only a WARN line to show for it.
# Once a day, inside the backup window, it dumps every database to /dumps
# (host: ${SENTINEL_DATA_DIR}/pgdump, root-only) and then writes .complete with
# the date. backup-loop.sh refuses to run the day's backup until .complete
# names today, so a missing dump is never silently backed up as "fine".
set -eu

WINDOW="${BACKUP_WINDOW:-01:00-03:00}"
DUMPS=/dumps
PGPASSWORD="$(cat /run/secrets/pg_password)"
export PGPASSWORD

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

umask 077
mkdir -p "$DUMPS"

dump_all() {
  for db in sentinel vaultwarden; do
    echo "[pgdump] pg_dump $db"
    if ! pg_dump -Fc -d "$db" -f "$DUMPS/$db.dump.tmp"; then
      echo "[pgdump] ERROR: pg_dump $db failed - today's backup will not run until it succeeds (SENT-B-003)" >&2
      rm -f "$DUMPS/$db.dump.tmp"
      return 1
    fi
    mv "$DUMPS/$db.dump.tmp" "$DUMPS/$db.dump"
  done
  # Roles and grants, so a restore into a fresh instance works.
  pg_dumpall --globals-only -f "$DUMPS/globals.sql.tmp" && mv "$DUMPS/globals.sql.tmp" "$DUMPS/globals.sql"
}

while true; do
  today=$(date +%Y-%m-%d)
  done_day=$(cat "$DUMPS/.complete" 2>/dev/null || true)
  if [ "$done_day" != "$today" ] && in_window; then
    if dump_all; then
      echo "$today" >"$DUMPS/.complete"
      echo "[pgdump] dumps complete for $today"
    fi
  fi
  sleep 120
done
