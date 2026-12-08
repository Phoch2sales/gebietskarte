-- =====================================================================================================
-- Powertown – Mail-Automatik, Benachrichtigungen, Zeitplan, Upload-Prüfung   (Stand 08.12.2026, ENTWURF)
-- Erst nach Florians Freigabe im Supabase SQL Editor ausführen (vorher Sicherung). Darf mehrfach laufen.
-- =====================================================================================================

-- 1) Schalter und Einstellungen ------------------------------------------------------------------------
alter table public.powertown_settings
  add column if not exists mail_customers boolean not null default false,  -- Kundenmails (1–7) erst nach juristischer Freigabe einschalten
  add column if not exists notify_florian boolean not null default true,   -- Benachrichtigungen an Florian (nur Anfrage-Nummer, keine Namen)
  add column if not exists notify_email   text check (notify_email is null or notify_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  add column if not exists cron_last_daily date;                           -- letzter Tageslauf (Fristen, Löschung)

-- 2) Upload-Link verschlüsselt aufbewahren, damit die Erinnerungen (Mail 5/6) denselben Link enthalten können.
--    Verschlüsselt mit einem Schlüssel, den nur die Edge Functions kennen (abgeleitet vom Service-Schlüssel).
alter table public.powertown_upload_links add column if not exists token_enc text;

-- 3) Ereignisart „mail“ für das Protokoll jeder Kundenmail
alter table public.powertown_lead_events drop constraint if exists powertown_lead_events_kind_check;
alter table public.powertown_lead_events add constraint powertown_lead_events_kind_check
  check (kind in ('eingang','erneute_anfrage','status','kontakt','beratung','notiz','export','doi','upload','einwilligung','widerruf','mail'));

-- 4) Prüfergebnis der Upload-Prüfung festhalten
alter table public.powertown_documents add column if not exists scan_note text check (scan_note is null or length(scan_note) <= 300);

-- 5) Zeitplan: alle 10 Minuten die Edge Function powertown-cron aufrufen ------------------------------------
--    Voraussetzung (einmalig, von Florian): im Supabase-Dashboard unter Project Settings → Vault ein Geheimnis
--    mit dem Namen  powertown_cron_key  anlegen. Inhalt: der Service-Role-Schlüssel des Projekts
--    (Project Settings → API Keys → secret/service_role). Der Schlüssel steht danach nur im Vault, nicht in diesem Skript.
create extension if not exists pg_cron;
create extension if not exists pg_net;

select cron.unschedule('powertown-cron') where exists (select 1 from cron.job where jobname = 'powertown-cron');
select cron.schedule('powertown-cron', '*/10 * * * *', $job$
  select net.http_post(
    url     := 'https://exffdaiwysgcjinjkkfb.supabase.co/functions/v1/powertown-cron',
    headers := jsonb_build_object(
                 'Content-Type', 'application/json',
                 'Authorization', 'Bearer ' || (select decrypted_secret from vault.decrypted_secrets where name = 'powertown_cron_key')),
    body    := '{"run":"zeitplan"}'::jsonb,
    timeout_milliseconds := 30000);
$job$);

-- Prüfen:  select * from cron.job;   select * from cron.job_run_details order by start_time desc limit 10;
-- Abschalten: select cron.unschedule('powertown-cron');

-- 6) Antworten der Kunden im Postfach tarifcheck@ lesen und zuordnen ---------------------------------------
--    Voraussetzung in Microsoft 365 (einmalig, von Florian): der Entra-App „P2 Supabase Mailversand“ zusätzlich die
--    Exchange-Rolle „Application Mail.Read“ geben – mit demselben Bereich „Nur Tarifcheck“ (siehe POWERTOWN_SETUP.md).
alter table public.powertown_settings
  add column if not exists mail_inbox       boolean not null default false,  -- Antworten automatisch zuordnen
  add column if not exists inbox_checked_at timestamptz;                      -- bis hierhin wurde das Postfach gelesen

alter table public.powertown_notifications drop constraint if exists powertown_notifications_kind_check;
alter table public.powertown_notifications add constraint powertown_notifications_kind_check check (kind in (
  'neue_anfrage','doi_bestaetigt','abrechnung_eingegangen','abrechnung_spaeter','abrechnung_fehlt','beratungsbereit',
  'rueckruf_faellig','frist','wiedervorlage','widerruf','antwort','antwort_unbekannt'));
