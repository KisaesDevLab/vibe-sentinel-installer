#!/usr/bin/env bash
# upgrade/upgrade.sh on a server that runs an older Sentinel: the older release
# is installed by its own install.sh, then this checkout takes its place, as
# after a `git pull`. The data must survive, the backup must exist and every
# module must be healthy on the new version. Real containers, Wazuh included.
#
# Stand-ins: Cloudflare (no account here: the tunnel connector is an idle
# container, and nobody waits for a certificate).
#
# Writes /etc/vibe-sentinel and /opt/vibe-sentinel-installer, so it runs only on
# a throwaway Ubuntu machine as root (CI: sudo CI=1). FROM_REF is the installer
# commit to start from; the default is the last one that installs 0.2.3.
set -euo pipefail
[ "${CI:-}" ] || { echo "This installs Sentinel on the machine it runs on. Set CI=1 on a throwaway machine."; exit 1; }
[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }
[ ! -e /etc/vibe-sentinel/config.json ] || { echo "Sentinel is installed here; this test would overwrite it."; exit 1; }

SRC="$(cd "$(dirname "$0")/../.." && pwd)" HERE=/opt/vibe-sentinel-installer ETC=/etc/vibe-sentinel
FROM_REF="${FROM_REF:-3043254}" WORK="$(mktemp -d)"
dc() { docker compose -p vibe-sentinel -f "$ETC/compose.yml" "$@"; }
sql() { dc exec -T sentinel-db psql -qtAU sentinel -d sentinel -c "$1"; }
ok() { echo "ok   $1"; }
fail() { echo "FAIL $1"; exit 1; }
finish() {
  local rc=$?
  [ "$rc" -eq 0 ] || { dc ps -a || true; dc logs --no-color --tail 25 sentinel-api sentinel-worker sentinel-db sentinel-backup 2>/dev/null | cut -c1-300 || true; free -m; df -h /; }
  exit "$rc"
}
trap finish EXIT

git config --global --add safe.directory "$SRC"
mkdir -p "$HERE" "$ETC"
git -C "$SRC" archive "$FROM_REF" | tar x -C "$HERE"
sysctl -qw vm.max_map_count=262144
cat >"$ETC/config.json" <<'JSON'
{"firm":{"domain":"example.com","legal_name":"Example CPA","qi_email":"qi@example.com","timezone":"America/Chicago"},
 "identity":{"vibe_auth_url":"https://auth.example.com"},"cloudflare":{"api_token":"none"},
 "modules":{"selected":["core","edge","runtime","ai"]}}
JSON

# Sourced after the libraries, by both the old install.sh and the new upgrade.sh.
cat >"$WORK/stand-ins.sh" <<'SH'
start_certificate_sidecar() { compose_cmd up -d --no-deps sentinel-certs; }
eval "real_$(declare -f write_env_file)"
write_env_file() { real_write_env_file; sed -i 's|^IMG_CLOUDFLARED=.*|IMG_CLOUDFLARED=registry.k8s.io/pause:3.10|' "$SENTINEL_ENV_FILE"; }
SH

{ # The old install.sh without its questions, preflight and Cloudflare steps.
  echo "set -euo pipefail; INSTALLER_ROOT=$HERE; export INSTALLER_ROOT"
  grep -E '^\. "\$INSTALLER_ROOT/lib/' "$HERE/install.sh"
  echo ". $WORK/stand-ins.sh"
  echo 'UNATTENDED=1 DOMAIN=example.com VW_MODE=tunnel TUNNEL_ID=t SELECTED_MODULES="core edge runtime ai"; export SELECTED_MODULES DOMAIN'
  echo write_docker_secrets
  sed -n '/^# Render: /,$p' "$HERE/install.sh"
} >"$WORK/install-old.sh"
echo "== installing $(jq -r .sentinel_version "$HERE/versions/manifest.json")"
bash "$WORK/install-old.sh" </dev/null >"$WORK/install.log" 2>&1 || { tail -60 "$WORK/install.log"; fail "the older release did not install"; }
[ -e "$ETC/.install-complete" ] || fail "the older release did not finish"
ok "the older release runs"

sql "insert into setting (key, value) values ('upgrade-test', '{\"kept\": true}')"
audit="$(sql 'select count(*) from audit_log')"
old_image="$(grep '^IMG_SENTINEL_API=' "$ETC/.env")"

# What a `git pull` does.
rm -rf "$HERE"; mkdir "$HERE"; git -C "$SRC" archive HEAD | tar x -C "$HERE"
to="$(jq -r .sentinel_version "$HERE/versions/manifest.json")"

if out="$(bash "$HERE/modules/module.sh" enable ai 2>&1)"; then fail "a module could be switched before the upgrade"; fi
grep -q "upgrade/upgrade.sh $to" <<<"$out" || { echo "$out"; fail "the refusal does not name the upgrade"; }
[ "$(grep '^IMG_SENTINEL_API=' "$ETC/.env")" = "$old_image" ] || fail "the refused switch changed .env"
ok "a module switch waits for the upgrade"

bash "$HERE/upgrade/upgrade.sh" "$to" --dry-run
[ "$(grep '^IMG_SENTINEL_API=' "$ETC/.env")" = "$old_image" ] || fail "the dry run changed .env"

sed -i "s|^\. \"\$INSTALLER_ROOT/lib/ntfy.sh\"|&; . $WORK/stand-ins.sh|" "$HERE/upgrade/upgrade.sh"
grep -q stand-ins "$HERE/upgrade/upgrade.sh" || fail "the stand-ins did not get in"
bash "$HERE/upgrade/upgrade.sh" "$to" </dev/null

[ "$(sql "select value->>'kept' from setting where key='upgrade-test'")" = true ] || fail "the data is gone"
[ "$(sql 'select count(*) from audit_log')" -ge "$audit" ] || fail "the audit log is shorter"
ok "the data is there"
[ "$(docker inspect -f '{{.Config.Image}}' "$(dc ps -q sentinel-worker)")" = "$(jq -r '.images["sentinel-worker"]|.repo+"@"+.digest' "$HERE/versions/manifest.json")" ] || fail "the worker is not the new one"
applied="$(sql 'select count(*) from drizzle.__drizzle_migrations')"
shipped="$(dc exec -T sentinel-api sh -c 'ls packages/schema/migrations/*.sql | wc -l' | tr -d '[:space:]')"
[ "$applied" = "$shipped" ] || fail "$applied of $shipped database changes applied"
ok "all $shipped database changes are applied"
dc --profile no-vault run --rm --no-deps -T --entrypoint restic sentinel-backup snapshots --tag sentinel-preupgrade | grep -q sentinel-preupgrade || fail "no backup from before the upgrade"
ok "the backup from before the upgrade exists"
sleep 20
for s in sentinel-api sentinel-worker; do
  [ "$(docker inspect -f '{{.RestartCount}} {{.State.Status}}' "$(dc ps -q $s)")" = "0 running" ] || fail "$s keeps restarting"
done
if dc logs --no-color sentinel-worker sentinel-api | grep -iE 'does not exist|undefined_(table|column)'; then fail "the database does not match the program"; fi
ok "the new version runs without database errors"
bash "$HERE/modules/module.sh" enable ai >/dev/null
ok "modules can be switched again"
echo "upgrade to $to: ok"
