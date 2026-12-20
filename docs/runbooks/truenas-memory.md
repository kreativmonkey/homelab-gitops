# TrueNAS middleware memory and API load

The exporter exposes local `/healthz` and `/readyz` endpoints. Only `/metrics`
queries TrueNAS. Each successful 60-second scrape makes two REST requests
for pools and alerts. During an API outage the probes stay healthy and
`truenas_up 0` still feeds `TruenasExporterDown`. At most two simultaneous
scrapes contact the NAS. Excess scrapes return 503.

## Direct notifications from TrueNAS

A TrueNAS POSTINIT command starts a transient systemd timer at boot.
Every five minutes it reads the whole `middlewared.service` cgroup from
`memory.current` and posts changes directly over HTTPS to the external ntfy
topic `monitoring`. The timer runs independently of the Kubernetes stack,
the TrueNAS REST API and middlewared after startup. The NAS, its local
FastStorage pool, working DNS, network and ntfy are still required.

| Reading | ntfy priority | Repeat while unchanged |
| --- | --- | --- |
| 6 GiB to below 8 GiB | high | 24 hours |
| At least 8 GiB | urgent | 6 hours |
| Missing or unreadable value | high | 6 hours |
| Below 6 GiB after an alert | default | Once |

Normal startup is silent. The last acknowledged state lives in
`/run/truenas-middlewared-watch.json` until reboot. Delivery failures
are retried on the next tick. Check failed units and the journal if
delivery is in doubt. The timer never restarts services.

## Respond to a warning

Run on TrueNAS as root.

```sh
systemctl list-timers truenas-middlewared-watch.timer
journalctl -u truenas-middlewared-watch.service --since '1 day ago'
python3 -I /mnt/FastStorage/.middlewared-watch/truenas_memory.py --dry-run
systemctl show middlewared.service -p MemoryCurrent -p MainPID
systemctl is-active scst.service
journalctl -k --since '2 days ago' -g 'Out of memory|oom-kill'
```

Check the Netdata `services.mem_usage` history for sustained growth and
compare with API request rates. At 8 GiB arrange maintenance promptly,
check the state of iSCSI clients and backups, and capture diagnostics
before a controlled recovery. An unplanned restart can disrupt clients.

## Install, restore and rotate

Flux deploys the exporter. Reapply the NAS timer from the reviewed checkout
after host restoration or changes to its script or boot command. These
commands assume a verified root SSH connection and a private, mounted
`/mnt/FastStorage`. Keep the watch directory out of all shares.

1. On the external ntfy host, provision a regular user `truenas-watch`
   with a random password and only `ntfy access truenas-watch monitoring write-only`.
   Confirm the default policy denies access to other topics.
2. Issue a dedicated token with `ntfy token add --label=middlewared truenas-watch`.
   Transfer it over SSH stdin into `/mnt/FastStorage/.middlewared-watch/ntfy.token`
   on the NAS. Use a root-owned directory with mode 0700 and a root-owned
   file with mode 0600. Keep credentials out of Git, shell arguments and
   the boot command. For rotation verify the new token's account and ACL
   before revoking the old token.
3. From the repository root run the following commands. The installer
   validates the script, reconciles the named TrueNAS POSTINIT hook and
   activates the timer immediately. No reboot is required.

```sh
nix develop -c just truenas-test
nix develop -c just truenas-watch-install root@NAS
```

Verify the timer and its journal after installation and after the next
reboot. To roll back, disable the `truenas-middlewared-watch` POSTINIT entry
in TrueNAS, then stop `truenas-middlewared-watch.timer`. Revoke the
dedicated token if retiring the monitor.
