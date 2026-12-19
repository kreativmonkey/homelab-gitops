# VictoriaMetrics Watchdog stayed green during a storage outage

**Date**: 2026-12-19
**Severity**: high
**Affected**: monitoring

## What Went Wrong

The routed vmstorage backend was unavailable. 53 of 55 vmalert rules
failed with HTTP 503, but Home Assistant kept receiving Watchdog webhooks.

## Why It Failed

The Watchdog evaluated `vector(1)`. vmselect could answer this constant
expression without reading vmstorage, so it kept reporting a heartbeat
during the storage outage.

## The Correct Approach

Use `max(max_over_time(up[5m])) == 1` to require at least one successful
scrape in the last five minutes and produce a single Watchdog alert.
Set the rule group's `denyPartialResponse` query parameter to `"true"`
so partial reads cannot sustain the heartbeat.

## Prevention

When investigating a green heartbeat alongside missing alerts, check
vmalert rule evaluation errors and vmselect storage connectivity. A test
that invokes the Home Assistant webhook only verifies delivery and the timer.

See [the Home Assistant integration guide](../integrations/dead-mans-switch-homeassistant.md).
