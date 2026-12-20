# Alerting → n8n → KI-Triage → Telegram

Automatische Auswertung von Homelab-Alerts, begrenzte Auto-Remediation und Telegram-Status mit Human-in-the-Loop.

## Architektur

```mermaid
flowchart LR
  VMAlert[VMAlert P0-Regeln]
  AM[Alertmanager]
  Bridge[ntfy-bridge]
  Ntfy[ntfy monitoring]
  N8n[n8n Workflow]
  LLM[LLM Triage]
  Rem[Remediation API optional]
  TG[Telegram]

  VMAlert --> AM
  AM --> Bridge --> Ntfy
  AM -->|continue: true| N8n
  N8n --> LLM
  LLM --> Rem
  N8n --> TG
  Rem --> TG
```

| Kanal | Zweck |
|-------|--------|
| **ntfy** | Schnelle Push-Benachrichtigung (bestehend) |
| **n8n** | Strukturierte AM-JSON-Payload, KI-Entscheidung, Telegram mit Status |
| **Telegram** | Zusammenfassung, Auto-Fix-Ergebnis, Rückfragen (Human-in-the-Loop) |

Alertmanager sendet **parallel** zu ntfy auch an n8n (`continue: true`), nur für Alerts mit Label `homelab_owner=platform` und `severity` critical/warning.

## Voraussetzungen

1. **n8n** erreichbar vom Cluster (z. B. `https://n8n.cluster.f4mily.net` oder In-Cluster-Service).
2. **Telegram-Bot** ([@BotFather](https://t.me/BotFather)) → Bot-Token in n8n Credentials.
3. **LLM** in n8n (OpenAI, Anthropic oder lokales Ollama) — Credential in n8n anlegen.
4. **Eigenes Bearer-Token** für den Alertmanager-Webhook.

## Einrichtung

Im Cluster verarbeitet der veröffentlichte Workflow **Cluster Triage** die Alerts.
Die [Vorlage](../../apps/base/monitoring/n8n-workflows/homelab-alert-triage.workflow.json)
hat zusätzliche Zweige für Remediation. Bei einer Reparatur des produktiven Workflows
dessen aktuelle Version sichern und nur die betroffenen Nodes ändern. Ein Import
der Vorlage würde individuelle Verbindungen und Einstellungen überschreiben.

1. Im SOPS-Secret `monitoring/alertmanager-n8n-webhook` den Schlüssel `token` mit einem eigenen, zufällig erzeugten Token belegen. Das Secret liegt unter `apps/base/monitoring/notifications/`.
2. Im selben n8n-Projekt wie der Workflow ein Credential vom Typ **Header Auth** mit dem Namen **Alertmanager Triage** anlegen. Als Header `Authorization` und als Wert `Bearer <Token>` mit einem Leerzeichen eintragen. Im Secret selbst steht nur das Token.
3. Im Webhook-Node ab Version 2.3 für `POST /webhook/homelab-alert` dieses Credential auswählen. Den Workflow veröffentlichen. Die Prüfung findet vor `Parse Alert` statt. `N8N_BLOCK_ENV_ACCESS_IN_NODE=true` beibehalten.
4. Via Flux die Alertmanager-Konfiguration ausrollen. Sie liest das Token aus `/etc/vm/secrets/alertmanager-n8n-webhook/token`. Bei Rotation beide Seiten gemeinsam aktualisieren.
5. Die nächste reguläre Ausführung in n8n bis zum letzten Node prüfen. HTTP 200 bestätigt nur die Annahme. Der optionale Befehl `just n8n-test-triage-webhook` löst eine echte Testnachricht aus.

Webhook 2.3 blendet den zur Anmeldung verwendeten Header in den Ausführungsdaten aus. Nach einem Wechsel von einer älteren Version das Token rotieren. Im produktiven Workflow erzeugt `Edit Fields` die gesamte JSON-Ausgabe mit `JSON.stringify`. Dadurch bleiben Anführungszeichen und Zeilenumbrüche der Modellantwort gültig.

## Workflow-Logik der Vorlage

1. **Webhook** prüft den Authorization-Header und empfängt die Alertmanager-Nutzdaten.
2. **Parse** extrahiert `alertname`, `severity`, Runbook, `homelab/auto_triage`.
3. **Resolved** → Telegram „behoben“, Ende.
4. **Firing** → LLM bewertet Handlungsbedarf (Runbook-Kontext im Prompt).
5. **Routing**
   - `no_action` / Lärm → nur Info-Telegram
   - `needs_human` → Telegram + Hinweis „Rückmeldung nötig“
   - `cannot_fix` → Telegram „Agent blockiert“
   - `automatable` + Allowlist + `homelab/auto_triage=true` → optional Remediation-HTTP → Telegram Ergebnis

### Auto-Fix-Allowlist (v1)

Nur diese Alertnamen dürfen **ohne deine Freigabe** eine Remediation-API aufrufen:

| Alert | Aktion (Beispiel) |
|-------|-------------------|
| `NtfyBridgeDown` | `kubectl rollout restart deployment/ntfy-bridge -n monitoring` |

Alles andere (CNPG, Node-Disk, Velero, …) → **nur** Telegram + LLM-Vorschlag, kein automatischer Cluster-Eingriff.

Label in VMRules setzen:

```yaml
labels:
  homelab/auto_triage: "true"   # nur wo Auto-Fix erlaubt ist
```

## Human-in-the-Loop (Phase 2)

Im importierten Workflow ist ein **Telegram-Reply**-Pfad vorbereitet (Node deaktiviert / Notiz):

- Inline-Buttons: `✅ Freigeben` / `❌ Ablehnen` / `📋 Details`
- n8n **Wait**-Node wartet auf Callback
- Freigabe → Remediation-Subworkflow

Aktivierung: Telegram-Trigger-Node + Bot-Webhook in n8n; siehe Kommentar im Workflow.

## KI-Agent „behebt Fehler“ — realistische Stufen

| Stufe | Was | Sicherheit |
|-------|-----|------------|
| **v1 (jetzt)** | LLM klassifiziert + Text an Telegram; Auto-Fix nur Allowlist | Niedriges Risiko |
| **v2** | Kleiner `homelab-remediation` Service im Cluster (JWT, Allowlist kubectl) | RBAC nur `monitoring` Namespace |
| **v3** | GitOps: Agent öffnet Forgejo-PR | Review vor Merge |

**Nicht empfohlen:** Vollautomatisches `kubectl` aus n8n mit Cluster-Admin — ein falscher Prompt kann mehr kaputt machen als der Ausfall.

## Phase 2: Remediation-API (optional)

Separater Deployment (noch nicht im Repo):

- POST `/v1/remediate` mit `{ "alertname", "action" }`
- Prüft JWT + Allowlist + Audit-Log
- Führt nur vordefinierte Actions aus

n8n-Node **Call Remediation** nutzt `REMEDIATION_URL` — solange leer, überspringt der Workflow den Schritt.

## Sicherheit

- Webhook-Secret rotieren, wenn geleakt.
- n8n nicht öffentlich ohne Auth (Reverse-Proxy, Netbird, Basic Auth).
- LLM-API-Keys nur in n8n Credentials, nicht in Git.
- Telegram-Chat-ID ist personenbezogen — nicht committen.

## Troubleshooting

| Symptom | Prüfung |
|---------|---------|
| Kein Telegram | n8n Execution Log; `TELEGRAM_CHAT_ID`; Bot gestartet (`/start`) |
| 401/403 Webhook | Header Auth, Bearer-Präfix und Token in beiden Systemen prüfen |
| Nur GitOps Remediation, keine Triage | Veröffentlichten Workflow, POST-Pfad und Ausführungen von `Cluster Triage` prüfen |
| Doppelte ntfy + n8n OK | `continue: true` auf Route `n8n-triage` |
| LLM Timeout | Modell/kürzerer Prompt; Ollama lokal |

## Referenzen

- Workflow: `apps/base/monitoring/n8n-workflows/`
- AM-Config: `apps/base/monitoring/vm-k8s-stack/helmrelease.yaml`
- P0-Regeln: `apps/base/monitoring/rules/platform-p0-vmrule.yaml`
- Plan: `KI-ALERT-PLAN.md` Phase 6
