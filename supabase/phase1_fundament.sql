-- P² Sales MultiTool – Phase 1 „Systemfundament“ (Masterprompt vom 03.12.2026, Abschnitte 6, 13, 23, 26).
-- Darf mehrfach ausgeführt werden. Löscht keine Daten, ändert keine bestehenden Rechte.
--
-- Inhalt
--  1) Rollenmodell: 11 Rollen, Zuweisung nur durch den Geschäftsführer, Freigabe-Status je Rolle.
--     Bestehende Zugänge behalten ihren Zugriff (Admin bleibt Admin). Rollen steuern ab Phase 2 die neuen Bereiche.
--  2) Neue Zugänge starten gesperrt, bis ein Admin sie freischaltet. Nur Admins dürfen Rolle/Sperre ändern.
--  3) Leadquellen (13 feste Quellen), Qualität je Lead, Privat/Gewerbe; gemeinsame Pipeline-Sicht und Dublettenabgleich.
--  4) Änderungsprotokoll für sensible Tabellen (wer, wann, was; personenbezogene Felder maskiert).
--
-- Rücksetzung (falls nötig): siehe Abschnitt „Rücksetzung“ am Dateiende.

-- 1) Rollen --------------------------------------------------------------------------------------------------
create table if not exists public.app_roles (
  key        text primary key,
  label      text not null,
  sort       smallint not null,
  admin_only boolean not null default false,  -- nur für Zugänge mit Admin-Rechten vergebbar
  note       text not null default ''
);
insert into public.app_roles (key, label, sort, admin_only, note) values
  ('geschaeftsfuehrer',    'Geschäftsführer',          1,  true,  'zentrale Kontrolle, gibt Rollen, Provisionsmodelle und Auszahlungen frei'),
  ('administrator',        'Administrator',            2,  true,  'technische Verwaltung'),
  ('vertriebsleiter',      'Bundesweiter Vertriebsleiter', 3, false, 'Karrierestufe 7'),
  ('regionalleiter',       'Regionalleiter',           4,  false, 'Karrierestufe 6'),
  ('standortleiter',       'Standortleiter',           5,  false, 'Karrierestufe 5'),
  ('teamleiter',           'Teamleiter',               6,  false, 'Karrierestufe 4'),
  ('senior_sales_partner', 'Senior Sales Partner',     7,  false, 'Karrierestufe 3'),
  ('sales_partner',        'Sales Partner',            8,  false, 'Karrierestufe 2'),
  ('tippgeber',            'Tippgeber',                9,  false, 'P² PartnerConnect, Karrierestufe 1'),
  ('inside_sales',         'Inside Sales',             10, false, 'Rückrufe, Beratungsvorbereitung'),
  ('kundenservice',        'Kundenservice',            11, false, 'Servicefälle, Wiedervorlagen')
on conflict (key) do update set label = excluded.label, sort = excluded.sort, admin_only = excluded.admin_only, note = excluded.note;
alter table public.app_roles enable row level security;
drop policy if exists "Rollen lesen" on public.app_roles;
create policy "Rollen lesen" on public.app_roles for select to authenticated using (public.is_active());
grant select on public.app_roles to authenticated;

create table if not exists public.user_roles (
  user_id    uuid not null references auth.users(id) on delete cascade,
  role_key   text not null references public.app_roles(key),
  status     text not null default 'freigegeben' check (status in ('beantragt', 'freigegeben', 'entzogen')),
  granted_by uuid references auth.users(id) on delete set null,
  granted_at timestamptz,
  created_at timestamptz not null default now(),
  note       text not null default '' check (char_length(note) <= 300),
  primary key (user_id, role_key)
);
create index if not exists user_roles_role on public.user_roles (role_key, status);

-- Rolle des angemeldeten Nutzers (freigegeben, Zugang aktiv)
create or replace function public.has_role(p_role text) returns boolean language sql stable security definer set search_path to '' as $$
  select exists (select 1 from public.user_roles r join public.profiles p on p.id = r.user_id and p.active
                  where r.user_id = auth.uid() and r.role_key = p_role and r.status = 'freigegeben');
$$;
create or replace function public.is_gf() returns boolean language sql stable security definer set search_path to '' as $$
  select public.has_role('geschaeftsfuehrer') and public.is_admin();
$$;
create or replace function public.my_roles() returns setof text language sql stable security definer set search_path to '' as $$
  select r.role_key from public.user_roles r where r.user_id = auth.uid() and r.status = 'freigegeben' and public.is_active();
$$;
revoke all on function public.has_role(text), public.is_gf(), public.my_roles() from public, anon;
grant execute on function public.has_role(text), public.is_gf(), public.my_roles() to authenticated;

alter table public.user_roles enable row level security;
drop policy if exists "eigene Rollen lesen" on public.user_roles;
drop policy if exists "Admin liest Rollen" on public.user_roles;
drop policy if exists "GF verwaltet Rollen" on public.user_roles;
create policy "eigene Rollen lesen" on public.user_roles for select to authenticated using (user_id = auth.uid() and public.is_active());
create policy "Admin liest Rollen"  on public.user_roles for select to authenticated using (public.is_admin());
create policy "GF verwaltet Rollen" on public.user_roles for all to authenticated using (public.is_gf()) with check (public.is_gf());
grant select, insert, update, delete on public.user_roles to authenticated;

-- Regeln: Admin-Rollen nur für Admin-Zugänge; Freigabe stempeln; der letzte Geschäftsführer bleibt.
create or replace function public.user_roles_guard() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if tg_op = 'DELETE' or (tg_op = 'UPDATE' and old.role_key = 'geschaeftsfuehrer' and old.status = 'freigegeben' and (new.status <> 'freigegeben' or new.role_key <> 'geschaeftsfuehrer')) then
    if old.role_key = 'geschaeftsfuehrer' and old.status = 'freigegeben' and not exists (
         select 1 from public.user_roles r where r.role_key = 'geschaeftsfuehrer' and r.status = 'freigegeben' and r.user_id <> old.user_id) then
      raise exception 'Der letzte Geschäftsführer kann nicht entfernt werden.';
    end if;
    if tg_op = 'DELETE' then return old; end if;
  end if;
  if (select a.admin_only from public.app_roles a where a.key = new.role_key)
     and not exists (select 1 from public.profiles p where p.id = new.user_id and p.role = 'admin') then
    raise exception 'Diese Rolle ist nur für Zugänge mit Admin-Rechten vorgesehen.';
  end if;
  if new.status = 'freigegeben' and (tg_op = 'INSERT' or old.status is distinct from 'freigegeben') then
    new.granted_at := now(); new.granted_by := coalesce(auth.uid(), new.granted_by);
  end if;
  return new;
end $$;
drop trigger if exists user_roles_guard on public.user_roles;
create trigger user_roles_guard before insert or update or delete on public.user_roles for each row execute function public.user_roles_guard();

-- Übernahme der bestehenden Zugänge (nur beim ersten Lauf, wenn noch keine Rollen existieren):
--  * Florian (f.pfeufer@…) → Geschäftsführer + Administrator; weitere Admins → Administrator
--  * aktive Mitglieder → Sales Partner; Teamleiter (Videocall-Liste oder Personal) → zusätzlich Teamleiter
do $$ begin
  if not exists (select 1 from public.user_roles) then
    insert into public.user_roles (user_id, role_key, note)
      select id, 'geschaeftsfuehrer', 'Übernahme 03.12.2026' from public.profiles where role = 'admin' and lower(email) like 'f.pfeufer@%';
    insert into public.user_roles (user_id, role_key, note)
      select id, 'administrator', 'Übernahme 03.12.2026' from public.profiles where role = 'admin';
    insert into public.user_roles (user_id, role_key, note)
      select id, 'sales_partner', 'Übernahme 03.12.2026' from public.profiles where role = 'member';
    insert into public.user_roles (user_id, role_key, note)
      select distinct p.id, 'teamleiter', 'Übernahme 03.12.2026' from public.profiles p
       where p.role = 'member' and (exists (select 1 from public.team_leads t where t.user_id = p.id)
                                 or exists (select 1 from public.hr_employees e where e.user_id = p.id and e.is_team_lead));
  end if;
end $$;

-- 2) Neue Zugänge starten gesperrt; Rolle/Sperre nur durch Admins ----------------------------------------
create or replace function public.profiles_guard() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if tg_op = 'INSERT' then
    -- Ausnahme: allererster Zugang (Einrichtung)
    if exists (select 1 from public.profiles) then new.active := false; new.role := 'member'; end if;
    return new;
  end if;
  if (new.role is distinct from old.role or new.active is distinct from old.active)
     and auth.uid() is not null and not public.is_admin() then
    raise exception 'Nur Admins dürfen Rolle oder Sperre ändern.';
  end if;
  if new.id = auth.uid() and old.role = 'admin' and new.role <> 'admin' then
    raise exception 'Du kannst dir die Admin-Rechte nicht selbst entziehen.';
  end if;
  return new;
end $$;
drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before insert or update on public.profiles for each row execute function public.profiles_guard();

-- 3) Leadquellen, Qualität, Segment ------------------------------------------------------------------------
create table if not exists public.lead_sources (key text primary key, label text not null, sort smallint not null);
insert into public.lead_sources (key, label, sort) values
  ('door_to_door', 'Door-to-Door', 1), ('instagram', 'Instagram', 2), ('facebook', 'Facebook', 3), ('linkedin', 'LinkedIn', 4),
  ('powertown', 'Powertown', 5), ('website', 'Website', 6), ('landingpage', 'Landingpage / Tarifcheck', 7), ('whatsapp', 'WhatsApp', 8),
  ('email', 'E-Mail', 9), ('partnerconnect', 'P² PartnerConnect', 10), ('empfehlung', 'Persönliche Empfehlung', 11),
  ('vibe_prospecting', 'Vibe Prospecting', 12), ('manuell', 'Weitere manuelle Quelle', 13)
on conflict (key) do update set label = excluded.label, sort = excluded.sort;
alter table public.lead_sources enable row level security;
drop policy if exists "Quellen lesen" on public.lead_sources;
create policy "Quellen lesen" on public.lead_sources for select to authenticated using (public.is_active());
grant select on public.lead_sources to authenticated;

-- Telefon-CRM: Quelle (leer = noch zuordnen), Qualität, Segment
alter table public.leads
  add column if not exists lead_source text references public.lead_sources(key),
  add column if not exists quality     text not null default 'ungeprueft',
  add column if not exists quality_note text not null default '',
  add column if not exists segment     text not null default 'gewerbe';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'leads_quality_check') then
    alter table public.leads add constraint leads_quality_check check (quality in ('ungeprueft', 'gut', 'mittel', 'schlecht'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'leads_segment_check') then
    alter table public.leads add constraint leads_segment_check check (segment in ('privat', 'gewerbe', 'partner'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'leads_quality_note_check') then
    alter table public.leads add constraint leads_quality_note_check check (char_length(quality_note) <= 500);
  end if;
end $$;
create index if not exists leads_lead_source on public.leads (lead_source);

-- Powertown: Segment (Quelle gibt es dort schon)
alter table public.powertown_leads add column if not exists segment text not null default 'privat';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'powertown_leads_segment_check') then
    alter table public.powertown_leads add constraint powertown_leads_segment_check check (segment in ('privat', 'gewerbe', 'partner'));
  end if;
end $$;

-- Zuordnung der bestehenden Powertown-Quellen zu den 13 Leadquellen
create or replace function public.p2_source_key(p text) returns text language sql immutable set search_path to '' as $$
  select case p
    when 'powertown_instagram' then 'instagram' when 'powertown_facebook' then 'facebook'
    when 'powertown_landingpage' then 'landingpage' when 'homepage' then 'website'
    when 'vibe_prospecting' then 'vibe_prospecting' when 'whatsapp' then 'whatsapp' when 'empfehlung' then 'empfehlung'
    when 'door_to_door' then 'door_to_door' else 'manuell' end;
$$;

-- Gemeinsame Pipeline (nur Admin). Statuswerte nach Masterprompt; die Originalwerte bleiben unverändert erhalten.
create or replace function public.p2_pipeline()
returns table (kind text, id uuid, ref text, name text, source text, segment text, stage text, raw_status text,
               created_at timestamptz, next_date date, email text, phone text)
language sql stable security definer set search_path to '' as $$
  select 'powertown', l.id, l.ref, l.name, public.p2_source_key(l.source), l.segment,
         case l.status when 'neu' then 'Neu' when 'doi_ausstehend' then 'Kontaktfreigabe ausstehend'
           when 'wartet_abrechnung' then 'Rechnung ausstehend'
           when 'abrechnung_eingegangen' then 'Qualifiziert' when 'abrechnung_pruefung' then 'Qualifiziert'
           when 'vergleich_vorbereitet' then 'Qualifiziert' when 'bereit_beratung' then 'Qualifiziert'
           when 'rueckruf_geplant' then 'Rückruf geplant' when 'kontaktiert' then 'Beratung erfolgt'
           when 'angebot' then 'Angebot vorbereitet' when 'abgeschlossen' then 'Vertrag eingereicht'
           when 'storniert' then 'Storniert' when 'kein_abschluss' then 'Kein Abschluss' when 'wiedervorlage' then 'Wiedervorlage'
           else l.status end,
         l.status, l.created_at, null::date, l.email, l.phone
    from public.powertown_leads l where public.is_admin()
  union all
  select 'telefon', d.id, null, d.company || coalesce(' – ' || d.contact_name, ''), coalesce(d.lead_source, ''), d.segment,
         case d.status when 'neu' then 'Neu' when 'nicht_erreicht' then 'Rückruf geplant' when 'rueckruf' then 'Rückruf geplant'
           when 'interesse' then 'Qualifiziert' when 'termin' then 'Rückruf geplant' when 'angebot' then 'Angebot vorbereitet'
           when 'abschluss' then 'Vertrag eingereicht' when 'kein_interesse' then 'Kein Abschluss' when 'falsche_nummer' then 'Kein Abschluss'
           else d.status end,
         d.status, d.created_at, d.next_call, d.email, d.phone
    from public.leads d where public.is_admin()
  union all
  select 'auftrag', o.id, o.ref, o.first_name || ' ' || o.last_name, case o.channel when 'vertreter' then 'door_to_door' else 'website' end, 'privat',
         case when o.kind = 'anfrage' then 'Neu' else case o.status when 'neu' then 'Kundenzustimmung erteilt' when 'bestaetigt' then 'Kundenzustimmung erteilt'
           when 'uebermittelt' then 'Vertrag eingereicht' when 'aktiv' then 'Vertrag bestätigt'
           when 'abgelehnt' then 'Storniert' when 'storniert' then 'Storniert' else o.status end end,
         o.status, o.created_at, null::date, o.email, o.phone
    from public.wm_orders o where public.is_admin();
$$;

-- Dublettenabgleich: gleiche E-Mail oder gleiche Telefonnummer (nur Ziffern, ohne 0/49 am Anfang) über alle Quellen.
-- Zeigt nur an, führt nichts automatisch zusammen.
create or replace function public.p2_duplicates()
returns table (match_on text, match_value text, n bigint, items jsonb)
language sql stable security definer set search_path to '' as $$
  with p as (select * from public.p2_pipeline()),
  k as (
    select 'E-Mail' m, lower(trim(email)) v, kind, id, ref, name, stage from p where coalesce(trim(email), '') <> ''
    union all
    select 'Telefon', regexp_replace(regexp_replace(phone, '\D', '', 'g'), '^(0049|49|0)', ''), kind, id, ref, name, stage
      from p where length(regexp_replace(coalesce(phone, ''), '\D', '', 'g')) >= 6)
  select m, case when m = 'E-Mail' then v else '…' || right(v, 4) end, count(*),
         jsonb_agg(jsonb_build_object('kind', kind, 'id', id, 'ref', ref, 'name', name, 'stage', stage) order by kind)
    from k group by m, v having count(*) > 1 order by count(*) desc limit 300;
$$;
revoke all on function public.p2_pipeline(), public.p2_duplicates() from public, anon;
grant execute on function public.p2_pipeline(), public.p2_duplicates() to authenticated;

-- 4) Änderungsprotokoll --------------------------------------------------------------------------------------
create table if not exists public.audit_log (
  id         bigint generated always as identity primary key,
  at         timestamptz not null default now(),
  actor      uuid,                       -- angemeldeter Nutzer (leer = System/Server)
  tbl        text not null,
  row_id     text,
  action     text not null check (action in ('INSERT', 'UPDATE', 'DELETE')),
  changes    jsonb not null default '{}'  -- geänderte Felder: {"feld": [alt, neu]}; personenbezogene Werte maskiert
);
create index if not exists audit_log_at on public.audit_log (at desc);
create index if not exists audit_log_tbl on public.audit_log (tbl, row_id);
alter table public.audit_log enable row level security;
drop policy if exists "Admin liest Protokoll" on public.audit_log;
create policy "Admin liest Protokoll" on public.audit_log for select to authenticated using (public.is_admin());
grant select on public.audit_log to authenticated;   -- schreiben nur über den Trigger

create or replace function public.p2_audit() returns trigger language plpgsql security definer set search_path to '' as $$
declare o jsonb; n jsonb; ch jsonb := '{}'; k text; mask constant text := '(email|phone|telefon|iban|bic|tax|steuer|birth|geburt|street|strasse|zip|plz|city|ort|meter|zaehler|malo|signature|token|hash|ip|address|adresse|first_name|last_name|contact_name|account_holder|vat_id|message|notes|note)';
begin
  o := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  n := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  for k in select jsonb_object_keys(coalesce(n, o)) loop
    continue when k in ('updated_at', 'created_at');
    if tg_op = 'UPDATE' and (o -> k) is not distinct from (n -> k) then continue; end if;
    if tg_op = 'INSERT' and (n -> k) = 'null'::jsonb then continue; end if;
    if k ~* mask then
      ch := ch || jsonb_build_object(k, jsonb_build_array(case when o ? k and o -> k <> 'null'::jsonb then '***' end, case when n ? k and n -> k <> 'null'::jsonb then '***' end));
    else
      ch := ch || jsonb_build_object(k, jsonb_build_array(o -> k, n -> k));
    end if;
  end loop;
  if tg_op = 'UPDATE' and ch = '{}'::jsonb then return null; end if;
  insert into public.audit_log (actor, tbl, row_id, action, changes)
  values (auth.uid(), tg_table_name, coalesce(n ->> 'id', o ->> 'id', n ->> 'user_id', o ->> 'user_id', n ->> 'tariff_id', o ->> 'tariff_id', n ->> 'agent_id', o ->> 'agent_id'), tg_op, ch);
  return null;
end $$;
revoke all on function public.p2_audit() from public, anon, authenticated;

do $$ declare t text; begin
  foreach t in array array['profiles', 'user_roles', 'hr_employees', 'hr_settings', 'wm_orders', 'wm_settings', 'wm_tariff_provision',
                           'wm_agent_share', 'wm_tariffs', 'powertown_settings', 'powertown_leads', 'leads'] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists p2_audit on public.%I', t);
      execute format('create trigger p2_audit after insert or update or delete on public.%I for each row execute function public.p2_audit()', t);
    end if;
  end loop;
end $$;

-- Rücksetzung -----------------------------------------------------------------------------------------------
-- drop trigger p2_audit on <jede Tabelle oben>; drop trigger profiles_guard on public.profiles;
-- drop trigger user_roles_guard on public.user_roles;
-- Tabellen app_roles, user_roles, lead_sources, audit_log und die neuen Spalten können bleiben (werden sonst nirgends benutzt).
