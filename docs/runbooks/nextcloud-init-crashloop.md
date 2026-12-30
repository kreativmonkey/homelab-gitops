# Nextcloud Init:CrashLoopBackOff (occ-db-sync)

## Symptom

- `https://nc.f4mily.net` returns 502 / blackbox `EndpointDown`
- Pod `nextcloud-*` stuck in `Init:CrashLoopBackOff`
- Init container `occ-db-sync` fails; main container never starts
- CronJobs may still complete (misleading)

## Do not

- **Pod restart / rollout-restart** — with `strategy: Recreate` this causes downtime and does not fix Init-script errors
- n8n auto-remediation should block restarts when `failed_init_containers` is set (remediation-api `/v1/investigate`)

## Quick checks

```bash
kubectl get pods -n nextcloud -l app.kubernetes.io/name=nextcloud
kubectl logs -n nextcloud deploy/nextcloud -c occ-db-sync --tail=50
kubectl get helmrelease -n nextcloud nextcloud
```

## Common causes

| Cause | Fix |
|-------|-----|
| `occ-db-sync` rewrites `config.php` on every start and fails | GitOps: fast-path in `helmrelease.yaml` (skip rewrite when `occ status` OK) |
| Wrong DB password in `config.php` vs secret | Restore from secret; avoid `occ config:system:set dbpassword` without env |
| iSCSI / config read-only | Treat as filesystem incident; do not test writes or run `fsck` while mounted |
| Flux Ready but pod crash looping | `disableWait: true` on HelmRelease — check pod, not only HelmRelease status |

## One-shot recovery after Redis/Valkey outage

`occ-db-sync` has an incident-specific recovery ID in the HelmRelease. It
recovers only when `occ status --output=json` parses with PHP's
`JSON_THROW_ON_ERROR`, reports installed version `35.0.4`, maintenance enabled,
and `needsDbUpgrade: false`, and a Redis `PING` succeeds. It atomically writes a
consumed marker to the persistent `config` subPath before disabling maintenance,
then checks `occ upgrade` and the final status. On upgrade or verification
failure it restores maintenance and exits failed. When maintenance is already
disabled, the first healthy start consumes the marker before normal upgrade
handling. Pending upgrades or mismatched versions never trigger maintenance
release; ordinary starts never disable maintenance.

For a new incident, diagnose the cause first and review a new recovery ID in
Git. Do not remove the consumed marker or reuse an incident ID to clear manual
maintenance. Verify the pod, maintenance state, and a fresh offsite backup after
recovery.

## `needsDbUpgrade` after an app update

The three OCC init containers mount the PVC's `html` subPath, so their app
directory is `/var/www/html/custom_apps` inside that mount. The chart's app
container and CronJob originally mounted the separate PVC `custom_apps`
subPath. An updater could therefore install newer Calendar/Mail files under
`html/custom_apps` and update their DB versions, while the app container still
loaded older files from `custom_apps`.

The HelmRelease post-renderers now point both chart containers at
`html/custom_apps`. Do not copy or delete app directories to reconcile this
split. Inspect rendered Deployment and CronJob mounts with `just helm-render`;
after rollout, verify `occ status` and installed app versions from the running
app container. If the DB records a version newer than the visible code, keep
maintenance enabled and resolve the app code/version mismatch before retrying
`occ upgrade`.

## iSCSI filesystem is read-only

`Read-only file system` or alert `IScsiEmergencyReadOnly` means kernel protected
filesystem after an error. Record pod, node, PVC/PV, device, CSI `globalmount`,
and recent node/CSI events first. Then stop every workload using volume before
unmounting or running filesystem repair. Never run `fsck` on mounted filesystem.

Detailed device mapping and offline-repair background:
[Nextcloud iSCSI Volume: Emergency Read-Only Remount](../learnings/nextcloud-iscsi-emergency-readonly.md).

## Manual recovery (DB password in config.php)

If `config.php` has wrong `dbpassword` and `occ` cannot boot:

```bash
kubectl scale deploy/nextcloud -n nextcloud --replicas=0
# Edit config.php on PVC subPath config (python/sed) using password from homelab-postgres-nextcloud secret
kubectl scale deploy/nextcloud -n nextcloud --replicas=1
```

## Verify

```bash
curl -sS -H 'Host: nc.f4mily.net' https://nc.f4mily.net/status.php
kubectl wait -n nextcloud --for=condition=ready pod -l app.kubernetes.io/component=app --timeout=300s
```
