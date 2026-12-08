# Powertown – Komplett-Test (Punkt 9)

Mit erfundenen Daten und Florians eigener E-Mail-Adresse. Dauer ca. 20 Minuten.
Voraussetzung: `powertown_mail_automatik.sql` ausgeführt, Funktionen bereitgestellt (siehe unten), Vault-Geheimnis `powertown_cron_key` angelegt.

## Bereitstellen (nach Freigabe)
1. Sicherung anlegen (Daten + Struktur).
2. SQL Editor: `supabase/powertown_mail_automatik.sql` ausführen.
3. `scripts/sync-shared.sh` (kopiert `_shared/mail.ts` und `_shared/pt.ts` in die Funktionen).
4. Funktionen bereitstellen (alle ohne JWT-Prüfung, sie prüfen selbst):
   `powertown-intake`, `powertown-upload`, `powertown-confirm` (neu), `powertown-cron` (neu).
5. Erst danach den Branch `powertown-mailautomatik` live schalten (bestaetigen.html ruft jetzt `powertown-confirm` auf).

## Ablauf
| # | Schritt | Erwartung |
|---|---|---|
| 1 | MultiTool → Powertown → Einstellungen: Kundenmails **ein**, Formular **öffnen** | Beide Schalter zeigen AN/GEÖFFNET |
| 2 | Tarifcheck-Seite mit `?utm_source=instagram&reel=TEST` öffnen, Formular mit „Test Testmann“, PLZ 40212, eigene E-Mail, Kontaktweg E-Mail absenden | Erfolgsmeldung; Lead im MultiTool mit Quelle Instagram, Reel TEST; Einwilligungen einzeln gespeichert |
| 3 | Postfach prüfen | **Mail 1** von tarifcheck@ mit Knopf „Ja, die Anfrage ist von mir“; Verlauf: „Mail 1 gesendet“ |
| 4 | Knopf in Mail 1 | Bestätigungsseite; Status „wartet auf Abrechnung“; **Mail 2** mit Upload-Knopf |
| 5 | Upload-Seite: „Später nachreichen“ | **Mail 4** mit demselben Link; Hinweis „Kunde reicht später nach“ |
| 6 | Upload-Seite: Testfoto (JPG) hochladen, „Fertig – abschicken“ | Datei mit „Prüfung bestanden“; **Mail 3**; Status „Abrechnung eingegangen“ |
| 7 | Upload einer PDF mit JavaScript (Testdatei) | wird abgelehnt mit Hinweis „Bitte mach einfach ein Foto“ |
| 8 | Nach ≤ 10 Minuten | Sammel-Hinweis an Florian (nur Anfrage-Nummer, keine Namen) |
| 9 | Erinnerungen: zweiten Test-Lead bis Schritt 4, dann im SQL Editor `doi_confirmed_at` um 2 Tage bzw. 5 Tage zurücksetzen | **Mail 5** bzw. **Mail 6** mit gültigem Upload-Link (beim nächsten 10-Minuten-Lauf) |
| 10 | Im MultiTool alle Kontakt-Einwilligungen des Test-Leads widerrufen | **Mail 7** „Wir melden uns nicht mehr“; danach keine weiteren Mails |
| 11 | Formular **schließen**, Kundenmails **aus** (bis zur Freigabe), Test-Leads löschen | Seite meldet „noch nicht geöffnet“ |

## Kontrollen
- `select * from cron.job_run_details order by start_time desc limit 5;` – Läufe ohne Fehler
- `select kind, detail, created_at from powertown_action_log where kind = 'cron' order by created_at desc limit 5;`
- Kein Name/keine Telefonnummer in Funktions-Protokollen (Supabase → Edge Functions → Logs)
