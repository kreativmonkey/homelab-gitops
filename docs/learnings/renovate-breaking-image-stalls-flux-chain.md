# One Broken Renovate Bump Stalls the Whole Flux Chain

**Date**: 2026-12-19
**Severity**: high
**Affected**: `infrastructure/base/mcp-server`, every Kustomization downstream of `infra-base`

## What Went Wrong

Renovate bumped `quay.io/containers/kubernetes_mcp_server` v0.0.67 → v0.2.0
(#1841). Renovate automerged it after CI went green. v0.2.0 removed all CLI flags
(`Error: unknown flag: --port`), so the pod crashlooped. The Deployment hit
`ProgressDeadlineExceeded`, `infra-base` failed its health check, and every
dependent Kustomization (`infra-main`, `infra-network-policies`, `apps`, …)
stopped with `dependency 'flux-system/infra-base' is not ready`. An unrelated
merge (CNPG major upgrade) silently did not roll out.

## Why It Failed

- `renovate.json` already had a 0.x guard (no automerge for `0.y` minors),
  but its `matchCurrentVersion` regex `/^0\./` did not match `v`-prefixed
  tags (`v0.0.67`), so the bump fell through to the global minor automerge.
- CI validates schemas and server-side admission, not container startup.
- Flux health checks on `infra-base` gate everything behind it, so a
  non-critical tool blocks critical infrastructure.

## The Correct Approach

- Fix forward fast: read `kubectl logs --previous`, adapt the manifest
  (here: TOML config via ConfigMap + `--config`), verify by applying the
  rendered manifests server-side with `--field-manager=kustomize-controller`,
  then merge and `flux reconcile ks infra-base`.
- After any merge that "did not land", check `flux get ks -A` for a stalled
  upstream dependency before debugging the change itself.

## Prevention

- Guard regex is now `/^v?0\./`. Version regexes in `renovate.json` must
  allow an optional `v` prefix.
- Keep non-critical tooling out of the `infra-base` health gate where possible.
