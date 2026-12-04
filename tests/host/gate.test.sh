#!/bin/bash
# sbx-run's isolation gate: no session on an image without an .ok self-test stamp for
# its digest. A stub `container` on PATH prints a fixed image table and records runs.
# Run with /bin/bash (3.2).
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
# sbx-run refuses sources under /private (where mktemp puts things), so work under $HOME
base=$(mktemp -d "$HOME/.sbx-gate-test.XXXXXX"); trap 'chmod -R u+w "$base" 2>/dev/null; rm -rf "$base"' EXIT
rc=0
fail() { echo "  FAIL: $*" >&2; rc=1; }

DIGEST=0123456789ab
mkdir -p "$base/stub" "$base/home" "$base/sbx/out" "$base/clones/a/repo"
cat > "$base/stub/container" <<EOF
#!/bin/bash
case "\$1 \${2:-}" in
  "system status"|"image inspect") exit 0;;
  "image ls"|"image list")
    printf '%-46s%-18s%s\n' NAME TAG DIGEST alpine 3.20 d9e853e87e55 claude-sandbox latest $DIGEST;;
  run\ *) printf '%s\n' "\$*" >> "$base/runs"
          # inner-fails: the selftest prints a FAIL line with an escape sequence and fails
          [ -e "$base/inner-fails" ] && { printf 'PASS version: v\nFAIL flags: fixture: \033[31mred\n'; exit 1; }
          exit 0;;
  *) echo "stub container: unexpected \$*" >&2; exit 99;;
esac
EOF
chmod +x "$base/stub/container"

state="$base/home/.claude-sandbox/state"
src="$base/clones/a/repo"
reset() { rm -rf "$state" "$base/runs"; mkdir -p "$state"; : > "$base/runs"; }
run_sbx() { # args... -> exit code in $code, stderr in $base/err
  code=0
  env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$base/sbx" SANDBOX_ANTHROPIC_KEY=dummy \
    "$@" > "$base/out" 2> "$base/err" < /dev/null || code=$?
}
runs_with() { grep -c -- "$1" "$base/runs" || true; }

# (a) .ok stamp for the current digest -> reaches container run, no selftest
reset; echo "PASS flags: x" > "$state/selftest-$DIGEST.ok"
run_sbx "$root/bin/sbx-run" "$src"
[ $code -eq 0 ] || fail "(a) exit $code: $(cat "$base/err")"
[ "$(wc -l < "$base/runs" | tr -d ' ')" -eq 1 ] || fail "(a) want one container run, got: $(cat "$base/runs")"
[ "$(runs_with sbx-selftest-inner)" -eq 0 ] || fail "(a) selftest ran despite .ok stamp"

# (b) .fail stamp -> exit 3, FAIL lines and the escape hatch named, no container run
reset; printf 'PASS version: ok\nFAIL flags: fixture: planted skill listed: evil\n' > "$state/selftest-$DIGEST.fail"
run_sbx "$root/bin/sbx-run" "$src"
[ $code -eq 3 ] || fail "(b) exit $code, want 3"
grep -q SBX_ALLOW_UNISOLATED "$base/err" || fail "(b) message does not name SBX_ALLOW_UNISOLATED: $(cat "$base/err")"
grep -q 'FAIL flags: fixture: planted skill listed: evil' "$base/err" || fail "(b) stamp's FAIL lines not printed"
[ ! -s "$base/runs" ] || fail "(b) container run recorded: $(cat "$base/runs")"

# (b2) same for sbx-review-inner and sbx-prepare commands
for cmd in sbx-review-inner sbx-prepare; do
  run_sbx "$root/bin/sbx-run" "$src" $cmd
  [ $code -eq 3 ] || fail "(b2) $cmd: exit $code, want 3"
done
[ ! -s "$base/runs" ] || fail "(b2) container run recorded: $(cat "$base/runs")"

# (c) .fail stamp with SBX_ALLOW_UNISOLATED=1 -> warning, reaches container run
run_sbx env SBX_ALLOW_UNISOLATED=1 "$root/bin/sbx-run" "$src"
[ $code -eq 0 ] || fail "(c) exit $code: $(cat "$base/err")"
[ "$(wc -l < "$base/runs" | tr -d ' ')" -eq 1 ] || fail "(c) want one container run, got: $(cat "$base/runs")"
grep -qi warning "$base/err" || fail "(c) no warning printed"

# (d) only an old digest's .ok stamp (image rebuilt) -> the gate runs the selftest first
reset; echo "PASS flags: x" > "$state/selftest-aaaaaaaaaaaa.ok"
run_sbx "$root/bin/sbx-run" "$src"
[ "$(runs_with sbx-selftest-inner)" -eq 1 ] || fail "(d) selftest not run: $(cat "$base/runs")"
[ -f "$state/selftest-$DIGEST.ok" ] || fail "(d) no .ok stamp for $DIGEST after a passing selftest"
[ $code -eq 0 ] || fail "(d) exit $code: $(cat "$base/err")"
[ "$(wc -l < "$base/runs" | tr -d ' ')" -eq 2 ] || fail "(d) want selftest then session, got: $(cat "$base/runs")"
tail -n 1 "$base/runs" | grep -q sbx-selftest-inner && fail "(d) last run is the selftest, session did not start"

# (e) sbx-run <dir> bash with a .fail stamp -> not gated
reset; echo "FAIL flags: x" > "$state/selftest-$DIGEST.fail"
run_sbx "$root/bin/sbx-run" "$src" bash
[ $code -eq 0 ] || fail "(e) exit $code: $(cat "$base/err")"
[ "$(wc -l < "$base/runs" | tr -d ' ')" -eq 1 ] || fail "(e) bash not run: $(cat "$base/runs")"

# (f) sbx-selftest: a failing inner run replaces an old .ok for this digest with .fail
reset; echo "PASS flags: x" > "$state/selftest-$DIGEST.ok"
touch "$base/inner-fails"
run_sbx "$root/bin/sbx-selftest"
[ $code -ne 0 ] || fail "(f) sbx-selftest exited 0 on a failing inner run"
[ ! -e "$state/selftest-$DIGEST.ok" ] || fail "(f) stale .ok stamp kept"
grep -q '^FAIL flags: fixture: \[31mred$' "$state/selftest-$DIGEST.fail" 2>/dev/null || fail "(f) .fail stamp missing or unsanitised: $(od -c "$state/selftest-$DIGEST.fail" 2>&1 | head -5)"
if od -c "$base/out" | grep -q '033'; then fail "(f) ESC reached the terminal"; fi

exit $rc
