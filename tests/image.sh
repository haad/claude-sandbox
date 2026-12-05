#!/bin/bash
# Runs the in-image tests against the source tree: tests/image.sh [node-test-args]
# node tests (tests/image/*.test.js), then each tests/image/*.test.sh with bash, as root with
# CAP_NET_ADMIN (review-inner.test.sh checks the runner gives it up).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
run() { # entrypoint args...
  local ep=$1; shift
  container run --rm --dns 1.1.1.1 --cap-add CAP_NET_ADMIN --entrypoint "$ep" \
    --mount "type=bind,source=$root/lib/image,target=/opt/sbx-src,readonly" \
    --mount "type=bind,source=$root/tests,target=/tests,readonly" \
    -e NODE_PATH=/opt/sbx/node_modules \
    claude-sandbox "$@"
}
rc=0
run node --test ${@+"$@"} "/tests/image/*.test.js" || rc=1
for t in "$root"/tests/image/*.test.sh; do
  [ -e "$t" ] || continue
  echo "# $(basename "$t")"
  run bash "/tests/image/$(basename "$t")" || { echo "FAIL: $(basename "$t")" >&2; rc=1; }
done
exit $rc
