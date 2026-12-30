#!/usr/bin/env bash
# CI stage: render every HelmRelease's chart (helm template) + kubeconform
# schema validation. No Docker required — see server-dry-run.sh for the
# admission-time (server-side) checks these renders also need.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"
source scripts/ci/lib.sh

BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

render_all_helmreleases "$BUILD_DIR" >"$BUILD_DIR/helm-renders.txt"
while IFS=' ' read -r rendered _release_name _release_ns; do
  kubeconform "${KUBECONFORM_ARGS[@]}" -summary -output text "$rendered"
done <"$BUILD_DIR/helm-renders.txt"

# The Helm chart mounts custom_apps under the volume's custom_apps subPath,
# while OCC init containers see it inside the html subPath. Apply the exact
# Flux strategic merge post-renderers in Kustomize and verify app + CronJob
# read the same html/custom_apps tree as the init containers.
NEXTCLOUD_RENDER="$BUILD_DIR/helm-nextcloud.yaml"
NEXTCLOUD_HR="apps/base/nextcloud/helmrelease.yaml"
POSTRENDER_DIR="$BUILD_DIR/nextcloud-postrender"
mkdir -p "$POSTRENDER_DIR"
cp "$NEXTCLOUD_RENDER" "$POSTRENDER_DIR/helm-render.yaml"
yq 'select(.kind == "HelmRelease" and .metadata.name == "nextcloud") |
  .spec.postRenderers[0].kustomize | .resources = ["helm-render.yaml"]' \
  "$NEXTCLOUD_HR" >"$POSTRENDER_DIR/kustomization.yaml"
kustomize build "$POSTRENDER_DIR" >"$POSTRENDER_DIR/rendered.yaml"
for check in \
  'select(.kind == "Deployment" and .metadata.name == "nextcloud") | (.spec.template.spec.containers[] | select(.name == "nextcloud") | .volumeMounts)' \
  'select(.kind == "CronJob" and .metadata.name == "nextcloud-cron") | (.spec.jobTemplate.spec.template.spec.containers[] | select(.name == "nextcloud-cron") | .volumeMounts)'; do
  actual_subpath="$(yq -r "${check} | .[] | select(.name == \"nextcloud-main\" and .mountPath == \"/var/www/html/custom_apps\") | .subPath" \
    "$POSTRENDER_DIR/rendered.yaml")"
  if [[ "$actual_subpath" != html/custom_apps ]]; then
    echo "ERROR: Nextcloud app or CronJob custom_apps mount does not use html/custom_apps" >&2
    exit 1
  fi
done

log "Helm render stage passed."
