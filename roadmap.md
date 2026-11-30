# 2. Instanz (frisch, ohne Altdaten)
- [x] Code übernommen
- [x] Datenbankstruktur eingespielt (ohne alte Daten)
- [ ] 5 öffentliche Dateiordner (Bilder/Logos) – von Arbeitsbereich-Regel blockiert
- [ ] Schlüssel für Resend, Stripe, ElevenLabs usw. hinterlegen
- [ ] Zeitgesteuerte Aufgaben für die neue Instanz einrichten
- [ ] Ersten Admin-Zugang anlegen

## Server-Aufbau (Reihenfolge)
1. [x] Server 2 – Backend (190.97.165.82, portalfuermitarbeiter.com): installiert, HTTPS aktiv, 76 Tabellen, keine Daten, Cron aus
2. [ ] Server 1 – Frontend (190.97.165.55): Portal einrichten und mit dem neuen Backend verbinden – eigene Frontend-Domain auf 190.97.165.55 noch nötig; Landing-Bewerbungen laufen über das Frontend ins Backend
3. [ ] Server 4 – Landing Page (190.97.165.80): Landing-Server einrichten und mit dem neuen Backend verbinden – wartet auf Domain
4. [ ] Server 3 – Backup (190.97.165.56): Pull-Sicherung von Backend, Frontend und Landing Page; Test-Sicherung und Wiederherstellung prüfen – wartet auf alle Produktionsserver
5. [ ] Schlüssel, zeitgesteuerte Aufgaben und Webhook-URLs auf die neue Instanz umstellen

WebID, Bot-Runner und Ident-Mirror werden vorerst nicht eingerichtet.
