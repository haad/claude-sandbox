#!/bin/bash
# sbx-review's host side: argument checks and the --context guard run before any VM, the
# context reaches sbx-run as a read-only /context mount, the review is always ro.
# A stub `container` on PATH records every call. Run with /bin/bash (3.2).
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
# sbx-run refuses sources under /private (where mktemp puts things), so work under $HOME
base=$(mktemp -d "$HOME/.sbx-review-test.XXXXXX"); trap 'chmod -R u+w "$base" 2>/dev/null; rm -rf "$base"' EXIT
rc=0
fail() { echo "  FAIL: $*" >&2; rc=1; }

DIGEST=0123456789ab
sbx="$base/sbx"; clone="$sbx/src/proj"
mkdir -p "$base/stub" "$base/home/.claude-sandbox/state" "$base/trusted" "$sbx/out" "$clone/repo/.git" "$clone/pr-meta"
echo "PASS flags: x" > "$base/home/.claude-sandbox/state/selftest-$DIGEST.ok"
# the stub records each call; for a run it also records what /context holds and exits with run-rc
cat > "$base/stub/container" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$base/calls"
case "\$1 \${2:-}" in
  "system status"|"image inspect") exit 0;;
  "image ls"|"image list")
    printf '%-46s%-18s%s\n' NAME TAG DIGEST claude-sandbox latest $DIGEST;;
  run\ *)
    for a in "\$@"; do
      case "\$a" in type=bind,source=*,target=/context,readonly)
        d=\${a#type=bind,source=}; d=\${d%,target=/context,readonly}
        cat "\$d/context.md" > "$base/ctx-seen"; echo "\$d" > "$base/ctx-dir";;
      esac
      case "\$a" in -v) ;; *:/out) mkdir -p "\${a%:/out}"; echo report > "\${a%:/out}/review.md";; esac
    done
    exit \$(cat "$base/run-rc" 2>/dev/null || echo 0);;
  *) echo "stub container: unexpected \$*" >&2; exit 99;;
esac
EOF
chmod +x "$base/stub/container"

review() { # args... -> $code, $base/out, $base/err
  rm -f "$base/calls" "$base/ctx-seen" "$base/ctx-dir"; code=0
  env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SANDBOX_ANTHROPIC_KEY=dummy \
    "$root/bin/sbx-review" "$@" > "$base/out" 2> "$base/err" < /dev/null || code=$?
}
no_calls() { [ ! -s "$base/calls" ] || fail "$1: container called: $(cat "$base/calls")"; }

# --- refusals: before any container call --------------------------------------------
echo "notes" > "$sbx/ctx.md"
review "$clone" --context "$sbx/ctx.md"
[ $code -ne 0 ] || fail "context under SBX_ROOT: exit 0"
grep -q refusing "$base/err" || fail "context under SBX_ROOT: no 'refusing': $(cat "$base/err")"
no_calls "context under SBX_ROOT"

ln -s "$sbx/ctx.md" "$base/trusted/link.md"
review "$clone" --context "$base/trusted/link.md"
[ $code -ne 0 ] || fail "symlink to SBX_ROOT: exit 0"
grep -q refusing "$base/err" || fail "symlink to SBX_ROOT: no 'refusing': $(cat "$base/err")"
no_calls "symlink to SBX_ROOT"

ln -s "$sbx" "$base/trusted/zone"   # a directory symlink in the path, resolved with pwd -P
review "$clone" --context "$base/trusted/zone/ctx.md"
[ $code -ne 0 ] && grep -q refusing "$base/err" || fail "dir symlink into SBX_ROOT: exit $code: $(cat "$base/err")"
no_calls "dir symlink into SBX_ROOT"

# link/.. : a logical cd makes it the link's parent, the kernel goes through the link into
# the zone (an rw sandbox writes under SBX_SRC_ROOT), so a planted file would be trusted
mkdir -p "$clone/repo/sub"; echo ATTACKER > "$clone/repo/ctx.md"
ln -s "$clone/repo/sub" "$base/trusted/link"
review "$clone" --context "$base/trusted/link/../ctx.md"
[ $code -ne 0 ] && grep -q refusing "$base/err" || fail "link/.. into SBX_SRC_ROOT: exit $code: $(cat "$base/err")"
no_calls "link/.. into SBX_SRC_ROOT"

ln "$sbx/ctx.md" "$base/trusted/hard.md"   # same inode as a file in the zone
review "$clone" --context "$base/trusted/hard.md"
[ $code -ne 0 ] && grep -q refusing "$base/err" || fail "hard link into SBX_ROOT: exit $code: $(cat "$base/err")"
no_calls "hard link into SBX_ROOT"

# case-insensitive APFS: the zone typed in another case is still the zone
echo notes > "$sbx/case.md"   # single link: the refusal must come from the zone check
if [ -e "$base/SBX/case.md" ]; then
  review "$clone" --context "$base/SBX/case.md"
  grep -q "under $sbx" "$base/err" || fail "zone in other case: not refused by the zone check: $(cat "$base/err")"
  [ $code -ne 0 ] && grep -q refusing "$base/err" || fail "zone in other case: exit $code: $(cat "$base/err")"
  no_calls "zone in other case"
else
  echo "  skip: case-sensitive file system"
fi

# CDPATH: a relative --context must be checked where it is read, not in a CDPATH dir
mkdir -p "$base/trusted/notes" "$clone/notes"
echo TRUSTED > "$base/trusted/notes/ctx.md"; echo ATTACKER > "$clone/notes/ctx.md"
rm -f "$base/calls" "$base/ctx-seen"; code=0
(cd "$clone" && env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SANDBOX_ANTHROPIC_KEY=dummy CDPATH="$base/trusted" \
  "$root/bin/sbx-review" "$clone" --context notes/ctx.md) > /dev/null 2> "$base/err" < /dev/null || code=$?
[ $code -ne 0 ] && grep -q refusing "$base/err" || fail "CDPATH relative context in SBX_SRC_ROOT: exit $code: $(cat "$base/err")"
no_calls "CDPATH relative context"
[ ! -e "$base/ctx-seen" ] || fail "CDPATH: context reached the VM: $(cat "$base/ctx-seen")"

mkdir -p "$base/elsewhere-out"; echo x > "$base/elsewhere-out/ctx.md"
code=0; env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SBX_OUT_ROOT="$base/elsewhere-out" \
  "$root/bin/sbx-review" "$clone" --context "$base/elsewhere-out/ctx.md" > /dev/null 2> "$base/err" < /dev/null || code=$?
[ $code -ne 0 ] && grep -q refusing "$base/err" || fail "context under SBX_OUT_ROOT: exit $code"
no_calls "context under SBX_OUT_ROOT"

review "$clone" --context "$base/trusted"
[ $code -ne 0 ] && grep -q refusing "$base/err" || fail "directory as context: exit $code"
head -c 262145 /dev/zero | tr '\0' a > "$base/trusted/big.md"
review "$clone" --context "$base/trusted/big.md"
[ $code -ne 0 ] && grep -q refusing "$base/err" || fail "context > 256 KiB: exit $code"
no_calls "directory or big context"

# --- bad arguments: exit 1 with usage, no container call -----------------------------
for args in "--bogus" "--prs" "--prs open,1" "--prs 1;2" "--prs -1" "--pass-budget 0" "--pass-budget -1" "--pass-budget 1e3" "--pass-budget abc"; do
  review "$clone" $args
  [ $code -eq 1 ] || fail "'$args': exit $code, want 1"
  grep -q 'usage: sbx-review' "$base/err" || fail "'$args': no usage line: $(cat "$base/err")"
  no_calls "'$args'"
done
review
[ $code -eq 1 ] && grep -q 'usage: sbx-review' "$base/err" || fail "no args: exit $code"

# --- a valid run: ro even for an rw clone, /context read-only, argv kept apart -------
printf 'rw\n' > "$clone/.sbx-mode"
printf '# notes\ntrusted\n' > "$base/trusted/ctx.md"
echo 2 > "$base/run-rc"
review "$clone" --context "$base/trusted/ctx.md" --prs 216,218 --pass-budget 0.5
[ $code -eq 2 ] || fail "valid run: exit $code, want sbx-run's 2: $(cat "$base/err")"
run=$(grep '^run ' "$base/calls" || true)
case "$run" in *"target=/work,readonly"*) ;; *) fail "rw clone not mounted read-only: $run";; esac
case "$run" in *"/work/repo"*) fail "rw mount used: $run";; esac
case "$run" in *" claude-sandbox sbx-review-inner --prs 216,218 --pass-budget 0.5") ;; *) fail "inner argv: $run";; esac
grep -q 'mode=ro' "$base/err" || fail "sandbox did not report mode=ro"
cmp -s "$base/ctx-seen" "$base/trusted/ctx.md" || fail "/context/context.md differs from --context"
[ -s "$base/ctx-dir" ] && [ ! -e "$(cat "$base/ctx-dir")" ] || fail "context temp dir not removed: $(cat "$base/ctx-dir" 2>/dev/null)"
grep -Eq "^sbx-report $sbx/out/proj-[0-9]{8}-[0-9]{6}-[A-Za-z0-9]{6}\$" "$base/out" || fail "no sbx-report line: $(cat "$base/out")"

# without --context: no /context mount; defaults --prs open --pass-budget 5
rm -f "$base/run-rc"
review "$clone"
[ $code -eq 0 ] || fail "default run: exit $code: $(cat "$base/err")"
grep -q 'target=/context' "$base/calls" && fail "/context mounted without --context"
grep -q ' claude-sandbox sbx-review-inner --prs open --pass-budget 5$' "$base/calls" || fail "defaults: $(grep '^run ' "$base/calls")"

# ALLOWED_HOSTS from the shell does not widen the review's egress
rm -f "$base/calls"; code=0
env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SANDBOX_ANTHROPIC_KEY=dummy ALLOWED_HOSTS="api.anthropic.com evil.example" \
  "$root/bin/sbx-review" "$clone" > /dev/null 2> "$base/err" < /dev/null || code=$?
[ $code -eq 0 ] || fail "ALLOWED_HOSTS run: exit $code: $(cat "$base/err")"
grep '^run ' "$base/calls" | grep -q evil.example && fail "ALLOWED_HOSTS reached the review: $(grep '^run ' "$base/calls")"
grep -q 'egress=api.anthropic.com  ' "$base/err" || grep -q 'egress=api.anthropic.com$' "$base/err" || fail "egress not api.anthropic.com: $(grep egress= "$base/err")"

# same-second runs of one clone get separate out dirs, never a reused one
printf '#!/bin/sh\necho 20990101-000000\n' > "$base/stub/date"; chmod +x "$base/stub/date"
rm -rf "$sbx/out"/proj-20990101-000000*
for i in 1 2; do
  env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SANDBOX_ANTHROPIC_KEY=dummy SBX_FORCE_RO=1 \
    "$root/bin/sbx-run" "$clone" bash > /dev/null 2>&1 < /dev/null || fail "same-second run $i failed"
done
n=$(ls -1d "$sbx/out"/proj-20990101-000000* 2>/dev/null | wc -l | tr -d ' ')
[ "$n" -eq 2 ] || fail "same-second runs: want 2 out dirs, got $n: $(ls "$sbx/out")"
rm -f "$base/stub/date"

# --- --force: runs despite a failed self-test; without it, exit 3 ---------------------
state="$base/home/.claude-sandbox/state"
mv "$state/selftest-$DIGEST.ok" "$state/selftest-$DIGEST.fail"
review "$clone"
[ $code -eq 3 ] || fail "failed self-test: exit $code, want 3: $(cat "$base/err")"
grep -q '^run ' "$base/calls" && fail "failed self-test: container run recorded"
review "$clone" --force
[ $code -eq 0 ] || fail "--force: exit $code: $(cat "$base/err")"
grep -q SBX_ALLOW_UNISOLATED "$base/err" || fail "--force: no unisolated warning"

# --- sbx-run regression: an rw clone without SBX_FORCE_RO still runs rw ---------------
mv "$state/selftest-$DIGEST.fail" "$state/selftest-$DIGEST.ok"
(cd "$clone/repo" && git init -q .)
rm -f "$base/calls" "$base/ctx-seen"; code=0
env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SANDBOX_ANTHROPIC_KEY=dummy \
  "$root/bin/sbx-run" "$clone" bash > /dev/null 2> "$base/err" < /dev/null || code=$?
grep -q 'mode=rw' "$base/err" || fail "sbx-run rw regression: $(cat "$base/err")"
code=0
env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SANDBOX_ANTHROPIC_KEY=dummy SBX_FORCE_RO=1 \
  "$root/bin/sbx-run" "$clone" bash > /dev/null 2> "$base/err" < /dev/null || code=$?
grep -q 'mode=ro' "$base/err" || fail "SBX_FORCE_RO=1 not honoured: $(cat "$base/err")"

# --- sbx-run: SBX_CONTEXT_DIR only in sbx-review's shape, refused before any container call
ctxrun() { # dir -> $code, $base/err
  rm -f "$base/calls"; code=0
  env PATH="$base/stub:$PATH" HOME="$base/home" SBX_ROOT="$sbx" SANDBOX_ANTHROPIC_KEY=dummy SBX_FORCE_RO=1 SBX_CONTEXT_DIR="$1" \
    "$root/bin/sbx-run" "$clone" bash > /dev/null 2> "$base/err" < /dev/null || code=$?
}
mkdir -p "$base/ctxdirs/extra" "$base/ctxdirs/good" "$base/ctxdirs/mdlink"
echo n > "$base/ctxdirs/extra/context.md"; echo secret > "$base/ctxdirs/extra/id_ed25519"
echo n > "$base/ctxdirs/good/context.md"
ln -s "$base/ctxdirs/good" "$base/ctxdirs/dirlink"
ln -s "$base/trusted/ctx.md" "$base/ctxdirs/mdlink/context.md"
for d in extra dirlink mdlink; do
  ctxrun "$base/ctxdirs/$d"
  [ $code -eq 1 ] && grep -q 'refusing SBX_CONTEXT_DIR' "$base/err" || fail "SBX_CONTEXT_DIR $d: exit $code: $(cat "$base/err")"
  no_calls "SBX_CONTEXT_DIR $d"
done
ctxrun "$base/ctxdirs/good"
[ $code -eq 0 ] && grep -q "source=$base/ctxdirs/good,target=/context,readonly" "$base/calls" || fail "SBX_CONTEXT_DIR good: exit $code: $(cat "$base/err")"

exit $rc
