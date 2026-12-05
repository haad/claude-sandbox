# Shared by the bin/ scripts (sbx-run, sbx-clone, sbx-review, sbx-report, sbx-selftest).
# Host-side handling of directories a sandbox wrote to.
# Rule: the host stores bytes, it never interprets them. Nothing here follows symlinks.

IMAGE=claude-sandbox
SBX_ROOT="${SBX_ROOT:-$HOME/sandbox}"           # untrusted zone on the host
SBX_SRC_ROOT="${SBX_SRC_ROOT:-$SBX_ROOT/src}"   # sbx-clone targets
SBX_OUT_ROOT="${SBX_OUT_ROOT:-$SBX_ROOT/out}"   # per-run output dirs
SBX_RW_EGRESS="api.anthropic.com registry.npmjs.org pypi.org files.pythonhosted.org github.com proxy.golang.org sum.golang.org"
QUARANTINE='0081;00000000;claude-sandbox;'

sbx_require_runtime() {
  container system status >/dev/null 2>&1 || { echo "sandbox: 'container system start' first" >&2; exit 1; }
  container image inspect "$IMAGE" >/dev/null 2>&1 || { echo "sandbox: image '$IMAGE' missing, run sbx-build" >&2; exit 1; }
}

# -it only when attached to a terminal; container returns ENOTSUP otherwise
# evaluated at source time: inside $(...) stdout is a pipe, so a function test is always false
SBX_TTY=; [ -t 0 ] && [ -t 1 ] && SBX_TTY=-it

# Clone mode lives in <clone-parent>/.sbx-mode, next to repo/ and pr-meta/. ro mounts
# the parent read-only at /work, rw mounts only repo/ and pr-meta/, so the agent cannot
# change its own mode.
#   ro  analysis: read-only mount, /out, defang      (default, also for missing/garbage/symlink marker)
#   rw  development: writable repo/, registry egress, git restore + audit
sbx_mode() {
  local f="$1/.sbx-mode" m=""
  [ -f "$f" ] && [ ! -L "$f" ] && m=$(tr -d '[:space:]' < "$f" | tr 'A-Z' 'a-z')
  case "$m" in rw) echo rw;; *) echo ro;; esac
}
sbx_write_mode() { rm -f "$1/.sbx-mode"; printf '%s\n' "$2" > "$1/.sbx-mode"; }

# rw runs: what the agent may have planted for the host. Paths relative to repo/.
SBX_WATCHED=".claude .mcp.json .envrc .vscode .github/workflows .pre-commit-config.yaml .husky lefthook.yml .lefthook.yml"

_sbx_exec_list() { (cd "$1" && find . -type f -perm +111 -not -path './.git/*' -not -path '*/_dot_git/*' -print0 | tr '\0' '\n' | sed 's|^\./||' | sort); }
_sbx_watched_sum() { # repo-dir watched-path -> checksum listing (files hashed, symlinks listed with target)
  [ -e "$1/$2" ] || [ -L "$1/$2" ] || return 0
  ( cd "$1" && {
      find "$2" -type f -print0 | xargs -0 shasum 2>/dev/null
      find "$2" -type l -print0 | while IFS= read -r -d '' l; do printf 'link %s -> %s\n' "$l" "$(readlink "$l")"; done
    } | sort )
}
sbx_rw_baseline() { # repo-dir snap-dir
  _sbx_exec_list "$1" > "$2/exec.before"
  local w; for w in $SBX_WATCHED; do
    _sbx_watched_sum "$1" "$w" > "$2/watched.$(echo "$w" | tr '/' '_').before"
  done
}
# Remove symlinks that resolve outside the clone, or dangle. NUL-separated: a
# newline in a filename must not turn into a second, attacker-chosen path.
_sbx_rm_escaping_links() { # repo-realpath -> prints removed names (relative)
  local repo=$1 l target
  find "$repo" -type l -print0 | while IFS= read -r -d '' l; do
    [ -L "$l" ] || continue
    target=$(readlink -f "$l" 2>/dev/null) || target=""
    case "$target" in "$repo"/*|"$repo") ;; *)
      rm -f -- "$l"; printf '%s\n' "${l#"$repo"/}";;
    esac
  done
}
sbx_rw_audit() { # repo-dir snap-dir
  [ -d "$1" ] || return 0
  local repo found=0 l w key
  repo=$(cd "$1" && pwd -P)
  find "$repo" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null
  while IFS= read -r l; do
    [ -n "$l" ] && { echo "audit: removed escaping symlink $l" >&2; found=1; }
  done < <(_sbx_rm_escaping_links "$repo")
  while IFS= read -r l; do
    [ -n "$l" ] && { echo "audit: new executable $l" >&2; found=1; }
  done < <(_sbx_exec_list "$repo" | comm -13 "$2/exec.before" -)
  for w in $SBX_WATCHED; do
    key="$2/watched.$(echo "$w" | tr '/' '_').before"
    if ! cmp -s "$key" <(_sbx_watched_sum "$repo" "$w"); then
      echo "audit: changed $w" >&2; found=1
    fi
  done
  [ $found -eq 0 ] && echo "audit: clean" >&2
  return 0
}

# rw runs: .git/config and .git/hooks are host-executed state. A rewritten
# core.sshCommand or a planted hook runs the next time you touch the repo with
# git on the host, so they are snapshotted before the run and restored after.
# Everything here refuses to follow symlinks and replaces rather than overwrites.
_sbx_hookspath() { # snap-dir -> in-tree core.hooksPath (relative) or empty
  local hp; hp=$(git config -f "$1/config" core.hooksPath 2>/dev/null) || return 0
  case "$hp" in ""|/*|*..*) return 0;; esac
  printf '%s' "$hp"
}
sbx_git_snapshot() { # repo-dir snap-dir
  [ -d "$1/.git" ] && [ ! -L "$1/.git" ] || { echo "sandbox: UNSAFE: $1/.git is not a real directory, refusing" >&2; return 2; }
  [ -f "$1/.git/config" ] && [ ! -L "$1/.git/config" ] || { echo "sandbox: UNSAFE: $1/.git/config is not a regular file, refusing" >&2; return 2; }
  cp "$1/.git/config" "$2/config"
  mkdir -p "$2/hooks"
  [ -d "$1/.git/hooks" ] && [ ! -L "$1/.git/hooks" ] && cp -R "$1/.git/hooks/." "$2/hooks/"
  local hp; hp=$(_sbx_hookspath "$2")
  if [ -n "$hp" ] && [ -d "$1/$hp" ] && [ ! -L "$1/$hp" ]; then
    mkdir -p "$2/hookspath"; cp -R "$1/$hp/." "$2/hookspath/"
  fi
  (cd "$1" && find . -mindepth 2 -name .git -print0 | tr '\0' '\n' | sort) > "$2/nested.before"
}
sbx_git_restore() { # repo-dir snap-dir   -> 0 ok, 2 repo quarantined
  local repo=$1 snap=$2 hp
  [ -f "$snap/config" ] || return 0
  if [ ! -d "$repo/.git" ] || [ -L "$repo/.git" ]; then
    local q="$repo.UNSAFE-$(date +%Y%m%d-%H%M%S)"
    mv "$repo" "$q"
    echo "sandbox: UNSAFE: .git was replaced (gitfile or symlink). Repo quarantined at $q. Do not run git in it." >&2
    return 2
  fi
  find "$repo/.git" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null
  # config: must be a regular file identical to the snapshot
  if [ -L "$repo/.git/config" ] || [ ! -f "$repo/.git/config" ] || ! cmp -s "$repo/.git/config" "$snap/config"; then
    rm -rf "$repo/.git/config"; cp "$snap/config" "$repo/.git/config"
    echo "sandbox: restored .git/config (the run changed it)" >&2
  fi
  # hooks: must be a real directory identical to the snapshot
  if [ -L "$repo/.git/hooks" ] || [ ! -d "$repo/.git/hooks" ] || ! diff -rq --no-dereference "$repo/.git/hooks" "$snap/hooks" >/dev/null 2>&1; then
    local added=""
    [ -d "$repo/.git/hooks" ] && [ ! -L "$repo/.git/hooks" ] && \
      added=$( (cd "$repo/.git/hooks" && find . \( -type f -o -type l \) | sed 's|^\./||' | sort) | comm -23 - <(cd "$snap/hooks" && find . \( -type f -o -type l \) | sed 's|^\./||' | sort) | tr '\n' ' ')
    rm -rf "$repo/.git/hooks"; mkdir "$repo/.git/hooks"; cp -R "$snap/hooks/." "$repo/.git/hooks/"
    echo "sandbox: restored .git/hooks (removed: ${added:-none, contents changed})" >&2
  fi
  # in-tree core.hooksPath directory (husky, this repo's own hooks/)
  hp=$(_sbx_hookspath "$snap")
  if [ -n "$hp" ] && [ -d "$snap/hookspath" ]; then
    if [ -L "$repo/$hp" ] || [ ! -d "$repo/$hp" ] || ! diff -rq --no-dereference "$repo/$hp" "$snap/hookspath" >/dev/null 2>&1; then
      rm -rf "$repo/$hp"; mkdir -p "$repo/$hp"; cp -R "$snap/hookspath/." "$repo/$hp/"
      echo "sandbox: restored $hp (core.hooksPath, the run changed it)" >&2
    fi
  fi
  # alternate config/hook locations git would honour instead of the restored ones
  local f; for f in commondir config.worktree; do
    [ -e "$repo/.git/$f" ] || [ -L "$repo/.git/$f" ] && { rm -rf "$repo/.git/$f"; echo "sandbox: removed .git/$f" >&2; }
  done
  for f in worktrees modules; do
    [ -e "$repo/.git/$f" ] && { rm -rf "$repo/.git/$f"; echo "sandbox: removed .git/$f" >&2; }
  done
  # nested repositories: git status, prompts and editors recurse into them
  (cd "$repo" && find . -mindepth 2 -name .git -print0) | while IFS= read -r -d '' l; do
    mv "$repo/$l" "$repo/$(dirname "$l")/_dot_git"
    echo "sandbox: nested repo ${l#./} neutralised (renamed to _dot_git)" >&2
  done
  return 0
}

# Make a sandbox-written tree inert for host tools:
#   - remove symlinks and anything that is not a regular file or directory
#   - strip exec bits, add Gatekeeper quarantine, make read-only
#   - with "defang": rename dot entries (.claude, .git, .envrc, .vscode ...) to _dot_<name>
#     so nothing auto-loads them. Not for cloned repos, where .git must stay.
sbx_harden_dir() {
  local dir=$1 mode=${2:-}
  [ -d "$dir" ] || return 0
  local n_links
  n_links=$(find "$dir" -mindepth 1 \( -type l -o \( ! -type f ! -type d \) \) -print -delete | wc -l | tr -d ' ')
  [ "$n_links" -gt 0 ] && echo "sandbox: removed $n_links symlink/special entries from $dir" >&2
  if [ "$mode" = defang ]; then
    find "$dir" -mindepth 1 -depth -name '.*' -print0 | while IFS= read -r -d '' p; do
      mv "$p" "$(dirname "$p")/_dot_$(basename "$p" | cut -c2-)"
    done
  fi
  chmod -R u+w "$dir"                      # xattr needs write permission (git packs are 0444)
  find "$dir" -type f -exec chmod a-x {} +
  find "$dir" -type f -exec xattr -w com.apple.quarantine "$QUARANTINE" {} + || echo "sandbox: warning, quarantine xattr failed on some files" >&2
  chmod -R a-w "$dir"
}

# stdin -> stdout, safe to print on a terminal. Text from a sandbox may carry escape
# sequences: invalid UTF-8 and non-Unicode code points (iconv -c on macOS lets those through) are dropped, then C0 (except \n \t), DEL, C1 and bidi controls.
# iconv -c can exit non-zero after dropping bytes; that is not a failure. perl's is.
sbx_sanitize() {
  { iconv -c -f UTF-8 -t UTF-8 || true; } |
    perl -CSD -pe 's/[^\x{0}-\x{D7FF}\x{E000}-\x{10FFFF}]//g; s/[\x{00}-\x{08}\x{0B}-\x{1F}\x{7F}-\x{9F}\x{202A}-\x{202E}\x{2066}-\x{2069}]//g'
}

# --- isolation self-test gate ------------------------------------------------------
# Stamps live in $HOME/.claude-sandbox/state/selftest-<digest>.{ok,fail}, one per image.
SBX_STATE_DIR="$HOME/.claude-sandbox/state"

# The digest of the image `container run $IMAGE` uses: the DIGEST column of the single
# "$IMAGE latest" row of `container image ls`. More or fewer rows is an error, not a guess.
sbx_image_digest() {
  local d n
  d=$(container image ls 2>/dev/null | awk -v img="$IMAGE" '$1 == img && $2 == "latest" {print $3}')
  n=$(printf '%s' "$d" | grep -c . || true)
  [ "$n" -eq 1 ] || { echo "sandbox: want exactly one '$IMAGE latest' row in 'container image ls', found $n" >&2; return 1; }
  case "$d" in ""|*[!0-9a-f]*) echo "sandbox: unexpected image digest '$d'" >&2; return 1;; esac
  printf '%s\n' "$d"
}

# sbx_selftest_gate <command args...>: called by sbx-run before any container run.
# Not for plain `bash` (sbx-shell, no further args), the self-test itself (SBX_SELFTEST=1
# with exactly `sbx-selftest-inner`), or SBX_ALLOW_UNISOLATED=1. No stamp (never tested,
# or the last test was inconclusive): run the test now, without sbx-review's context.
sbx_selftest_gate() {
  [ "${SBX_SELFTEST:-}" = 1 ] && [ $# -eq 1 ] && [ "$1" = sbx-selftest-inner ] && return 0
  [ $# -eq 1 ] && [ "$1" = bash ] && return 0
  if [ "${SBX_ALLOW_UNISOLATED:-}" = 1 ]; then
    echo "sandbox: WARNING: SBX_ALLOW_UNISOLATED=1, running without a passing isolation self-test" >&2
    return 0
  fi
  local d s
  d=$(sbx_image_digest) || exit 3
  s="$SBX_STATE_DIR/selftest-$d"
  [ -f "$s.ok" ] && return 0
  if [ ! -f "$s.fail" ]; then
    echo "sandbox: image $d has no isolation self-test yet, running it" >&2
    env -u SBX_CONTEXT_DIR -u SBX_FORCE_RO "$(dirname "${BASH_SOURCE[0]}")/../bin/sbx-selftest" >&2 || true
    [ -f "$s.ok" ] && return 0
  fi
  [ ! -f "$s.fail" ] || grep '^FAIL ' "$s.fail" >&2 || true
  echo "sandbox: rerun the test: sbx-selftest" >&2
  echo "sandbox: isolation self-test failed for this image; rebuild, or set SBX_ALLOW_UNISOLATED=1 to run anyway" >&2
  exit 3
}
