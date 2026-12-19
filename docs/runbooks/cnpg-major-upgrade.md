# CNPG Postgres Major Upgrade (in-place)

Offline in-place major upgrade via CNPG `pg_upgrade --link`, triggered by
changing `spec.imageName` to a higher major. Done for `immich-postgres`
16.15 → 18.6 on 2026-12-19 (CNPG 1.31, ~4 min DB downtime, 1.1 GB DB).

Upstream: CNPG docs "Postgres upgrades" (`docs/src/postgres_upgrades.md`).

## Preconditions

- Source and target image share the **same OS distribution** (e.g. both
  `bookworm`). Check the `org.opencontainers.image.base.name` label.
- Every installed extension exists in the target image. For Immich: same
  `vchord` version in both images avoids an `ALTER EXTENSION` (the `immich`
  role cannot run it, see `learnings/immich-vchord-extension-update.md`).
- PG 17.0–17.5 as source: set `max_slot_wal_keep_size: "-1"` first or go to
  17.6+.
- No offsite job running (Garage multipart contention, see
  `infrastructure/base/offsite-backup/AGENTS.md`).

## Rehearsal (recommended)

1. Apply a temporary Cluster (out of GitOps) with `bootstrap.recovery` from
   the production archive, same old `imageName`, **no `backup` section** (it
   must never write into the production archive).
2. Compare row counts / extensions with production.
3. Patch `imageName` to the target major, wait for the `*-major-upgrade` Job
   and `server_version`.
4. Re-check data, run `ANALYZE`, test vector index scans; delete the Cluster.

## Production

1. On-demand `Backup` on the old major (rollback point).
2. One PR changing together:
   - `spec.imageName` → target major
   - `backup.barmanObjectStore.serverName` → `<cluster>-pg<major>`
     (pg_upgrade resets System ID and timeline to 1; sharing a serverName
     overwrites timeline files of the old archive)
   - same `serverName` in `infrastructure/overlays/disaster-recovery/patches/`
   - Renovate `allowedVersions` pin in `renovate.json` to the new major
3. Merge, reconcile Flux. CNPG stops all instances, runs the upgrade Job on
   the primary, then deletes and re-clones replica PVCs.
4. After `Cluster in healthy state`:
   - `ANALYZE` (pg_upgrade drops planner statistics)
   - `pg_stat_archiver`: failures during the downtime window are expected;
     `ContinuousArchiving` condition must be `True`
   - **New base backup immediately** — PITR across majors is impossible

## Rollback

Upgrade Job failed: revert `imageName` (and `serverName`); CNPG deletes the
failed Job and restarts on the old major — data is untouched until success.
After a successful upgrade the old data dir is gone (`--link`): rollback =
recovery from the pre-upgrade backup on the old `serverName`.
