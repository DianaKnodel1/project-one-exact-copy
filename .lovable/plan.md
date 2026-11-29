# Projekt 1:1 übernehmen

Das hochgeladene Projekt (Bewerber-/Mitarbeiter-Portal mit Postfach, Lead-Versand, Website-Themes, Terminbuchung, KI-Interview, Vertragsunterschrift) wird vollständig in dieses Projekt übernommen – gleiche Seiten, gleiches Design, gleiche Funktionen.

## Was passiert

1. Lovable Cloud aktivieren (Datenbank, Anmeldung, Dateispeicher).
2. Den kompletten App-Code übernehmen: alle 91 Seiten, Komponenten, Bilder, Logos, Themes und Einstellungen. Die festgelegten Versionen dieses Projekts bleiben erhalten.
3. Die Datenbankstruktur aus allen Migrationen neu aufbauen (30 reguläre + 158 manuelle Migrationen, in Reihenfolge), inklusive Rollen, Zugriffsregeln, Echtzeit-Chat und Dateispeicher-Ordnern.
4. Öffentliche Adressen beibehalten: Bewerbungs-, Buchungs-, Kontakt- und Chat-Endpunkte, Resend- und Calendly-Webhooks sowie die zeitgesteuerten Aufgaben (Lead-Versand, automatische Zuweisung, Domain-Prüfung, SMS-Abfrage, Erinnerungen).
5. Externe Dienste behalten: Resend (Mails), Stripe, ElevenLabs (Sprache), Cloudflare, Calendly, KI-Funktionen. Die nötigen Schlüssel werden später sicher im Chat abgefragt – niemals in den Chat einfügen.
6. Prüfen: App startet fehlerfrei, wichtige Seiten laden, Anmeldung, eine Bewerbung anlegen/lesen/ändern/löschen.

## Benutzer und Daten

Datenbank und Benutzer ziehen in Lovable Cloud um. Bestehende Benutzer behalten ihre Profile und Daten; beim ersten Besuch bestätigen sie ihre E-Mail und wählen ein neues Passwort. Alte Passwörter und Sitzungen werden nicht übernommen.

Die ZIP-Datei enthält keine Datensätze. Die Vorschau startet daher leer; danach bitte ich um CSV/JSON-Exporte der Tabellen und Benutzer.

## Nicht Teil dieser App

Die separaten Server-Programme (bot-runner, landing-server, ident-mirror-server, webid-sim-server) laufen auf eigenen Servern und nicht in Lovable. Sie werden als Dateien mitgenommen, müssen aber auf die neue Adresse umgestellt werden (Umstellung am Ende).

## Technische Details

- Ledger zuerst unter `.lovable/migrate-external-project/ledger.json`.
- `.env` aus dem Archiv wird ignoriert; Laufzeitvariablen des alten Supabase (`SUPABASE_URL`, Service-Key, `DATABASE_URL`, `JWT_SECRET`) werden durch Cloud ersetzt.
- Edge Functions unter `supabase/functions/` (Mail-Versand, Erinnerungen) werden übernommen bzw. auf die bestehenden Server-Routen abgebildet.
- Auth-Zuordnung alte→neue Benutzer-IDs serverseitig, Freischaltung erst nach verifizierter E-Mail.
- AGENTS.md und Projektregeln des Quellprojekts werden übernommen.
