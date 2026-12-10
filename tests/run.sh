#!/usr/bin/env bash
# tests/run.sh - run every tests/test_*.sh. Exit 1 if any test failed.
#
#   bash tests/run.sh
#
# Needs bash, jq and python3; no root, Docker or network.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Windows dev boxes often have only `python` (python3 is a Store stub there).
if ! python3 -c 'pass' >/dev/null 2>&1 && command -v python >/dev/null 2>&1; then
  shim="$(mktemp -d)"
  printf '#!/usr/bin/env bash\nexec python "$@"\n' >"$shim/python3"
  chmod +x "$shim/python3"
  PATH="$shim:$PATH"; export PATH
fi

rc=0
for f in "$here"/test_*.sh; do
  basename "$f"
  bash "$f" </dev/null || rc=1
done
if [ "$rc" -eq 0 ]; then echo "All tests passed."; else echo "Some tests FAILED."; fi
exit "$rc"
