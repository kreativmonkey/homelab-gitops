# Purpose

Helper scripts: CI validation/audit (`ci/`), monitoring purge tools (`monitoring/`), one-off ops helpers (TrueNAS iSCSI discovery, n8n webhook test).

# Ownership

- Owns: shell scripts invoked by CI pipeline and manual ops.
- GitHub Actions runs CI, scheduled scans, and upstream-health. Forgejo is a pull mirror with Actions disabled.

# Local Contracts

- Both validation stages discover public build roots from `clusters/main/*.yaml`. Keep the inactive disaster recovery overlay in validation. The Flux bootstrap path and private sources are outside this list.

- CI validation is split into independent stage scripts: `ci/lib.sh` (shared helpers, sourced not run), `ci/kustomize-validate.sh`, `ci/helm-render.sh` (includes Nextcloud Deployment and CronJob mount checks after Flux post-rendering), and `ci/server-dry-run.sh` (needs Docker), plus `ci/offsite-capture-test.sh` (capture retries and Storage Box quota), `ci/nextcloud-maintenance-test.sh` (maintenance ownership and same-Job restart behavior), `ci/nextcloud-maintenance-recovery-test.sh` (incident-scoped maintenance recovery), `ci/renovate-audit.sh`, and the inline yamllint recipe in `justfile`. `just offsite-capture-test` runs the offsite regressions and is part of `just validate`; `just validate-full` adds server dry-run. `ci/kustomize-validate.sh` also runs `ci/homepage-kubernetes-access.sh` for cross-resource discovery/RBAC and annotated Ingress path checks. GitHub Actions runs stages as separate parallel jobs in `.github/workflows/pr-validation.yaml`.
- Server dry-run uses an isolated kubeconfig, the committed Flux CRDs and synthetic namespaces and declared ServiceAccounts inside a disposable cluster. Secrets and SOPS-encrypted documents are omitted from Kustomize admission. Missing CRDs for known operators are checked per resource. Other admission errors fail CI. Keep the Kind Kubernetes minor aligned with the Omni cluster template and use a published `kindest/node` tag.
- When `helm template` fails for a resolved HTTP HelmRepository chart, fail both the Helm render and server dry-run stages. Git/OCI chart sources and unresolved repositories remain warning-only skips.
- `ci/upstream-health.sh` + `ci/upstream-health.py` (stdlib only) + `ci/upstream-health.json` (sources/eol/frozen/ignore): weekly dead/moved/EOL-upstream check, run by `.github/workflows/upstream-health.yaml` via `just upstream-health --publish` in `nix develop .#upstream`; writes the `upstream-health` GitHub issue. Details `docs/renovate.md` § Upstream Health.
- Version pins in shell/Python scripts use `NAME_VERSION="x" # renovate: datasource=… depName=…` (spaces around `=` allowed; optional `registryUrl=…` for Helm). The custom manager in `renovate.json` covers `.sh` and `.py`. Reuse existing version owners: `eso-spike.py` reads CNPG chart version/image tag from its HelmRelease; ESO has its own Helm marker.
- Shell scripts must be POSIX/bash; Python helpers use the standard library. Scripts are idempotent where possible and safe to run standalone.
- Destructive scripts (`monitoring/purge-*`) must state scope and require explicit target.
- `eso-spike.py` (`just eso-spike`) creates and removes its own local Kind cluster and kubeconfig; tests ESO lifecycle, per-namespace source allowlists/shared DB/OIDC readers, Outline's 64-hex key format, and CNPG password rotation with synthetic credentials. Never point it at an existing cluster or import production secrets. Flux prune, Velero restore and production Cilium are separate checks.

# Work Guidance

- Keep scripts self-documenting with a header comment describing purpose + usage.

# Verification

- Run the script against a dry-run/non-prod target before wiring into CI.
- `nix develop -c just eso-spike` requires a working Docker/Podman runtime; rootless Podman: `KIND_EXPERIMENTAL_PROVIDER=podman systemd-run --user --scope -p Delegate=yes nix develop -c just eso-spike`. Opt-in integration spike, not part of `just validate`.
- `nix develop -c python3 scripts/ci/cert-manager-ttl-migration-test.py` executes the inline media ACME TTL migration Job with mocked HTTPS; covers value-preserving TTL update, no-op, unexpected TTL refusal, bounded polling, and sanitized failures. Requires dev-shell `yq`; never contacts Hetzner.

# Child DOX Index

No child AGENTS.md.
