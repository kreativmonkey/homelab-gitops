#!/usr/bin/env python3
"""Check middlewared's cgroup from a local timer. Use --dry-run to inspect it."""

import argparse
import http.client
import json
import sys
import time
from pathlib import Path

CGROUP = Path("/sys/fs/cgroup/system.slice/middlewared.service/memory.current")
TOKEN = Path(__file__).with_name("ntfy.token")
STATE = Path("/run/truenas-middlewared-watch.json")
WARNING = 6 * 1024**3
CRITICAL = 8 * 1024**3
REMIND = {"warning": 24 * 3600, "critical": 6 * 3600, "unknown": 6 * 3600}


def classify(value):
    if value >= CRITICAL:
        return "critical"
    if value >= WARNING:
        return "warning"
    return "normal"


def send(message, priority):
    # Fixed host and no redirects. The token can only publish to monitoring.
    headers = {
        "Authorization": "Bearer " + TOKEN.read_text().strip(),
        "Priority": priority,
        "Title": "TrueNAS middlewared",
        "Content-Type": "text/plain; charset=utf-8",
    }
    conn = http.client.HTTPSConnection("ntfy.f4mily.net", timeout=10)
    try:
        conn.request("POST", "/monitoring", message.encode(), headers)
        response = conn.getresponse()
        if response.status != 200:
            raise OSError(f"ntfy HTTP {response.status}")
    finally:
        conn.close()


def run(dry_run=False, cgroup=CGROUP, state_path=STATE, sender=send, now=None):
    now = time.time() if now is None else now
    try:
        value = int(cgroup.read_text())
        if value < 0:
            raise ValueError("negative memory.current")
        status = classify(value)
        detail = f"middlewared nutzt {value / 1024**3:.2f} GiB RAM."
    except (OSError, ValueError):
        status, detail = "unknown", "Speicherwert von middlewared nicht lesbar. Dienst und cgroup prüfen."
    print(status, detail)
    if dry_run:
        return 0 if status != "unknown" else 1

    try:
        old = json.loads(state_path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        old = {}

    if status == old.get("status", "normal"):
        if status == "normal" or now - old.get("sent_at", 0) < REMIND[status]:
            return 0

    message, priority = {
        "warning": (f"WARNUNG ab 6 GiB. {detail}", "high"),
        "critical": (f"KRITISCH ab 8 GiB. {detail} OOM und iSCSI-Ausfall drohen.", "urgent"),
        "unknown": (detail, "high"),
        "normal": (f"Entwarnung. {detail}", "default"),
    }[status]
    try:
        sender(message, priority)
    except (OSError, http.client.HTTPException, ValueError) as exc:
        print(f"ntfy delivery failed ({type(exc).__name__})", file=sys.stderr)
        return 1

    # Commit only acknowledged transitions. Retry delivery on the next timer tick.
    tmp = state_path.with_suffix(".tmp")
    tmp.write_text(json.dumps({"status": status, "sent_at": now}))
    tmp.replace(state_path)
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--dry-run", action="store_true")
    sys.exit(run(parser.parse_args().dry_run))
