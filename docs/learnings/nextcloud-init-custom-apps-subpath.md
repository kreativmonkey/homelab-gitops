# Nextcloud OCC init containers need the app container's custom app tree

## What went wrong

Calendar and Mail updates ran successfully in OCC init containers, but the
Nextcloud app container loaded older versions and reported a pending database
upgrade.

## Why it failed

OCC init containers mount the PVC's `html` subPath and use
`/var/www/html/custom_apps` beneath it. The Helm chart's app container and
CronJob used the separate PVC `custom_apps` subPath. The updater wrote new app
files into the first tree and updated the database, while the UI and CronJob
continued reading the second tree.

## The correct approach

Point the chart's app container and CronJob at the same `html/custom_apps` PVC
subPath used by OCC init containers. Apply changes through HelmRelease
post-renderers and verify rendered Deployment and CronJob mounts. Keep the
existing files in place; do not copy, delete, or downgrade app directories as
part of the mount fix.

## Prevention

Keep app, CronJob, and every OCC init container on one persistent
`custom_apps` tree. `ci/helm-render.sh` checks rendered mounts after applying
the exact post-renderer patches.
