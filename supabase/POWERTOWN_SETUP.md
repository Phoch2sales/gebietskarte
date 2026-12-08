# Powertown-CRM – Einrichtung

**Stand 01.12.2026: technisch eingerichtet, für Kunden geschlossen.**
- Datenbank: `powertown_leads.sql` und `wechselmeister_freigabe.sql` ausgeführt (Sicherung vorher: Daten + Struktur, 01.12.2026).
- Edge Functions: `powertown-intake`, `powertown-upload`, `admin-user-access` bereitgestellt; `wechselmeister-sync` prüft vor jeder Übermittlung `wm_transfer_allowed`.
- Secrets: `ALLOWED_ORIGINS`, `IP_HASH_SALT` gesetzt.
- MultiTool (main) aktualisiert.
- Systemtest mit erfundenem Kunden von Anfrage bis Abschluss bestanden; Testdaten entfernt.
- **Tarifcheck-Formular geschlossen** (`powertown_settings.intake_open = false`). Öffnen erst nach juristischer Freigabe: MultiTool → Powertown → Einstellungen.

## Was dieser Branch enthält
| Teil | Datei | Zweck |
|---|---|---|
| Datenbank CRM | `supabase/powertown_leads.sql` | Leads mit Leadquelle, Qualität, 14 Status, Unterlagenstatus; Einwilligungsregister; Double-Opt-in; Upload-Links und Unterlagen; Benachrichtigungen; Kosten; Dashboard-Zahlen |
| Datenbank Wechselsperre | `supabase/wechselmeister_freigabe.sql` | Wechselfreigaben nach Gespräch; Sperre für Wechselmeister-Aufträge und Powertown-Abschlüsse; V1-Dauervollmacht abgeschaltet |
| Formular-Eingang | `supabase/functions/powertown-intake/` | Prüft Anfragen, legt Lead und jede Einwilligung einzeln an, Dubletten-, Spam- und Ratenschutz |
| Tarifcheck-Seite | `tarifcheck/index.html` | Landingpage; Datenschutz-Kenntnisnahme und Kontakt-Einwilligung jetzt getrennt |
| Bestätigungsseiten | `tarifcheck/bestaetigen.html`, `tarifcheck/freigabe.html` | Kunde bestätigt seine Anfrage (Double-Opt-in) bzw. den Wechselauftrag für genau einen Tarif; Widerruf per Link |
| Oberfläche | `index.html`, Reiter „Powertown“ | Eingang mit Hinweisen, Übersicht nach Status, Tabelle, Rückrufe & Fristen, Auswertung, Einstellungen; Detail mit Einwilligungen, Unterlagen, Wechselfreigabe (Link oder Unterschrift), Übergabe-Paket fürs Partnerportal, Abschlüsse |
| Abschlüsse | `powertown_contracts` (in `wechselmeister_freigabe.sql`) | Partner (Stromkreis, 4Motions, sonstige), Vertragsnummer, Laufzeit, Provision; Laufzeitende setzt die Wiedervorlage für den nächsten Wechsel |
| Tests | `supabase/tests/` | 80 automatische Prüfungen gegen eine lokale Datenbank (nicht in Supabase ausführen) |

## Regelfall beim Abschluss
Florian berät am Telefon, ist dabei im Portal (Stromkreis oder 4Motions) eingeloggt und löst dort die kontaktlose Unterschrift aus. Der Kunde unterschreibt den Liefervertrag selbst; P² braucht dafür keine Vollmacht. Im MultiTool: „Kundendaten kopieren“ → im Portal abschließen → „Abschluss erfassen“ mit Portal, Auftragsnummer, Zeitpunkt der Unterschrift, Tarif, Gesprächsnotiz (optional PDF des Vertrags). Freigabe per Link oder Unterschrift auf einem P²-Gerät bleiben als Ausnahmen.

## Regeln, die die Datenbank erzwingt (auch für Admins)
- Nur Admins sehen Powertown-Leads. Zuständig kann nur ein Admin sein (Standard: Florian). Keine automatische Verteilung.
- Kontakt per Telefon, WhatsApp oder E-Mail lässt sich nur eintragen, wenn eine gültige Einwilligung für genau diesen Weg vorliegt. Für Telefon zusätzlich bestätigter Double-Opt-in (abschaltbar nur in den Einstellungen). Jede Verwendung wird an der Einwilligung vermerkt.
- Einwilligungen sind unveränderlich; Widerruf nur über eine Funktion; Aufbewahrung 5 Jahre (§ 7a UWG), auch wenn der Lead gelöscht wird.
- „Bereit zur Beratung“ nur mit bestätigtem Double-Opt-in, vollständigen Unterlagen und gültiger Kontakt-Einwilligung.
- Ein Abschluss beim Partner lässt sich nur mit bestätigter Freigabe dieses Kunden und genau diesem Versorger/Tarif erfassen; Abschlüsse werden nicht gelöscht, nur storniert.
- „Vertrag abgeschlossen“ (Powertown) und „übermittelt/aktiv“ (Wechselmeister) nur mit einer Wechselfreigabe, die nach einem dokumentierten Gespräch angelegt und vom Kunden selbst bestätigt wurde (E-Mail-Link oder Unterschrift), für genau diesen Tarif, nicht widerrufen, nur einmal nutzbar.
- Neue Dauervollmachten (V1, automatischer Wechsel bei Schweigen) werden abgelehnt.
- Upload- und Bestätigungslinks: nur der Hash wird gespeichert. Upload-Links gelten 7 Tage, sind widerrufbar und nach „Fertig“ deaktiviert; nur PDF, JPG, PNG, HEIC bis 15 MB.
- Benachrichtigungen enthalten nur die Lead-Referenz, keine Namen oder Telefonnummern.

## Noch offen (nächste Schritte)
1. Upload: `tarifcheck/upload.html` + Edge Function `powertown-upload` (Dateityp am Inhalt geprüft, PDFs mit JavaScript abgelehnt) – bereitstellen mit `supabase functions deploy powertown-upload --no-verify-jwt`.
2. Schnittstelle zu Stromkreis / 4Motions: bis dahin Übergabe-Paket (kopieren) und Abschluss von Hand erfassen; API oder Datei-Import, sobald der Partner eine Beschreibung liefert.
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

## Mailversand (Stand 01.12.2026)
- Absender: `tarifcheck@phoch2sales.de` (freigegebenes Postfach, Microsoft 365).
- Entra-App „P2 Supabase Mailversand“ (Client-ID `bd7f4002-68e9-4d65-bf67-d1c801f45524`), **ohne** Mail.Send in Entra.
- Exchange-RBAC für Anwendungen: Bereich „Nur Tarifcheck“ + Rolle „Application Mail.Send“ → App darf **nur** von tarifcheck@ senden (Test: tarifcheck True, Admin-Postfach False). Skript: `P2_Mailversand_einschraenken.ps1`.
- Supabase-Secrets (von Florian gesetzt): `MS_TENANT_ID`, `MS_CLIENT_ID`, `MS_CLIENT_SECRET` (läuft nach 24 Monaten ab → Ende 2028 erneuern), `MS_SENDER`.
- Edge Function `powertown-mail` (JWT-Prüfung aus, prüft selbst auf aktiven Admin): bisher nur Aktion `test` → Testmail an die eigene Adresse. Erfolgreich getestet am 01.12.2026.
- Kunden-Mails (DOI-Link, Upload-Link, Erinnerungen) erst nach juristischer Freigabe der Texte.

## Mail-Automatik (Stand 08.12.2026, vorbereitet im Branch `powertown-mailautomatik`)
- SQL: `supabase/powertown_mail_automatik.sql` (Schalter, Zeitplan pg_cron alle 10 Minuten, Upload-Link verschlüsselt, Antworten zuordnen).
- Neue Funktionen: `powertown-confirm` (Bestätigung + Mail 2), `powertown-cron` (Erinnerungen, Widerruf-Mail, Hinweise an Florian, Postfach lesen). Geändert: `powertown-intake` (Mail 1), `powertown-upload` (Mail 3/4, erweiterte Inhaltsprüfung).
- Vor dem Bereitstellen `scripts/sync-shared.sh` ausführen (kopiert `_shared/*.ts` in die Funktionen).
- Vault-Geheimnis `powertown_cron_key` = Service-Role-Schlüssel (Florian trägt ein).
- Alle Schalter stehen auf AUS: Kundenmails, Antworten zuordnen. Hinweise an Florian: AN.
- Antworten lesen – Exchange Online PowerShell (Florian, einmalig; gleiche App und gleicher Bereich wie beim Senden):
  `New-ManagementRoleAssignment -App <ServicePrincipal-ID der App "P2 Supabase Mailversand"> -Role "Application Mail.Read" -CustomResourceScope "Nur Tarifcheck"`
  Test: `Test-ServicePrincipalAuthorization -Identity <ServicePrincipal-ID> -Resource tarifcheck@phoch2sales.de` → Mail.Read True; Admin-Postfach → False.
- Testplan: `supabase/tests/powertown_komplett_test.md`.
