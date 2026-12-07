# core — migrations

Placeholder. Versioned migration steps for the core module live here as
`NNN-description.sh`, executed in order by `upgrade/upgrade.sh` when moving
between tagged releases. Each step must be idempotent and must not assume the
stack is running (the upgrade runs them between `down` and `up`).

Covers: Wazuh manager config and indexer ISM policy changes. The Postgres
schema is NOT migrated here and NOT on API boot: install.sh and upgrade.sh run
the Drizzle migrations (packages/schema/src/migrate-cli.ts) as the database
owner in a one-off sentinel-api container before the API starts.
Identity lives in Vibe Auth
(Decision 27), so there is nothing of Authentik's to migrate here.
