#!/bin/bash
# Runs the host-side tests: tests/host.sh
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
fail=0
for t in "$here"/host/*.test.sh; do
  if /bin/bash "$t"; then echo "PASS $(basename "$t")"; else echo "FAIL $(basename "$t")"; fail=1; fi
done
exit $fail
