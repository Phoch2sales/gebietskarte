-- Lokaler Test für powertown_leads.sql und wechselmeister_freigabe.sql (NICHT in Supabase ausführen).
-- Aufruf: psql -d <testdb> -f _supabase_stub.sql, Wechselmeister-Tabellen, beide Skripte, dann diese Datei.
\set ON_ERROR_STOP 1
set client_min_messages = warning;
create schema if not exists t;
create table if not exists t.results (n serial, name text, ok boolean, detail text);
truncate t.results;
create table if not exists t.vars (k text primary key, v text);
truncate t.vars;

-- Führt SQL als Rolle/Nutzer aus; gibt Fehlermeldung oder 'OK:<ergebnis>' zurück
create or replace function t.run(p_sql text, p_role text default 'postgres', p_uid uuid default null, p_service boolean default false)
returns text language plpgsql as $$
declare r text;
begin
  perform set_config('request.jwt.claim.sub', coalesce(p_uid::text, ''), true);
  perform set_config('request.jwt.claim.role', case when p_service then 'service_role' else p_role end, true);
  perform set_config('role', p_role, true);
  begin
    execute p_sql into r;
    perform set_config('role', 'postgres', true);
    return 'OK:' || coalesce(r, '');
  exception when others then
    perform set_config('role', 'postgres', true);
    return 'ERR:' || sqlerrm;
  end;
end $$;
create or replace function t.check(p_name text, p_got text, p_expect text) returns void language plpgsql as $$
begin
  insert into t.results (name, ok, detail) values (p_name, coalesce(p_got like p_expect, false), p_got);
end $$;

-- Testnutzer
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'florian@test'), ('00000000-0000-0000-0000-00000000000b', 'vertreter@test')
on conflict do nothing;
insert into public.profiles (id, email, role) values
  ('00000000-0000-0000-0000-00000000000a', 'florian@test', 'admin'), ('00000000-0000-0000-0000-00000000000b', 'vertreter@test', 'member')
on conflict do nothing;
update public.powertown_settings set owner_id = '00000000-0000-0000-0000-00000000000a' where id = 1;

\set A '''00000000-0000-0000-0000-00000000000a'''
\set M '''00000000-0000-0000-0000-00000000000b'''

-- 1 Lead über die Service-Rolle anlegen (wie powertown-intake)
select t.check('01 Service legt Lead an', t.run($q$ insert into public.powertown_leads (name, phone, email, zip, contact_pref, source, dedupe_key, request_id)
  values ('Erika Test', '+4917612345678', 'erika@test.de', '40212', 'telefon', 'powertown_instagram', '+4917612345678', gen_random_uuid()) returning id::text $q$, 'service_role', null, true), 'OK:%');
insert into t.vars select 'lead', id::text from public.powertown_leads where name = 'Erika Test';
select t.check('02 Zuständig automatisch Florian', (select owner_id::text from public.powertown_leads where name = 'Erika Test'), '00000000-0000-0000-0000-00000000000a');
select t.check('03 Benachrichtigung neue Anfrage', (select count(*)::text from public.powertown_notifications where kind = 'neue_anfrage'), '1');
select t.check('04 Anonym liest nichts', t.run('select count(*)::text from public.powertown_leads', 'anon'), 'ERR:permission denied%');
select t.check('05 Vertreter sieht keine Leads', t.run('select count(*)::text from public.powertown_leads', 'authenticated', :M), 'OK:0');
select t.check('06 Admin sieht Lead', t.run('select count(*)::text from public.powertown_leads', 'authenticated', :A), 'OK:1');
select t.check('07 Zuweisung an Vertreter verboten', t.run(format('update public.powertown_leads set owner_id = %L where id = %L returning 1', '00000000-0000-0000-0000-00000000000b', (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%nur dem Geschäftsführer%');

-- Einwilligungen aus dem Formular (Service-Rolle)
select t.run(format($q$ insert into public.powertown_consents (lead_id, lead_ref, subject, kind, text_version, method, source)
  select id, ref, jsonb_build_object('name', name, 'phone', phone), k, 'pt-kontakt-2026-11-22', 'formular', 'Tarifcheck'
  from public.powertown_leads, unnest(array['datenschutz_kenntnis','telefon_beratung','email_kontakt']) k where id = %L returning 1 $q$, (select v from t.vars where k = 'lead')), 'service_role', null, true);
select t.check('08 Anruf vor Double-Opt-in gesperrt', t.run(format($q$ insert into public.powertown_lead_events (lead_id, kind, channel) values (%L, 'kontakt', 'telefon') returning 1 $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%Keine gültige Einwilligung%');
select t.check('09 WhatsApp ohne Einwilligung gesperrt', t.run(format($q$ insert into public.powertown_lead_events (lead_id, kind, channel) values (%L, 'kontakt', 'whatsapp') returning 1 $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%Keine gültige Einwilligung%');

-- Double-Opt-in
select t.check('10 Vertreter darf keinen DOI-Link erzeugen', t.run(format('select public.powertown_issue_doi(%L)', (select v from t.vars where k = 'lead')), 'authenticated', :M), 'ERR:%nur Admin%');
insert into t.vars select 'doi', substr(t.run(format('select public.powertown_issue_doi(%L)', (select v from t.vars where k = 'lead')), 'authenticated', :A), 4);
select t.check('11 Nur Hash gespeichert', (select (doi_token_hash <> (select v from t.vars where k = 'doi'))::text from public.powertown_leads where name = 'Erika Test'), 'true');
select t.check('12 Status DOI ausstehend', (select status from public.powertown_leads where name = 'Erika Test'), 'doi_ausstehend');
select t.check('13 Falscher Schlüssel', t.run($q$ select public.powertown_confirm_doi(repeat('a', 64))::text $q$, 'anon'), 'OK:{"ok": false}');
insert into t.vars select 'up0', substr(t.run(format($q$ select public.powertown_confirm_doi(%L)->>'upload' $q$, (select v from t.vars where k = 'doi')), 'anon'), 4);
select t.check('14 Bestätigung anonym liefert Upload-Link', (select v from t.vars where k = 'up0'), '________________________________________________________________');
select t.check('14a Rechnung später', t.run(format($q$ select public.powertown_upload_later(%L)->>'ok' $q$, (select v from t.vars where k = 'up0')), 'service_role', null, true), 'OK:true');
select t.check('14b Hinweis Rechnung später', (select count(*)::text from public.powertown_notifications where kind = 'abrechnung_spaeter'), '1');
select t.check('15 Schlüssel nur einmal', t.run(format('select public.powertown_confirm_doi(%L)::text', (select v from t.vars where k = 'doi')), 'anon'), 'OK:{"ok": false}');
select t.check('16 Status wartet auf Abrechnung', (select status from public.powertown_leads where name = 'Erika Test'), 'wartet_abrechnung');
select t.check('17 Einwilligungen bestätigt', (select count(*)::text from public.powertown_consents where confirmed_at is not null and confirm_method = 'doi_email'), '3');
select t.check('18 Anruf nach DOI erlaubt', t.run(format($q$ insert into public.powertown_lead_events (lead_id, kind, channel) values (%L, 'kontakt', 'telefon') returning consent_id::text $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'OK:________-%');
select t.check('19 Verwendung vermerkt', (select (last_used_at is not null)::text from public.powertown_consents where kind = 'telefon_beratung'), 'true');
select t.check('20 Kontaktzähler', (select contact_count::text from public.powertown_leads where name = 'Erika Test'), '1');
select t.check('21 Beratungsbereit ohne Unterlagen gesperrt', t.run(format($q$ update public.powertown_leads set status = 'bereit_beratung' where id = %L returning 1 $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%Unterlagen vollständig%');

-- Upload-Link
insert into t.vars select 'up', substr(t.run(format('select public.powertown_create_upload_link(%L)', (select v from t.vars where k = 'lead')), 'authenticated', :A), 4);
select t.check('22 Anonym kann Upload nicht registrieren', t.run(format($q$ select public.powertown_upload_register(%L, 'x/a.pdf', 'application/pdf', 1000, 'abc')::text $q$, (select v from t.vars where k = 'up')), 'anon'), 'ERR:permission denied%');
select t.check('23 Falscher Dateityp abgelehnt', t.run(format($q$ select public.powertown_upload_register(%L, 'x/a.exe', 'application/x-msdownload', 1000, 'abc')::text $q$, (select v from t.vars where k = 'up')), 'service_role', null, true), 'ERR:%check constraint%');
select t.check('24 Upload registriert', t.run(format($q$ select public.powertown_upload_register(%L, 'x/a.pdf', 'application/pdf', 1000, 'abc')::text $q$, (select v from t.vars where k = 'up')), 'service_role', null, true), 'OK:{"ok": true%');
select t.check('25 Status Abrechnung eingegangen', (select status || '/' || docs_status from public.powertown_leads where name = 'Erika Test'), 'abrechnung_eingegangen/teilweise');
select t.check('26 Upload fertig', t.run(format('select public.powertown_upload_finish(%L)::text', (select v from t.vars where k = 'up')), 'service_role', null, true), 'OK:{"ok": true, "files": 1}');
select t.check('27 Link danach ungültig', t.run(format('select coalesce(public.powertown_upload_check(%L)::text, %L)', (select v from t.vars where k = 'up'), 'ungueltig'), 'service_role', null, true), 'OK:ungueltig');
select t.check('28 Benachrichtigung Abrechnung', (select count(*)::text from public.powertown_notifications where kind = 'abrechnung_eingegangen'), '1');

-- Beratungsbereit, Abschluss nur mit Freigabe
select t.check('29 Beratungsbereit mit allem erlaubt', t.run(format($q$ update public.powertown_leads set docs_status = 'vollstaendig', status = 'bereit_beratung' where id = %L returning status $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'OK:bereit_beratung');
select t.check('30 Abschluss ohne Freigabe gesperrt', t.run(format($q$ update public.powertown_leads set status = 'abgeschlossen' where id = %L returning 1 $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%bestätigten Wechselfreigabe%');
select t.check('31 Abschluss ohne Freigabe auch für Datenbank-Admin gesperrt', t.run(format($q$ update public.powertown_leads set status = 'abgeschlossen' where id = %L returning 1 $q$, (select v from t.vars where k = 'lead'))), 'ERR:%bestätigten Wechselfreigabe%');
select t.check('32 Freigabe ohne Gesprächsnotiz abgelehnt', t.run(format($q$ select public.wm_approval_create(null, %L, '{"provider":"Testwerk","name":"Öko 24"}', now(), 'telefon', 'kurz', 'V2-2026-12')::text $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%check constraint%');
select t.check('33 Vertreter darf keine Freigabe anlegen', t.run(format($q$ select public.wm_approval_create(null, %L, '{"provider":"Testwerk","name":"Öko 24"}', now(), 'telefon', 'Kunde wünscht Öko 24 nach Vergleich', 'V2-2026-12')::text $q$, (select v from t.vars where k = 'lead')), 'authenticated', :M), 'ERR:%nur Admin%');
insert into t.vars select 'appr', substr(t.run(format($q$ select (public.wm_approval_create(null, %L, '{"provider":"Testwerk","name":"Öko 24"}', now() - interval '10 minutes', 'telefon', 'Kunde wünscht Öko 24 nach Vergleich', 'V2-2026-12'))->>'token' $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 4);
select t.check('34 Unbestätigte Freigabe reicht nicht', t.run(format($q$ update public.powertown_leads set status = 'abgeschlossen' where id = %L returning 1 $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%bestätigten Wechselfreigabe%');
select t.check('35 Kunde sieht Tarif zur Bestätigung', t.run(format($q$ select public.wm_approval_view(%L)->'tariff'->>'name' $q$, (select v from t.vars where k = 'appr')), 'anon'), 'OK:Öko 24');
select t.check('36a Unterschrift ohne Namen abgelehnt', t.run(format($q$ select public.wm_approval_confirm(%L, 'data:image/png;base64,' || repeat('A', 600), null)->>'ok' $q$, (select v from t.vars where k = 'appr')), 'anon'), 'OK:false');
select t.check('36 Kunde bestätigt am Telefon mit Unterschrift', t.run(format($q$ select public.wm_approval_confirm(%L, 'data:image/png;base64,' || repeat('A', 600), 'Erika Test')->>'ok' $q$, (select v from t.vars where k = 'appr')), 'anon'), 'OK:true');
select t.check('36b Art der Bestätigung gespeichert', (select confirm_method || '/' || signer_name from public.wm_switch_approvals where lead_id is not null), 'link_unterschrift/Erika Test');
select t.check('37 Abschluss mit Freigabe', t.run(format($q$ update public.powertown_leads set status = 'abgeschlossen' where id = %L returning status $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'OK:abgeschlossen');
select t.check('38 Freigabe verbraucht', (select (used_at is not null)::text from public.wm_switch_approvals), 'true');
select t.check('39 Freigabe unveränderlich', t.run($q$ update public.wm_switch_approvals set tariff = '{"provider":"X","name":"Y"}' returning 1 $q$), 'ERR:%unveränderlich%');
select t.check('40 Freigabe nicht löschbar', t.run('delete from public.wm_switch_approvals returning 1'), 'ERR:%nicht gelöscht%');

-- Einwilligungen: unveränderlich, Widerruf sperrt Kontakt
select t.check('41 Einwilligung nicht änderbar', t.run($q$ update public.powertown_consents set text_version = 'x' where kind = 'telefon_beratung' returning 1 $q$), 'ERR:%unveränderlich%');
select t.check('42 Einwilligung nicht löschbar', t.run($q$ delete from public.powertown_consents where kind = 'telefon_beratung' returning 1 $q$), 'ERR:%5 Jahre%');
select t.check('43 Vertreter darf nicht widerrufen eintragen', t.run(format($q$ select public.powertown_revoke_consent(%L, 'Test')::text $q$, (select id from public.powertown_consents where kind = 'telefon_beratung')), 'authenticated', :M), 'ERR:%nur Admin%');
select t.check('44 Widerruf eintragen', t.run(format($q$ select public.powertown_revoke_consent(%L, 'Anruf Kunde')::text $q$, (select id from public.powertown_consents where kind = 'telefon_beratung')), 'authenticated', :A), 'OK:');
select t.check('45 Anruf nach Widerruf gesperrt', t.run(format($q$ insert into public.powertown_lead_events (lead_id, kind, channel) values (%L, 'kontakt', 'telefon') returning 1 $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%Keine gültige Einwilligung%');
select t.check('46 Benachrichtigung Widerruf', (select count(*)::text from public.powertown_notifications where kind = 'widerruf'), '1');
select t.check('47 Benachrichtigungen ohne Personendaten', (select count(*)::text from public.powertown_notifications where lead_ref ~ '[a-z@+ ]'), '0');

-- Wechselmeister
insert into public.wm_tariffs (commodity, name, provider, arbeitspreis_ct) values ('strom', 'Öko 24', 'Testwerk', 30) on conflict do nothing;
select t.check('48 Dauervollmacht V1 abgelehnt', t.run($q$ insert into public.wm_orders (commodity, plz, consumption, first_name, last_name, email, consent_privacy, mandate) values ('strom','40212',2500,'Max','Test','max@test.de',true,true) returning 1 $q$), 'ERR:%Dauervollmacht%');
select t.run($q$ insert into public.wm_orders (commodity, plz, consumption, first_name, last_name, email, consent_privacy, tariff) values ('strom','40212',2500,'Max','Test','max@test.de',true,'{"provider":"Testwerk","name":"Öko 24"}') returning 1 $q$);
insert into t.vars select 'order', id::text from public.wm_orders where email = 'max@test.de';
select t.check('49 Übermitteln ohne Freigabe gesperrt (Admin)', t.run(format($q$ update public.wm_orders set status = 'uebermittelt' where id = %L returning 1 $q$, (select v from t.vars where k = 'order'))), 'ERR:%Kein Wechsel ohne%');
select t.check('50 transfer_at ohne Freigabe gesperrt (Service)', t.run(format($q$ update public.wm_orders set transfer_at = now() where id = %L returning 1 $q$, (select v from t.vars where k = 'order')), 'service_role', null, true), 'ERR:%Kein Wechsel ohne%');
select t.check('51 Freigabe mit anderem Tarif abgelehnt', t.run(format($q$ select public.wm_approval_create(%L, null, '{"provider":"Anderswerk","name":"Billig 12"}', now(), 'telefon', 'Kunde wünscht anderen Tarif', 'V2-2026-12')::text $q$, (select v from t.vars where k = 'order')), 'authenticated', :A), 'ERR:%Tarif im Auftrag%');
select t.check('52 Gespräch in der Zukunft abgelehnt', t.run(format($q$ select public.wm_approval_create(%L, null, '{"provider":"Testwerk","name":"Öko 24"}', now() + interval '1 day', 'telefon', 'Termin ist morgen geplant', 'V2-2026-12')::text $q$, (select v from t.vars where k = 'order')), 'authenticated', :A), 'ERR:%vor der Freigabe stattgefunden%');
insert into t.vars select 'wmappr', substr(t.run(format($q$ select (public.wm_approval_create(%L, null, '{"provider":"Testwerk","name":"Öko 24"}', now(), 'vor_ort', 'Beratung beim Kunden zu Hause, Öko 24 gewählt', 'V2-2026-12'))->>'id' $q$, (select v from t.vars where k = 'order')), 'authenticated', :A), 4);
select t.check('53 Sync-Prüfung vor Bestätigung: nein', t.run(format('select public.wm_transfer_allowed(%L)::text', (select v from t.vars where k = 'order')), 'service_role', null, true), 'OK:false');
select t.check('54 Unterschrift zu kurz abgelehnt', t.run(format($q$ select public.wm_approval_sign(%L, 'data:image/png;base64,AAAA')::text $q$, (select v from t.vars where k = 'wmappr')), 'authenticated', :A), 'ERR:%unterschreiben%');
select t.check('55 Unterschrift', t.run(format($q$ select public.wm_approval_sign(%L, 'data:image/png;base64,' || repeat('A', 600))->>'ok' $q$, (select v from t.vars where k = 'wmappr')), 'authenticated', :A), 'OK:true');
select t.check('56 Sync-Prüfung nach Bestätigung: ja', t.run(format('select public.wm_transfer_allowed(%L)::text', (select v from t.vars where k = 'order')), 'service_role', null, true), 'OK:true');
select t.check('57 Übermitteln mit Freigabe', t.run(format($q$ update public.wm_orders set status = 'uebermittelt', transfer_at = now() where id = %L returning status $q$, (select v from t.vars where k = 'order'))), 'OK:uebermittelt');
select t.run(format($q$ update public.wm_orders set status = 'bestaetigt', transfer_at = null where id = %L returning 1 $q$, (select v from t.vars where k = 'order')));
select t.check('58 Freigabe nur einmal nutzbar', t.run(format($q$ update public.wm_orders set status = 'uebermittelt' where id = %L returning 1 $q$, (select v from t.vars where k = 'order'))), 'ERR:%Kein Wechsel ohne%');
-- Widerruf vor Ausführung sperrt
insert into t.vars select 'wmappr2', t.run(format($q$ select (public.wm_approval_create(%L, null, '{"provider":"Testwerk","name":"Öko 24"}', now(), 'telefon', 'Zweites Gespräch, Kunde bestätigt Öko 24', 'V2-2026-12'))->>'token' $q$, (select v from t.vars where k = 'order')), 'authenticated', :A);
update t.vars set v = substr(v, 4) where k = 'wmappr2';
select t.run(format($q$ select public.wm_approval_confirm(%L)::text $q$, (select v from t.vars where k = 'wmappr2')), 'anon');
select t.check('59 Kunde widerruft per Link', t.run(format($q$ select public.wm_approval_revoke(%L)->>'ok' $q$, (select v from t.vars where k = 'wmappr2')), 'anon'), 'OK:true');
select t.check('60 Nach Widerruf kein Wechsel', t.run(format($q$ update public.wm_orders set status = 'uebermittelt' where id = %L returning 1 $q$, (select v from t.vars where k = 'order'))), 'ERR:%Kein Wechsel ohne%');
select t.check('61 Anonym kann keine Freigaben lesen', t.run('select count(*)::text from public.wm_switch_approvals', 'anon'), 'ERR:permission denied%');
select t.check('62 Vertreter sieht keine Freigaben', t.run('select count(*)::text from public.wm_switch_approvals', 'authenticated', :M), 'OK:0');

-- Dashboard, Übersicht
select t.check('63 Dashboard Admin', t.run($q$ select (public.powertown_stats(current_date - 30, current_date))->>'abschluesse_beides' $q$, 'authenticated', :A), 'OK:1');
select t.check('64 Dashboard Vertreter gesperrt', t.run($q$ select public.powertown_stats(current_date - 30, current_date)::text $q$, 'authenticated', :M), 'ERR:%nur Admin%');
select t.check('65 Übersicht mit Kennzeichen', t.run($q$ select may_call::text || '/' || documents from public.powertown_leads_overview $q$, 'authenticated', :A), 'OK:false/1');
select t.check('66 Statusverlauf protokolliert', (select count(*)::text from public.powertown_lead_events where kind = 'status'), '5');
select t.check('67 Fristen-Benachrichtigung', t.run($q$ with u as (update public.powertown_leads set contract_end = current_date + 20, notice_period_days = 14 returning 1) select public.powertown_plan_notifications()::text $q$, 'authenticated', :A), 'OK:0');

-- Abschlüsse beim Partner
select t.check('68 Abschluss ohne passende Freigabe abgelehnt', t.run(format($q$ insert into public.powertown_contracts (lead_id, approval_id, commodity, partner, supplier, tariff_name) values (%L, (select id from public.wm_switch_approvals where lead_id is not null limit 1), 'strom', '4motions', 'Anderswerk', 'Billig 12') returning 1 $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'ERR:%entsprechen%');
select t.check('69 Abschluss bei 4Motions erfasst', t.run(format($q$ insert into public.powertown_contracts (lead_id, approval_id, commodity, partner, partner_order_no, supplier, tariff_name, delivery_start, term_end, notice_period_days, provision_expected) values (%L, (select id from public.wm_switch_approvals where lead_id is not null limit 1), 'strom', '4motions', 'SS-12345', 'Testwerk', 'Öko 24', current_date + 30, current_date + 395, 30, 80) returning partner $q$, (select v from t.vars where k = 'lead')), 'authenticated', :A), 'OK:4motions');
select t.check('70 Wiedervorlage für nächsten Wechsel', (select (next_due = contract_end - 90)::text from public.powertown_leads where name = 'Erika Test'), 'true');
select t.check('71 Vertreter sieht keine Abschlüsse', t.run('select count(*)::text from public.powertown_contracts', 'authenticated', :M), 'OK:0');
select t.check('72 Abschluss nicht löschbar', t.run('delete from public.powertown_contracts returning 1', 'authenticated', :A), 'ERR:permission denied%');
select t.check('73 Dashboard nach Partner', t.run($q$ select (public.powertown_stats(current_date - 30, current_date))->'nach_partner'->>'4motions' $q$, 'authenticated', :A), 'OK:1');

-- Regelfall: kontaktlose Unterschrift im Partnerportal während des Anrufs
select t.run($q$ insert into public.powertown_leads (name, phone, source, contact_pref) values ('Paul Portal', '+491709999999', 'empfehlung', 'telefon') returning 1 $q$, 'service_role', null, true);
insert into t.vars select 'lead2', id::text from public.powertown_leads where name = 'Paul Portal';
select t.check('74 Portal-Nachweis ohne Auftragsnummer abgelehnt', t.run(format($q$ select public.wm_approval_record_portal(%L, '{"provider":"LichtBlick","name":"Öko 12","commodity":"strom"}', now(), 'telefon', 'Beratung am Telefon, Kunde wählt Öko 12', '4motions', '', now())::text $q$, (select v from t.vars where k = 'lead2')), 'authenticated', :A), 'ERR:%Auftragsnummer%');
select t.check('75 Vertreter darf keinen Portal-Nachweis erfassen', t.run(format($q$ select public.wm_approval_record_portal(%L, '{"provider":"LichtBlick","name":"Öko 12"}', now(), 'telefon', 'Beratung am Telefon, Kunde wählt Öko 12', '4motions', 'SS-777', now())::text $q$, (select v from t.vars where k = 'lead2')), 'authenticated', :M), 'ERR:%nur Admin%');
insert into t.vars select 'pappr', substr(t.run(format($q$ select (public.wm_approval_record_portal(%L, '{"provider":"LichtBlick","name":"Öko 12","commodity":"strom"}', now() - interval '20 minutes', 'telefon', 'Beratung am Telefon, Kunde wählt Öko 12', '4motions', 'SS-777', now()))->>'id' $q$, (select v from t.vars where k = 'lead2')), 'authenticated', :A), 4);
select t.check('76 Portal-Unterschrift gilt als Freigabe', (select confirm_method || '/' || (confirm_meta->>'partner_order_no') from public.wm_switch_approvals where id::text = (select v from t.vars where k = 'pappr')), 'portal_unterschrift/SS-777');
select t.check('77 Abschluss mit Portal-Nachweis', t.run(format($q$ insert into public.powertown_contracts (lead_id, approval_id, commodity, partner, partner_order_no, supplier, tariff_name, term_end) values (%L, %L, 'strom', '4motions', 'SS-777', 'LichtBlick', 'Öko 12', current_date + 365) returning 1 $q$, (select v from t.vars where k = 'lead2'), (select v from t.vars where k = 'pappr')), 'authenticated', :A), 'OK:1');
select t.check('78 Status abgeschlossen erlaubt', t.run(format($q$ update public.powertown_leads set status = 'abgeschlossen' where id = %L returning status $q$, (select v from t.vars where k = 'lead2')), 'authenticated', :A), 'OK:abgeschlossen');

select n, case when ok then 'ok ' else 'FEHLER' end, name, case when ok then '' else detail end from t.results order by n;
select count(*) filter (where ok) || ' von ' || count(*) || ' Tests bestanden' as ergebnis from t.results;
