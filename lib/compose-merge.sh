#!/usr/bin/env bash
# lib/compose-merge.sh — merges the selected modules' compose.yml files into a
# single canonical /etc/vibe-sentinel/compose.yml via `docker compose config`.
# Modules stay self-contained (each declares its own networks/volumes; Compose
# unions them on merge); cross-module startup ordering is enforced by the
# install.sh health-gated first-boot sequence, not depends_on.
# shellcheck shell=bash

# Copy module directories (compose + config assets referenced via
# ${SENTINEL_MODULES_DIR}) into /etc/vibe-sentinel/modules so the running
# stack never depends on the installer checkout location.
stage_modules() {
  local m
  mkdir -p "$SENTINEL_ETC/modules"
  for m in $SELECTED_MODULES; do
    rm -rf "$SENTINEL_ETC/modules/$m"
    cp -a "$INSTALLER_ROOT/modules/$m" "$SENTINEL_ETC/modules/$m"
  done
  # The relay (mesh) and mesh-only (keys) overlays ship with their module and
  # are merged only when their setting is on (module_compose_files).
  # Readable by everyone, writable by root only. These are bind-mounted into
  # containers that do not run as root: Postgres reads core/db-init as its own
  # user, and with root-only files it restarted for ever ("can't open
  # '/docker-entrypoint-initdb.d/': Permission denied"). Nothing here is
  # secret - secrets live in $SECRETS_DIR and .env, which stay 600 (the one
  # exception, management.json, is set to 600 by render_mesh_config).
  chmod -R u+rwX,go+rX,go-w "$SENTINEL_ETC/modules"
  ! module_selected mesh || { ensure_mesh_certificate; render_mesh_config; }
}

# The certificate NetBird's management and signal show to cloudflared. Only
# cloudflared sees it, and does not verify it, so it is self-signed, made once
# and never has to be renewed in time.
ensure_mesh_certificate() {
  local crt="$SECRETS_DIR/netbird_tls_cert" key="$SECRETS_DIR/netbird_tls_key"
  mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
  if [ ! -s "$crt" ] || [ ! -s "$key" ]; then
    ( umask 077
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 7300 \
        -subj /CN=netbird -addext "subjectAltName=DNS:netbird-management,DNS:netbird-signal" \
        -keyout "$key.tmp" -out "$crt.tmp" 2>/dev/null && mv "$key.tmp" "$key" && mv "$crt.tmp" "$crt"
    ) || die "Could not make NetBird's internal certificate in $SECRETS_DIR." \
      "Check the disk is not full (df -h /etc) and that openssl runs (openssl version), then re-run."
  fi
  chmod 600 "$crt" "$key"
}

# NetBird's management.json ships with placeholders. Rendered on every staging:
# each module change stages all modules afresh, and NetBird does not start
# with the placeholders in place.
render_mesh_config() {
  local f="$SENTINEL_ETC/modules/mesh/management.json" domain issuer
  domain="$(config_get '.firm.domain')"
  issuer="$(grep -m1 '^IDENTITY_ISSUER_BASE=' "$SENTINEL_ENV_FILE" 2>/dev/null | cut -d= -f2- || true)"
  [ -n "$issuer" ] || die "IDENTITY_ISSUER_BASE is missing from $SENTINEL_ENV_FILE." \
    "Decision 27: NetBird authenticates against the firm's Authentik, served by Vibe Auth. Re-run the installer so the wizard records the Vibe Auth URL."
  # NetBird encrypts its activity store with this key. Without one it makes one
  # and writes it into this file, which is mounted read-only, and exits. Kept
  # with the other secrets: a new key could not read the existing store.
  ensure_secret_file netbird_datastore_key openssl rand -base64 32 >/dev/null
  ( umask 077
    sed -e "s/__SENTINEL_DOMAIN__/$domain/g" -e "s|__IDENTITY_ISSUER_BASE__|$issuer|g" "$f" \
      | jq --rawfile key "$SECRETS_DIR/netbird_datastore_key" '.DataStoreEncryptionKey = ($key | rtrimstr("\n"))' >"$f.tmp"
  ) || die "Could not render $f." "Check that $SENTINEL_CONFIG and $SENTINEL_ENV_FILE are readable and the disk is not full, then re-run."
  chmod 600 "$f.tmp"; mv "$f.tmp" "$f"
}

module_compose_files() { # echoes -f args for every selected module with services
  local m
  for m in $SELECTED_MODULES; do
    [ "$m" = "ai" ] && continue   # ai is config-only: no containers (plan §2.5)
    printf ' -f %s/modules/%s/compose.yml' "$SENTINEL_ETC" "$m"
  done
  if module_selected mesh && [ "$(config_get '.modules.mesh.relay_enabled' 'false')" = "true" ]; then
    printf ' -f %s/modules/mesh/relay/compose.yml' "$SENTINEL_ETC"
  fi
  # Vaultwarden's mesh :443 listener exists only in mesh_only mode - the
  # same condition as the `when` on that port in modules/keys/manifest.json.
  if module_selected keys && [ "$(config_get '.modules.keys.vaultwarden_mode' 'tunnel')" = "mesh_only" ]; then
    printf ' -f %s/modules/keys/mesh-only/compose.yml' "$SENTINEL_ETC"
  fi
}

merge_compose() {
  local files
  files="$(module_compose_files)"
  log "Merging module compose files: $files"
  # --profile no-vault: `config` renders only services in active profiles, so
  # without it the built-in backup services vanish from the merged file and
  # install.sh's `--profile no-vault up` has nothing to start. The rendered
  # services keep their `profiles:` key, so a plain `up -d` still skips them.
  # umask 077: the rendered file has every secret from .env interpolated in.
  local old_umask rc=0
  old_umask="$(umask)"; umask 077
  rm -f "$SENTINEL_COMPOSE.tmp"
  # shellcheck disable=SC2086
  docker compose --project-name vibe-sentinel --project-directory "$SENTINEL_ETC" \
        --env-file "$SENTINEL_ENV_FILE" --profile no-vault $files config -o "$SENTINEL_COMPOSE.tmp" || rc=$?
  umask "$old_umask"
  if [ "$rc" -ne 0 ]; then
    rm -f "$SENTINEL_COMPOSE.tmp"
    die "docker compose config failed while merging module files." \
        "Run the command above manually to see the offending module; fix its env.schema values in $SENTINEL_ENV_FILE."
  fi
  chmod 600 "$SENTINEL_COMPOSE.tmp"
  mv "$SENTINEL_COMPOSE.tmp" "$SENTINEL_COMPOSE"
  log_ok "Merged compose written to $SENTINEL_COMPOSE"
}

# Validate that every required key in each selected module's env.schema is
# present in the generated .env. Format: KEY=description:required|optional
validate_env_schema() {
  local m schema line key requirement missing=0
  for m in $SELECTED_MODULES; do
    schema="$INSTALLER_ROOT/modules/$m/env.schema"
    [ -f "$schema" ] || continue
    while IFS= read -r line; do
      case "$line" in ''|'#'*) continue;; esac
      key="${line%%=*}"
      requirement="${line##*:}"
      if [ "$requirement" = "required" ] && ! grep -q "^${key}=" "$SENTINEL_ENV_FILE"; then
        log_err "Module '$m' requires env key '$key' but it is missing from $SENTINEL_ENV_FILE"
        missing=1
      fi
    done <"$schema"
  done
  [ "$missing" -eq 0 ] || die "Environment is incomplete for the selected modules." \
    "Re-run the wizard (bash install.sh) or add the missing keys to $SENTINEL_ENV_FILE."
  log_ok "env.schema validation passed for: $SELECTED_MODULES"
}
