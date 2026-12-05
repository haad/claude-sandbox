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
          # inner-rc: the selftest run prints inner-out and exits with inner-rc
          case "\$*" in *sbx-selftest-inner*) [ -e "$base/inner-rc" ] && { cat "$base/inner-out"; exit \$(cat "$base/inner-rc"); };; esac
          exit 0;;
  *) echo "stub container: unexpected \$*" >&2; exit 99;;
esac
EOF
chmod +x "$base/stub/container"

state="$base/home/.claude-sandbox/state"
src="$base/clones/a/repo"
reset() { rm -rf "$state" "$base/runs" "$base/inner-rc" "$base/inner-out"; mkdir -p "$state"; : > "$base/runs"; }
inner() { printf "$2" > "$base/inner-out"; echo "$1" > "$base/inner-rc"; } # rc printf-format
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

# (e) sbx-run <dir> bash with a .fail stamp -> not gated; bash -c x is gated
reset; echo "FAIL flags: x" > "$state/selftest-$DIGEST.fail"
run_sbx "$root/bin/sbx-run" "$src" bash
[ $code -eq 0 ] || fail "(e) exit $code: $(cat "$base/err")"
[ "$(wc -l < "$base/runs" | tr -d ' ')" -eq 1 ] || fail "(e) bash not run: $(cat "$base/runs")"
: > "$base/runs"
run_sbx "$root/bin/sbx-run" "$src" bash -c x
[ $code -eq 3 ] || fail "(e) bash -c x: exit $code, want 3"
[ ! -s "$base/runs" ] || fail "(e) bash -c x ran: $(cat "$base/runs")"

# (e1) SBX_SELFTEST=1 skips the gate only for the self-test's own command
reset; echo "FAIL flags: x" > "$state/selftest-$DIGEST.fail"
for args in "" "sbx-review-inner" "bash -c x" "sbx-selftest-inner extra"; do
  : > "$base/runs"
  run_sbx env SBX_SELFTEST=1 "$root/bin/sbx-run" "$src" $args
  [ $code -eq 3 ] || fail "(e1) SBX_SELFTEST=1 '$args': exit $code, want 3"
  [ ! -s "$base/runs" ] || fail "(e1) SBX_SELFTEST=1 '$args' ran: $(cat "$base/runs")"
done
: > "$base/runs"
run_sbx env SBX_SELFTEST=1 "$root/bin/sbx-run" "$src" sbx-selftest-inner
[ $code -eq 0 ] && [ "$(runs_with sbx-selftest-inner)" -eq 1 ] || fail "(e1) SBX_SELFTEST=1 sbx-selftest-inner: exit $code, runs: $(cat "$base/runs")"

# (e3) the self-test the gate starts does not inherit sbx-review's context mount
reset; mkdir -p "$base/ctx"; echo notes > "$base/ctx/context.md"
run_sbx env SBX_FORCE_RO=1 SBX_CONTEXT_DIR="$base/ctx" "$root/bin/sbx-run" "$src" sbx-review-inner
[ "$(runs_with sbx-selftest-inner)" -eq 1 ] || fail "(e3) selftest not run: $(cat "$base/runs")"
grep sbx-selftest-inner "$base/runs" | grep -q target=/context && fail "(e3) selftest run got the /context mount: $(grep sbx-selftest-inner "$base/runs")"
tail -n 1 "$base/runs" | grep -q 'target=/context,readonly.* sbx-review-inner$' || fail "(e3) session lost its /context mount: $(tail -n 1 "$base/runs")"

# (e2) claude args always go through sbx-claude
reset; echo "PASS flags: x" > "$state/selftest-$DIGEST.ok"
run_sbx "$root/bin/sbx-run" "$src" claude -p x
tail -n 1 "$base/runs" | grep -q ' claude-sandbox sbx-claude -p x$' || fail "(e2) claude not rewritten: $(tail -n 1 "$base/runs")"
run_sbx "$root/bin/sbx-run" "$src" -p x
tail -n 1 "$base/runs" | grep -q ' claude-sandbox sbx-claude -p x$' || fail "(e2) sbx-claude not prepended: $(tail -n 1 "$base/runs")"
run_sbx "$root/bin/sbx-run" "$src" --resume
tail -n 1 "$base/runs" | grep -q ' claude-sandbox sbx-claude --resume$' || fail "(e2) --resume: $(tail -n 1 "$base/runs")"

# (f) sbx-selftest: an isolation failure (inner exit 10) replaces an old .ok with .fail,
# sanitised; the gate then prints it, the rerun hint and the required sentence
reset; echo "PASS flags: x" > "$state/selftest-$DIGEST.ok"
inner 10 'PASS version: v\nFAIL flags: fixture: \033[31mred\n'
run_sbx "$root/bin/sbx-selftest"
[ $code -ne 0 ] || fail "(f) sbx-selftest exited 0 on a failing inner run"
[ ! -e "$state/selftest-$DIGEST.ok" ] || fail "(f) stale .ok stamp kept"
grep -q '^FAIL flags: fixture: \[31mred$' "$state/selftest-$DIGEST.fail" 2>/dev/null || fail "(f) .fail stamp missing or unsanitised: $(od -c "$state/selftest-$DIGEST.fail" 2>&1 | head -5)"
if od -c "$base/out" | grep -q '033'; then fail "(f) ESC reached the terminal"; fi
run_sbx "$root/bin/sbx-run" "$src"
[ $code -eq 3 ] || fail "(f) gate exit $code, want 3"
grep -qx 'sandbox: rerun the test: sbx-selftest' "$base/err" || fail "(f) no rerun hint: $(cat "$base/err")"
grep -qx 'sandbox: isolation self-test failed for this image; rebuild, or set SBX_ALLOW_UNISOLATED=1 to run anyway' "$base/err" || fail "(f) required sentence missing"

# (g) infrastructure failure (any other exit, e.g. a claude call failed): no stamp, old .ok
# removed, non-zero; the gate retries next time and exits 3 meanwhile
reset; echo "PASS flags: x" > "$state/selftest-$DIGEST.ok"
inner 2 'PASS version: v\nFAIL flags: fixture: claude call failed (exit 1)\n'
run_sbx "$root/bin/sbx-selftest"
[ $code -ne 0 ] || fail "(g) sbx-selftest exited 0 on an inconclusive run"
[ -z "$(ls "$state" | grep "^selftest-$DIGEST\.")" ] || fail "(g) stamp written: $(ls "$state")"
grep -q 'FAIL flags: fixture: claude call failed' "$base/out" || fail "(g) FAIL line not printed"
: > "$base/runs"
run_sbx "$root/bin/sbx-run" "$src"
[ $code -eq 3 ] || fail "(g) gate exit $code, want 3"
[ "$(runs_with sbx-selftest-inner)" -eq 1 ] || fail "(g) gate did not retry the selftest"
grep -qx 'sandbox: rerun the test: sbx-selftest' "$base/err" || fail "(g) no rerun hint"
rm -f "$base/inner-rc"; : > "$base/runs"
run_sbx "$root/bin/sbx-run" "$src"
[ $code -eq 0 ] && [ -f "$state/selftest-$DIGEST.ok" ] || fail "(g) retry after recovery: exit $code, stamps: $(ls "$state")"

# (h) a multibyte character at the 300-byte cut leaves valid UTF-8 without C1 controls
# (U+0080-U+009F, e.g. CSI 0x9B), whether cut counts bytes (C, splits it) or characters
c1_free() { # file -> 0 when valid UTF-8 with no C1 code point
  iconv -f UTF-8 -t UTF-8 "$1" > /dev/null 2>&1 && perl -CSD -ne 'exit 1 if /[\x{80}-\x{9F}]/' "$1"
}
long="FAIL flags: $(printf 'a%.0s' $(seq 286))"   # 298 bytes, then U+26C0 = e2 9b 80
for loc in C en_US.UTF-8; do
  reset; inner 10 "$long\xe2\x9b\x80tail\n"
  run_sbx env LC_ALL=$loc LANG=$loc "$root/bin/sbx-selftest"
  c1_free "$base/out" || fail "(h) $loc: printed output not clean: $(od -An -tx1 "$base/out" | tail -2)"
  c1_free "$state/selftest-$DIGEST.fail" || fail "(h) $loc: stored stamp not clean"
  grep -q '^FAIL flags: aaa' "$state/selftest-$DIGEST.fail" || fail "(h) $loc: line lost"
done

exit $rc
