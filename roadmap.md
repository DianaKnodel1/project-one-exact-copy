# 2. Instanz (frisch, ohne Altdaten)
- [x] Code übernommen
- [x] Datenbankstruktur eingespielt (ohne alte Daten)
- [ ] 5 öffentliche Dateiordner (Bilder/Logos) – von Arbeitsbereich-Regel blockiert
- [ ] Schlüssel für Resend, Stripe, ElevenLabs usw. hinterlegen
- [ ] Zeitgesteuerte Aufgaben für die neue Instanz einrichten
- [ ] Ersten Admin-Zugang anlegen

## Server-Aufbau (Reihenfolge)
1. [ ] Backend-Server: frisch einrichten, nur Schema übernehmen – wartet auf neue IP und Betriebssystem
2. [ ] Frontend-Server: Portal einrichten und mit dem neuen Backend verbinden – wartet auf Backend und neue Server-/Domain-Angaben
3. [ ] Backup-Server: Pull-Sicherung beider Server, Test-Sicherung + Wiederherstellung prüfen – wartet auf Backend/Frontend und neue Backup-IP
4. [ ] Platzierung der Zusatzdienste (Bot-Runner, Landing, Ident-Mirror, WebID-SIM) klären – keine weiteren Server voraussetzen
5. [ ] Schlüssel, zeitgesteuerte Aufgaben und Webhook-URLs auf die neue Instanz umstellen
