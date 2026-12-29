#!/usr/bin/env bash
# preflight/images.sh — can this host download every image the selected
# modules run? Asked before anything is generated or changed at Cloudflare:
# otherwise the first refused download stops the install half way, with the
# tunnel and DNS records already created.
#
# Two failures are worth telling apart, because the fix is different:
#   refused  the image is private and this host is not signed in
#            (or its token was revoked)
#   gone     the pinned build no longer exists at the registry. Greenbone's
#            registry removes old builds of its `stable` tag.
#
# Read-only: it reads image manifests and downloads no layers.
# shellcheck shell=bash

# One image: prints "ok|refused|gone|unknown <key> <ref>".
_image_probe() { # manifest-key
  local key="$1" ref out rc=0
  ref="$(resolve_image "$key")"
  if docker image inspect "$ref" >/dev/null 2>&1; then echo "ok $key $ref"; return 0; fi
  out="$(timeout 40 docker manifest inspect "$ref" 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ] && ! printf '%s' "$out" | grep -qiE 'unauthorized|denied|forbidden|no such manifest|manifest unknown|not found'; then
    # A slow or dropped connection: one more try before saying anything.
    rc=0; out="$(timeout 40 docker manifest inspect "$ref" 2>&1 >/dev/null)" || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then echo "ok $key $ref"
  elif printf '%s' "$out" | grep -qiE 'unauthorized|denied|forbidden'; then echo "refused $key $ref"
  elif printf '%s' "$out" | grep -qiE 'no such manifest|manifest unknown|not found'; then echo "gone $key $ref"
  else echo "unknown $key $ref"; fi
}

preflight_images() {
  local key m hit tmp n=0 refused gone unknown
  tmp="$(mktemp -d)"
  for key in $(jq -r '.images | to_entries[] | select((.value.build // "") == "") | .key' "$MANIFEST_FILE"); do
    hit=0
    for m in $(jq -r --arg k "$key" '.images[$k].used_by // [] | join(" ")' "$MANIFEST_FILE"); do
      module_selected "$m" && hit=1
    done
    [ "$hit" -eq 1 ] || continue
    n=$((n + 1))
    _image_probe "$key" >"$tmp/$key" &
    [ $((n % 8)) -ne 0 ] || wait
  done
  wait
  refused="$(cat "$tmp"/* 2>/dev/null | awk '$1=="refused"{print $3}' | sed 's/@.*//' | paste -sd ' ' -)"
  gone="$(cat "$tmp"/* 2>/dev/null | awk '$1=="gone"{print $2}' | paste -sd ' ' -)"
  unknown="$(cat "$tmp"/* 2>/dev/null | awk '$1=="unknown"{print $3}' | sed 's/@.*//' | paste -sd ' ' -)"
  rm -rf "$tmp"

  local rc=0
  if [ -n "$refused" ]; then
    pf_fail "The registry refused these images: $refused. They are private, and this host is not signed in with a token that may read them." \
      "On a Vibe Appliance: save the GitHub token from Kisaes in Configuration > System > GitHub access. Otherwise: echo <token> | sudo docker login ghcr.io -u <github-user> --password-stdin"
    rc=1
  fi
  if [ -n "$gone" ]; then
    pf_fail "The registry no longer has the pinned build of: $gone." \
      "Update the installer (cd ${INSTALLER_ROOT:-.} && sudo git pull). If it still fails, leave out the module that uses it (greenbone-*: scan) and tell Kisaes."
    rc=1
  fi
  if [ -n "$unknown" ]; then
    pf_fail "Could not ask the registry about: $unknown." \
      "Usually a network problem. Check: curl -sSI https://ghcr.io/v2/ | head -1  — then run this again."
    rc=1
  fi
  [ "$rc" -ne 0 ] || pf_pass "Every image can be downloaded ($n checked)."
  return "$rc"
}
