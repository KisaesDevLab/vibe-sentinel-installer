#!/usr/bin/env bash
# uninstall.sh: the volumes are copied with the services stopped, and an export
# that fails starts them again and removes nothing.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

printf '{"firm":{"domain":"firm.example","legal_name":"Firm"},"modules":{"selected":["core"]}}' >"$SENTINEL_CONFIG"
printf 'POSTGRES_USER=sentinel\nIMG_POSTGRES=pg\n' >"$SENTINEL_ENV_FILE"
export T_TMP CALLS="$T_TMP/calls" INSTALLER_ROOT SENTINEL_DATA_DIR="$T_TMP/data"
mkdir -p "$T_TMP/bin" "$SENTINEL_DATA_DIR"
cat >"$T_TMP/bin/docker" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  compose*" ps -q "*) echo cid ;;
  compose*" stop"*)   echo stop >>"$CALLS" ;;
  compose*" start"*)  echo start >>"$CALLS" ;;
  compose*" down"*)   echo down >>"$CALLS" ;;
  "exec "*" psql "*)  echo sentinel ;;
  "exec "*)           echo dump ;;
  "volume ls"*)       echo vibe-sentinel_a; [ -z "${QUEUE:-}" ] || echo vibe-sentinel_wazuh-queue ;;
  "run "*)            echo copy >>"$CALLS"; echo "$*" >>"$T_TMP/runs"; [ "$COPY" = ok ] || exit 1
                      for a; do case "$a" in *:/out) : >"${a%:/out}/vibe-sentinel_a.tar.gz"; : >"${a%:/out}/vibe-sentinel_wazuh-queue.tar.gz" ;; esac; done ;;
esac
exit 0
EOS
printf '#!/usr/bin/env bash\n[ "$1" = -u ] && echo 0 || exec /usr/bin/id "$@"\n' >"$T_TMP/bin/id"
chmod +x "$T_TMP/bin/"*; export PATH="$T_TMP/bin:$PATH"

run_uninstall() { : >"$CALLS"; COPY="$1" bash "$INSTALLER_ROOT/uninstall.sh" --yes --export-dir "$T_TMP/out" >"$T_TMP/log" 2>&1; }

test_a_failed_export_starts_the_services_again_and_removes_nothing() {
  local rc=0
  run_uninstall bad || rc=$?
  assert_eq 1 "$rc"
  assert_eq "stop copy start" "$(paste -sd' ' "$CALLS")"
}

test_a_good_export_is_followed_by_the_removal() {
  run_uninstall ok || true
  assert_contains "$(paste -sd' ' "$CALLS")" "stop copy"
  assert_contains "$(paste -sd' ' "$CALLS")" "down"
  assert_not_contains "$(paste -sd' ' "$CALLS")" "start"
}

test_a_failed_export_says_which_volume() {
  run_uninstall bad || true
  assert_contains "$(cat "$T_TMP/log")" "could not archive volume vibe-sentinel_a"
}

test_only_wazuhs_public_database_is_left_out() {
  : >"$T_TMP/runs"
  QUEUE=1 run_uninstall ok || true
  assert_not_contains "$(grep 'vibe-sentinel_a:' "$T_TMP/runs")" "--exclude"
  assert_contains "$(grep 'wazuh-queue:' "$T_TMP/runs")" "--exclude=./vd --exclude=./vd_updater"
}

test_a_removal_leaves_no_installed_marks_and_tells_the_appliance() {
  mkdir -p "$T_TMP/appl/lib"
  printf 'echo "$VIBE_SENTINEL_ACTION" >"%s"\n' "$T_TMP/told" >"$T_TMP/appl/lib/sentinel-module.sh"
  : >"$SENTINEL_COMPOSE"; : >"$SENTINEL_ETC/.install-complete"
  VIBE_APPLIANCE_DIR="$T_TMP/appl" run_uninstall ok
  assert_eq "no no" "$([ -e "$SENTINEL_COMPOSE" ] && echo yes || echo no) $([ -e "$SENTINEL_ETC/.install-complete" ] && echo yes || echo no)"
  assert_eq refresh "$(cat "$T_TMP/told")"
}

run_tests
