#!/usr/bin/env bash
# lib/wazuh.sh — everything the Wazuh single-node stack needs on disk before it
# starts, rendered under /etc/vibe-sentinel/wazuh:
#
#   ca/                  the appliance's internal Wazuh CA (key never mounted)
#   clients/root-ca.pem  that CA's certificate, for sentinel-api/worker
#                        (NODE_EXTRA_CA_CERTS) so they VERIFY the indexer and
#                        the manager API instead of skipping verification
#   indexer/             opensearch.yml, internal_users.yml, certs/
#   dashboard/           opensearch_dashboards.yml, certs/
#   manager/             ossec.conf, 10-sentinel.sh (entrypoint hook),
#                        sentinel/{rules,decoders,integrations,tls,ingest-token}
#
# ABOUT THE PRIVATE CA: the "no private CA" rule (CLAUDE.md, plan §2.2) governs
# user-facing TLS, which is the public ACME DNS-01 wildcard. The indexer's
# node/HTTP TLS, the manager's Filebeat client cert and the manager API cert are
# container-to-container transport on the compose network; wazuh-docker
# necessarily uses its own CA for them, and so does this. Nothing outside the
# host sees this CA: 9200 and 55000 bind to loopback only and the dashboard is
# reached through the tunnel, which terminates the public certificate.
#
# The Sentinel rule pack (rules/, decoders/, the custom-sentinel integration
# and the manager vulnerability-detection fragment) is copied out of the pinned
# sentinel-api image, so the rules on the manager are always the ones the
# running API's registry was built against. SENTINEL_WAZUH_SRC=<checkout>/
# packages/rules/wazuh overrides that for development.
# shellcheck shell=bash

WAZUH_DIR="${WAZUH_DIR:-$SENTINEL_ETC/wazuh}"
# Numeric ids inside the pinned 4.9 images (verified against the images; a
# Wazuh upgrade that changes them must change these).
WAZUH_GID=999          # group wazuh in wazuh/wazuh-manager
WAZUH_INDEXER_UID=1000 # wazuh-indexer in wazuh/wazuh-indexer (runs as 1000, gid 0 or 1000)
WAZUH_DASHBOARD_UID=1000 # wazuh-dashboard in wazuh/wazuh-dashboard
WAZUH_CERT_DAYS=3650
# Subject DNs. opensearch.yml (modules/core/wazuh/indexer) lists the admin and
# node DNs verbatim; change both together.
WAZUH_DN_BASE="/C=US/O=Vibe Sentinel/OU=Wazuh"

_wz_img() { grep -m1 "^$1=" "$SENTINEL_ENV_FILE" | cut -d= -f2-; }

# ---------------------------------------------------------------------------
# Certificates (openssl on the host; no extra image to pin or download).
# Generated once; a re-run reuses them. Keys are PKCS#8, which OpenSearch needs.
# ---------------------------------------------------------------------------
_wz_issue() { # name CN [dns-san]
  local name="$1" cn="$2" san="${3:-}" d="$WAZUH_DIR/ca" ext
  [ -s "$d/$name.pem" ] && [ -s "$d/$name-key.pem" ] && return 0
  ext="$(mktemp)"
  {
    echo "basicConstraints=CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=serverAuth,clientAuth"
    [ -n "$san" ] && echo "subjectAltName=DNS:$san"
  } >"$ext"
  ( umask 077
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$d/$name-key.pem" 2>/dev/null
    openssl req -new -key "$d/$name-key.pem" -subj "$WAZUH_DN_BASE/CN=$cn" -out "$d/$name.csr"
    openssl x509 -req -in "$d/$name.csr" -CA "$d/root-ca.pem" -CAkey "$d/root-ca.key" \
      -CAcreateserial -days "$WAZUH_CERT_DAYS" -sha256 -extfile "$ext" -out "$d/$name.pem" 2>/dev/null
  ) || { rm -f "$ext"; die "Could not issue the internal Wazuh certificate '$name'." "Check that openssl works on this host, then re-run."; }
  rm -f "$ext" "$d/$name.csr"
}

wazuh_generate_certs() {
  local d="$WAZUH_DIR/ca"
  install -d -m 0700 -o root -g root "$d"
  if [ ! -s "$d/root-ca.key" ] || [ ! -s "$d/root-ca.pem" ]; then
    log "Creating the internal Wazuh CA (container-to-container TLS only; never user-facing)."
    ( umask 077
      openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$d/root-ca.key" 2>/dev/null
      openssl req -x509 -new -key "$d/root-ca.key" -sha256 -days "$WAZUH_CERT_DAYS" \
        -subj "$WAZUH_DN_BASE/CN=Vibe Sentinel Wazuh internal CA" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -out "$d/root-ca.pem"
    ) || die "Could not create the internal Wazuh CA." "Check that openssl works on this host, then re-run."
  fi
  _wz_issue wazuh-indexer   wazuh-indexer   wazuh-indexer
  _wz_issue admin           admin
  _wz_issue wazuh-manager   wazuh-manager   wazuh-manager
  _wz_issue wazuh-dashboard wazuh-dashboard wazuh-dashboard
  chmod 600 "$d"/*-key.pem "$d/root-ca.key"
}

_wz_put() { # src dest owner group mode
  install -m "$5" -o "$3" -g "$4" "$1" "$2"
}

# ---------------------------------------------------------------------------
# Indexer: opensearch.yml, internal_users.yml (bcrypt), certs.
# ---------------------------------------------------------------------------
# bcrypt hash with the indexer's own tool; the password travels in the
# environment, never argv.
_wz_hash() { # env-var-name-holding-password
  docker run --rm -e "$1" -e JAVA_HOME=/usr/share/wazuh-indexer/jdk \
    --entrypoint /usr/share/wazuh-indexer/plugins/opensearch-security/tools/hash.sh \
    "$(_wz_img IMG_WAZUH_INDEXER)" -env "$1" 2>/dev/null | grep -E '^\$2[aby]\$' | tail -n1
}

wazuh_render_indexer() {
  local d="$WAZUH_DIR/indexer" ca="$WAZUH_DIR/ca" u="$WAZUH_INDEXER_UID"
  install -d -m 0750 -o "$u" -g "$u" "$d" "$d/certs"
  _wz_put "$INSTALLER_ROOT/modules/core/wazuh/indexer/opensearch.yml" "$d/opensearch.yml" "$u" "$u" 0640
  _wz_put "$ca/root-ca.pem"            "$d/certs/root-ca.pem"           "$u" "$u" 0640
  _wz_put "$ca/wazuh-indexer.pem"      "$d/certs/wazuh-indexer.pem"     "$u" "$u" 0640
  _wz_put "$ca/wazuh-indexer-key.pem"  "$d/certs/wazuh-indexer.key"     "$u" "$u" 0640
  _wz_put "$ca/admin.pem"              "$d/certs/admin.pem"             "$u" "$u" 0640
  _wz_put "$ca/admin-key.pem"          "$d/certs/admin-key.pem"         "$u" "$u" 0640

  # Rendered when missing, or when a password it was rendered from changed.
  # Only admin (Sentinel, Filebeat, the manager) and kibanaserver (the
  # dashboard's service user) exist; the image's demo users with their
  # published default passwords are deliberately absent.
  local stamp_file="$d/.internal_users.sha256" stamp
  stamp="$(cat "$SECRETS_DIR/wazuh_indexer_password" "$SECRETS_DIR/wazuh_dashboard_password" | openssl dgst -sha256 | awk '{print $NF}')"
  if [ ! -s "$d/internal_users.yml" ] || [ "$(cat "$stamp_file" 2>/dev/null)" != "$stamp" ]; then
    log "Rendering the Wazuh indexer's internal users (bcrypt)."
    local h_admin h_kib
    h_admin="$(WZ_PW="$(secret_value wazuh_indexer_password)" _wz_hash WZ_PW)"
    h_kib="$(WZ_PW="$(secret_value wazuh_dashboard_password)" _wz_hash WZ_PW)"
    [ -n "$h_admin" ] && [ -n "$h_kib" ] || die "Could not bcrypt-hash the Wazuh indexer passwords." \
      "The hash runs in the pinned wazuh-indexer image ($(_wz_img IMG_WAZUH_INDEXER)); check that it can be pulled, then re-run."
    ( umask 027
      cat >"$d/internal_users.yml.tmp" <<EOF
# Rendered by vibe-sentinel-installer (lib/wazuh.sh). Applied at the indexer's
# first boot and re-applied with securityadmin on every install/upgrade.
_meta:
  type: "internalusers"
  config_version: 2

admin:
  hash: "$h_admin"
  reserved: true
  backend_roles:
    - "admin"
  description: "Sentinel / Filebeat / manager"

kibanaserver:
  hash: "$h_kib"
  reserved: true
  description: "Wazuh dashboard service user"
EOF
    )
    mv "$d/internal_users.yml.tmp" "$d/internal_users.yml"
    printf '%s\n' "$stamp" >"$stamp_file"; chmod 600 "$stamp_file"
  fi
  chown "$u":"$u" "$d/internal_users.yml"; chmod 0640 "$d/internal_users.yml"
}

# Re-apply internal_users.yml to a running indexer. First boot needs no help
# (allow_default_init_securityindex), but once the security index exists the
# file is only read by securityadmin - without this a changed password would
# never reach the indexer.
wazuh_apply_security() {
  compose_cmd exec -T wazuh-indexer bash -c '
    export JAVA_HOME=/usr/share/wazuh-indexer/jdk
    T=/usr/share/wazuh-indexer
    $T/plugins/opensearch-security/tools/securityadmin.sh \
      -f $T/opensearch-security/internal_users.yml -t internalusers \
      -icl -nhnv -h 127.0.0.1 \
      -cacert $T/certs/root-ca.pem -cert $T/certs/admin.pem -key $T/certs/admin-key.pem' >/dev/null 2>&1 \
  || die "securityadmin could not apply the indexer's internal users." \
         "Logs: sudo docker compose -p vibe-sentinel logs wazuh-indexer. The admin certificate is $WAZUH_DIR/indexer/certs/admin.pem."
  log_ok "Wazuh indexer internal users applied (securityadmin)."
}

# ---------------------------------------------------------------------------
# Dashboard.
# ---------------------------------------------------------------------------
wazuh_render_dashboard() {
  local d="$WAZUH_DIR/dashboard" ca="$WAZUH_DIR/ca" u="$WAZUH_DASHBOARD_UID"
  install -d -m 0750 -o "$u" -g "$u" "$d" "$d/certs"
  _wz_put "$INSTALLER_ROOT/modules/core/wazuh/dashboard/opensearch_dashboards.yml" "$d/opensearch_dashboards.yml" "$u" "$u" 0640
  _wz_put "$ca/root-ca.pem"              "$d/certs/root-ca.pem"              "$u" "$u" 0640
  _wz_put "$ca/wazuh-dashboard.pem"      "$d/certs/wazuh-dashboard.pem"      "$u" "$u" 0640
  _wz_put "$ca/wazuh-dashboard-key.pem"  "$d/certs/wazuh-dashboard-key.pem"  "$u" "$u" 0640
}

# ---------------------------------------------------------------------------
# Manager: the Sentinel rule pack, the integration, ossec.conf.
# ---------------------------------------------------------------------------
# Copies packages/rules/wazuh out of the pinned sentinel-api image into $1.
wazuh_fetch_sentinel_pack() { # dest-dir
  local dest="$1" img cid
  if [ -n "${SENTINEL_WAZUH_SRC:-}" ]; then
    cp -a "$SENTINEL_WAZUH_SRC/." "$dest/"
  else
    img="$(_wz_img IMG_SENTINEL_API)"
    [ -n "$img" ] || die "IMG_SENTINEL_API is not set in $SENTINEL_ENV_FILE."
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null \
      || die "Could not pull $img to read the Sentinel Wazuh rule pack from it."
    cid="$(docker create "$img")" || die "docker create $img failed."
    docker cp "$cid:/app/packages/rules/wazuh/." "$dest/" >/dev/null 2>&1 || { docker rm -f "$cid" >/dev/null 2>&1; \
      die "$img has no /app/packages/rules/wazuh." "That sentinel-api build predates the Wazuh rule pack; pin a newer sentinel-api in versions/manifest.json."; }
    docker rm -f "$cid" >/dev/null 2>&1 || true
  fi
  local need
  for need in integrations/custom-sentinel ossec-conf/manager-vulnerability-detector.conf; do
    [ -s "$dest/$need" ] || die "The Sentinel Wazuh rule pack is missing $need." \
      "Pin a sentinel-api build that ships packages/rules/wazuh/$need."
  done
  ls "$dest"/rules/*.xml "$dest"/decoders/*.xml >/dev/null 2>&1 || die "The Sentinel Wazuh rule pack has no rules/ or decoders/ XML."
}

# Integration filters. integratord ANDs <level>, <group> and <rule_id> inside
# one block, so "Sentinel rules at any level, plus rootcheck, plus anything
# else at or above the threshold" is three blocks; the third excludes what the
# first two already send, so nothing is delivered twice.
#  - group sentinel: every SENT-* rule in rules/*.xml (100010-100199)
#  - rule 510: Wazuh's rootcheck anomaly, which IS SENT-H-006 (level 7); its
#    stock children 511 (level 0) and 512 (Windows audit) are not anomalies
#  - level >= WAZUH_ALERT_LEVEL (wizard .wazuh.alert_level, default 10): the
#    plan's "alert-level events (level >= configurable threshold)", §5 Phase 2
_wz_integration_block() { # alert-level
  local hook="http://sentinel-api:4600/api/ingest/wazuh"
  cat <<EOF

<!-- Vibe Sentinel: forward alerts to sentinel-api over the compose network
     (nothing leaves the host). The ingest token is read by the script from
     /var/ossec/sentinel/ingest-token, so no <api_key> is set here. -->
<ossec_config>
  <integration>
    <name>custom-sentinel</name>
    <hook_url>$hook</hook_url>
    <group>sentinel</group>
    <alert_format>json</alert_format>
  </integration>
  <integration>
    <name>custom-sentinel</name>
    <hook_url>$hook</hook_url>
    <rule_id>510</rule_id>
    <alert_format>json</alert_format>
  </integration>
  <integration>
    <name>custom-sentinel</name>
    <hook_url>$hook</hook_url>
    <level>$1</level>
    <alert_format>json</alert_format>
    <options>{"exclude_groups": ["sentinel"], "exclude_rule_ids": ["510"]}</options>
  </integration>
</ossec_config>
EOF
}

# The image's own default ossec.conf, with:
#  - its <vulnerability-detection> and <indexer> blocks removed (the Sentinel
#    fragment below replaces them; both at once stops the manager),
#  - the Sentinel rule/decoder dirs added to <ruleset>,
#  - agent enrollment requiring the password the Lite bundles carry,
# then the Sentinel vulnerability-detection fragment and the integration.
wazuh_render_ossec_conf() { # pack-dir alert-level out
  local pack="$1" level="$2" out="$3" base
  base="$(docker run --rm --entrypoint cat "$(_wz_img IMG_WAZUH_MANAGER)" \
          /var/ossec/data_tmp/permanent/var/ossec/etc/ossec.conf)" \
    || die "Could not read the default ossec.conf from $(_wz_img IMG_WAZUH_MANAGER)."
  printf '%s\n' "$base" | grep -q '</ruleset>' || die "The manager image's default ossec.conf has no <ruleset>; this installer does not know this Wazuh version."
  {
    printf '%s\n' "$base" | awk '
      /<vulnerability-detection>/ { skip = 1 }
      /<indexer>/                 { skip = 1 }
      skip { if ($0 ~ /<\/vulnerability-detection>/ || $0 ~ /<\/indexer>/) skip = 0; next }
      /<\/ruleset>/ && !done {
        print "    <!-- Vibe Sentinel rule pack (mounted read-only from /etc/vibe-sentinel/wazuh/manager/sentinel) -->"
        print "    <decoder_dir>sentinel/decoders</decoder_dir>"
        print "    <rule_dir>sentinel/rules</rule_dir>"
        done = 1
      }
      { sub(/<use_password>no<\/use_password>/, "<use_password>yes</use_password>"); print }
    '
    echo ""
    sed 's/{{INDEXER_HOST}}/wazuh-indexer/g' "$pack/ossec-conf/manager-vulnerability-detector.conf"
    _wz_integration_block "$level"
  } >"$out"
  grep -q '{{' "$out" && die "Unrendered {{...}} placeholder left in the manager ossec.conf." "Report this: the Sentinel fragment gained a template variable this installer does not fill."
  return 0
}

wazuh_render_manager() {
  local d="$WAZUH_DIR/manager" ca="$WAZUH_DIR/ca" g="$WAZUH_GID" s level pack
  s="$d/sentinel"
  level="$(config_get '.wazuh.alert_level' '10')"
  case "$level" in [1-9]|1[0-6]) ;; *) die "Wizard value .wazuh.alert_level must be 1-16 (got '$level')." ;; esac

  pack="$(mktemp -d)"
  wazuh_fetch_sentinel_pack "$pack"

  install -d -m 0750 -o root -g "$g" "$d" "$s" "$s/integrations" "$s/tls"
  # Replace the pack wholesale so a rule file removed upstream does not linger.
  rm -rf "$s/rules" "$s/decoders"
  install -d -m 0750 -o root -g "$g" "$s/rules" "$s/decoders"
  local f
  for f in "$pack"/rules/*.xml;    do _wz_put "$f" "$s/rules/$(basename "$f")"    root "$g" 0640; done
  for f in "$pack"/decoders/*.xml; do _wz_put "$f" "$s/decoders/$(basename "$f")" root "$g" 0640; done
  # The entrypoint hook installs it into /var/ossec/integrations root:wazuh 0750.
  _wz_put "$pack/integrations/custom-sentinel" "$s/integrations/custom-sentinel" root "$g" 0750

  _wz_put "$ca/root-ca.pem"           "$s/tls/root-ca.pem"           root "$g" 0640
  _wz_put "$ca/wazuh-manager.pem"     "$s/tls/wazuh-manager.pem"     root "$g" 0640
  _wz_put "$ca/wazuh-manager-key.pem" "$s/tls/wazuh-manager-key.pem" root "$g" 0640

  ( umask 027; printf '%s\n' "$(secret_value ingest_token)" >"$s/ingest-token.tmp" )
  chown root:"$g" "$s/ingest-token.tmp"; chmod 0640 "$s/ingest-token.tmp"
  mv "$s/ingest-token.tmp" "$s/ingest-token"

  wazuh_render_ossec_conf "$pack" "$level" "$d/ossec.conf.tmp"
  chown root:"$g" "$d/ossec.conf.tmp"; chmod 0640 "$d/ossec.conf.tmp"
  mv "$d/ossec.conf.tmp" "$d/ossec.conf"
  _wz_put "$INSTALLER_ROOT/modules/core/wazuh/manager/10-sentinel.sh" "$d/10-sentinel.sh" root root 0755
  rm -rf "$pack"
}

# Public CA certificate for the Sentinel app containers (uid 10001).
wazuh_render_clients() {
  install -d -m 0755 -o root -g root "$WAZUH_DIR" "$WAZUH_DIR/clients"
  _wz_put "$WAZUH_DIR/ca/root-ca.pem" "$WAZUH_DIR/clients/root-ca.pem" root root 0644
}

# Everything above. Runs on install and upgrade before the first container that
# mounts any of it starts (sentinel-api mounts clients/root-ca.pem), and after
# write_env_file (it reads the IMG_* pins from .env).
prepare_wazuh() {
  log "Rendering Wazuh certificates, indexer/dashboard config and the Sentinel rule pack."
  install -d -m 0755 -o root -g root "$WAZUH_DIR"
  wazuh_generate_certs
  wazuh_render_clients
  wazuh_render_indexer
  wazuh_render_dashboard
  wazuh_render_manager
  log_ok "Wazuh configuration rendered under $WAZUH_DIR."
}
