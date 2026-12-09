# Renovate — Konzept

**Grundregel: Jede Versionszeile hat genau einen Besitzer.**
Doppelte Erkennung durch mehrere Manager erzeugt doppelte PRs für dieselbe
Änderung (siehe PRs #385/#386/#387: dreimal derselbe Immich-Bump).

## Wer besitzt was

| Besitzer | Zuständig für | Beispiel |
|---|---|---|
| `flux`-Manager (nativ) | HelmRelease-Chart-Versionen, GitRepository/OCIRepository `ref.tag`, `repository:`+`tag:`-Paare in HelmRelease-values | `apps/base/immich/helmrelease.yaml` |
| `kubernetes`-Manager (nativ) | `image:`-Zeilen in Dateien, deren Name auf `…deployment/daemonset/statefulset/job/cronjob.yaml` endet | `apps/base/teslamate/mosquitto-deployment.yaml` |
| `kustomize`-Manager (nativ) | Remote-Bases (`?ref=`), `images:`-Overrides (`newTag:`) | derzeit ungenutzt |
| `github-actions`-Manager (nativ) | `uses:` in `.github/workflows/` | `pr-validation.yaml` |
| `nix`-Manager + lockFileMaintenance | `flake.nix` / `flake.lock` | |
| Regex-Marker (`# renovate: datasource=… depName=…`) | **Nur** Felder, die kein nativer Manager versteht | CNPG `imageName:`, tag-only values, Image-Strings in values/ConfigMaps, Omni-Cluster-Template `version:` (Talos/Kubernetes), Env-`value:` direkt unter dem Marker |

## Dateinamens-Konvention (wichtig!)

Der kubernetes-Manager scannt **naiv jede `image:`-Zeile** in Dateien, die er
matcht — auch in HelmRelease-values, ConfigMap-Daten oder SUC-Plans. Er darf
deshalb nur Dateien sehen, die wirklich Workloads enthalten:

- Workload-Manifeste heißen `<name>-deployment.yaml`, `<name>-statefulset.yaml`,
  `<name>-daemonset.yaml` (oder schlicht `deployment.yaml` usw.).
- HelmReleases heißen `helmrelease*.yaml` — **niemals** eine HelmRelease in eine
  Datei namens `deployment.yaml` legen (war bei kite/sterling-pdf der Fall).
- Eine falsch benannte Workload-Datei wird von Renovate **gar nicht** überwacht
  (so waren dawarich-valkey und spectrumknx-timescaledb unbeobachtet).

## Marker-Policy

Einen `# renovate:`-Marker **nur** setzen, wenn flux/kubernetes/kustomize die
Zeile nachweislich nicht erkennen. Sonst entsteht wieder Doppel-Monitoring.
Aktuell legitime Marker:

- CNPG `Cluster.spec.imageName` (kein Manager kennt CNPG)
- Tag-only-Werte ohne `repository:`-Geschwisterfeld (Immich common `image.tag`, Goloom, Nextcloud `image.tag`)
- Vollständige Image-Strings **innerhalb von HelmRelease-values / ConfigMap-Daten** (Nextcloud occ-Init-Container, Busybox-Helper)
- Omni-Cluster-Template `kubernetes.version` / `talos.version` und die omnictl-Version (Env-`value:`) in `infrastructure/base/omni-sync/`
- Datasource-Overrides (Readeck: Codeberg-Registry ist per Docker-Datasource nicht auflösbar → `gitea-tags`)
- Lookup-Umleitung (Forgejo: `data.forgejo.org` liefert Mend wegen Anubis `no-result` → `overridePackageName` auf `codeberg.org/forgejo/forgejo`, gezogen wird weiter von `data.forgejo.org`)
- Grafana-Plugins (Custom-Datasource gegen den grafana.com-Katalog)

## Gruppierung: ein PR pro App

Eine einzige Regel gruppiert alles per Verzeichnis: `groupName: {{parentDir}}`.
Ein neues App-Verzeichnis braucht **keine** Renovate-Konfiguration — Chart,
Images und Marker desselben Verzeichnisses landen automatisch im selben PR.
Damit sind Lockstep-Kopplungen (Nextcloud Chart+occ-Images, Teslamate
App+Grafana, Immich server+ML)
ohne Extra-Regeln erfüllt. Major-Updates trennt Renovate weiterhin ab
(`update <app> (major)`).

Ausnahmen (explizite Regeln, stehen nach der Gruppenregel und gewinnen):

- **SparkyFitness**: Das GitRepository-Chart-Tag bleibt auf `v1.12.1`, solange
  die Images aus PR #2019 aktiv sind. Chart `v1.13.1` prüft `/api/health/ready`.
  Dieser Endpunkt fehlt im gepinnten Server-Image. Chart- und Image-Upgrade
  gemeinsam prüfen und danach die Ausnahme entfernen.
- **Talos** (`siderolabs/talos`): eigene Gruppe `talos linux`. Merge -> omni-sync
  synct das Omni-Template -> Omni rollt Talos Node fuer Node aus.
- **Kubernetes** (`ghcr.io/siderolabs/kubelet`): eigene Gruppe, `separateMultipleMinor`
  — Omni kann nur eine Minor pro Schritt, ein Rueckstand kommt als ein PR je Minor.
  Ob die Talos-Version die Ziel-Minor unterstuetzt, prueft erst Omni beim Sync;
  ein abgelehnter Sync zeigt sich als omni-sync CrashLoopBackOff.
- **omnictl** (`siderolabs/omni`): kein Automerge — gehoert zur Omni-Server-Version
  (homelab-infrastructure, NixOS-Host srv1) und wird mit ihr zusammen angehoben.
- **CNPG-Images**: Major = manuelle Migration (`pg_upgrade`/Re-Bootstrap). Die
  `allowedVersions`-Regexe pinnen die aktuelle Major und filtern Betas
  (`19beta1` war mit `versioning=loose` sonst ein "Update"). **Für einen
  geplanten Major-Sprung die Regex in `renovate.json` anheben.**
- **Authentik**: CalVer, gepinnt auf 2026.5.x — für Upgrades Pin anheben.
- **Fast lane** (searxng rolling, Renovate selbst): 2 Tage Soak + Automerge,
  statt global 7 Tage.

## Timing & Automerge

- Global `minimumReleaseAge: 7 days` — alles bekommt eine Woche Soak.
- **Automerge ist die Regel, nicht die Ausnahme:** `digest`, `pin`, `patch` und
  `minor` mergen nach Soak + grünem `validate`-Check automatisch (`automergeType:
  pr` + `platformAutomerge`, d. h. Forgejo/GitHub merged selbst, sobald der
  Check grün ist).
- **Manuell bleibt nur `major`** — plus zwei Ausnahmen:
  - **0.x-Minors** (`matchCurrentVersion: /^0\./`): bei `0.y.z` ist `y` laut
    Semver die Breaking-Stelle, also wie ein Major behandeln. `0.y.Z` (patch)
    automerged weiter.
  - Was per `allowedVersions` gepinnt ist (CNPG-PG-Majors, Authentik-CalVer)
    kommt ohnehin erst nach manuellem Anheben des Pins als PR.
- Fast lane (searxng, Renovate selbst): 2 Tage Soak statt 7, Automerge für alle
  Update-Typen — beides sind Rolling Releases, bei denen ein Major-Sprung
  (CalVer-Jahreswechsel) kein Breaking-Change ist.
- Konsequenz: stateful Dienste (Nextcloud, Immich, Authentik, Forgejo, DBs)
  ziehen Minor-Upgrades inkl. Schema-Migration unbeaufsichtigt. Kontrolle
  liegt beim Soak, beim CI-Check und bei den Backups (CNPG/Velero) — nicht
  mehr beim Review.

## Abandonment (eingeschlafene Upstreams)

Renovate meldet nur neue Versionen — ein Upstream ohne Releases sieht aus wie
"alles aktuell". `abandonmentThreshold: 1 year` markiert jede Dependency,
deren neuestes Release älter als ein Jahr ist; das Dependency Dashboard listet
sie unter **Abandoned Dependencies**.

- Grundlage ist der Release-Zeitstempel der Datasource. Helm-Repos und
  GitHub-Releases/Tags liefern ihn zuverlässig, Docker-Registries nur teils —
  ein Image ohne Zeitstempel wird nie als abandoned markiert.
- Archivierte, umbenannte oder umgezogene Repos erkennt Renovate damit nicht.

## Verifikation nach Config-Änderungen

```sh
LOG_LEVEL=debug npx -y renovate@43 --platform=local --dry-run=extract
```

zeigt pro Manager die extrahierten Dependencies. Jede Dependency darf genau
einmal auftauchen. Nach dem Merge räumt Renovate die obsoleten Gruppen-PRs
(`flux helm releases`, `helm chart values`, `renovate markers`) selbst ab.

## Upstream Health (tote, umgezogene, EOL-Upstreams)

Wöchentlicher GitHub-Workflow `.github/workflows/upstream-health.yaml`
(Mo 05:41 UTC, manuell per `workflow_dispatch`), lokal
`nix develop .#upstream -c just upstream-health`:

1. Renovate-Lookup gegen den Checkout (`--platform=local --dry-run=lookup
   --report-type=file`) liefert jede Dependency mit `sourceUrl`.
2. `scripts/ci/upstream-health.py` prüft die Quell-Repos (GitHub GraphQL,
   Codeberg/Forgejo-API) und die Release-Zyklen (endoflife.date).
3. Ergebnis landet im GitHub-Issue mit Label `upstream-health`: Body wird
   jede Woche ersetzt, ein Kommentar (= Benachrichtigung) nur bei **neuen**
   Befunden; ohne Befunde schließt sich das Issue.

Befundarten: archiviert, Quelle verschwunden, eingefrorene Registry,
EOL / EOL bald (90 Tage), umbenannt/übertragen, keine Commits bzw. keine
Releases seit 365 Tagen, Renovate-Lookup scheitert (flüchtig möglich, löst
keinen Kommentar aus).

Pflege in `scripts/ci/upstream-health.json`:

- `sources` — Quell-Repo für Dependencies ohne `sourceUrl` (das Issue listet
  sie unter "Nicht prüfbar").
- `eol` — Dependency-Regex → endoflife.date-Produkt; der Zyklus wird aus der
  Version abgeleitet (`major.minor`, sonst `major`).
- `frozen` — Registries ohne Updates (z. B. `bitnamilegacy`).
- `ignore` — bewusst akzeptierte Befunde (`match`, optional `kinds`,
  `reason`); erscheinen eingeklappt statt als Befund.

Die Renovate-Version im Skript (`RENOVATE_VERSION`) hält der Regex-Manager
für `scripts/**/*.sh` und `scripts/**/*.py` aktuell. Der Regex-Manager erkennt
Version-Zuweisungen mit optionalen Leerzeichen um `=` und Markern auf derselben
Zeile: `# renovate: datasource=… depName=…`, optional mit `registryUrl=…`.
`eso-spike.py` besitzt nur den ESO-Helm-Pin; CNPG-Chartversion und Image-Tag
liest der Spike aus der bestehenden HelmRelease.
