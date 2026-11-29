# 2. Instanz (frisch, ohne Altdaten)
- [x] Code übernommen
- [x] Datenbankstruktur eingespielt (ohne alte Daten)
- [ ] 5 öffentliche Dateiordner (Bilder/Logos) – von Arbeitsbereich-Regel blockiert
- [ ] Schlüssel für Resend, Stripe, ElevenLabs usw. hinterlegen
- [ ] Zeitgesteuerte Aufgaben für die neue Instanz einrichten
- [ ] Ersten Admin-Zugang anlegen

## Server-Aufbau (Reihenfolge)
1. [ ] Server 2 – Backend: frisch einrichten, nur Schema übernehmen – wartet auf IP-Adresse und Betriebssystem
2. [ ] Server 1 – Frontend: Portal einrichten und mit dem neuen Backend verbinden – wartet auf Backend sowie Server-/Domain-Angaben
3. [ ] Server 4 – Landing Page: Landing-Server einrichten und mit dem neuen Backend verbinden – wartet auf IP-Adresse und Domain
4. [ ] Server 3 – Backup: Pull-Sicherung von Backend, Frontend und Landing Page; Test-Sicherung und Wiederherstellung prüfen – wartet auf alle Produktionsserver und Backup-IP
5. [ ] Schlüssel, zeitgesteuerte Aufgaben und Webhook-URLs auf die neue Instanz umstellen

WebID, Bot-Runner und Ident-Mirror werden vorerst nicht eingerichtet.
