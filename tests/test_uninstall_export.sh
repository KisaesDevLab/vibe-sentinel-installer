#!/usr/bin/env bash
# uninstall.sh: the volumes are copied with the services stopped, and an export
# that fails starts them again and removes nothing.
# shellcheck source=tests/helpers.sh
. "$(dirname "$0")/helpers.sh"

printf '{"firm":{"domain":"firm.example","legal_name":"Firm"},"modules":{"selected":["core"]}}' >"$SENTINEL_CONFIG"
printf 'POSTGRES_USER=sentinel\nIMG_POSTGRES=pg\n' >"$SENTINEL_ENV_FILE"
export CALLS="$T_TMP/calls" INSTALLER_ROOT SENTINEL_DATA_DIR="$T_TMP/data"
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
  "volume ls"*)       echo vibe-sentinel_a ;;
  "run "*)            echo copy >>"$CALLS"; [ "$COPY" = ok ] || exit 1
                      for a; do case "$a" in *:/out) : >"${a%:/out}/vibe-sentinel_a.tar.gz" ;; esac; done ;;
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

run_tests
