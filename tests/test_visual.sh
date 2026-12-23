#!/usr/bin/env bash
# Runs the web UI visual regression (headless Firefox vs a committed
# baseline). See tests/visual/run.sh: it SKIPs cleanly when firefox is absent.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

out=$(bash "$HERE/visual/run.sh" 2>&1)
status=$?
printf '%s\n' "$out"

if [ "$status" -eq 0 ]; then
  echo "PASS: test_visual.sh"
else
  echo "FAIL: test_visual.sh"
fi
exit "$status"
