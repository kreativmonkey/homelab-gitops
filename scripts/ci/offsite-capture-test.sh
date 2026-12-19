#!/usr/bin/env bash
# Regression: nextcloud-capture.sh übersteht einen Container-Restart im Tar.
# Extrahiert das Script aus der ConfigMap und läuft gegen einen kubectl-Stub.
set -euo pipefail
cd "$(dirname "$0")/../.."

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Block-Scalar "nextcloud-capture.sh: |" bis zum nächsten Key, 4 Spaces Einzug.
awk '/^  nextcloud-capture.sh: \|/ {on=1; next} on && /^  [a-z-]+\.sh: / {exit} on {sub(/^    /, ""); print}' \
  infrastructure/base/offsite-backup/scripts.configmap.yaml > "$tmp/capture.sh"
[ -s "$tmp/capture.sh" ] || { echo "nextcloud-capture.sh nicht gefunden"; exit 1; }

mkdir -p "$tmp/bin"
cat > "$tmp/bin/kubectl" <<'STUB'
#!/bin/sh
# nc-1 läuft, ist aber (Wartungsmodus) nicht ready -> muss gewählt werden;
# nc-0 läuft nicht (kein state.running).
# FAIL_TARS = Anzahl Tar-Versuche, die mit 143 abbrechen (Container-Restart).
case "$*" in
  *"get pods -n cnpg-system"*) echo "pg-1" ;;
  *"exec -n cnpg-system"*) echo "dump" ;;
  *"get pods -n nextcloud"*)
    [ -f "$T/no-pod" ] || printf 'nc-0 \nnc-1 2026-10-08T04:00:00Z\n' ;;
  *"exec -n nextcloud"*)
    n=$(($(cat "$T/tars" 2>/dev/null || echo 0) + 1)); echo "$n" > "$T/tars"
    if [ "$n" -le "${FAIL_TARS:-0}" ]; then printf 'partial'; exit 143; fi
    echo "pod=$4" > "$T/pod"; printf 'x' | gzip ;;
esac
STUB
chmod +x "$tmp/bin/kubectl"

run() { # $1=Name, $2=FAIL_TARS, $3=erwartet (ok|failed), $4=Tar-Versuche
  rm -rf "$tmp/work" "$tmp/staging" "$tmp/tars" "$tmp/pod"
  mkdir -p "$tmp/work" "$tmp/staging"
  # Skript nutzt absolute /work, /staging -> per sed auf Tempdir umlenken.
  sed "s#/work#$tmp/work#g; s#/staging#$tmp/staging#g" "$tmp/capture.sh" > "$tmp/c.sh"
  T="$tmp" PATH="$tmp/bin:$PATH" FAIL_TARS="$2" CAPTURE_ATTEMPTS=3 \
    CAPTURE_RETRY_SLEEP=0 CAPTURE_POD_WAIT=0 sh "$tmp/c.sh" >"$tmp/log" 2>&1
  [ -f "$tmp/work/nextcloud-capture.$3" ] || { echo "FAIL $1: Marker $3 fehlt"; cat "$tmp/log"; exit 1; }
  [ "$(cat "$tmp/tars")" = "$4" ] || { echo "FAIL $1: Tar-Versuche $(cat "$tmp/tars") != $4"; exit 1; }
  if [ "$3" = ok ]; then
    [ -f "$tmp/staging/nextcloud-app.tar.gz" ] && [ ! -e "$tmp/staging/nextcloud-app.tar.gz.partial" ] \
      || { echo "FAIL $1: Archiv fehlt/.partial übrig"; exit 1; }
    grep -q 'pod=nc-1' "$tmp/pod" || { echo "FAIL $1: nicht laufender Pod gewählt"; exit 1; }
  else
    [ ! -e "$tmp/staging/nextcloud-app.tar.gz" ] && [ ! -e "$tmp/staging/nextcloud-app.tar.gz.partial" ] \
      || { echo "FAIL $1: Rest-Archiv nach Fehlschlag"; exit 1; }
    grep -q 'App-State-Tar aus /var/www/html fehlgeschlagen' "$tmp/log" \
      || { echo "FAIL $1: Fehlerbeleg fehlt"; exit 1; }
  fi
  echo "ok   $1"
}

run "kein Restart" 0 ok 1
run "Restart im 1. Tar" 1 ok 2
run "Restart im 1.+2. Tar" 2 ok 3
run "dauerhafter Fehler" 9 failed 3

touch "$tmp/no-pod"
rm -rf "$tmp/work" "$tmp/staging" "$tmp/tars"; mkdir -p "$tmp/work" "$tmp/staging"
T="$tmp" PATH="$tmp/bin:$PATH" CAPTURE_ATTEMPTS=2 CAPTURE_RETRY_SLEEP=0 CAPTURE_POD_WAIT=0 \
  sh "$tmp/c.sh" >"$tmp/log" 2>&1
[ -f "$tmp/work/nextcloud-capture.failed" ] && [ ! -f "$tmp/tars" ] \
  && grep -q 'kein laufender Nextcloud-App-Pod' "$tmp/log" \
  || { echo "FAIL kein Pod"; cat "$tmp/log"; exit 1; }
echo "ok   kein laufender Pod"

# Regression: Tandoor tar kann emergency_ro-PVCs lesen. Deshalb muss der
# Mount vor und nach dem Tar geprueft werden, auch wenn kubectl exec erfolgreich ist.
awk '/^  appdata-capture\.sh: \|/ {on=1; next} on && /^  [a-z-]+\.sh: / {exit} on {sub(/^    /, ""); print}' \
  infrastructure/base/offsite-backup/scripts.configmap.yaml > "$tmp/appdata.sh"
[ -s "$tmp/appdata.sh" ] || { echo "appdata-capture.sh nicht gefunden"; exit 1; }

cat > "$tmp/bin/kubectl-appdata" <<'STUB'
#!/bin/sh
case "$*" in
  *"get pods -n audiobookshelf"*|*"get pods -n jellyfin"*|*"get pods -n kavita"*) echo app-1 ;;
  *"get pods -n tandoor"*) echo tandoor-1 ;;
  *"exec -n tandoor"*awk*)
    n=$(($(cat "$T/probes" 2>/dev/null || echo 0) + 1)); echo "$n" > "$T/probes"
    [ "${FAIL_PROBE:-0}" != "$n" ] || exit 1
    if [ "${MISSING_PROBE:-0}" = "$n" ]; then
      printf '/dev/sda /opt/recipes ext4 rw,relatime 0 0\n' > "$T/proc-mounts"
    elif [ "${READONLY_PROBE:-0}" = "$n" ]; then
      printf '/dev/sda /opt/recipes/mediafiles ext4 %s,relatime 0 0\n' \
        "${READONLY_OPTION:-ro}" > "$T/proc-mounts"
    else
      printf '/dev/sda /opt/recipes/mediafiles ext4 rw,relatime 0 0\n' > "$T/proc-mounts"
    fi
    printf '%s\n' "${10}" | sed "s#/proc/mounts#$T/proc-mounts#g" > "$T/probe.sh"
    sh "$T/probe.sh"
    ;;
  *"exec -n tandoor"*tar*)
    n=$(($(cat "$T/tars" 2>/dev/null || echo 0) + 1)); echo "$n" > "$T/tars"
    [ "${FAIL_TAR:-0}" != "$n" ] || exit 1
    printf archive
    ;;
  *"exec -n "*tar*) printf archive ;;
esac
STUB
chmod +x "$tmp/bin/kubectl-appdata"

run_appdata() {
  label="$1"
  fail_probe="$2"
  readonly_probe="$3"
  expected_probes="$4"
  expected_tars="$5"
  expected_status="$6"
  archive_expected="$7"
  readonly_option="$8"
  missing_probe="$9"
  fail_tar="${10}"
  rm -rf "$tmp/staging" "$tmp/probes" "$tmp/tars"
  mkdir -p "$tmp/staging"
  sed "s#/staging#$tmp/staging#g" "$tmp/appdata.sh" > "$tmp/appdata-run.sh"
  status=0
  T="$tmp" PATH="$tmp/bin:$PATH" FAIL_PROBE="$fail_probe" \
    READONLY_PROBE="$readonly_probe" READONLY_OPTION="$readonly_option" \
    MISSING_PROBE="$missing_probe" FAIL_TAR="$fail_tar" \
    sh "$tmp/appdata-run.sh" >"$tmp/appdata.log" 2>&1 || status=$?
  if [ "$status" -ne "$expected_status" ]; then
    echo "FAIL $label: exit $status != $expected_status"; cat "$tmp/appdata.log"; exit 1
  fi
  [ "$(cat "$tmp/probes" 2>/dev/null || echo 0)" = "$expected_probes" ] \
    || { echo "FAIL $label: Mount-Pruefungen falsch"; exit 1; }
  [ "$(cat "$tmp/tars" 2>/dev/null || echo 0)" = "$expected_tars" ] \
    || { echo "FAIL $label: Tar-Aufrufe falsch"; exit 1; }
  if [ "$archive_expected" = yes ]; then
    [ -s "$tmp/staging/tandoor-mediafiles.tar.gz" ] || { echo "FAIL $label: Archiv fehlt"; exit 1; }
  elif [ "$archive_expected" = empty ]; then
    [ -e "$tmp/staging/tandoor-mediafiles.tar.gz" ] \
      && [ ! -s "$tmp/staging/tandoor-mediafiles.tar.gz" ] \
      || { echo "FAIL $label: erwartetes leeres Teilarchiv fehlt"; exit 1; }
  else
    [ ! -e "$tmp/staging/tandoor-mediafiles.tar.gz" ] || { echo "FAIL $label: Archiv trotz Fehler"; exit 1; }
  fi
  echo "ok   $label"
}

# Stub als kubectl installieren (Stub selbst unterscheidet Mount-Check und Tar).
mv "$tmp/bin/kubectl-appdata" "$tmp/bin/kubectl"
run_appdata "Tandoor-Mount gesund" 0 0 2 1 0 yes ro 0 0
run_appdata "Tandoor Mount mit ro" 0 1 1 0 1 no ro 0 0
run_appdata "Tandoor Mount mit emergency_ro" 0 1 1 0 1 no emergency_ro 0 0
run_appdata "Tandoor wechselt beim Tar auf read-only" 0 2 2 1 1 yes ro 0 0
run_appdata "Tandoor-Mount fehlt vor Tar" 0 0 1 0 1 no ro 1 0
run_appdata "Tandoor-Mount fehlt nach Tar" 0 0 2 1 1 yes ro 2 0
run_appdata "kubectl exec scheitert vor Tar" 1 0 1 0 1 no ro 0 0
run_appdata "kubectl exec scheitert nach Tar" 2 0 2 1 1 yes ro 0 0
run_appdata "Tandoor-Tar scheitert" 0 0 1 1 1 empty ro 0 1

# Quota: bounded retries for transient SSH failures; quota/parse errors stay fatal.
awk '/^  storagebox-quota.sh: \|/ {on=1; next} on && /^  [a-z-]+\.sh: / {exit} on {sub(/^    /, ""); print}' \
  infrastructure/base/offsite-backup/scripts.configmap.yaml > "$tmp/quota.sh"
cat > "$tmp/bin/rclone" <<'STUB'
#!/bin/sh
n=$(($(cat "$T/quota-attempts" 2>/dev/null || echo 0) + 1))
echo "$n" > "$T/quota-attempts"
[ "$n" -gt "$QUOTA_FAILURES" ] || exit 1
printf '%s\n' "$QUOTA_JSON"
STUB
cat > "$tmp/bin/sleep" <<'STUB'
#!/bin/sh
[ "$1" = 30 ] || exit 1
echo retry >> "$T/quota-sleeps"
STUB
chmod +x "$tmp/bin/rclone" "$tmp/bin/sleep"
quota_case() { # label, failures, JSON, expected rc, attempts, sleeps
  rm -f "$tmp/quota-attempts"
  : > "$tmp/quota-sleeps"
  rc=0
  T="$tmp" PATH="$tmp/bin:$PATH" MIN_FREE_BYTES=100 QUOTA_FAILURES="$2" QUOTA_JSON="$3" \
    sh "$tmp/quota.sh" > "$tmp/quota-log" 2>&1 || rc=$?
  [ "$rc" = "$4" ] && [ "$(cat "$tmp/quota-attempts")" = "$5" ] \
    && [ "$(wc -l < "$tmp/quota-sleeps")" -eq "$6" ] \
    || { echo "FAIL quota $1"; cat "$tmp/quota-log"; exit 1; }
  echo "ok   quota $1"
}
quota_case success 0 '{"free":1000}' 0 1 0
quota_case transient 2 '{"free":1000}' 0 3 2
quota_case exhausted 9 '{"free":1000}' 1 3 2
quota_case full 0 '{"free":99}' 1 1 0
quota_case malformed 0 '{}' 1 1 0

# Forgejo: generated archives are omitted and durable files keep their tar paths.
awk '/^  forgejo-capture\.sh: \|/ {on=1; next} on && /^  [a-z-]+\.sh: / {exit} on {sub(/^    /, ""); print}' \
  infrastructure/base/offsite-backup/scripts.configmap.yaml | sed "s#/staging#$tmp/staging#g" > "$tmp/forgejo.sh"
cat > "$tmp/bin/kubectl" <<'STUB'
#!/bin/sh
case "$1" in
  get) echo forgejo-1 ;;
  exec)
    shift 7
    if [ "$1" = sh ]; then
      probe=$(($(cat "$T/forgejo-probes" 2>/dev/null || echo 0) + 1))
      echo "$probe" > "$T/forgejo-probes"
      fixture=rw
      if [ "$probe" = "${BAD_PROBE:-0}" ]; then
        fixture="$BAD_MOUNT"
      fi
      case "$fixture" in
        exec-failure) exit 1 ;;
        missing) printf '/dev/sda /data-other ext4 rw,relatime 0 0\n' ;;
        *) printf '/dev/sda /data ext4 %s,relatime 0 0\n' "$fixture" ;;
      esac > "$T/forgejo-mounts"
      if [ "$fixture" = unreadable ]; then
        rm "$T/forgejo-mounts"
      fi
      command=$(printf '%s\n' "$3" | sed "s#/proc/mounts#$T/forgejo-mounts#g")
      exec sh -c "$command"
    fi
    test "$1" = tar && test "$2" = -C && test "$3" = / || exit 1
    touch "$T/forgejo-tar"
    shift 3
    exec tar -C "$T/forgejo-source" "$@"
    ;;
esac
STUB
mkdir -p "$tmp/forgejo-source/data/gitea/"{repo-archive,packages}
touch "$tmp/forgejo-source/data/gitea/"{repo-archive/generated,packages/durable}
T="$tmp" PATH="$tmp/bin:$PATH" sh "$tmp/forgejo.sh"
[ "$(cat "$tmp/forgejo-probes")" = 2 ]
tar -tzf "$tmp/staging/forgejo-data.tar.gz" > "$tmp/forgejo-contents"
grep -qx 'data/gitea/packages/durable' "$tmp/forgejo-contents"
if grep -q 'data/gitea/repo-archive' "$tmp/forgejo-contents"; then
  echo "FAIL Forgejo: erzeugtes Repository-Archiv im Backup"
  exit 1
fi
echo "ok   Forgejo-Archivcache ausgelassen, Packages gesichert"

for bad_probe in 1 2; do
  for bad_mount in ro rw,ro rw,emergency_ro no-rw missing unreadable exec-failure; do
    rm -f "$tmp/forgejo-probes" "$tmp/forgejo-tar" "$tmp/staging/forgejo-data.tar.gz"
    if T="$tmp" PATH="$tmp/bin:$PATH" BAD_PROBE="$bad_probe" BAD_MOUNT="$bad_mount" \
      sh "$tmp/forgejo.sh" > "$tmp/forgejo.log" 2>&1; then
      echo "FAIL Forgejo: $bad_mount bei Mount-Prüfung $bad_probe akzeptiert"
      exit 1
    fi
    [ "$(cat "$tmp/forgejo-probes")" = "$bad_probe" ]
    if [ "$bad_probe" = 1 ]; then
      [ ! -e "$tmp/forgejo-tar" ]
    else
      [ -e "$tmp/forgejo-tar" ]
      [ -s "$tmp/staging/forgejo-data.tar.gz" ]
    fi
    echo "ok   Forgejo lehnt $bad_mount bei Mount-Prüfung $bad_probe ab"
  done
done

# Verification: hash samples from the initial restore, download missing ones,
# and keep verification failed if the hash of a reused sample is wrong.
awk '/^  verify\.sh: \|/ {on=1; next} on && /^  [a-z-]+\.sh: / {exit} on {sub(/^    /, ""); print}' \
  infrastructure/base/offsite-backup/scripts.configmap.yaml \
  | sed "s#\"/restore#\"$tmp/restore#g; s# /restore# $tmp/restore#g; s#\"/work#\"$tmp/work#g; s# /work# $tmp/work#g" > "$tmp/verify.sh"
cat > "$tmp/bin/restic" <<'STUB'
#!/bin/sh
case "$1" in
  snapshots|unlock|check) exit 0 ;;
  prune) touch "$T/pruned"; exit ;;
  restore)
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --target) target="$2"; shift ;;
        --tag) tag="$2"; shift ;;
      esac
      shift
    done
    mkdir -p "$target/staging/verify"
    sample="/staging/$tag sample.bin"
    if [ "$target" = "$T/restore/$tag-sample" ]; then
      echo "$tag" >> "$T/sample-downloads"
      if [ "$tag:$BAD_SAMPLE" = immich:fallback-symlink ]; then
        ln -s "$T/outside.bin" "$target$sample"
      else
        printf 'restored sample' > "$target$sample"
      fi
    else
      if [ "$tag:$BAD_SAMPLE" = forgejo:traversal ]; then
        sample="/staging/../../outside.bin"
      fi
      printf '%s\n' "$sample" > "$target/staging/verify/$tag-sample.path"
      printf 'restored sample' | sha256sum | cut -d ' ' -f 1 > "$target/staging/verify/$tag-sample.sha256"
      case "$tag" in
        forgejo|appdata) printf 'restored sample' > "$target$sample" ;;
      esac
      case "$tag:$BAD_SAMPLE" in
        forgejo:hash) printf 'incorrect sample' > "$target$sample" ;;
        forgejo:symlink)
          rm "$target$sample"
          ln -s "$T/outside.bin" "$target$sample"
          ;;
      esac
    fi
    ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$tmp/bin/restic"
for bad_sample in no hash traversal symlink fallback-symlink; do
  rm -rf "$tmp/restore" "$tmp/work" "$tmp/sample-downloads" "$tmp/pruned"
  mkdir -p "$tmp/work" "$tmp/restore"
  printf 'restored sample' > "$tmp/outside.bin"
  cp "$tmp/outside.bin" "$tmp/restore/outside.bin"
  BAD_SAMPLE="$bad_sample" T="$tmp" PATH="$tmp/bin:$PATH" sh "$tmp/verify.sh" > "$tmp/verify.log" 2>&1
  diff -u <(printf 'immich\nnextcloud\npaperless\n') "$tmp/sample-downloads"
  [ ! -e "$tmp/restore/immich-sample" ]
  if [ "$bad_sample" = no ]; then
    [ -f "$tmp/restore/forgejo/staging/forgejo sample.bin" ]
    [ -f "$tmp/work/restore.ok" ] && [ -f "$tmp/pruned" ] || { cat "$tmp/verify.log"; exit 1; }
  else
    case "$bad_sample" in
      hash) failure='Hash-Vergleich forgejo' ;;
      traversal) failure='Sample-Pfad forgejo ungueltig' ;;
      symlink) failure='Sample-Pfad forgejo ausserhalb' ;;
      fallback-symlink) failure='Sample-Pfad immich ausserhalb' ;;
    esac
    [ -f "$tmp/work/restore.failed" ] && [ ! -e "$tmp/pruned" ] \
      && grep -q "$failure" "$tmp/verify.log" || { cat "$tmp/verify.log"; exit 1; }
  fi
done
echo "ok   Restore-Proben wiederverwendet, Hash- und Pfadfehler erkannt"
