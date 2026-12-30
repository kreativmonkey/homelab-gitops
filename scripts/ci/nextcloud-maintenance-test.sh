#!/usr/bin/env bash
# Regression: maintenance sidecar fails closed and only releases its own mode.
set -euo pipefail
cd "$(dirname "$0")/../.."

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

awk '/^  nextcloud-maintenance\.sh: \|/ {on=1; next} on && /^  [a-z-]+\.sh: / {exit} on {sub(/^    /, ""); print}' \
  infrastructure/base/offsite-backup/scripts.configmap.yaml > "$tmp/maintenance.sh"
[ -s "$tmp/maintenance.sh" ] || { echo "nextcloud-maintenance.sh nicht gefunden"; exit 1; }
sed "s#/work#$tmp/work#g; s#/staging#$tmp/staging#g" "$tmp/maintenance.sh" > "$tmp/run.sh"

job_uid=11111111-2222-3333-4444-555555555555
owner_marker="$tmp/staging/.maintenance-owned-${job_uid}"
mkdir -p "$tmp/bin" "$tmp/work" "$tmp/staging"
cat > "$tmp/bin/kubectl" <<'STUB'
#!/bin/sh
case "$*" in
  *"get pods -n nextcloud"*)
    [ "${POD_STATE:-running}" = absent ] || echo nc-1
    ;;
  *"config:system:get"*"maintenance"*)
    echo "get-maintenance" >> "$T/calls"
    case "${OCC_GET_FAIL:-0}" in
      always) exit 1 ;;
      after-on) [ "$(cat "$T/mode")" = false ] || exit 1 ;;
    esac
    cat "$T/mode"
    ;;
  *"maintenance:mode --on"*)
    echo "mode-on" >> "$T/calls"
    echo true > "$T/mode"
    ;;
  *"maintenance:mode --off"*)
    echo "mode-off" >> "$T/calls"
    echo false > "$T/mode"
    ;;
  *".maintenance-probe"*) ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 2 ;;
esac
STUB
cat > "$tmp/bin/sleep" <<'STUB'
#!/bin/sh
case "${SLEEP_ACTION:-}" in
  terminate)
    if [ ! -f "$T/term-sent" ]; then
      touch "$T/term-sent"
      kill -TERM "$PPID"
    fi
    ;;
  capture)
    if [ -f "$T/work/capture-complete" ]; then
      if [ ! -f "$T/term-sent" ]; then
        touch "$T/term-sent"
        kill -TERM "$PPID"
      fi
    elif [ "$(cat "$T/mode")" = true ]; then
      touch "$T/work/capture-complete"
    fi
    ;;
esac
STUB
chmod +x "$tmp/bin/kubectl" "$tmp/bin/sleep"
real_touch="$(command -v touch)"
cat > "$tmp/bin/touch" <<'STUB'
#!/bin/sh
case "$*" in
  *".maintenance-owned-"*)
    [ "${FAIL_OWNER_TOUCH:-0}" = 0 ] || exit 1
    ;;
esac
exec "$REAL_TOUCH" "$@"
STUB
chmod +x "$tmp/bin/touch"
real_rm="$(command -v rm)"
cat > "$tmp/bin/rm" <<'STUB'
#!/bin/sh
case "$*" in
  *".maintenance-owned-"*)
    [ "${FAIL_OWNER_RM:-0}" = 0 ] || exit 1
    ;;
esac
exec "$REAL_RM" "$@"
STUB
chmod +x "$tmp/bin/rm"
count_calls() {
  [ -f "$tmp/calls" ] || { echo 0; return; }
  grep -c "$1" "$tmp/calls" || true
}

run_case() { # label, initial mode, pod state, get failure, sleep action, expected mode, expected on, expected off, expected result
  label="$1" initial="$2" pod="$3" get_fail="$4" action="$5"
  expected_mode="$6" expected_on="$7" expected_off="$8" expected_result="$9"
  owner_fail="${10:-0}"
  owner_rm_fail="${11:-0}"
  rm -f "$tmp/calls" "$tmp/work"/* "$tmp/staging"/* "$owner_marker" "$tmp/term-sent"
  mkdir -p "$tmp/work" "$tmp/staging"
  printf '%s\n' "$initial" > "$tmp/mode"
  result=0
  T="$tmp" REAL_TOUCH="$real_touch" REAL_RM="$real_rm" PATH="$tmp/bin:$PATH" JOB_UID="$job_uid" \
    POD_STATE="$pod" OCC_GET_FAIL="$get_fail" SLEEP_ACTION="$action" \
    FAIL_OWNER_TOUCH="$owner_fail" FAIL_OWNER_RM="$owner_rm_fail" \
    sh "$tmp/run.sh" > "$tmp/log" 2>&1 || result=$?
  actual_mode="$(cat "$tmp/mode")"
  actual_on="$(grep -c '^mode-on$' "$tmp/calls" 2>/dev/null || true)"
  actual_off="$(grep -c '^mode-off$' "$tmp/calls" 2>/dev/null || true)"
  [ -n "$actual_on" ] || actual_on=0
  [ -n "$actual_off" ] || actual_off=0
  if [ "$actual_mode" != "$expected_mode" ] || [ "$actual_on" != "$expected_on" ] \
      || [ "$actual_off" != "$expected_off" ] || [ "$result" != "$expected_result" ]; then
    echo "FAIL $label: mode=$actual_mode on=$actual_on off=$actual_off result=$result"
    cat "$tmp/log"
    exit 1
  fi
  echo "ok   $label"
}

# No pod or an unreadable OCC state must never release a mode owned elsewhere.
run_case "kein Pod bei fremdem Wartungsmodus" true absent 0 terminate true 0 0 1
run_case "fremder Wartungsmodus bleibt aktiv" true running 0 terminate true 0 0 1
run_case "occ-Abfragefehler bleibt geschlossen" false running always terminate false 0 0 1
run_case "Ownership-Markerfehler bleibt geschlossen" false running 0 terminate false 0 0 1 1
run_case "OCC-Ausfall nach Aktivierung bleibt geschlossen" false running after-on terminate true 1 0 1
[ -e "$owner_marker" ] || { echo "FAIL Ownership-Marker bei unklarem Status entfernt"; exit 1; }
run_case "Ownership-Entfernfehler bleibt sichtbar" false running 0 capture false 1 1 1 0 1
[ -e "$owner_marker" ] || { echo "FAIL Ownership-Marker bei Entfernen-Fehler verschwunden"; exit 1; }

# A marker from a different Job cannot claim an existing maintenance window.
rm -f "$tmp/calls" "$tmp/work"/* "$tmp/staging"/* "$owner_marker" "$tmp/term-sent"
mkdir -p "$tmp/work" "$tmp/staging"
echo true > "$tmp/mode"
touch "$tmp/staging/.maintenance-owned-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
result=0
T="$tmp" REAL_TOUCH="$real_touch" PATH="$tmp/bin:$PATH" JOB_UID="$job_uid" POD_STATE=running OCC_GET_FAIL=0 SLEEP_ACTION=terminate \
  sh "$tmp/run.sh" > "$tmp/log" 2>&1 || result=$?
[ "$(cat "$tmp/mode")" = true ] && [ "$result" = 1 ] \
  && [ "$(count_calls '^mode-off$')" = 0 ] \
  || { echo "FAIL anderer Job uebernimmt Wartungsmodus"; cat "$tmp/log"; exit 1; }
echo "ok   fremde Job-UID bleibt fremd"

# A restarted sidecar releases its own maintenance window before pod preflight.
rm -f "$tmp/calls" "$tmp/work"/* "$tmp/staging"/* "$owner_marker" "$tmp/term-sent"
mkdir -p "$tmp/work" "$tmp/staging"
echo true > "$tmp/mode"
touch "$tmp/work/capture-complete" "$owner_marker"
result=0
T="$tmp" REAL_TOUCH="$real_touch" REAL_RM="$real_rm" PATH="$tmp/bin:$PATH" JOB_UID="$job_uid" POD_STATE=absent OCC_GET_FAIL=0 SLEEP_ACTION=terminate \
  sh "$tmp/run.sh" > "$tmp/log" 2>&1 || result=$?
[ "$(cat "$tmp/mode")" = false ] && [ "$result" = 0 ] \
  && [ -f "$tmp/work/maintenance-off" ] \
  && [ "$(count_calls '^mode-off$')" = 1 ] \
  && [ "$(count_calls 'get pods -n nextcloud')" = 0 ] \
  || { echo "FAIL Neustart gibt eigenen Modus vor Pod-Preflight frei"; cat "$tmp/log"; exit 1; }
echo "ok   Neustart gibt eigenen Modus vor Pod-Preflight frei"

# An existing release marker makes a restart a no-op, even with no app pod.
rm -f "$tmp/calls" "$tmp/work"/* "$tmp/staging"/* "$owner_marker" "$tmp/term-sent"
mkdir -p "$tmp/work" "$tmp/staging"
echo false > "$tmp/mode"
touch "$tmp/work/maintenance-off"
result=0
T="$tmp" REAL_TOUCH="$real_touch" REAL_RM="$real_rm" PATH="$tmp/bin:$PATH" JOB_UID="$job_uid" POD_STATE=absent OCC_GET_FAIL=0 SLEEP_ACTION=terminate \
  sh "$tmp/run.sh" > "$tmp/log" 2>&1 || result=$?
[ "$(cat "$tmp/mode")" = false ] && [ "$result" = 0 ] \
  && [ "$(count_calls '^mode-off$')" = 0 ] \
  && [ "$(count_calls 'get pods -n nextcloud')" = 0 ] \
  || { echo "FAIL bereits freigegebener Neustart"; cat "$tmp/log"; exit 1; }
echo "ok   bereits freigegebener Neustart"

# A replacement Pod adopts only the same Job's marker and resumes capture.
rm -f "$tmp/calls" "$tmp/work"/* "$tmp/staging"/* "$owner_marker" "$tmp/term-sent"
mkdir -p "$tmp/work" "$tmp/staging"
echo true > "$tmp/mode"
touch "$owner_marker"
result=0
T="$tmp" REAL_TOUCH="$real_touch" REAL_RM="$real_rm" PATH="$tmp/bin:$PATH" JOB_UID="$job_uid" POD_STATE=absent OCC_GET_FAIL=0 SLEEP_ACTION=capture \
  sh "$tmp/run.sh" > "$tmp/log" 2>&1 || result=$?
[ "$(cat "$tmp/mode")" = false ] && [ "$result" = 0 ] \
  && [ -f "$tmp/work/maintenance-ready" ] \
  && [ -f "$tmp/work/capture-complete" ] \
  && [ ! -e "$owner_marker" ] \
  && [ "$(count_calls '^mode-off$')" = 1 ] \
  && [ "$(count_calls 'get pods -n nextcloud')" = 0 ] \
  || { echo "FAIL gleicher Job uebernimmt aktive Wartung und setzt Capture fort"; cat "$tmp/log"; exit 1; }
echo "ok   gleicher Job uebernimmt aktive Wartung und setzt Capture fort"

# An owned marker with maintenance off follows normal pod preflight and re-enables it.
rm -f "$tmp/calls" "$tmp/work"/* "$tmp/staging"/* "$owner_marker" "$tmp/term-sent"
mkdir -p "$tmp/work" "$tmp/staging"
echo false > "$tmp/mode"
touch "$owner_marker"
result=0
T="$tmp" REAL_TOUCH="$real_touch" REAL_RM="$real_rm" PATH="$tmp/bin:$PATH" JOB_UID="$job_uid" POD_STATE=running OCC_GET_FAIL=0 SLEEP_ACTION=capture \
  sh "$tmp/run.sh" > "$tmp/log" 2>&1 || result=$?
[ "$(cat "$tmp/mode")" = false ] && [ "$result" = 0 ] \
  && [ "$(count_calls '^mode-on$')" = 1 ] \
  && [ "$(count_calls '^mode-off$')" = 1 ] \
  && [ ! -e "$owner_marker" ] \
  || { echo "FAIL gleicher Job reaktiviert Wartung nach bestaetigtem false"; cat "$tmp/log"; exit 1; }
echo "ok   gleicher Job reaktiviert Wartung nach bestaetigtem false"

# A successful activation is owned by this sidecar and released after capture.
run_case "eigener Wartungsmodus wird freigegeben" false running 0 capture false 1 1 0
[ ! -e "$owner_marker" ] || { echo "FAIL Ownership-Marker nach Freigabe uebrig"; exit 1; }
