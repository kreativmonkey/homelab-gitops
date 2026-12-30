#!/usr/bin/env bash
# Regression test for Nextcloud's incident-scoped maintenance recovery.
# Run from repository root with: nix develop -c just nextcloud-maintenance-recovery-test
set -euo pipefail

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
REAL_PHP="$(command -v php)" || { echo "FAIL: php missing from PATH" >&2; exit 1; }
export REAL_PHP

yq -r '.spec.values.nextcloud.extraInitContainers[] | select(.name == "occ-db-sync") | .command[-1]' \
  apps/base/nextcloud/helmrelease.yaml | sed 's#cd /var/www/html#cd "${NEXTCLOUD_ROOT:-/var/www/html}"#' >"$tmp/occ-db-sync.sh"
[ -s "$tmp/occ-db-sync.sh" ] || { echo "FAIL: occ-db-sync script missing" >&2; exit 1; }

mkdir -p "$tmp/bin"
cat >"$tmp/bin/php" <<'PHP_STUB'
#!/bin/sh
if [ "${1:-}" = "-r" ]; then
  case "$2" in
    *'new Redis()'*)
      [ "${REDIS_OK:-0}" = 1 ] || exit 1
      exit 0
      ;;
    *) exec "$REAL_PHP" "$@" ;;
  esac
fi
if [ "${1:-}" = "occ" ] && [ "${2:-}" = "status" ] && [ "${3:-}" = "--output=json" ]; then
  IFS='|' read -r mode needs version <"$STATE_FILE"
  maintenance=false
  [ "$mode" = maintenance ] && maintenance=true
  needs_upgrade=false
  [ "$needs" = true ] && needs_upgrade=true
  printf '{"installed":true,"versionstring":"%s","maintenance":%s,"needsDbUpgrade":%s}\n' \
    "$version" "$maintenance" "$needs_upgrade"
  exit "${STATUS_RC:-0}"
fi
if [ "${1:-}" = "occ" ] && [ "${2:-}" = "status" ]; then
  echo 'installed: true'
  exit 0
fi
if [ "${1:-}" = "occ" ] && [ "${2:-}" = "maintenance:mode" ]; then
  IFS='|' read -r _ needs version <"$STATE_FILE"
  if [ "${3:-}" = "--off" ]; then
    printf 'active|%s|%s\n' "$needs" "$version" >"$STATE_FILE"
    echo off >>"$CALLS_FILE"
  else
    printf 'maintenance|%s|%s\n' "$needs" "$version" >"$STATE_FILE"
    echo on >>"$CALLS_FILE"
  fi
  exit 0
fi
if [ "${1:-}" = "occ" ] && [ "${2:-}" = "upgrade" ]; then
  echo upgrade >>"$CALLS_FILE"
  [ "${UPGRADE_FAIL:-0}" = 0 ] || exit 1
  IFS='|' read -r mode _ version <"$STATE_FILE"
  printf '%s|false|%s\n' "$mode" "$version" >"$STATE_FILE"
  exit 0
fi
echo "unexpected php call: $*" >&2
exit 2
PHP_STUB
chmod +x "$tmp/bin/php"

run_case() {
  local name="$1" initial="$2" expected_rc="$3" redis="$4" upgrade_fail="$5"
  local root="$tmp/$name/root" calls="$tmp/$name/calls" state="$tmp/$name/state"
  mkdir -p "$root/config"
  touch "$root/config/config.php"
  printf '%s\n' "$initial" >"$state"
  : >"$calls"
  set +e
  PATH="$tmp/bin:$PATH" NEXTCLOUD_ROOT="$root" NEXTCLOUD_RECOVERY_ID=incident-1 \
    REDIS_OK="$redis" UPGRADE_FAIL="$upgrade_fail" STATE_FILE="$state" CALLS_FILE="$calls" \
    /bin/sh -ec "$(cat "$tmp/occ-db-sync.sh")" >"$tmp/$name.log" 2>&1
  local rc=$?
  set -e
  [ "$rc" -eq "$expected_rc" ] || { echo "FAIL $name: rc=$rc expected=$expected_rc"; cat "$tmp/$name.log"; exit 1; }
}

run_case success 'maintenance|false|35.0.4' 0 1 0
grep -q '^off$' "$tmp/success/calls"
grep -q '^upgrade$' "$tmp/success/calls"
[ -d "$tmp/success/root/config/.maintenance-recovery-incident-1.consumed" ]
[ "$(cat "$tmp/success/state")" = 'active|false|35.0.4' ]
[ "$(cat "$tmp/success/calls" | head -1)" = off ]

STATUS_RC=1 run_case invalid-status 'maintenance|false|35.0.4' 1 1 0
[ ! -s "$tmp/invalid-status/calls" ]

run_case valkey-down 'maintenance|false|35.0.4' 1 0 0
[ ! -e "$tmp/valkey-down/root/config/.maintenance-recovery-incident-1.consumed" ]
[ ! -s "$tmp/valkey-down/calls" ]

run_case upgrade-failed 'maintenance|false|35.0.4' 1 1 1
[ -d "$tmp/upgrade-failed/root/config/.maintenance-recovery-incident-1.consumed" ]
[ "$(cat "$tmp/upgrade-failed/state")" = 'maintenance|false|35.0.4' ]
[ "$(cat "$tmp/upgrade-failed/calls" | tr '\n' ' ')" = 'off upgrade on ' ]

run_case pending-upgrade 'maintenance|true|35.0.4' 1 1 0
[ ! -e "$tmp/pending-upgrade/root/config/.maintenance-recovery-incident-1.consumed" ]
[ ! -s "$tmp/pending-upgrade/calls" ]

run_case wrong-version 'maintenance|false|35.0.5' 1 1 0
[ ! -e "$tmp/wrong-version/root/config/.maintenance-recovery-incident-1.consumed" ]
[ ! -s "$tmp/wrong-version/calls" ]

run_case normal-start 'active|false|35.0.4' 0 1 0
[ -d "$tmp/normal-start/root/config/.maintenance-recovery-incident-1.consumed" ]
[ "$(cat "$tmp/normal-start/calls")" = upgrade ]
printf 'maintenance|false|35.0.4\n' >"$tmp/normal-start/state"
PATH="$tmp/bin:$PATH" NEXTCLOUD_ROOT="$tmp/normal-start/root" NEXTCLOUD_RECOVERY_ID=incident-1 \
  REDIS_OK=1 UPGRADE_FAIL=0 STATE_FILE="$tmp/normal-start/state" CALLS_FILE="$tmp/normal-start/calls" \
  /bin/sh -ec "$(cat "$tmp/occ-db-sync.sh")" >"$tmp/normal-start-manual-maintenance.log" 2>&1
[ "$(cat "$tmp/normal-start/state")" = 'maintenance|false|35.0.4' ]
[ "$(cat "$tmp/normal-start/calls" | tail -1)" = upgrade ]

echo "Nextcloud maintenance recovery regression passed"
