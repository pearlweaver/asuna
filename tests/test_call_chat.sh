#!/usr/bin/env bash
# Runs the call chat-entry tests (grouping, blank turns, interrupted replies,
# empty-call cleanup) against the functions extracted from the shipped
# ui/asuna-companion.js. See tests/call_chat_test.js for what and why.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

out=$(node "$HERE/call_chat_test.js" "$HERE/../ui/asuna-companion.js" 2>&1)
status=$?
printf '%s\n' "$out" | sed -e 's/^PASS\t/  PASS  /' -e 's/^FAIL\t/  FAIL  /'

if [ "$status" -eq 0 ]; then
  echo "  PASS  the call chat entry (grouping, blank, interrupted)"
else
  echo "  FAIL  the call chat entry (grouping, blank, interrupted)"
fi
exit "$status"
