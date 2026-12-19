# CNPG Backup & Disaster Recovery (S3 / Barman)

PostgreSQL clusters (`homelab-postgres`, `immich-postgres`, `dawarich-postgres`) use **Barman Cloud** via `barmanObjectStore` for continuous WAL archiving and scheduled base backups to S3-compatible Garage storage through `https://s3.nas.f4mily.net`. The endpoint uses public-WebPKI validation; do not configure `endpointCA` or disable verification unless the documented trust contract changes.

## Prerequisites

1. S3 bucket `cnpg-backups` exists on the object store (create manually before first reconcile).
2. S3 credentials in `cnpg-barman-s3-credentials` (SOPS or ExternalSecret — never plaintext in Git).
3. CNPG operator and cluster healthy in normal operation (`infrastructure/overlays/main`).

## Normal operation (backup)

Flux path: `./infrastructure/overlays/main`

- WAL archived continuously (`archive_timeout` default ~5 min RPO)
- `ScheduledBackup` `homelab-postgres-daily`, `immich-postgres-daily`, and `dawarich-postgres-daily`
- Retention: `30d` on object store

- Archive per PG major: after an in-place major upgrade the `serverName` changes
  (`immich-postgres-pg18` since 2026-12-19; PG16 archive under `immich-postgres`).
  DR patches must point to the current one. See
  [`runbooks/cnpg-major-upgrade.md`](../runbooks/cnpg-major-upgrade.md).

Verify:

```bash
kubectl get cluster -n cnpg-system homelab-postgres
kubectl get scheduledbackup -n cnpg-system
kubectl get backup -n cnpg-system
```

## Disaster recovery (full cluster rebuild)

> **Full runbook** (Talos reset, Flux bootstrap, pitfalls): [README.md](README.md)

**Flux** reconciles from `https://github.com/kreativmonkey/homelab-gitops` branch `main`. Push DR commits to **GitHub** before `flux reconcile source git flux-system`.

### 1. Suspend app reconciliation (recommended)

```bash
flux suspend kustomization apps -n flux-system
```

### 2. Switch infrastructure overlay to DR

Edit [`clusters/main/infrastructure.yaml`](../../clusters/main/infrastructure.yaml) — change `infra-main` path:

```yaml
path: ./infrastructure/overlays/disaster-recovery
```

Commit/push or patch locally, then reconcile:

```bash
flux reconcile kustomization infra-main --with-source
```

The DR overlay applies recovery patches for all three clusters:

- [`patches/cluster-recovery.yaml`](../../infrastructure/overlays/disaster-recovery/patches/cluster-recovery.yaml) — `homelab-postgres`
- [`patches/cluster-recovery-immich.yaml`](../../infrastructure/overlays/disaster-recovery/patches/cluster-recovery-immich.yaml) — `immich-postgres`
- [`patches/cluster-recovery-dawarich.yaml`](../../infrastructure/overlays/disaster-recovery/patches/cluster-recovery-dawarich.yaml) — `dawarich-postgres`

Each injects `bootstrap.recovery` from its S3 prefix under `cnpg-backups/`.

When restoring clusters with the **same name** into the **same S3 prefix** as production backups, CNPG requires
`cnpg.io/skipEmptyWalArchiveCheck: enabled` on the Cluster (included in the DR patches). Without it, recovery pods fail with
`Expected empty archive`.

### 3. Wait for CNPG recovery

```bash
kubectl wait --for=condition=Ready cluster/homelab-postgres -n cnpg-system --timeout=30m
kubectl wait --for=condition=Ready cluster/immich-postgres -n cnpg-system --timeout=30m
kubectl wait --for=condition=Ready cluster/dawarich-postgres -n cnpg-system --timeout=30m
kubectl get cluster -n cnpg-system homelab-postgres immich-postgres dawarich-postgres -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,READY:.status.conditions[?(@.type==\'Ready\')].status
```

Managed roles and `Database` CRs reconcile after the cluster becomes primary.

### 4. Restore normal overlay

Revert `infra-main` path to:

```yaml
path: ./infrastructure/overlays/main
```

Reconcile infrastructure, then resume apps:

```bash
flux reconcile kustomization infra-main --with-source
flux resume kustomization apps -n flux-system
flux reconcile kustomization apps --with-source
```

### 5. Validate applications

```bash
just validate
kubectl get database -A
```

## Credentials

| Method | File |
|--------|------|
| SOPS (default) | `infrastructure/overlays/main/database-clusters/barman-s3-credentials.secret.yaml` |
| Template | `barman-s3-credentials.secret.yaml.template` |

```bash
cd infrastructure/overlays/main/database-clusters
just sops-create cnpg-barman-s3-credentials cnpg-system \
  ACCESS_KEY_ID=xxx ACCESS_SECRET_KEY=yyy
# Produces barman-s3-credentials.secret.yaml (encrypted). Use real Garage/S3 keys, not placeholders.
```

## Velero vs Barman

| Layer | Tool | Purpose |
|-------|------|---------|
| PostgreSQL logical/physical | Barman (`barmanObjectStore`) | PITR, cross-cluster restore |
| Kubernetes volumes | Velero | Namespace/PV disaster recovery |

Normal CNPG recovery uses Barman through the documented disaster-recovery overlay. A one-shot Velero `Restore` CR must be created explicitly with a concrete `backupName` (or selected schedule backup); it must not live in the continuously reconciled main overlay.
