#!/usr/bin/env bash
# Run with "just truenas-watch-install root@NAS" after provisioning ntfy.token.
# Files stay on the private pool. TrueNAS recreates the transient timer at boot.
set -euo pipefail
target=${1:?expected root@NAS}
dir=/mnt/FastStorage/.middlewared-watch
checksum=$(sha256sum scripts/monitoring/truenas_memory.py | cut -d' ' -f1)
ssh -T -o BatchMode=yes "$target" "
    set -eu
    mountpoint -q /mnt/FastStorage
    test ! -L $dir
    test \"\$(stat -c %u:%a $dir)\" = 0:700
    test -s $dir/ntfy.token
    test \"\$(stat -c %u:%a $dir/ntfy.token)\" = 0:600
    umask 077
    cat > $dir/truenas_memory.py.new
    echo '$checksum  $dir/truenas_memory.py.new' | sha256sum --check
" < scripts/monitoring/truenas_memory.py

ssh -T -o BatchMode=yes "$target" /bin/bash -se <<'REMOTE'
set -euo pipefail
cd /mnt/FastStorage/.middlewared-watch
/usr/bin/python3 -I truenas_memory.py.new --dry-run
mv -f truenas_memory.py.new truenas_memory.py

unit=truenas-middlewared-watch
start="/usr/bin/systemd-run --unit=$unit --on-active=10s --on-unit-active=5min --timer-property=AccuracySec=5s --property=RuntimeMaxSec=45s --property=NoNewPrivileges=yes --property=UMask=0077 /usr/bin/python3 -I $PWD/truenas_memory.py"
# Manage only this named hook. Never replace other init commands.
spec=$(jq -nc --arg command "$start" --arg comment "$unit" \
    '{type:"COMMAND",when:"POSTINIT",command:$command,comment:$comment,enabled:true,timeout:30}')
hooks=$(midclt call initshutdownscript.query | jq --arg name "$unit" '[.[] | select(.comment == $name)]')
case "$(jq length <<< "$hooks")" in
    0) midclt call initshutdownscript.create "$spec" >/dev/null ;;
    1) if ! jq -e --argjson spec "$spec" '.[0] as $hook | $spec | to_entries | all(.value == $hook[.key])' <<< "$hooks" >/dev/null; then
           midclt call initshutdownscript.update "$(jq -r '.[0].id' <<< "$hooks")" "$spec" >/dev/null
           systemctl stop "$unit.timer" || true
       fi ;;
    *) echo "Duplicate $unit init hooks" >&2; exit 1 ;;
esac
if ! systemctl is-active --quiet "$unit.timer"; then
    /bin/sh -c "$start"
else
    systemctl start "$unit.service"
fi
systemctl list-timers "$unit.timer" --no-pager
REMOTE
