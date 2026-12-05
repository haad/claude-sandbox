# syntax=docker/dockerfile:1
FROM node:22-bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      git ca-certificates curl ripgrep iptables gosu jq \
    && rm -rf /var/lib/apt/lists/* \
    && update-alternatives --set iptables /usr/sbin/iptables-legacy

ARG CLAUDE_CODE_VERSION=2.1.321
RUN npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} \
    && mkdir -p /opt/sbx && echo $CLAUDE_CODE_VERSION > /opt/sbx/claude-code.version

# /work is a host bind mount owned by a foreign uid; inside the sandbox that is fine
RUN git config --system safe.directory '*' && git config --system core.fileMode false \
    && git config --system user.name claude-sandbox && git config --system user.email claude-sandbox@localhost

COPY <<'EOF' /usr/local/bin/init-firewall.sh
#!/bin/bash
# Egress allowlist. Runs as root, then execs the real command as 'node', except the review
# runner: sbx-review-inner stays root (without CAP_NET_ADMIN) and runs every scanner and model
# pass as node itself.
set -euo pipefail

ALLOWED_HOSTS="${ALLOWED_HOSTS:-api.anthropic.com}"

# GitHub's DNS rotates a single A record per query, so IP pinning fails. Use the
# published web/api/git CIDRs instead. Fetched BEFORE lockdown, on the trusted path.
github_cidrs=""
case " $ALLOWED_HOSTS " in *github.com*|*githubusercontent.com*)
  github_cidrs=$(curl -fsS --max-time 10 https://api.github.com/meta \
    | node -e 'const m=JSON.parse(require("fs").readFileSync(0,"utf8"));
               console.log([...m.web,...m.api,...m.git].filter(c=>!c.includes(":")).join("\n"))') \
    || { echo "firewall: cannot fetch GitHub IP ranges" >&2; exit 1; }
  echo "firewall: $(echo "$github_cidrs" | wc -l) GitHub CIDRs" >&2;;
esac

iptables -F; iptables -X
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP

iptables -A INPUT  -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT
iptables -A INPUT  -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

# DNS: only to the configured resolvers
for ns in $(awk '/^nameserver/{print $2}' /etc/resolv.conf); do
  iptables -A OUTPUT -p udp -d "$ns" --dport 53 -j ACCEPT
  iptables -A OUTPUT -p tcp -d "$ns" --dport 53 -j ACCEPT
done

# HTTPS: only to the allowlisted hosts. GitHub hosts use the prefetched CIDRs,
# anything else is resolved several times and the answers unioned.
for host in $ALLOWED_HOSTS; do
  case "$host" in
    github.com|api.github.com|codeload.github.com|*.githubusercontent.com)
      if [ -n "$github_cidrs" ]; then
        for cidr in $github_cidrs; do
          iptables -A OUTPUT -p tcp -d "$cidr" --dport 443 -j ACCEPT
        done
        github_cidrs=""   # add once
      fi;;
    *)
      ips=$(for _ in 1 2 3 4 5; do getent ahostsv4 "$host" | awk '{print $1}'; done | sort -u)
      [ -n "$ips" ] || { echo "firewall: cannot resolve $host" >&2; exit 1; }
      for ip in $ips; do
        iptables -A OUTPUT -p tcp -d "$ip" --dport 443 -j ACCEPT
      done;;
  esac
done

iptables -A OUTPUT -j REJECT --reject-with icmp-admin-prohibited

# self-test: a host outside the allowlist must be blocked, the first allowed host reachable
canary=example.com
case " $ALLOWED_HOSTS " in *" $canary "*) canary=cloudflare.com;; esac
if curl -s --max-time 5 "https://$canary" >/dev/null 2>&1; then
  echo "firewall: FAILED, $canary reachable" >&2; exit 1
fi
first=${ALLOWED_HOSTS%% *}
if ! curl -s --max-time 10 -o /dev/null "https://$first/"; then
  echo "firewall: FAILED, $first unreachable" >&2; exit 1
fi
echo "firewall: ok (egress limited to: $ALLOWED_HOSTS)" >&2

if [ "${1:-}" = sbx-review-inner ]; then shift; exec /opt/sbx/bin/sbx-review-inner "$@"; fi

# writable home for claude state when rootfs is read-only
mkdir -p /home/node/.claude && chown -R node:node /home/node

exec gosu node "$@"
EOF

COPY <<'EOF' /usr/local/bin/sbx-clone-inner
#!/bin/bash
# Runs INSIDE the sandbox. Clones a GitHub repo into /out with every PR head
# and the PR metadata. No host git ever touches the remote.
#   sbx-clone-inner owner/repo
set -euo pipefail
slug="${1:?owner/repo}"
export GIT_LFS_SKIP_SMUDGE=1 GIT_TERMINAL_PROMPT=0

echo "clone: https://github.com/$slug.git -> /out" >&2
git clone --no-recurse-submodules "https://github.com/$slug.git" /out/repo
cd /out/repo
git fetch origin '+refs/pull/*/head:refs/remotes/origin/pr/*' 2>&1 | tail -1 >&2
echo "clone: $(git branch -r | grep -c 'origin/pr/') PR heads as origin/pr/N" >&2

# PR metadata via REST, unauthenticated unless GITHUB_TOKEN is set (60 req/h without)
meta=/out/pr-meta; mkdir -p "$meta"
auth=(); [ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
fetch_pages() { # name url-without-page   (max 30 pages = 3000 items)
  local name=$1 url=$2 page=1 body
  while [ $page -le 30 ]; do
    body=$(curl -fsS --max-time 30 "${auth[@]}" -H 'Accept: application/vnd.github+json' \
            "$url&per_page=100&page=$page" 2>/dev/null) || { echo "clone: $name page $page failed (rate limit?)" >&2; break; }
    # GitHub returns an empty page as "[\n\n]"
    [ "$(printf '%s' "$body" | tr -d '[:space:]')" = "[]" ] && break
    printf '%s\n' "$body" > "$meta/$name.$page.json"
    page=$((page+1))
  done
  echo "clone: $name: $((page-1)) page(s)" >&2
}
fetch_pages pulls           "https://api.github.com/repos/$slug/pulls?state=all"
fetch_pages review-comments "https://api.github.com/repos/$slug/pulls/comments?"
fetch_pages issue-comments  "https://api.github.com/repos/$slug/issues/comments?"
echo "clone: done" >&2
EOF
RUN chmod 755 /usr/local/bin/init-firewall.sh /usr/local/bin/sbx-clone-inner

# Scanners for sbx-prepare: pinned release binaries, checksums from the release's own sums file
ARG TARGETARCH
ARG GITLEAKS_VERSION=8.30.1
ARG GITLEAKS_SHA256_ARM64=e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080
ARG GITLEAKS_SHA256_AMD64=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb
ARG OSV_SCANNER_VERSION=2.7.1
ARG OSV_SCANNER_SHA256_ARM64=983d22fbad9724514e3fcc6acc83b5fa64c5ffa6b0d9f510028f22c1b223ff81
ARG OSV_SCANNER_SHA256_AMD64=fb7dab19a8bd9bbe5c3189f09d4b7ee1820c9553a23bac202648a56efd2f6ee8
RUN set -eu; arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
    case "$arch" in \
      arm64) gl=arm64; gl_sha=$GITLEAKS_SHA256_ARM64; osv=arm64; osv_sha=$OSV_SCANNER_SHA256_ARM64;; \
      amd64) gl=x64;   gl_sha=$GITLEAKS_SHA256_AMD64; osv=amd64; osv_sha=$OSV_SCANNER_SHA256_AMD64;; \
      *) echo "unsupported arch $arch" >&2; exit 1;; \
    esac; \
    cd /tmp; \
    curl -fsSLo gitleaks.tar.gz "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_${gl}.tar.gz"; \
    echo "$gl_sha  gitleaks.tar.gz" | sha256sum -c; \
    tar -xzf gitleaks.tar.gz gitleaks; install -m 755 gitleaks /usr/local/bin/gitleaks; \
    curl -fsSLo osv-scanner "https://github.com/google/osv-scanner/releases/download/v${OSV_SCANNER_VERSION}/osv-scanner_linux_${osv}"; \
    echo "$osv_sha  osv-scanner" | sha256sum -c; \
    install -m 755 osv-scanner /usr/local/bin/osv-scanner; \
    rm -f gitleaks.tar.gz gitleaks osv-scanner; \
    gitleaks version; osv-scanner --version

# osv-scanner offline database, seeded by scanning one dummy lockfile per ecosystem.
# Its age is reported in the osv-scanner tool note (file mtimes); rebuild to refresh.
# OSV_DB_STAMP (sbx-build passes the date) busts this layer's cache once a day.
ENV OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY=/opt/sbx/osv-db
ARG OSV_DB_STAMP=unset
RUN set -eu; echo "osv db stamp: $OSV_DB_STAMP"; d=$(mktemp -d); cd "$d"; \
    printf 'module seed\n\ngo 1.21\n\nrequire golang.org/x/text v0.3.0\n' > go.mod; \
    echo '{"name":"seed","version":"1.0.0","lockfileVersion":3,"requires":true,"packages":{"":{"name":"seed","version":"1.0.0"},"node_modules/lodash":{"version":"4.17.20"}}}' > package-lock.json; \
    echo 'django==2.2.0' > requirements.txt; \
    printf 'version = 3\n\n[[package]]\nname = "smallvec"\nversion = "1.6.0"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n' > Cargo.lock; \
    printf 'GEM\n  remote: https://rubygems.org/\n  specs:\n    rack (2.0.0)\n\nPLATFORMS\n  ruby\n\nDEPENDENCIES\n  rack\n\nBUNDLED WITH\n   2.4.0\n' > Gemfile.lock; \
    echo '<project><modelVersion>4.0.0</modelVersion><groupId>seed</groupId><artifactId>seed</artifactId><version>1</version><dependencies><dependency><groupId>org.apache.logging.log4j</groupId><artifactId>log4j-core</artifactId><version>2.14.0</version></dependency></dependencies></project>' > pom.xml; \
    echo '{"packages":[{"name":"guzzlehttp/guzzle","version":"7.0.0"}],"packages-dev":[]}' > composer.lock; \
    rc=0; osv-scanner scan source --offline-vulnerabilities --download-offline-databases -r --format json . > /dev/null || rc=$?; \
    [ $rc -eq 1 ] || { echo "osv seed scan exited $rc, expected 1 (vulnerabilities found)" >&2; exit 1; }; \
    for e in Go npm PyPI crates.io RubyGems Maven Packagist; do \
      test -s "$OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY/osv-scalibr/$e/all.zip" || { echo "osv db: $e missing" >&2; exit 1; }; \
    done; \
    cd /; rm -rf "$d"; chmod -R a+rX "$OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY"; du -sh "$OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY"

COPY image/ /opt/sbx/
RUN npm install --prefix /opt/sbx ajv@8.17.1 \
    && chmod 755 /opt/sbx/bin/* \
    && install -D -m 644 -o root /opt/sbx/etc/managed-settings.json /etc/claude-code/managed-settings.json

ENV PATH=/opt/sbx/bin:$PATH
ENV CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
WORKDIR /work

# root only to install the firewall; the script drops to 'node' (uid 1000) before exec,
# except for sbx-review-inner, which drops capabilities and runs its untrusted work as node
ENTRYPOINT ["/usr/local/bin/init-firewall.sh"]
CMD ["sbx-claude"]
