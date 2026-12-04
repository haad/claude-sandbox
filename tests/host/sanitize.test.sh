#!/bin/bash
# sbx_sanitize and sbx-report must never emit control sequences. Run with /bin/bash (3.2).
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
. "$root/lib/lib.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
rc=0
fail() { echo "  FAIL: $*" >&2; rc=1; }

# 1. exact bytes: ESC, C1 CSI as UTF-8 and as a raw byte, RLO dropped; tab and newline kept
printf 'ok\033[31mred\n\xc2\x9bX\x9bY\xe2\x80\xaeZ\ttab\n' | sbx_sanitize > "$tmp/got"
printf 'ok[31mred\nXYZ\ttab\n' > "$tmp/want"
cmp -s "$tmp/got" "$tmp/want" || { fail "sbx_sanitize bytes"; od -c "$tmp/got" >&2; }

# 1b. over-range sequences that iconv -c on macOS passes: no 0x9b, no stderr noise
for in in 'a\xf4\x90\x80\x9b31mb\n' 'a\xf8\x88\x80\x80\x9b31mb\n'; do
  printf "$in" | sbx_sanitize > "$tmp/got" 2> "$tmp/err" || fail "sbx_sanitize exited non-zero on $in"
  printf 'a31mb\n' > "$tmp/want"
  cmp -s "$tmp/got" "$tmp/want" || { fail "over-range bytes for $in"; od -c "$tmp/got" >&2; }
  [ ! -s "$tmp/err" ] || { fail "stderr noise for $in"; cat "$tmp/err" >&2; }
done

# 2. invalid UTF-8 does not make the filter fail under pipefail
printf 'a\xffb\xc3\n' | sbx_sanitize > "$tmp/got" || fail "sbx_sanitize exited non-zero on invalid UTF-8"
printf 'ab\n' > "$tmp/want"
cmp -s "$tmp/got" "$tmp/want" || { fail "invalid UTF-8 bytes"; od -c "$tmp/got" >&2; }

# 3. sbx-report on an explicit dir: OSC title with BEL, raw C1 byte
mkdir "$tmp/run"
printf 'hello \033]0;title\007world\n\x9b31m end\n' > "$tmp/run/review.md"
"$root/bin/sbx-report" "$tmp/run" > "$tmp/got"
if od -c "$tmp/got" | grep -Eq '033|\\a|\\0'; then fail "sbx-report leaked a control byte"; od -c "$tmp/got" >&2; fi
printf 'hello ]0;titleworld\n31m end\n' > "$tmp/want"
cmp -s "$tmp/got" "$tmp/want" || { fail "sbx-report bytes"; od -c "$tmp/got" >&2; }

# 4. default: newest dir under SBX_OUT_ROOT that has a review.md; dirs without one are skipped
out="$tmp/out"; mkdir -p "$out/old" "$out/new" "$out/empty"
echo old > "$out/old/review.md"; echo new > "$out/new/review.md"
touch -t 202001010000 "$out/old"; touch -t 202101010000 "$out/new"; touch -t 202201010000 "$out/empty"
got=$(SBX_OUT_ROOT="$out" "$root/bin/sbx-report")
[ "$got" = new ] || fail "default dir: got '$got', want new"

# 5. errors: dir without review.md, empty out root
if "$root/bin/sbx-report" "$out/empty" 2>/dev/null; then fail "no review.md should fail"; fi
mkdir "$tmp/none"
if SBX_OUT_ROOT="$tmp/none" "$root/bin/sbx-report" 2>/dev/null; then fail "empty out root should fail"; fi

# 6. review.json is never read: unreadable review.json beside review.md changes nothing
echo '{"x":1}' > "$out/new/review.json"; chmod 000 "$out/new/review.json"
got=$(SBX_OUT_ROOT="$out" "$root/bin/sbx-report"); chmod 644 "$out/new/review.json"
[ "$got" = new ] || fail "review.json affected output"

exit $rc
