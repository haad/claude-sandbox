# Project context: lablabs/cloudflare-exporter

Trusted notes for `sbx-review --context`. The review skill reads this before anything
in the repository.

## What the project is

A Go Prometheus exporter that polls the Cloudflare GraphQL Analytics API and REST API,
and exposes metrics over HTTP. It ships as a container image (ko, attested) and a Helm
chart, and runs in customer Kubernetes clusters with a Cloudflare credential
(`CF_API_TOKEN`, or the legacy `CF_API_KEY` plus `CF_API_EMAIL`). The maintainers merge
PRs from outside contributors on forks. The base branch is `master`.

## What an attacker wants here, roughly in order of impact

1. The Cloudflare credential. It can be account-scoped and may allow writes.
2. Code execution in the clusters that run the image, or in the release pipeline that
   builds and signs it.
3. Taking down the exporter or its Prometheus (memory, cardinality, goroutine leaks).
4. Leaking analytics data or internal endpoints.

## Project-specific checks

- Credential handling: where `CF_*` values flow. Logged at any level, including debug,
  error wrapping and panics? Exposed in `/metrics` labels, pprof or health output? Sent
  to any host other than `api.cloudflare.com`?
- HTTP surface: listen address default, metrics path, pprof (`enable_pprof`): default,
  bind address, auth. Health endpoints.
- Outbound requests: can the Cloudflare base URL be overridden (SSRF or credential
  forwarding)?
- Resource exhaustion: label values taken from API data (paths, user agents, ASNs,
  countries, rule names) with no bound; series never deleted between scrapes;
  unbounded goroutines, maps or slices per zone.
- Concurrency: data races on shared metric vectors or maps.
- Supply chain: `go.mod`/`go.sum` (replace directives, abandoned modules), ko and
  attestation config, GitHub Actions.
- Helm chart: how the token is passed (Secret vs plain value), ServiceMonitor and
  Service exposure, service account token automount, image tag defaults.
- For a PR, a new metric whose labels come from attacker-influenced API data, retries
  without backoff that hammer the Cloudflare API, or a shutdown path that logs the token.

There is no Go toolchain in the sandbox. Where a known Go CVE would need the exact
module version range, write "check with govulncheck" in `notes` instead of an id.
