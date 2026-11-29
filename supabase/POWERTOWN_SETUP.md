# Powertown-CRM – Einrichtung (Entwurf, noch nicht live)

Nichts davon ist aktiv, bevor Florian es ausdrücklich freigibt. Stand: 29.11.2026, Fassung 2.

## Was dieser Branch enthält
| Teil | Datei | Zweck |
|---|---|---|
| Datenbank CRM | `supabase/powertown_leads.sql` | Leads mit Leadquelle, Qualität, 14 Status, Unterlagenstatus; Einwilligungsregister; Double-Opt-in; Upload-Links und Unterlagen; Benachrichtigungen; Kosten; Dashboard-Zahlen |
| Datenbank Wechselsperre | `supabase/wechselmeister_freigabe.sql` | Wechselfreigaben nach Gespräch; Sperre für Wechselmeister-Aufträge und Powertown-Abschlüsse; V1-Dauervollmacht abgeschaltet |
| Formular-Eingang | `supabase/functions/powertown-intake/` | Prüft Anfragen, legt Lead und jede Einwilligung einzeln an, Dubletten-, Spam- und Ratenschutz |
| Tarifcheck-Seite | `tarifcheck/index.html` | Landingpage; Datenschutz-Kenntnisnahme und Kontakt-Einwilligung jetzt getrennt |
| Tests | `supabase/tests/` | 67 automatische Prüfungen gegen eine lokale Datenbank (nicht in Supabase ausführen) |

## Regeln, die die Datenbank erzwingt (auch für Admins)
- Nur Admins sehen Powertown-Leads. Zuständig kann nur ein Admin sein (Standard: Florian). Keine automatische Verteilung.
- Kontakt per Telefon, WhatsApp oder E-Mail lässt sich nur eintragen, wenn eine gültige Einwilligung für genau diesen Weg vorliegt. Für Telefon zusätzlich bestätigter Double-Opt-in (abschaltbar nur in den Einstellungen). Jede Verwendung wird an der Einwilligung vermerkt.
- Einwilligungen sind unveränderlich; Widerruf nur über eine Funktion; Aufbewahrung 5 Jahre (§ 7a UWG), auch wenn der Lead gelöscht wird.
- „Bereit zur Beratung“ nur mit bestätigtem Double-Opt-in, vollständigen Unterlagen und gültiger Kontakt-Einwilligung.
- „Vertrag abgeschlossen“ (Powertown) und „übermittelt/aktiv“ (Wechselmeister) nur mit einer Wechselfreigabe, die nach einem dokumentierten Gespräch angelegt und vom Kunden selbst bestätigt wurde (E-Mail-Link oder Unterschrift), für genau diesen Tarif, nicht widerrufen, nur einmal nutzbar.
- Neue Dauervollmachten (V1, automatischer Wechsel bei Schweigen) werden abgelehnt.
- Upload- und Bestätigungslinks: nur der Hash wird gespeichert. Upload-Links gelten 7 Tage, sind widerrufbar und nach „Fertig“ deaktiviert; nur PDF, JPG, PNG, HEIC bis 15 MB.
- Benachrichtigungen enthalten nur die Lead-Referenz, keine Namen oder Telefonnummern.

## Noch offen (nächste Schritte)
1. MultiTool-Oberfläche auf die neuen Status umbauen: Kanban und Tabelle, Einwilligungen, Upload-Link, Wechselfreigabe, Dashboard. Die heutige Oberfläche im Reiter „Powertown“ nutzt noch die alten Status.
2. Edge Function für den Upload (Kundenseite) und für die Bestätigungsseiten (Double-Opt-in, Wechselfreigabe).
3. Mailversand (Double-Opt-in, Upload-Link, Benachrichtigungen an Florian) über Microsoft 365 – Kosten vorher klären.
4. Tägliche Aufgaben (Fristen, Rückrufe, Löschfrist): pg_cron ist nicht installiert; bis dahin per Knopf.
5. Schadsoftwareprüfung für hochgeladene Dateien: noch keine; Dateien bleiben bis zur Prüfung auf „ausstehend“.
6. Edge Function `wechselmeister-sync` liegt nicht im Repository. Sie muss vor jeder Übermittlung `wm_transfer_allowed(order_id)` prüfen (die Datenbank sperrt den Statuswechsel ohnehin).

## Inbetriebnahme (erst nach Freigabe)
1. Sicherung anlegen (Daten + Struktur, wie am 29.11.2026).
2. Supabase → SQL Editor: zuerst `supabase/powertown_leads.sql`, dann `supabase/wechselmeister_freigabe.sql` (beide dürfen mehrfach laufen).
3. In `powertown_settings` die eigene Nutzer-ID als `owner_id` eintragen.
4. Edge Function bereitstellen: `supabase functions deploy powertown-intake --no-verify-jwt`; Secrets `ALLOWED_ORIGINS`, `IP_HASH_SALT` (nie ins Repository).
5. Texte (Einwilligungen, Datenschutz, Wechselauftrag) juristisch freigeben lassen.
6. End-to-End-Test mit erfundenen Daten, danach erst Link in die Instagram-Bio.

## Tests lokal ausführen
```
psql -d test -f supabase/tests/_supabase_stub.sql
psql -d test -f <Wechselmeister-Tabellen aus der Sicherung>
psql -d test -f supabase/powertown_leads.sql
psql -d test -f supabase/wechselmeister_freigabe.sql
psql -d test -f supabase/tests/powertown_crm_test.sql
```
