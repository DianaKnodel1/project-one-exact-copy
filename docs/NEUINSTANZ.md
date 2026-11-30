# Neue, leere Instanz — 4 Server

```text
Server 1 — Frontend       190.97.165.55
Server 2 — Backend        190.97.165.82   portalfuermitarbeiter.com
Server 3 — Pull-Backup    190.97.165.56
Server 4 — Landing Page   190.97.165.80
```

Alle Server starten leer: neue Schlüssel, neue Datenbank, keine alten Benutzer
und keine alten Bewerbungen. Die bestehende Instanz in ihrem anderen Repository
wird nicht angerufen oder verändert. WebID, Bot-Runner und Ident-Mirror werden
vorerst nicht eingerichtet. `setup-all-in-one.sh` wird für diese Aufteilung nicht
verwendet.

## Datenfluss

- Die Backend-Domain `portalfuermitarbeiter.com` zeigt auf Server 2.
- Das Frontend erhält eine eigene Domain, die auf Server 1 zeigt.
- Landing-Seiten auf Server 4 senden Bewerbungen an den öffentlichen
  Bewerbungsendpunkt des Frontends. Das Frontend speichert sie im Backend.
  Bewerber müssen dafür nicht direkt mit der Backend-Domain verbunden werden.
- Nur Server 3 holt Sicherungen von den drei Produktionsservern ab. Kein
  Produktionsserver erhält SSH-Zugriff auf Server 3.

## Reihenfolge

1. Backend auf Server 2 installieren und prüfen.
2. Frontend auf Server 1 installieren und mit Server 2 verbinden.
3. Landing-Server auf Server 4 installieren und mit Server 1 verbinden.
4. Backup auf Server 3 für Server 1, 2 und 4 einrichten und testen.
5. Neue Anbieterschlüssel, Webhooks und automatische Aufgaben einrichten.

## Teil A — Backend auf Server 2

### Voraussetzungen

- Ubuntu 24.04 und root-SSH-Zugang sind vorhanden.
- Der A-Record von `portalfuermitarbeiter.com` zeigt auf `190.97.165.82`.
  Bei der ersten Prüfung zeigte die Domain noch auf `185.53.179.149`.
- Das Projekt dieser Instanz liegt auf Server 2 unter `/opt/apps/portal`.
- Für die Let's-Encrypt-Registrierung wird zunächst
  `admin@portalfuermitarbeiter.com` verwendet; das kann später geändert werden.

### Installation

```bash
ssh root@190.97.165.82
cd /opt/apps/portal
API_DOMAIN=portalfuermitarbeiter.com \
ADMIN_EMAIL=admin@portalfuermitarbeiter.com \
bash scripts/setup-backend-server.sh
```

Das Skript installiert Docker, nginx und den offiziellen Backend-Stack. Es
kopiert die Edge Functions, erzeugt neue Instanzschlüssel und spielt nur das
bereinigte leere Schema aus `drizzle/migrations` ein. Datenbank und Pooler sind
nur auf localhost erreichbar; öffentlich sind nur SSH, HTTP und HTTPS.

Die Abschlussprüfung verlangt mindestens 79 öffentliche Tabellen sowie genau
0 Benutzer, 0 Bewerbungen und 0 automatische Aufgaben. Private und öffentliche
Dateiordner werden auf diesem selbst gehosteten Backend neu angelegt.

Die neuen Schlüssel liegen ausschließlich in:

```text
/opt/supabase/.instance-secrets
```

Diese Datei mit root-Rechten sicher in einem Passwortmanager ablegen. Ihre
Werte nicht in Chat, Tickets oder öffentliche DNS-Einträge kopieren.

### Kontrolle

```bash
docker ps
curl -I https://portalfuermitarbeiter.com/auth/v1/health
docker exec supabase-db psql -U postgres -d postgres -tAc \
  "SELECT count(*) FROM pg_tables WHERE schemaname='public';"
```

Wenn HTTPS wegen eines noch nicht umgestellten DNS-Eintrags fehlschlägt, nach
der DNS-Änderung denselben Installationsbefehl erneut ausführen. Vorhandene
Instanzschlüssel und bereits angewandte Schema-Schritte werden wiederverwendet.

## Teil B — Frontend auf Server 1

Nach erfolgreichem Backend-Check erhält Server 1 eine eigene Frontend-Domain.
Beim Frontend-Setup werden die neue Backend-Adresse und die neuen Schlüssel aus
Server 2 hinterlegt. Erst danach Login, Registrierung und eine Testbewerbung
prüfen. Der erste Admin wird neu angelegt; kein alter Admin wird übernommen.

## Teil C — Landing Page auf Server 4

Nach dem Frontend-Setup wird der Landing-Server auf Server 4 installiert. Die
Landing-Domain und die neue Frontend-Adresse werden dabei hinterlegt. Danach
eine echte Testbewerbung über eine Landing-Seite absenden und im Admin-Portal
kontrollieren.

## Teil D — Pull-Backup auf Server 3

Die Vorlage `scripts/backup-orchestrator.neuinstanz.env.example` enthält bereits
die drei neuen Produktionsserver. Nach ihrer Installation:

```bash
ssh root@190.97.165.56
cd /opt/apps/portal
cp scripts/backup-orchestrator.neuinstanz.env.example \
  scripts/backup-orchestrator.env
bash scripts/install-backup-orchestrator.sh
bash scripts/backup-orchestrator.sh full
bash scripts/backup-status.sh
bash scripts/backup-verify.sh
```

Der öffentliche SSH-Schlüssel des Backup-Servers wird auf Server 1, 2 und 4
freigeschaltet. Umgekehrt wird kein Zugriff eingerichtet. Anschließend eine
Test-Wiederherstellung nach `docs/DISASTER-RECOVERY.md` durchführen.

## Teil E — Erst später aktivieren

Neue Resend-, Zahlungs-, Sprach- und DNS-Schlüssel werden einzeln sicher
hinterlegt. Webhook-Adressen zeigen ausschließlich auf die neue Instanz. Erst
danach werden Lead-Versand, Erinnerungen, Domain-Prüfung und andere automatische
Aufgaben eingerichtet und kontrolliert aktiviert.
