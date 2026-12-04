#!/bin/bash
# Runs the in-image node tests against the source tree: tests/image.sh [node-test-args]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
exec container run --rm --dns 1.1.1.1 --entrypoint node \
  --mount "type=bind,source=$root/lib/image,target=/opt/sbx-src,readonly" \
  --mount "type=bind,source=$root/tests,target=/tests,readonly" \
  -e NODE_PATH=/opt/sbx/node_modules \
  claude-sandbox --test ${@+"$@"} "/tests/image/*.test.js"
