# Purpose

Encrypted offsite backups of irreplaceable Immich, Nextcloud, and Forgejo data to the Hetzner Storage Box. This is the primary protection for volume data — Velero keeps Kubernetes objects, CNPG keeps databases locally for fast restores.

# Ownership

- Owns: Storage Box credentials, Restic repository jobs, Nextcloud backup staging, restore verification, and namespace-scoped backup RBAC.
- Parent `infrastructure/AGENTS.md` owns cluster-wide storage and backup policy.

# Local Contracts

- Storage Box credentials and Restic password stay SOPS-encrypted in `storagebox-credentials.secret.yaml`.
- Restic is the durable backup format; rclone only exposes the SFTP target and stages Nextcloud S3 objects.
- All jobs share one Restic repository, and `forget`/`prune`/`check` take an exclusive lock. Every locking command therefore passes `--retry-lock`, so an overlapping job queues instead of failing. Do not rely on schedule spacing alone — runtimes change.
- Every job runs `restic unlock` before it locks. A pod that dies mid-run (deleted ad-hoc job, OOM kill, node reboot) leaves its lock file behind, and Restic only verifies the PID when the hostname matches — for a foreign pod name it never cleans up on its own. The result is not a single failed job but a permanent outage of all of them: `backup` still succeeds on its non-exclusive lock, while every `forget` burns through `--retry-lock` and fails. Never use `--remove-all` here; plain `unlock` removes only locks Restic itself deems stale, and a live Restic process keeps refreshing its own, so a genuinely overlapping job is never affected.
- `restic-backup.sh` checks `restic cat config` before using the shared repository. Only Restic exit code 10 (repository missing) permits `restic init`; lock, password, transport, and unknown errors retry a bounded number of times and then fail. Never infer that initialization is safe from a failed `snapshots` command or log raw probe output, which can expose repository details.
- Immich backups include `Bilder`, `Fotos`, and a fresh PostgreSQL dump.
- The `databases` job dumps every database of every CNPG cluster. Clusters and databases are discovered from pod labels and `pg_database`, never listed in the manifest — a list would rot and silently leave new apps unprotected. Barman keeps the same data locally for fast restores; this job is the copy that survives losing the NAS. The per-app jobs keep their own dump so data and database restore as a matching pair.
- Forgejo staging is a bounded `emptyDir`; keep its capacity covered by `ephemeral-storage` requests in both capture and backup containers. Size archive + database dump together, preserving node filesystem headroom.
- `storagebox-quota-check` retries transient connection failures three times, 30 seconds apart, before failing. It fails once free space on the Storage Box drops below its threshold. The quota is shared with other backups on the same box, and a full box blocks writing clients entirely — including their lock files, which makes cleanup impossible from the inside.
- Paperless backups include the document archive and its search-index data, plus a fresh dump of the `paperless` database. `consume/` and `export/` stay out: they are transit directories.
- The `appdata` job captures Audiobookshelf config and metadata, Jellyfin and Kavita config, and Tandoor media files as tarballs from their running app pods. Tandoor's exact `/opt/recipes/mediafiles` mount must exist and stay read-write across its tar; check `/proc/mounts` before and after because ext4 emergency-read-only mounts can still be read. Embedded application databases are part of those archives; PostgreSQL databases come from the `databases` job. Regression coverage: `just offsite-capture-test`.
- Volumes on RWO iSCSI cannot be mounted by a second pod. Backing them up means `kubectl exec` into the owning pod, which buys the backup ServiceAccount exec rights in that namespace — only worth it when the volume holds state that is not in a database. That is why `authentik-media` is not backed up: re-uploadable assets are not worth exec rights next to Authentik's secrets.
- Forgejo backups capture `/data` as a tarball from its running pod plus a fresh dump of the `forgejo` database. Forgejo is not quiesced: git objects are written before refs are updated, so a push during the backup leaves at most an unreferenced object. Do not add a maintenance window for it without a reason that outweighs the downtime.
- Forgejo capture requires the exact `/data` mount to report `rw` without `ro` or `emergency_ro` in the running pod before and after the tar. Missing mounts and failed probes abort capture before Restic uploads. Regression: `just offsite-capture-test`.
- Nextcloud backups include the primary S3 bucket, PostgreSQL dump, and app/config state.
- Maintenance mode covers only the consistency-critical core: the incremental object re-sync, the PostgreSQL dump, and the app-state tar. Object prefetch and the restic upload run with Nextcloud online — never widen the window back to the whole pipeline.
- The maintenance sidecar reads `occ config:system:get maintenance --default-value=false` and fails closed if OCC fails or returns an invalid value. It starts only from verified `false`, records ownership at `/staging/.maintenance-owned-${JOB_UID}` before `--on`, and releases only that Job's activation. `JOB_UID` comes from the pod's `batch.kubernetes.io/controller-uid` label; the sidecar mounts the Nextcloud staging PVC to preserve ownership across replacement Pods. Existing maintenance mode without this Job's marker stays enabled. A release that cannot be confirmed leaves `/work/maintenance-off.failed` behind and must fail the job; never swallow the error.
- A same-Job restart with owned maintenance still active marks maintenance ready and waits for `/work/capture-complete`, so capture can resume. Verified `false` follows the normal preflight and activation path. Restarts after capture handle release before app-pod preflight; release removes the PVC ownership marker only after confirming `false`. Regression coverage: `just offsite-capture-test`.
- The maintenance sidecar resolves a running Nextcloud app pod before probing `/var/www/html/config` for writability. An absent pod (for example, an init-container crash) writes `maintenance-pod.failed`; a failed write writes `maintenance-ro.failed`. Investigate pod and volume state before retrying.
- `stage-objects-prefetch` runs `rclone sync` under `timeout 1800`; the TrueNAS→Garage link (`192.168.10.94`) is shared with CNPG/Velero and an unbound sync previously stretched a failed job to 3.5h. The authoritative sync in the maintenance window is unaffected.
- The app-state tar retries (`CAPTURE_ATTEMPTS`, default 3): each attempt re-resolves a Running pod whose `nextcloud` container is running (`state.running`, not Ready: readiness returns 503 in maintenance mode by design; waits up to `CAPTURE_POD_WAIT`), writes to `nextcloud-app.tar.gz.partial`, and only a `gzip -t`-verified file is renamed to the final name. A container restart mid-tar (exec exit 143) therefore costs one retry; exhausting all attempts logs `App-State-Tar aus /var/www/html fehlgeschlagen` and writes `nextcloud-capture.failed`. Maintenance mode lives in `config.php` on the volume and survives the restart. Regression: `just offsite-capture-test`.
- `capture-complete` releases the maintenance mode and must be written on every path out of the capture step, including failures.
- RWO app-state volumes are captured through namespace-scoped `pods`/`pods/exec` RBAC into disposable on-site staging; they are never mounted in the backup namespace. Staging is disposable and remains on-site.
- Weekly verification must check repository data, restore every database dump (Immich, Nextcloud, Forgejo), tar-test Nextcloud, Forgejo, and app-state archives, and hash-check a restored user-data sample per backup tag. Reuse samples already restored by the same job and remove separately downloaded samples after hashing. Keep the bounded restore volume and ephemeral-storage requests sized for restored archives, dumps and one extra sample. A new backup job is only complete once `verify.sh` and the `validate` container cover it.
- `restic restore` runs with `--exclude-xattr 'security.*'`: the container may not set the SELinux label of the target directory and restic treats that as fatal even though the data is complete.
- Every CronJob here carries the watchdog opt-in labels (`homelab.f4mily.net/watchdog`, `max-age-hours`, `max-runtime-hours`, see `docs/runbooks/job-watchdog.md`); pull `max-age-hours` along whenever `schedule` or `activeDeadlineSeconds` changes.
- No job in this directory may run during the Velero/CNPG backup window (03:45–05:50 Berlin in summer, 02:45–04:50 in winter — Velero and CNPG are UTC-pinned, these jobs are `Europe/Berlin`-pinned). All of them read from TrueNAS `192.168.10.94`, which also hosts the Garage S3 endpoint Velero/CNPG back up to; concurrent load stretches CNPG base backups until Garage expires their multipart upload.

# Work Guidance

- Preserve Nextcloud object IDs and database together; never reconstruct `oc_filecache` from object names.
- Keep Storage Box transfers below its ten-connection limit.
- Run a full isolated application restore after initial seeding and after restore-contract changes.

# Verification

- `just lint`
- `just offsite-capture-test` (part of `just validate`)
- `just kustomize-validate`
- Server-side dry-run of decrypted output before merge.

# Child DOX Index

No child AGENTS.md.
