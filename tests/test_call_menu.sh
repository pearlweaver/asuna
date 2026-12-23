#!/usr/bin/env bash
# Runs the call Emotes/Reactions menu tests against the pure functions
# extracted from the shipped ui/asuna-companion.js. See tests/call_menu_test.js.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

out=$(node "$HERE/call_menu_test.js" "$HERE/../ui/asuna-companion.js" 2>&1)
status=$?
printf '%s\n' "$out" | sed -e 's/^PASS\t/  PASS  /' -e 's/^FAIL\t/  FAIL  /'

if [ "$status" -eq 0 ]; then
  echo "  PASS  the call menus (contents and forced actions)"
else
  echo "  FAIL  the call menus (contents and forced actions)"
fi
exit "$status"
