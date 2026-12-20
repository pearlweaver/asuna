#!/usr/bin/env bash
# Prints the daemon package as ONE Python source stream, in dependency order.
#
# The daemon used to be a single file and is being split into
# daemon/perla_companion/*.py. Tests that read "the daemon source" should not
# have to track the split, so this is the only place that knows it: modules
# come out in dependency order (each one after everything it may import) and
# daemon last, because daemon.py is the transitional catch-all that imports
# from all of them. Missing files are skipped, so the same stream is correct
# before, during and after the split.
#
# Keep the order in sync with ALLOWED_IMPORTS in tests/test_daemon_split.sh:
# printing a module before something it imports only matters if a test slices
# the stream by position, but the two lists describing different worlds would
# be a trap.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PKG="$HERE/../daemon/perla_companion"

for module in config auth sessions uploads speech transfer drive system \
              history reminders turns conversation web main daemon; do
  file="$PKG/$module.py"
  [ -f "$file" ] || continue
  cat "$file"
  # Concatenation is only line-safe if every file ends with a newline; a file
  # saved without one would glue the next module's first line onto its last.
  [ -z "$(tail -c 1 "$file")" ] || echo
done
