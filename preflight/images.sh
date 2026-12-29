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

# Reads one image's index from the registry. `docker manifest inspect` also
# fetches every platform's manifest, 4 to 9 requests an image; Docker Hub
# allows about 100 an hour without a sign-in, so a few runs of this check used
# them all up. buildx asks once. It is installed with Docker by the Appliance;
# without it the old way still works.
_image_ask() { # ref
  if docker buildx version >/dev/null 2>&1; then
    timeout 40 docker buildx imagetools inspect --raw "$1"
  else
    timeout 40 docker manifest inspect "$1"
  fi
}

# What a registry's error text means: refused|gone|limited|unknown.
_image_verdict() { # error-text
  if printf '%s' "$1" | grep -qiE 'toomanyrequests|too many requests|rate limit'; then echo limited
  elif printf '%s' "$1" | grep -qiE 'unauthorized|denied|forbidden'; then echo refused
  elif printf '%s' "$1" | grep -qiE 'no such manifest|manifest unknown|not found'; then echo gone
  else echo unknown; fi
}

# One image: prints "ok|refused|gone|limited|unknown <key> <ref> [<reason>]".
_image_probe() { # manifest-key
  local key="$1" ref out rc=0 verdict
  ref="$(resolve_image "$key")"
  if docker image inspect "$ref" >/dev/null 2>&1; then echo "ok $key $ref"; return 0; fi
  out="$(_image_ask "$ref" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" -ne 0 ] || { echo "ok $key $ref"; return 0; }
  verdict="$(_image_verdict "$out")"
  if [ "$verdict" = "unknown" ]; then
    # A slow or dropped connection: one more try before saying anything.
    rc=0; out="$(_image_ask "$ref" 2>&1 >/dev/null)" || rc=$?
    [ "$rc" -ne 0 ] || { echo "ok $key $ref"; return 0; }
    verdict="$(_image_verdict "$out")"
  fi
  echo "$verdict $key $ref $(printf '%s' "${out:-no answer within 40 seconds}" | tr -s '\n\r\t ' ' ' | tail -c 200)"
}

preflight_images() {
  local key m hit tmp n=0 refused gone limited unknown why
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
  limited="$(cat "$tmp"/* 2>/dev/null | awk '$1=="limited"{print $3}' | sed 's/@.*//' | paste -sd ' ' -)"
  why="$(cat "$tmp"/* 2>/dev/null | awk '$1=="unknown"{$1=$2=$3=""; print; exit}' | sed 's/^ *//')"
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
  if [ -n "$limited" ]; then
    pf_fail "The registry is refusing more downloads for now (too many requests from this network): $limited." \
      "Wait an hour without running this again, then retry. To go on sooner, sign in with a free Docker Hub account: sudo docker login -u <docker-user>"
    rc=1
  fi
  if [ -n "$unknown" ]; then
    pf_fail "Could not ask the registry about: $unknown. The first answer was: ${why:-none}" \
      "Usually a network problem. Check: curl -sSI https://registry-1.docker.io/v2/ | head -1  and  curl -sSI https://ghcr.io/v2/ | head -1  (both should say 401). Then run this again."
    rc=1
  fi
  [ "$rc" -ne 0 ] || pf_pass "Every image can be downloaded ($n checked)."
  return "$rc"
}
