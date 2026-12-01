-- P² Sales MultiTool: Powertown-CRM (Leadpool, Pipeline, Einwilligungen, Double-Opt-in, Upload-Links, Benachrichtigungen).
-- Fassung 2 (29.11.2026). ENTWURF – erst nach Florians ausdrücklicher Freigabe in Supabase ausführen.
-- Darf mehrfach ausgeführt werden. Voraussetzung: public.is_admin(), public.profiles (schema.sql).
--
-- Grundsätze (alle serverseitig erzwungen, nicht nur in der Oberfläche):
--  * Nur Admins (Geschäftsführer) sehen und bearbeiten Powertown-Leads. Kein Zugriff für Vertreter, Teamleiter, Anonyme.
--  * Zuständig kann nur ein Admin sein. Keine automatische Verteilung an Handelsvertreter.
--  * Anfragen kommen nur über die Edge Function "powertown-intake" (Service-Rolle) herein.
--  * Einwilligungen stehen in einem eigenen, unveränderlichen Register (Art, Textfassung, Methode, Bestätigung, Widerruf, Verwendung).
--  * Kein Anruf / keine WhatsApp / keine E-Mail-Kontaktaufnahme wird protokolliert, ohne dass eine gültige Einwilligung vorliegt.
--  * "Bereit zur Beratung" nur mit bestätigtem Double-Opt-in, gültiger Kontakt-Einwilligung und vollständigen Unterlagen.
--  * "Vertrag abgeschlossen" nur mit einer vom Kunden bestätigten Wechselfreigabe (siehe wechselmeister_freigabe.sql).
--  * Upload- und Bestätigungslinks: nur der Hash wird gespeichert, nie der Link selbst.
--  * Benachrichtigungen enthalten nur die Lead-Referenz, keine Personendaten.

-- =====================================================================================================
-- Einstellungen (eine Zeile)
-- =====================================================================================================
create table if not exists public.powertown_settings (
  id                  integer primary key default 1 check (id = 1),
  export_enabled      boolean not null default false,  -- Leadverteiler-Export: erst nach Prüfung von Empfänger und Rechtsgrundlage
  publishing_enabled  boolean not null default false,  -- NOT-AUS für jede Meta-Veröffentlichung
  publishing_note     text,
  retention_days      integer not null default 365 check (retention_days between 30 and 3650),
  updated_at          timestamptz not null default now()
);
alter table public.powertown_settings
  add column if not exists owner_id            uuid references auth.users(id) on delete set null, -- Florian: Standard-Zuständiger
  add column if not exists phone_requires_doi  boolean not null default true,  -- Telefonkontakt erst nach bestätigtem Double-Opt-in
  add column if not exists consent_valid_days  integer not null default 365 check (consent_valid_days between 30 and 1825),
  add column if not exists doi_valid_days      integer not null default 7  check (doi_valid_days between 1 and 30),
  add column if not exists upload_valid_days   integer not null default 7  check (upload_valid_days between 1 and 30),
  add column if not exists intake_open         boolean not null default false; -- Tarifcheck-Formular nimmt erst Anfragen an, wenn Florian es öffnet
insert into public.powertown_settings (id) values (1) on conflict (id) do nothing;

-- =====================================================================================================
-- Leads
-- =====================================================================================================
create table if not exists public.powertown_leads (
  id                   uuid primary key default gen_random_uuid(),
  ref                  text not null unique default upper(substr(md5(gen_random_uuid()::text), 1, 8)),
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  request_id           uuid unique,                    -- vom Formular erzeugt: doppelte Absendung = derselbe Datensatz
  source               text not null default 'powertown_landingpage' check (source in (
                         'powertown_instagram','powertown_facebook','powertown_landingpage','homepage','vibe_prospecting',
                         'whatsapp','empfehlung','door_to_door','eigen','manuell','sonstige')),
  quality              text not null default 'interessiert' check (quality in (
                         'kalt','interessiert','warm','qualifiziert','beratungsbereit','abschlussbereit')),
  status               text not null default 'neu' check (status in (
                         'neu','doi_ausstehend','wartet_abrechnung','abrechnung_eingegangen','abrechnung_pruefung',
                         'vergleich_vorbereitet','bereit_beratung','rueckruf_geplant','kontaktiert','angebot',
                         'wiedervorlage','abgeschlossen','kein_abschluss','storniert')),
  docs_status          text not null default 'fehlt' check (docs_status in ('fehlt','teilweise','vollstaendig')),
  owner_id             uuid references auth.users(id) on delete set null,   -- nur Admins (Trigger)
  reel_id              text,
  utm_source           text, utm_medium text, utm_campaign text, utm_content text,
  name                 text not null check (length(trim(name)) between 2 and 120),
  phone                text,
  email                text,
  zip                  text check (zip is null or zip ~ '^[0-9]{5}$'),
  product              text not null default 'beides' check (product in ('strom','gas','beides')),
  customer_type        text not null default 'privat' check (customer_type in ('privat','gewerbe')),
  contact_pref         text not null default 'telefon' check (contact_pref in ('telefon','whatsapp','email')),
  current_supplier     text,
  consumption_kwh      numeric check (consumption_kwh is null or consumption_kwh >= 0),
  message              text check (message is null or length(message) <= 1000),
  contract_end         date,                            -- Vertragsende laut Abrechnung
  notice_period_days   integer check (notice_period_days is null or notice_period_days between 0 and 365),
  next_due             date,                            -- Wiedervorlage / nächster Schritt
  callback_at          timestamptz,                     -- geplanter Rückruf
  next_action          text,
  last_contact         timestamptz,
  contact_count        integer not null default 0 check (contact_count >= 0),
  consult_minutes      integer check (consult_minutes is null or consult_minutes between 0 and 600),
  savings_eur          numeric(10,2),                   -- errechnete Ersparnis des Kunden (nur nach Beratung eintragen)
  provision_eur        numeric(10,2),                   -- tatsächlich erhaltene Provision
  notes                text not null default '',
  doi_token_hash       text,                            -- sha256 des Bestätigungslinks, nie der Link
  doi_sent_at          timestamptz,
  doi_expires_at       timestamptz,
  doi_confirmed_at     timestamptz,
  doi_meta             jsonb,
  dedupe_key           text,                            -- normalisierte Telefonnummer bzw. E-Mail
  delete_after         date,
  constraint powertown_contact_way check (phone is not null or email is not null)
);
alter table public.powertown_leads add column if not exists docs_later_at timestamptz;   -- Kunde hat „Rechnung reiche ich später nach“ gewählt

-- Angaben für die Übergabe an den Partner (erst nach der Beratung erfassen)
alter table public.powertown_leads
  add column if not exists street       text check (street is null or length(street) <= 120),
  add column if not exists city         text check (city is null or length(city) <= 80),
  add column if not exists meter_number text check (meter_number is null or length(meter_number) <= 40),
  add column if not exists malo_id      text check (malo_id is null or malo_id ~ '^[0-9]{11}$');
create index if not exists powertown_leads_status  on public.powertown_leads (status);
create index if not exists powertown_leads_due     on public.powertown_leads (next_due) where next_due is not null;
create index if not exists powertown_leads_dedupe  on public.powertown_leads (dedupe_key);
create index if not exists powertown_leads_created on public.powertown_leads (created_at desc);
create unique index if not exists powertown_leads_doi on public.powertown_leads (doi_token_hash) where doi_token_hash is not null;

-- =====================================================================================================
-- Einwilligungsregister (unveränderlich; Widerruf nur über Funktion)
-- Aufbewahrung nach § 7a UWG: 5 Jahre ab Erteilung bzw. letzter Verwendung. Bleibt erhalten, auch wenn der Lead gelöscht wird.
-- =====================================================================================================
create table if not exists public.powertown_consents (
  id             uuid primary key default gen_random_uuid(),
  lead_id        uuid references public.powertown_leads(id) on delete set null,
  lead_ref       text not null,                          -- bleibt nach Löschung des Leads als Bezug erhalten
  subject        jsonb not null,                         -- Name, Telefon, E-Mail zum Zeitpunkt der Erteilung (Nachweis)
  kind           text not null check (kind in ('datenschutz_kenntnis','telefon_beratung','email_kontakt','whatsapp_kontakt','werbung')),
  text_version   text not null,
  text_sha256    text,
  method         text not null check (method in ('formular','unterschrift','schriftlich','manuell')),
  source         text,
  granted_at     timestamptz not null default now(),
  confirmed_at   timestamptz,                            -- Double-Opt-in bestätigt
  confirm_method text check (confirm_method is null or confirm_method in ('doi_email','unterschrift','manuell')),
  revoked_at     timestamptz,
  revoked_via    text,
  last_used_at   timestamptz,
  evidence       jsonb not null default '{}',            -- z. B. Herkunft, Kampagne; IP nur als Hash
  created_by     uuid default auth.uid()
);
create index if not exists powertown_consents_lead on public.powertown_consents (lead_id, kind);

-- =====================================================================================================
-- Verlauf
-- =====================================================================================================
create table if not exists public.powertown_lead_events (
  id         uuid primary key default gen_random_uuid(),
  lead_id    uuid not null references public.powertown_leads(id) on delete cascade,
  created_at timestamptz not null default now(),
  kind       text not null,
  channel    text,
  status     text,
  note       text check (note is null or length(note) <= 2000),
  consent_id uuid references public.powertown_consents(id) on delete set null,  -- verwendete Einwilligung (Kontakt)
  created_by uuid default auth.uid()
);
alter table public.powertown_lead_events drop constraint if exists powertown_lead_events_kind_check;
alter table public.powertown_lead_events add constraint powertown_lead_events_kind_check
  check (kind in ('eingang','erneute_anfrage','status','kontakt','beratung','notiz','export','doi','upload','einwilligung','widerruf'));
alter table public.powertown_lead_events add column if not exists consent_id uuid references public.powertown_consents(id) on delete set null;
create index if not exists powertown_events_lead on public.powertown_lead_events (lead_id, created_at desc);

-- =====================================================================================================
-- Upload-Links und Unterlagen
-- =====================================================================================================
create table if not exists public.powertown_upload_links (
  id          uuid primary key default gen_random_uuid(),
  lead_id     uuid not null references public.powertown_leads(id) on delete cascade,
  token_hash  text not null unique,                       -- sha256 des Links; der Link selbst wird nirgends gespeichert
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null,
  revoked_at  timestamptz,
  finished_at timestamptz,                                -- Kunde hat "Fertig" gedrückt → Link deaktiviert
  files_count integer not null default 0 check (files_count between 0 and 20),
  created_by  uuid default auth.uid()
);
create index if not exists powertown_upload_links_lead on public.powertown_upload_links (lead_id);

create table if not exists public.powertown_documents (
  id           uuid primary key default gen_random_uuid(),
  lead_id      uuid not null references public.powertown_leads(id) on delete cascade,
  link_id      uuid references public.powertown_upload_links(id) on delete set null,
  created_at   timestamptz not null default now(),
  storage_path text not null unique,
  mime         text not null check (mime in ('application/pdf','image/jpeg','image/png','image/heic','image/heif')),
  size_bytes   integer not null check (size_bytes between 1 and 15728640),
  sha256       text not null,
  scan_status  text not null default 'ausstehend' check (scan_status in ('ausstehend','sauber','verdaechtig')),
  kind         text not null default 'abrechnung' check (kind in ('abrechnung','vertrag','sonstiges'))
);
create index if not exists powertown_documents_lead on public.powertown_documents (lead_id);

-- Privater Speicher für Abrechnungen (max. 15 MB je Datei, nur PDF/JPG/PNG/HEIC)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('powertown-belege', 'powertown-belege', false, 15728640,
        array['application/pdf','image/jpeg','image/png','image/heic','image/heif'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

-- =====================================================================================================
-- Benachrichtigungen (Ausgang). Nur Referenz und Art, keine Personendaten.
-- =====================================================================================================
create table if not exists public.powertown_notifications (
  id         uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  kind       text not null,
  lead_ref   text,
  sent_at    timestamptz,
  attempts   integer not null default 0
);
create index if not exists powertown_notifications_open on public.powertown_notifications (created_at) where sent_at is null;
alter table public.powertown_notifications drop constraint if exists powertown_notifications_kind_check;
alter table public.powertown_notifications add constraint powertown_notifications_kind_check check (kind in (
  'neue_anfrage','doi_bestaetigt','abrechnung_eingegangen','abrechnung_spaeter','abrechnung_fehlt','beratungsbereit',
  'rueckruf_faellig','frist','wiedervorlage','widerruf'));

-- =====================================================================================================
-- Kosten (für Wirtschaftlichkeit; Plan und Ist getrennt)
-- =====================================================================================================
create table if not exists public.powertown_costs (
  id         uuid primary key default gen_random_uuid(),
  day        date not null,
  category   text not null check (category in ('marketing','technik','arbeitszeit','sonstiges')),
  amount_eur numeric(10,2) not null check (amount_eur >= 0),
  is_plan    boolean not null default false,
  note       text,
  created_at timestamptz not null default now()
);

-- =====================================================================================================
-- Unveränderte Teile aus Fassung 1: Exportprotokoll, Aktionsprotokoll, Ratenbegrenzung
-- =====================================================================================================
create table if not exists public.powertown_exports (
  id          uuid primary key default gen_random_uuid(),
  created_at  timestamptz not null default now(),
  lead_id     uuid references public.powertown_leads(id) on delete set null,
  recipient   text not null check (length(trim(recipient)) > 0),
  purpose     text not null check (length(trim(purpose)) > 0),
  legal_basis text not null check (length(trim(legal_basis)) > 0),
  fields      text[] not null default '{}',
  created_by  uuid default auth.uid()
);
create table if not exists public.powertown_action_log (
  id         uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  kind       text not null,
  account    text,
  target     text,
  status     text not null check (status in ('ok','fehler','blockiert')),
  detail     text,
  created_by uuid default auth.uid()
);
create index if not exists powertown_action_log_created on public.powertown_action_log (created_at desc);
create table if not exists public.powertown_intake_hits (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  ip_hash    text not null
);
create index if not exists powertown_hits_ip on public.powertown_intake_hits (ip_hash, created_at desc);

-- =====================================================================================================
-- Hilfsfunktionen
-- =====================================================================================================
create or replace function public.powertown_new_token() returns text language sql volatile set search_path to '' as
$$ select replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '') $$;   -- 2 × 122 Bit Zufall

create or replace function public.powertown_hash(p text) returns text language sql immutable set search_path to '' as
$$ select encode(sha256(convert_to(coalesce(p, ''), 'UTF8')), 'hex') $$;

create or replace function public.powertown_is_service() returns boolean language sql stable set search_path to '' as $$
  select coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::json->>'role', '') = 'service_role'
$$;

create or replace function public.powertown_notify(p_kind text, p_ref text) returns void language sql security definer set search_path to '' as
$$ insert into public.powertown_notifications (kind, lead_ref) values (p_kind, p_ref) $$;

-- Gültige Einwilligung einer Art für einen Lead? Gibt die Einwilligungs-ID zurück (oder null).
create or replace function public.powertown_valid_consent(p_lead uuid, p_kind text) returns uuid
language sql stable security definer set search_path to '' as $$
  select c.id
  from public.powertown_consents c
  join public.powertown_leads l on l.id = c.lead_id
  cross join public.powertown_settings s
  where c.lead_id = p_lead and c.kind = p_kind and s.id = 1
    and c.revoked_at is null
    and c.granted_at > now() - make_interval(days => s.consent_valid_days)
    and (p_kind <> 'telefon_beratung' or not s.phone_requires_doi or l.doi_confirmed_at is not null)
  order by c.granted_at desc
  limit 1;
$$;

-- =====================================================================================================
-- Regeln für Leads: Zuständigkeit, Pipeline-Bedingungen, Benachrichtigung
-- =====================================================================================================
create or replace function public.powertown_leads_guard() returns trigger language plpgsql security definer set search_path to '' as $$
declare s public.powertown_settings%rowtype;
begin
  select * into s from public.powertown_settings where id = 1;
  new.updated_at := now();
  if tg_op = 'INSERT' then
    if new.delete_after is null then new.delete_after := (now() + make_interval(days => coalesce(s.retention_days, 365)))::date; end if;
    if new.owner_id is null then new.owner_id := s.owner_id; end if;
  end if;

  -- Zuständig kann nur ein aktiver Admin sein (keine Vertreter, keine automatische Verteilung)
  if new.owner_id is not null and (tg_op = 'INSERT' or new.owner_id is distinct from old.owner_id) then
    if not exists (select 1 from public.profiles p where p.id = new.owner_id and p.active and p.role = 'admin') then
      raise exception 'Powertown-Leads können nur dem Geschäftsführer (Admin) zugeordnet werden.';
    end if;
  end if;

  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if new.status = 'bereit_beratung' then
      if new.doi_confirmed_at is null then raise exception 'Bereit zur Beratung erst nach bestätigtem Double-Opt-in.'; end if;
      if new.docs_status <> 'vollstaendig' then raise exception 'Bereit zur Beratung erst, wenn die Unterlagen vollständig sind.'; end if;
      if public.powertown_valid_consent(new.id, case new.contact_pref when 'telefon' then 'telefon_beratung'
           when 'whatsapp' then 'whatsapp_kontakt' else 'email_kontakt' end) is null then
        raise exception 'Bereit zur Beratung erst mit gültiger Einwilligung für den gewünschten Kontaktweg.';
      end if;
    end if;
    if new.status = 'abgeschlossen' then
      if not exists (select 1 from public.wm_switch_approvals a where a.lead_id = new.id
                     and a.confirmed_at is not null and a.revoked_at is null) then
        raise exception 'Vertrag abgeschlossen nur mit einer vom Kunden bestätigten Wechselfreigabe.';
      end if;
    end if;
    if new.status = 'bereit_beratung' then perform public.powertown_notify('beratungsbereit', new.ref); end if;
  end if;
  return new;
end $$;
drop trigger if exists powertown_leads_delete_after on public.powertown_leads;
drop function if exists public.powertown_set_delete_after();
drop trigger if exists powertown_leads_guard on public.powertown_leads;
create trigger powertown_leads_guard before insert or update on public.powertown_leads
  for each row execute function public.powertown_leads_guard();

create or replace function public.powertown_leads_after_insert() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  perform public.powertown_notify('neue_anfrage', new.ref);
  return null;
end $$;
drop trigger if exists powertown_leads_after_insert on public.powertown_leads;
create trigger powertown_leads_after_insert after insert on public.powertown_leads
  for each row execute function public.powertown_leads_after_insert();

-- Kontakt nur mit gültiger Einwilligung; Verwendung wird an der Einwilligung vermerkt (§ 7a UWG)
create or replace function public.powertown_events_guard() returns trigger language plpgsql security definer set search_path to '' as $$
declare v_kind text; v_cid uuid;
begin
  if new.kind = 'kontakt' then
    v_kind := case new.channel when 'telefon' then 'telefon_beratung' when 'whatsapp' then 'whatsapp_kontakt'
                               when 'email' then 'email_kontakt' else null end;
    if v_kind is null then raise exception 'Bitte den Kontaktweg angeben (telefon, whatsapp oder email).'; end if;
    v_cid := public.powertown_valid_consent(new.lead_id, v_kind);
    if v_cid is null then
      raise exception 'Keine gültige Einwilligung für Kontakt per %. Kontakt nicht erlaubt.', new.channel;
    end if;
    new.consent_id := v_cid;
    update public.powertown_consents set last_used_at = now() where id = v_cid;
    update public.powertown_leads set last_contact = now(), contact_count = contact_count + 1 where id = new.lead_id;
  end if;
  return new;
end $$;
drop trigger if exists powertown_events_guard on public.powertown_lead_events;
create trigger powertown_events_guard before insert on public.powertown_lead_events
  for each row execute function public.powertown_events_guard();

-- Einwilligungen: Nachweisfelder dürfen nachträglich nicht verändert werden
create or replace function public.powertown_consents_guard() returns trigger language plpgsql set search_path to '' as $$
begin
  if tg_op = 'DELETE' then
    if old.granted_at > now() - interval '5 years' or coalesce(old.last_used_at, old.granted_at) > now() - interval '5 years' then
      raise exception 'Einwilligungsnachweise werden 5 Jahre aufbewahrt (§ 7a UWG).';
    end if;
    return old;
  end if;
  if (new.kind, new.text_version, new.method, new.granted_at, new.subject, new.lead_ref, new.evidence)
     is distinct from (old.kind, old.text_version, old.method, old.granted_at, old.subject, old.lead_ref, old.evidence)
     or (old.confirmed_at is not null and new.confirmed_at is distinct from old.confirmed_at)
     or (old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at) then
    raise exception 'Einwilligungsnachweise sind unveränderlich. Für einen Widerruf bitte powertown_revoke_consent verwenden.';
  end if;
  return new;
end $$;
drop trigger if exists powertown_consents_guard on public.powertown_consents;
create trigger powertown_consents_guard before update or delete on public.powertown_consents
  for each row execute function public.powertown_consents_guard();

-- =====================================================================================================
-- Funktionen für die Oberfläche (nur Admin) und die Edge Functions (nur Service-Rolle)
-- =====================================================================================================

-- Einwilligung manuell erfassen (z. B. schriftlich); "telefonisch" gibt es bewusst nicht als Methode.
create or replace function public.powertown_add_consent(p_lead uuid, p_kind text, p_method text, p_text_version text, p_note text default null)
returns uuid language plpgsql security definer set search_path to '' as $$
declare l public.powertown_leads%rowtype; v_id uuid;
begin
  if not public.is_admin() then raise exception 'nur Admin'; end if;
  select * into l from public.powertown_leads where id = p_lead;
  if not found then raise exception 'Lead nicht gefunden.'; end if;
  insert into public.powertown_consents (lead_id, lead_ref, subject, kind, text_version, method, source, evidence)
  values (l.id, l.ref, jsonb_build_object('name', l.name, 'phone', l.phone, 'email', l.email), p_kind, p_text_version, p_method,
          'MultiTool', jsonb_build_object('note', left(coalesce(p_note, ''), 500)))
  returning id into v_id;
  insert into public.powertown_lead_events (lead_id, kind, note) values (l.id, 'einwilligung', p_kind || ' erfasst (' || p_method || ')');
  return v_id;
end $$;

-- Widerruf einer Einwilligung (Admin trägt ein, z. B. nach Anruf oder E-Mail des Kunden)
create or replace function public.powertown_revoke_consent(p_consent uuid, p_via text) returns void
language plpgsql security definer set search_path to '' as $$
declare v_lead uuid; v_ref text;
begin
  if not public.is_admin() and not public.powertown_is_service() then raise exception 'nur Admin'; end if;
  update public.powertown_consents set revoked_at = now(), revoked_via = left(coalesce(p_via, 'unbekannt'), 120)
  where id = p_consent and revoked_at is null returning lead_id, lead_ref into v_lead, v_ref;
  if v_ref is null then return; end if;
  if v_lead is not null then
    insert into public.powertown_lead_events (lead_id, kind, note) values (v_lead, 'widerruf', 'Einwilligung widerrufen über ' || coalesce(p_via, 'unbekannt'));
  end if;
  perform public.powertown_notify('widerruf', v_ref);
end $$;

-- Double-Opt-in: Link erzeugen (gibt den Schlüssel EINMAL zurück; gespeichert wird nur der Hash)
create or replace function public.powertown_issue_doi(p_lead uuid) returns text
language plpgsql security definer set search_path to '' as $$
declare v_tok text; v_days int;
begin
  if not public.is_admin() and not public.powertown_is_service() then raise exception 'nur Admin'; end if;
  select doi_valid_days into v_days from public.powertown_settings where id = 1;
  v_tok := public.powertown_new_token();
  update public.powertown_leads set doi_token_hash = public.powertown_hash(v_tok), doi_sent_at = now(),
    doi_expires_at = now() + make_interval(days => v_days),
    status = case when status = 'neu' then 'doi_ausstehend' else status end
  where id = p_lead and doi_confirmed_at is null;
  if not found then raise exception 'Lead nicht gefunden oder bereits bestätigt.'; end if;
  insert into public.powertown_lead_events (lead_id, kind, note) values (p_lead, 'doi', 'Bestätigungslink erstellt');
  return v_tok;
end $$;

-- Double-Opt-in bestätigen (vom Kunden über den Link; anonym aufrufbar, Schlüssel ist einmalig).
-- Fehlen noch Unterlagen, entsteht dabei gleich ein Upload-Link, damit der Kunde in einem Zug weitermachen kann.
create or replace function public.powertown_confirm_doi(p_token text) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare l public.powertown_leads%rowtype; v_hdr json; v_up text; v_days int;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false); end if;
  select * into l from public.powertown_leads where doi_token_hash = public.powertown_hash(p_token) for update;
  if not found then return jsonb_build_object('ok', false); end if;
  if l.doi_expires_at < now() then return jsonb_build_object('ok', false, 'expired', true); end if;
  begin v_hdr := current_setting('request.headers', true)::json; exception when others then v_hdr := null; end;
  update public.powertown_leads set doi_confirmed_at = now(), doi_token_hash = null,
    doi_meta = jsonb_build_object('ip_sha256', public.powertown_hash(split_part(coalesce(v_hdr->>'x-forwarded-for', ''), ',', 1)),
                                  'user_agent', left(coalesce(v_hdr->>'user-agent', ''), 300)),
    status = case when status in ('neu','doi_ausstehend') then
               case when docs_status = 'fehlt' then 'wartet_abrechnung' else 'abrechnung_eingegangen' end else status end
  where id = l.id;
  update public.powertown_consents set confirmed_at = now(), confirm_method = 'doi_email'
  where lead_id = l.id and method = 'formular' and confirmed_at is null and revoked_at is null;
  insert into public.powertown_lead_events (lead_id, kind, note, created_by) values (l.id, 'doi', 'Double-Opt-in bestätigt', null);
  perform public.powertown_notify('doi_bestaetigt', l.ref);
  if l.docs_status <> 'vollstaendig' then
    select upload_valid_days into v_days from public.powertown_settings where id = 1;
    update public.powertown_upload_links set revoked_at = now() where lead_id = l.id and revoked_at is null and finished_at is null;
    v_up := public.powertown_new_token();
    insert into public.powertown_upload_links (lead_id, token_hash, expires_at, created_by)
    values (l.id, public.powertown_hash(v_up), now() + make_interval(days => coalesce(v_days, 7)), null);
    insert into public.powertown_lead_events (lead_id, kind, note, created_by) values (l.id, 'upload', 'Upload-Link nach Bestätigung erstellt', null);
  end if;
  return jsonb_build_object('ok', true, 'upload', v_up);
end $$;

-- Upload-Link erzeugen (gibt den Schlüssel EINMAL zurück)
create or replace function public.powertown_create_upload_link(p_lead uuid) returns text
language plpgsql security definer set search_path to '' as $$
declare v_tok text; v_days int;
begin
  if not public.is_admin() then raise exception 'nur Admin'; end if;
  if not exists (select 1 from public.powertown_leads where id = p_lead) then raise exception 'Lead nicht gefunden.'; end if;
  select upload_valid_days into v_days from public.powertown_settings where id = 1;
  -- ältere, noch offene Links desselben Leads werden ungültig
  update public.powertown_upload_links set revoked_at = now() where lead_id = p_lead and revoked_at is null and finished_at is null;
  v_tok := public.powertown_new_token();
  insert into public.powertown_upload_links (lead_id, token_hash, expires_at) values (p_lead, public.powertown_hash(v_tok), now() + make_interval(days => v_days));
  insert into public.powertown_lead_events (lead_id, kind, note) values (p_lead, 'upload', 'Upload-Link erstellt');
  return v_tok;
end $$;

create or replace function public.powertown_revoke_upload_link(p_link uuid) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'nur Admin'; end if;
  update public.powertown_upload_links set revoked_at = now() where id = p_link and revoked_at is null;
end $$;

-- Für die Upload-Edge-Function: ist der Schlüssel gültig? (nur Service-Rolle)
create or replace function public.powertown_upload_check(p_token text) returns uuid
language sql stable security definer set search_path to '' as $$
  select u.id from public.powertown_upload_links u
  where u.token_hash = public.powertown_hash(p_token) and u.revoked_at is null and u.finished_at is null
    and u.expires_at > now() and u.files_count < 20;
$$;

-- Für die Upload-Edge-Function: hochgeladene Datei eintragen (nur Service-Rolle)
create or replace function public.powertown_upload_register(p_token text, p_path text, p_mime text, p_size integer, p_sha256 text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v_link uuid; v_lead uuid; v_ref text;
begin
  v_link := public.powertown_upload_check(p_token);
  if v_link is null then raise exception 'Link ungültig oder abgelaufen.'; end if;
  select lead_id into v_lead from public.powertown_upload_links where id = v_link for update;
  insert into public.powertown_documents (lead_id, link_id, storage_path, mime, size_bytes, sha256)
  values (v_lead, v_link, p_path, p_mime, p_size, p_sha256);
  update public.powertown_upload_links set files_count = files_count + 1 where id = v_link;
  update public.powertown_leads set
    docs_status = case when docs_status = 'fehlt' then 'teilweise' else docs_status end,
    status = case when status = 'wartet_abrechnung' then 'abrechnung_eingegangen' else status end
  where id = v_lead returning ref into v_ref;
  return jsonb_build_object('ok', true, 'ref', v_ref);
end $$;

-- Für die Upload-Edge-Function: Kunde ist fertig → Link deaktivieren, Florian benachrichtigen
create or replace function public.powertown_upload_finish(p_token text) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare v_link uuid; v_lead uuid; v_n int; v_ref text;
begin
  v_link := public.powertown_upload_check(p_token);
  if v_link is null then return jsonb_build_object('ok', false); end if;
  update public.powertown_upload_links set finished_at = now() where id = v_link returning lead_id, files_count into v_lead, v_n;
  if v_n = 0 then return jsonb_build_object('ok', true, 'files', 0); end if;
  select ref into v_ref from public.powertown_leads where id = v_lead;
  insert into public.powertown_lead_events (lead_id, kind, note, created_by) values (v_lead, 'upload', v_n || ' Datei(en) hochgeladen', null);
  perform public.powertown_notify('abrechnung_eingegangen', v_ref);
  return jsonb_build_object('ok', true, 'files', v_n);
end $$;

-- Für die Upload-Edge-Function: Kunde reicht die Abrechnung später nach (Link bleibt gültig)
create or replace function public.powertown_upload_later(p_token text) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare v_link uuid; v_lead uuid; v_ref text; v_exp timestamptz;
begin
  v_link := public.powertown_upload_check(p_token);
  if v_link is null then return jsonb_build_object('ok', false); end if;
  select lead_id, expires_at into v_lead, v_exp from public.powertown_upload_links where id = v_link;
  update public.powertown_leads set docs_later_at = coalesce(docs_later_at, now()) where id = v_lead returning ref into v_ref;
  if not exists (select 1 from public.powertown_lead_events where lead_id = v_lead and kind = 'upload' and note like 'Kunde reicht%' and created_at > now() - interval '1 day') then
    insert into public.powertown_lead_events (lead_id, kind, note, created_by) values (v_lead, 'upload', 'Kunde reicht die Abrechnung später nach', null);
    perform public.powertown_notify('abrechnung_spaeter', v_ref);
  end if;
  return jsonb_build_object('ok', true, 'expires_at', v_exp);
end $$;

-- Fällige Rückrufe, Fristen und Wiedervorlagen als Benachrichtigung vormerken (täglich aufrufen; ohne pg_cron per Knopf)
create or replace function public.powertown_plan_notifications() returns integer
language plpgsql security definer set search_path to '' as $$
declare n int := 0; k int;
begin
  if not public.is_admin() and not public.powertown_is_service() then raise exception 'nur Admin'; end if;
  insert into public.powertown_notifications (kind, lead_ref)
  select 'rueckruf_faellig', l.ref from public.powertown_leads l
  where l.callback_at < now() + interval '1 day' and l.status not in ('abgeschlossen','kein_abschluss','storniert')
    and not exists (select 1 from public.powertown_notifications x where x.kind = 'rueckruf_faellig' and x.lead_ref = l.ref and x.created_at > now() - interval '20 hours');
  get diagnostics k = row_count; n := n + k;
  insert into public.powertown_notifications (kind, lead_ref)
  select 'frist', l.ref from public.powertown_leads l
  where l.contract_end is not null and l.contract_end - coalesce(l.notice_period_days, 30) - 14 <= current_date
    and l.contract_end >= current_date and l.status not in ('abgeschlossen','kein_abschluss','storniert')
    and not exists (select 1 from public.powertown_notifications x where x.kind = 'frist' and x.lead_ref = l.ref and x.created_at > now() - interval '6 days');
  get diagnostics k = row_count; n := n + k;
  insert into public.powertown_notifications (kind, lead_ref)
  select 'wiedervorlage', l.ref from public.powertown_leads l
  where l.next_due <= current_date and l.status not in ('abgeschlossen','kein_abschluss','storniert')
    and not exists (select 1 from public.powertown_notifications x where x.kind = 'wiedervorlage' and x.lead_ref = l.ref and x.created_at > now() - interval '20 hours');
  get diagnostics k = row_count; n := n + k;
  insert into public.powertown_notifications (kind, lead_ref)
  select 'abrechnung_fehlt', l.ref from public.powertown_leads l
  where l.status in ('doi_ausstehend','wartet_abrechnung') and l.docs_status = 'fehlt' and l.created_at < now() - interval '2 days'
    and not exists (select 1 from public.powertown_notifications x where x.kind = 'abrechnung_fehlt' and x.lead_ref = l.ref and x.created_at > now() - interval '3 days');
  get diagnostics k = row_count; n := n + k;
  return n;
end $$;

-- Löschfrist: abgelaufene Leads löschen (Einwilligungsnachweise bleiben, siehe oben)
create or replace function public.powertown_purge() returns integer language plpgsql security definer set search_path to '' as $$
declare n integer;
begin
  if not public.is_admin() and not public.powertown_is_service() then raise exception 'nur Admin'; end if;
  delete from public.powertown_leads where delete_after < current_date
    and status in ('neu','doi_ausstehend','wartet_abrechnung','kein_abschluss','storniert','abgeschlossen');
  get diagnostics n = row_count;
  delete from public.powertown_intake_hits where created_at < now() - interval '2 days';
  delete from public.powertown_notifications where sent_at < now() - interval '90 days';
  return n;
end $$;

-- =====================================================================================================
-- Übersicht für Liste und Kanban (Hervorhebungen werden in der Datenbank berechnet)
-- =====================================================================================================
drop view if exists public.powertown_leads_overview;   -- neu anlegen, falls Spalten hinzugekommen sind (enthält keine eigenen Daten)
create view public.powertown_leads_overview with (security_invoker = true) as
select l.*,
  (l.status not in ('abgeschlossen','kein_abschluss','storniert')
     and (l.callback_at < now() or l.next_due < current_date)) as overdue,
  (l.contract_end is not null and l.status not in ('abgeschlossen','kein_abschluss','storniert')
     and l.contract_end - coalesce(l.notice_period_days, 30) - 14 <= current_date) as deadline_critical,
  public.powertown_valid_consent(l.id, 'telefon_beratung') is not null as may_call,
  public.powertown_valid_consent(l.id, 'whatsapp_kontakt') is not null as may_whatsapp,
  public.powertown_valid_consent(l.id, 'email_kontakt')    is not null as may_email,
  (select count(*) from public.powertown_documents d where d.lead_id = l.id) as documents
from public.powertown_leads l;

-- =====================================================================================================
-- Dashboard-Zahlen für einen Zeitraum (nur Admin). Plan- und Ist-Kosten getrennt.
-- =====================================================================================================
create or replace function public.powertown_stats(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path to '' as $$
declare r jsonb; v_leads int; v_qual int; v_won int; v_storno int; v_cost numeric; v_plan numeric; v_prov numeric := 0; v_prov_exp numeric := 0; v_partner jsonb;
begin
  if not public.is_admin() then raise exception 'nur Admin'; end if;
  select count(*) into v_leads from public.powertown_leads where created_at::date between p_from and p_to;
  select count(*) into v_qual from public.powertown_lead_events e where e.kind = 'status' and e.status = 'bereit_beratung' and e.created_at::date between p_from and p_to;
  select count(*) filter (where status = 'abgeschlossen'), count(*) filter (where status = 'storniert')
    into v_won, v_storno from public.powertown_leads where updated_at::date between p_from and p_to;
  select coalesce(sum(amount_eur) filter (where not is_plan), 0), coalesce(sum(amount_eur) filter (where is_plan), 0)
    into v_cost, v_plan from public.powertown_costs where day between p_from and p_to;
  -- Provision aus den Abschlüssen beim Partner (Tabelle aus wechselmeister_freigabe.sql), sonst aus dem Lead
  if to_regclass('public.powertown_contracts') is not null then
    execute $q$ select coalesce(sum(provision_received) filter (where provision_paid_at between $1 and $2), 0),
                      coalesce(sum(provision_expected) filter (where created_at::date between $1 and $2 and status not in ('abgelehnt','storniert')), 0),
                      coalesce(jsonb_object_agg(partner, n) filter (where partner is not null), '{}')
               from (select *, count(*) over (partition by partner) n from public.powertown_contracts where created_at::date between $1 and $2) c $q$
      into v_prov, v_prov_exp, v_partner using p_from, p_to;
  end if;
  if v_prov = 0 then
    select coalesce(sum(provision_eur), 0) into v_prov from public.powertown_leads where status = 'abgeschlossen' and updated_at::date between p_from and p_to;
  end if;
  select jsonb_build_object(
    'zeitraum', jsonb_build_array(p_from, p_to),
    'neue_anfragen', v_leads,
    'doi_offen', (select count(*) from public.powertown_leads where status = 'doi_ausstehend'),
    'abrechnung_fehlt', (select count(*) from public.powertown_leads where status = 'wartet_abrechnung'),
    'beratungsbereit', (select count(*) from public.powertown_leads where status = 'bereit_beratung'),
    'rueckrufe_geplant', (select count(*) from public.powertown_leads where callback_at >= now() and status not in ('abgeschlossen','kein_abschluss','storniert')),
    'rueckrufe_ueberfaellig', (select count(*) from public.powertown_leads where callback_at < now() and status not in ('abgeschlossen','kein_abschluss','storniert')),
    'beratungen', (select count(*) from public.powertown_lead_events where kind = 'beratung' and created_at::date between p_from and p_to),
    'abschluesse_strom', (select count(*) from public.powertown_leads where status = 'abgeschlossen' and product = 'strom' and updated_at::date between p_from and p_to),
    'abschluesse_gas', (select count(*) from public.powertown_leads where status = 'abgeschlossen' and product = 'gas' and updated_at::date between p_from and p_to),
    'abschluesse_beides', (select count(*) from public.powertown_leads where status = 'abgeschlossen' and product = 'beides' and updated_at::date between p_from and p_to),
    'abschlussquote_pct', case when v_leads > 0 then round(100.0 * v_won / v_leads, 1) end,
    'stornoquote_pct', case when v_won + v_storno > 0 then round(100.0 * v_storno / (v_won + v_storno), 1) end,
    'beratungsdauer_min_schnitt', (select round(avg(consult_minutes), 0) from public.powertown_leads where consult_minutes is not null and updated_at::date between p_from and p_to),
    'ersparnis_eur_schnitt', (select round(avg(savings_eur), 2) from public.powertown_leads where status = 'abgeschlossen' and savings_eur is not null and updated_at::date between p_from and p_to),
    'provision_eur', v_prov,
    'provision_erwartet_eur', v_prov_exp,
    'kosten_ist_eur', v_cost,
    'kosten_plan_eur', v_plan,
    'kosten_pro_lead', case when v_leads > 0 then round(v_cost / v_leads, 2) end,
    'kosten_pro_qualifiziertem_lead', case when v_qual > 0 then round(v_cost / v_qual, 2) end,
    'kosten_pro_abschluss', case when v_won > 0 then round(v_cost / v_won, 2) end,
    'deckungsbeitrag_eur', v_prov - v_cost,
    'nach_partner', v_partner,
    'hinweis', 'Ist-Werte aus der Datenbank; kosten_plan_eur sind Planannahmen und fließen nicht in die Ist-Rechnung ein.'
  ) into r;
  return r;
end $$;

-- Statuswechsel automatisch im Verlauf festhalten (Grundlage für Auswertungen)
create or replace function public.powertown_log_status() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.status is distinct from old.status then
    insert into public.powertown_lead_events (lead_id, kind, status, note) values (new.id, 'status', new.status, old.status || ' → ' || new.status);
  end if;
  return null;
end $$;
drop trigger if exists powertown_log_status on public.powertown_leads;
create trigger powertown_log_status after update on public.powertown_leads for each row execute function public.powertown_log_status();

-- =====================================================================================================
-- Zugriffsregeln: nur Admin. Anonyme: nur Double-Opt-in bestätigen. Service-Rolle: Upload-Funktionen.
-- =====================================================================================================
alter table public.powertown_leads          enable row level security;
alter table public.powertown_lead_events    enable row level security;
alter table public.powertown_consents       enable row level security;
alter table public.powertown_upload_links   enable row level security;
alter table public.powertown_documents      enable row level security;
alter table public.powertown_notifications  enable row level security;
alter table public.powertown_costs          enable row level security;
alter table public.powertown_exports        enable row level security;
alter table public.powertown_settings       enable row level security;
alter table public.powertown_action_log     enable row level security;
alter table public.powertown_intake_hits    enable row level security;   -- keine Policy: nur Service-Rolle

drop policy if exists "Admin alles" on public.powertown_leads;
drop policy if exists "Admin alles" on public.powertown_lead_events;
drop policy if exists "Admin lesen" on public.powertown_consents;
drop policy if exists "Admin lesen" on public.powertown_upload_links;
drop policy if exists "Admin lesen" on public.powertown_documents;
drop policy if exists "Admin alles" on public.powertown_notifications;
drop policy if exists "Admin alles" on public.powertown_costs;
drop policy if exists "Admin lesen" on public.powertown_exports;
drop policy if exists "Admin anlegen wenn freigegeben" on public.powertown_exports;
drop policy if exists "Admin alles" on public.powertown_settings;
drop policy if exists "Admin lesen" on public.powertown_action_log;
create policy "Admin alles" on public.powertown_leads         for all    to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "Admin alles" on public.powertown_lead_events   for all    to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "Admin lesen" on public.powertown_consents      for select to authenticated using (public.is_admin());
create policy "Admin lesen" on public.powertown_upload_links  for select to authenticated using (public.is_admin());
create policy "Admin lesen" on public.powertown_documents     for select to authenticated using (public.is_admin());
drop policy if exists "Admin anlegen" on public.powertown_documents;
create policy "Admin anlegen" on public.powertown_documents   for insert to authenticated with check (public.is_admin());
create policy "Admin alles" on public.powertown_notifications for all    to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "Admin alles" on public.powertown_costs         for all    to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "Admin alles" on public.powertown_settings      for all    to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "Admin lesen" on public.powertown_action_log    for select to authenticated using (public.is_admin());
create policy "Admin lesen" on public.powertown_exports       for select to authenticated using (public.is_admin());
create policy "Admin anlegen wenn freigegeben" on public.powertown_exports for insert to authenticated
  with check (public.is_admin() and exists (select 1 from public.powertown_settings s where s.id = 1 and s.export_enabled));

-- Speicher: Abrechnungen nur für Admins lesbar; hochladen nur über die Edge Function (Service-Rolle)
drop policy if exists "Powertown Belege Admin lesen" on storage.objects;
drop policy if exists "Powertown Belege Admin hochladen" on storage.objects;
create policy "Powertown Belege Admin hochladen" on storage.objects for insert to authenticated
  with check (bucket_id = 'powertown-belege' and public.is_admin());
create policy "Powertown Belege Admin lesen" on storage.objects for select to authenticated
  using (bucket_id = 'powertown-belege' and public.is_admin());

revoke all on public.powertown_leads, public.powertown_lead_events, public.powertown_consents, public.powertown_upload_links,
              public.powertown_documents, public.powertown_notifications, public.powertown_costs, public.powertown_exports,
              public.powertown_settings, public.powertown_action_log, public.powertown_intake_hits
       from anon, authenticated;
revoke all on public.powertown_leads_overview from anon, authenticated;
grant select, insert, update, delete on public.powertown_leads, public.powertown_lead_events, public.powertown_costs to authenticated;
grant select on public.powertown_consents, public.powertown_upload_links, public.powertown_documents, public.powertown_leads_overview to authenticated;
grant insert on public.powertown_documents to authenticated;
grant select, update on public.powertown_notifications, public.powertown_settings to authenticated;
grant select, insert on public.powertown_exports to authenticated;
grant select on public.powertown_action_log to authenticated;

do $$ declare f text; begin
  foreach f in array array['powertown_is_service()','powertown_new_token()','powertown_hash(text)','powertown_notify(text,text)',
    'powertown_valid_consent(uuid,text)','powertown_add_consent(uuid,text,text,text,text)','powertown_revoke_consent(uuid,text)',
    'powertown_issue_doi(uuid)','powertown_confirm_doi(text)','powertown_create_upload_link(uuid)','powertown_revoke_upload_link(uuid)',
    'powertown_upload_check(text)','powertown_upload_register(text,text,text,integer,text)','powertown_upload_finish(text)','powertown_upload_later(text)',
    'powertown_plan_notifications()','powertown_purge()','powertown_stats(date,date)',
    'powertown_leads_guard()','powertown_leads_after_insert()','powertown_events_guard()','powertown_consents_guard()','powertown_log_status()']
  loop execute format('revoke all on function public.%s from public, anon, authenticated', f); end loop;
end $$;
grant execute on function public.powertown_valid_consent(uuid,text), public.powertown_add_consent(uuid,text,text,text,text),
  public.powertown_revoke_consent(uuid,text), public.powertown_issue_doi(uuid), public.powertown_create_upload_link(uuid),
  public.powertown_revoke_upload_link(uuid), public.powertown_plan_notifications(), public.powertown_purge(),
  public.powertown_stats(date,date) to authenticated;
grant execute on function public.powertown_confirm_doi(text) to anon, authenticated;
grant execute on function public.powertown_upload_check(text), public.powertown_upload_register(text,text,text,integer,text),
  public.powertown_upload_finish(text), public.powertown_upload_later(text), public.powertown_issue_doi(uuid), public.powertown_plan_notifications(),
  public.powertown_revoke_consent(uuid,text), public.powertown_purge() to service_role;
-- Optional, sobald pg_cron aktiv ist: select cron.schedule('powertown-taeglich', '15 6 * * *', 'select public.powertown_plan_notifications(); select public.powertown_purge();');
