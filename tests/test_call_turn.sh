#!/usr/bin/env bash
# Runs the call-mode pure-core tests (turn detector, call state machine,
# payload routing) against the functions extracted from the shipped
# ui/asuna-companion.js. See tests/call_turn_test.js for what and why.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

out=$(node "$HERE/call_turn_test.js" "$HERE/../ui/asuna-companion.js" 2>&1)
status=$?
printf '%s\n' "$out" | sed -e 's/^PASS\t/  PASS  /' -e 's/^FAIL\t/  FAIL  /'

if [ "$status" -eq 0 ]; then
  echo "  PASS  the call pure core (detector, machine, routing)"
else
  echo "  FAIL  the call pure core (detector, machine, routing)"
fi
exit "$status"
