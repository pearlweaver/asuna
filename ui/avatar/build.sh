#!/usr/bin/env bash
# Builds the avatar bundle. dist/avatar.js is committed: the daemon serves it
# and the flake only sees git-tracked files.
set -euo pipefail
cd "$(dirname "$0")"
npm ci
npx esbuild src/main.js --bundle --minify --outfile=dist/avatar.js
