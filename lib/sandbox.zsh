# Claude sandbox helpers. Source from ~/.zshrc:
#   export SBX_ROOT=/Volumes/Devel/sandbox      # optional, default ~/sandbox
#   source ~/.claude-sandbox/lib/sandbox.zsh

SBX_LIB="${0:A:h}"            # .../lib  (Dockerfile, lib.sh, this file)
SBX_BIN="${SBX_LIB:h}/bin"    # .../bin  (sbx-run, sbx-clone)

# sbx <clone-dir> [claude args]  run Claude Code in the sandbox; mode (ro/rw) comes from the clone
sbx() { "$SBX_BIN/sbx-run" "$@"; }

# sbx-shell <clone-dir>          same sandbox, plain bash instead of claude
sbx-shell() { "$SBX_BIN/sbx-run" "${1:?clone dir}" bash; }

# sbx-mode <clone-dir>           print ro or rw
sbx-mode() { ( . "$SBX_LIB/lib.sh"; sbx_mode "${1:?clone dir}" ); }

# sbx-build                      rebuild the image, then run the isolation self-test on it
#                                 (OSV_DB_STAMP refreshes the osv-scanner database once a day)
sbx-build() {
  container builder status >/dev/null 2>&1 || container builder start --dns 1.1.1.1 --cpus 4 --memory 4g
  container build --dns 1.1.1.1 --build-arg OSV_DB_STAMP="$(date +%Y%m%d)" -t claude-sandbox:latest "$SBX_LIB" || return
  ( . "$SBX_LIB/lib.sh"; d=$(sbx_image_digest) && echo "sbx-build: claude-sandbox:latest is $d" ) || return
  "$SBX_BIN/sbx-selftest"
}

# sbx-selftest                   rerun the isolation self-test for the current image (clears its stamp)
sbx-selftest() { "$SBX_BIN/sbx-selftest" "$@"; }

# sbx-key                        store a dedicated, spend-capped API key in Keychain
sbx-key() {
  local key
  read -rs "key?Sandbox Anthropic API key (not echoed): "; echo
  [[ -n "$key" ]] || { echo "empty, aborting" >&2; return 1; }
  security add-generic-password -a "$USER" -s claude-sandbox -w "$key" -U \
    && echo "stored in Keychain as 'claude-sandbox'"
}

# sbx-clone [--rw] <owner/repo|url> [dest]   clone + all PR heads + PR metadata, inside a VM
#                                 default ro (analysis, hardened); --rw lets the agent edit and commit
sbx-clone() { "$SBX_BIN/sbx-clone" "$@"; }

# sbx-out                        list run outputs, newest first
sbx-out() { ls -1t "${SBX_OUT_ROOT:-${SBX_ROOT:-$HOME/sandbox}/out}"; }

# sbx-review <clone-dir> [--context FILE] [--prs open|none|N,M,...] [--pass-budget USD] [--force]
#                                 headless security review, always ro: review.json + review.md in a new out dir
sbx-review() { "$SBX_BIN/sbx-review" "$@"; }

# sbx-report [out-dir]           print a run's review.md (default: newest), control characters stripped
sbx-report() { "$SBX_BIN/sbx-report" "$@"; }

# sbx-clean                      remove stopped sandbox containers (normally none, --rm)
sbx-clean() { container ls -a 2>/dev/null | awk '$2 ~ /claude-sandbox/ && $5 != "running" {print $1}' | xargs -r container rm; }

if (( $+functions[compdef] )); then compdef '_files -/' sbx sbx-shell sbx-mode sbx-review; fi
