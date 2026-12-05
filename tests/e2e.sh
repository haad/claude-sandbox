#!/bin/bash
# End-to-end sbx-review against the real cloudflare-exporter clone. Spends API money.
#
#   tests/e2e.sh budget   --prs 216 --pass-budget 0.05: exit 2, pr-216 in limitations (cents)
#   tests/e2e.sh full     --prs 216,218 with the example context: exit 0 (at most $15)
#
# Checks only what sbx-review prints and the report as sbx-report prints it: the host never
# reads review.json. Env: SBX_ROOT (the clone is $SBX_SRC_ROOT/cloudflare-exporter).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
. "$root/lib/lib.sh"
clone="$SBX_SRC_ROOT/cloudflare-exporter"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
rc=0
fail() { echo "FAIL: $*" >&2; rc=1; }
ok() { echo "ok: $*"; }

case "${1:-}" in
  budget) args=(--prs 216 --pass-budget 0.05); want_rc=2;;
  full)   args=(--context "$root/examples/contexts/cloudflare-exporter.md" --prs 216,218); want_rc=0;;
  *) echo "usage: tests/e2e.sh budget|full" >&2; exit 64;;
esac

# stderr through tee in the same pipeline, so it is complete when the pipeline ends
set +e
"$root/bin/sbx-review" "$clone" "${args[@]}" 2>&1 > "$tmp/out" | tee "$tmp/err" >&2
code=${PIPESTATUS[0]}
set -e
[ $code -eq $want_rc ] && ok "exit $code" || fail "exit $code, want $want_rc"
dir=$(sed -n 's/^sbx-report //p' "$tmp/out")
[ -n "$dir" ] || { fail "no sbx-report line"; exit 1; }
"$root/bin/sbx-report" "$dir" > "$tmp/report" || { fail "sbx-report failed"; exit 1; }
echo "report: sbx-report $dir"

has() { # description pattern [file]
  if grep -Eq -- "$2" "${3:-$tmp/report}"; then ok "$1"; else fail "$1 (no match for: $2)"; fi
}
section() { # heading -> lines from that heading to the next blank-line-separated heading
  awk -v h="$1" 'index($0, h) == 1 {on=1; print; next} on && /^## / {exit} on {print}' "$tmp/report"
}

if [ "$1" = budget ]; then
  has "2 passes announced" '^2 passes, at most \$0\.1$' "$tmp/err"
  section 'Limitations:' > "$tmp/lim"
  has "pr-216 under limitations" '^- pass pr-216 (budget|failed): ' "$tmp/lim"
else
  has "3 passes announced" '^3 passes, at most \$15$' "$tmp/err"
  has "verdict row #216" '^\| #216 \| '
  has "verdict row #218" '^\| #218 \| '
  section '## PR #216:' > "$tmp/pr216"; section '## PR #218:' > "$tmp/pr218"
  has "#216 overlaps #218" '^Overlaps with: #218$' "$tmp/pr216"
  has "#218 overlaps #216" '^Overlaps with: #216$' "$tmp/pr218"
  has "gitleaks ran" '^\| gitleaks \| [^|]+ \| ran \|'
  has "osv-scanner ran" '^\| osv-scanner \| [^|]+ \| ran \|'
  for p in base pr-216 pr-218; do has "pass $p ok" "^- $p: ok, "; done
fi
exit $rc
