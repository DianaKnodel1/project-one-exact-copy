# 2. Instanz (frisch, ohne Altdaten)
- [x] Code übernommen
- [x] Datenbankstruktur eingespielt (ohne alte Daten)
- [ ] 5 öffentliche Dateiordner (Bilder/Logos) – von Arbeitsbereich-Regel blockiert
- [ ] Schlüssel für Resend, Stripe, ElevenLabs usw. hinterlegen
- [ ] Zeitgesteuerte Aufgaben für die neue Instanz einrichten
- [ ] Ersten Admin-Zugang anlegen

## Server-Aufbau (Reihenfolge)
1. [ ] Hauptserver: Backend + Portal + WebID in einem Durchlauf (`scripts/setup-all-in-one.sh`)
2. [ ] Backup-Server: einrichten, Test-Sicherung + Wiederherstellung prüfen
3. [ ] Sonder-Server: Bot-Runner, Landing-Server, Ident-Mirror, WebID-SIM
4. [ ] Schlüssel, zeitgesteuerte Aufgaben und Webhook-URLs auf die neue Instanz umstellen
