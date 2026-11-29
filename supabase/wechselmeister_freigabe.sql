-- P² Sales MultiTool: Wechselfreigabe – kein Anbieterwechsel ohne Gespräch und ausdrückliche Zustimmung des Kunden.
-- ENTWURF (29.11.2026) – erst nach juristischer Freigabe des Vollmachtstextes und Florians ausdrücklichem OK ausführen.
-- Reihenfolge: zuerst powertown_leads.sql, dann diese Datei. Darf mehrfach ausgeführt werden.
--
-- Was diese Datei erzwingt (in der Datenbank, für alle – auch Admins und die Service-Rolle):
--  1. Ein Wechselmeister-Auftrag kann nur auf "übermittelt"/"aktiv" gesetzt oder mit transfer_at versehen werden,
--     wenn eine bestätigte, nicht widerrufene, nicht verbrauchte Wechselfreigabe für genau diesen Auftrag und Tarif vorliegt.
--  2. Ein Powertown-Lead kann nur auf "abgeschlossen" gesetzt werden, wenn eine bestätigte Freigabe vorliegt (Trigger in powertown_leads.sql).
--  3. Eine Freigabe entsteht nur aus einem dokumentierten Gespräch (Datum, Art, Berater, Notiz) und wird vom Kunden selbst bestätigt:
--     per einmaligem E-Mail-Link oder per Unterschrift. Schweigen bestätigt nichts; es gibt keinen Zeitablauf, der etwas auslöst.
--  4. Neue Dauervollmachten der Fassung V1 (automatischer Wechsel bei Schweigen) werden abgelehnt.
--  5. Ein Widerruf sperrt sofort alle noch nicht ausgeführten Wechsel aus dieser Freigabe.

create table if not exists public.wm_switch_approvals (
  id              uuid primary key default gen_random_uuid(),
  ref             text not null unique default upper(substr(md5(gen_random_uuid()::text), 1, 8)),
  created_at      timestamptz not null default now(),
  order_id        uuid references public.wm_orders(id) on delete cascade,
  lead_id         uuid references public.powertown_leads(id) on delete cascade,
  tariff          jsonb not null,                    -- Anbieter, Tarifname, Preise, Laufzeit, Preisgarantie, Jahreskosten, Quelle/Stand
  text_version    text not null,                     -- Fassung des Wechselauftrags (Text 2)
  text_sha256     text,
  talk_at         timestamptz not null,              -- persönliches Gespräch
  talk_mode       text not null check (talk_mode in ('telefon','vor_ort','video')),
  talk_by         uuid default auth.uid(),
  talk_note       text not null check (length(trim(talk_note)) >= 10 and length(talk_note) <= 2000),
  token_hash      text unique,                       -- sha256 des Bestätigungslinks
  link_expires_at timestamptz,
  confirmed_at    timestamptz,
  confirm_method  text check (confirm_method is null or confirm_method in ('email_link','link_unterschrift','unterschrift','portal_unterschrift')),
  confirm_meta    jsonb,
  signature       text,                              -- nur bei Unterschrift (PNG als data-URL)
  valid_until     timestamptz,                       -- Einzelvollmacht erlischt spätestens hier
  revoked_at      timestamptz,
  revoked_via     text,
  used_at         timestamptz,                       -- Wechsel ausgelöst
  constraint wm_switch_one_target check (num_nonnulls(order_id, lead_id) = 1),
  constraint wm_switch_tariff_named check (coalesce(tariff->>'provider', '') <> '' and coalesce(tariff->>'name', '') <> '')
);
alter table public.wm_switch_approvals add column if not exists signer_name text check (signer_name is null or length(signer_name) between 2 and 120);
alter table public.wm_switch_approvals drop constraint if exists wm_switch_approvals_confirm_method_check;
alter table public.wm_switch_approvals add constraint wm_switch_approvals_confirm_method_check
  check (confirm_method is null or confirm_method in ('email_link','link_unterschrift','unterschrift','portal_unterschrift'));
create index if not exists wm_switch_approvals_order on public.wm_switch_approvals (order_id);
create index if not exists wm_switch_approvals_lead  on public.wm_switch_approvals (lead_id);

-- Gesprächs- und Tarifangaben sind nach dem Anlegen unveränderlich
create or replace function public.wm_switch_approvals_guard() returns trigger language plpgsql set search_path to '' as $$
begin
  if tg_op = 'DELETE' then raise exception 'Wechselfreigaben werden nicht gelöscht (Nachweis).'; end if;
  if (new.order_id, new.lead_id, new.tariff, new.text_version, new.text_sha256, new.talk_at, new.talk_mode, new.talk_by, new.talk_note, new.created_at)
     is distinct from (old.order_id, old.lead_id, old.tariff, old.text_version, old.text_sha256, old.talk_at, old.talk_mode, old.talk_by, old.talk_note, old.created_at)
     or (old.confirmed_at is not null and (new.confirmed_at, new.confirm_method, new.confirm_meta, new.signature, new.signer_name)
                                          is distinct from (old.confirmed_at, old.confirm_method, old.confirm_meta, old.signature, old.signer_name))
     or (old.revoked_at is not null and new.revoked_at is distinct from old.revoked_at)
     or (old.used_at is not null and new.used_at is distinct from old.used_at) then
    raise exception 'Wechselfreigaben sind nach dem Anlegen unveränderlich (nur Bestätigung, Widerruf, Ausführung).';
  end if;
  return new;
end $$;
drop trigger if exists wm_switch_approvals_guard on public.wm_switch_approvals;
create trigger wm_switch_approvals_guard before update or delete on public.wm_switch_approvals
  for each row execute function public.wm_switch_approvals_guard();

-- Gibt es eine gültige Freigabe für diesen Auftrag (und diesen Tarif)? Auch für die Edge Function wechselmeister-sync.
create or replace function public.wm_transfer_allowed(p_order uuid) returns boolean
language sql stable security definer set search_path to '' as $$
  select exists (
    select 1 from public.wm_switch_approvals a join public.wm_orders o on o.id = a.order_id
    where a.order_id = p_order and a.confirmed_at is not null and a.revoked_at is null and a.used_at is null
      and a.valid_until > now()
      and a.tariff->>'provider' = o.tariff->>'provider' and a.tariff->>'name' = o.tariff->>'name');
$$;

-- Sperre am Wechselmeister-Auftrag
create or replace function public.wm_orders_switch_lock() returns trigger language plpgsql security definer set search_path to '' as $$
declare v_id uuid;
begin
  if tg_op = 'INSERT' then
    if new.mandate then
      raise exception 'Die Dauervollmacht mit automatischem Wechsel ist abgeschaltet. Gewechselt wird nur nach persönlichem Gespräch und ausdrücklicher Zustimmung.';
    end if;
    if new.status <> 'neu' or new.transfer_at is not null then raise exception 'Neue Aufträge starten immer mit Status "neu".'; end if;
    return new;
  end if;
  if (new.status in ('uebermittelt','aktiv') and old.status not in ('uebermittelt','aktiv'))
     or (new.transfer_at is not null and old.transfer_at is null) then
    select a.id into v_id from public.wm_switch_approvals a
    where a.order_id = new.id and a.confirmed_at is not null and a.revoked_at is null and a.used_at is null and a.valid_until > now()
      and a.tariff->>'provider' = new.tariff->>'provider' and a.tariff->>'name' = new.tariff->>'name'
    order by a.confirmed_at desc limit 1 for update;
    if v_id is null then
      raise exception 'Kein Wechsel ohne bestätigte Wechselfreigabe des Kunden für genau diesen Tarif.';
    end if;
    update public.wm_switch_approvals set used_at = now() where id = v_id;
  end if;
  if new.mandate and not old.mandate then raise exception 'Dauervollmachten können nicht nachträglich gesetzt werden.'; end if;
  return new;
end $$;
drop trigger if exists wm_orders_switch_lock on public.wm_orders;
create trigger wm_orders_switch_lock before insert or update on public.wm_orders
  for each row execute function public.wm_orders_switch_lock();

-- Freigabe nach dem Gespräch anlegen (nur Admin). Gibt den Bestätigungsschlüssel EINMAL zurück.
create or replace function public.wm_approval_create(p_order uuid, p_lead uuid, p_tariff jsonb, p_talk_at timestamptz,
  p_talk_mode text, p_talk_note text, p_text_version text, p_text_sha256 text default null) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare v_tok text; v_id uuid; v_ref text;
begin
  if not public.is_admin() then raise exception 'nur Admin'; end if;
  if p_talk_at > now() + interval '5 minutes' then raise exception 'Das Gespräch muss vor der Freigabe stattgefunden haben.'; end if;
  if p_talk_at < now() - interval '30 days' then raise exception 'Das Gespräch liegt zu lange zurück. Bitte neu beraten.'; end if;
  if p_order is not null and not exists (select 1 from public.wm_orders o where o.id = p_order
       and o.tariff->>'provider' = p_tariff->>'provider' and o.tariff->>'name' = p_tariff->>'name') then
    raise exception 'Der Tarif der Freigabe muss dem Tarif im Auftrag entsprechen.';
  end if;
  -- ältere offene Freigaben desselben Vorgangs werden ungültig
  update public.wm_switch_approvals set revoked_at = now(), revoked_via = 'ersetzt durch neue Freigabe'
  where revoked_at is null and used_at is null and ((p_order is not null and order_id = p_order) or (p_lead is not null and lead_id = p_lead));
  v_tok := public.powertown_new_token();
  insert into public.wm_switch_approvals (order_id, lead_id, tariff, text_version, text_sha256, talk_at, talk_mode, talk_note, token_hash, link_expires_at)
  values (p_order, p_lead, p_tariff, p_text_version, p_text_sha256, p_talk_at, p_talk_mode, p_talk_note,
          public.powertown_hash(v_tok), now() + interval '7 days')
  returning id, ref into v_id, v_ref;
  if p_lead is not null then
    insert into public.powertown_lead_events (lead_id, kind, channel, note) values (p_lead, 'beratung', p_talk_mode, 'Wechselfreigabe ' || v_ref || ' angelegt, wartet auf Bestätigung des Kunden');
  end if;
  return jsonb_build_object('id', v_id, 'ref', v_ref, 'token', v_tok);
end $$;

-- Für die Bestätigungsseite: was soll der Kunde bestätigen? (anonym, nur mit gültigem Schlüssel, ohne Personendaten)
create or replace function public.wm_approval_view(p_token text) returns jsonb
language sql stable security definer set search_path to '' as $$
  select jsonb_build_object('ok', true, 'ref', a.ref, 'tariff', a.tariff, 'text_version', a.text_version,
                            'talk_at', a.talk_at, 'confirmed', a.confirmed_at is not null)
  from public.wm_switch_approvals a
  where p_token ~ '^[0-9a-f]{64}$' and a.token_hash = public.powertown_hash(p_token)
    and a.revoked_at is null and a.link_expires_at > now();
$$;

-- Kunde bestätigt per Link auf seinem eigenen Gerät (anonym, einmalig) – typischerweise während des Telefonats.
-- Mit Namen und Unterschrift (Finger/Maus) = 'link_unterschrift'; nur Häkchen = 'email_link'.
drop function if exists public.wm_approval_confirm(text,text,text);
create or replace function public.wm_approval_confirm(p_token text, p_signature text default null, p_signer text default null) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare a public.wm_switch_approvals%rowtype; v_hdr json;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return jsonb_build_object('ok', false); end if;
  if p_signature is not null and (p_signature !~ '^data:image/png;base64,[A-Za-z0-9+/=]+$' or length(p_signature) < 500 or length(p_signature) > 300000) then
    return jsonb_build_object('ok', false, 'signature', false);
  end if;
  if p_signature is not null and length(trim(coalesce(p_signer, ''))) < 2 then return jsonb_build_object('ok', false, 'name', false); end if;
  select * into a from public.wm_switch_approvals where token_hash = public.powertown_hash(p_token) for update;
  if not found or a.revoked_at is not null then return jsonb_build_object('ok', false); end if;
  if a.confirmed_at is not null then return jsonb_build_object('ok', true, 'already', true, 'ref', a.ref); end if;
  if a.link_expires_at < now() then return jsonb_build_object('ok', false, 'expired', true); end if;
  begin v_hdr := current_setting('request.headers', true)::json; exception when others then v_hdr := null; end;
  update public.wm_switch_approvals set confirmed_at = now(),
    confirm_method = case when p_signature is null then 'email_link' else 'link_unterschrift' end,
    signature = p_signature, signer_name = nullif(left(trim(coalesce(p_signer, '')), 120), ''),
    valid_until = now() + interval '3 months',
    confirm_meta = jsonb_build_object('ip_sha256', public.powertown_hash(split_part(coalesce(v_hdr->>'x-forwarded-for', ''), ',', 1)),
                                      'user_agent', left(coalesce(v_hdr->>'user-agent', ''), 300))
  where id = a.id;
  if a.lead_id is not null then
    insert into public.powertown_lead_events (lead_id, kind, note, created_by) values (a.lead_id, 'beratung',
      'Kunde hat Wechselfreigabe ' || a.ref || ' bestätigt' || case when p_signature is null then '' else ' (mit Unterschrift)' end, null);
  end if;
  return jsonb_build_object('ok', true, 'ref', a.ref);
end $$;

-- Regelfall Powertown: Der Kunde unterschreibt den Liefervertrag während des Beratungsanrufs selbst kontaktlos
-- im Portal des Partners (Stromkreis, 4Motions). P² handelt dabei nicht als Bevollmächtigter.
-- Diese Funktion hält den Nachweis fest: Gespräch, Tarif, Portal, Auftragsnummer, Zeitpunkt der Unterschrift.
create or replace function public.wm_approval_record_portal(p_lead uuid, p_tariff jsonb, p_talk_at timestamptz, p_talk_mode text,
  p_talk_note text, p_partner text, p_partner_order_no text, p_signed_at timestamptz) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare v_id uuid; v_ref text;
begin
  if not public.is_admin() then raise exception 'nur Admin'; end if;
  if p_lead is null or not exists (select 1 from public.powertown_leads where id = p_lead) then raise exception 'Lead nicht gefunden.'; end if;
  if p_partner not in ('stromkreis','4motions','sonstige') then raise exception 'Bitte das Portal angeben.'; end if;
  if length(trim(coalesce(p_partner_order_no, ''))) < 3 then raise exception 'Bitte die Auftragsnummer aus dem Portal eintragen (Nachweis der Unterschrift).'; end if;
  if p_signed_at is null or p_signed_at > now() + interval '5 minutes' then raise exception 'Die Unterschrift muss bereits erfolgt sein.'; end if;
  if p_talk_at > now() + interval '5 minutes' or p_talk_at < now() - interval '30 days' then raise exception 'Bitte das Datum des Beratungsgesprächs prüfen.'; end if;
  insert into public.wm_switch_approvals (lead_id, tariff, text_version, talk_at, talk_mode, talk_note, confirmed_at, confirm_method, confirm_meta, valid_until)
  values (p_lead, p_tariff || jsonb_build_object('partner', p_partner), 'Portal ' || p_partner, p_talk_at, p_talk_mode, p_talk_note,
          p_signed_at, 'portal_unterschrift',
          jsonb_build_object('partner', p_partner, 'partner_order_no', left(trim(p_partner_order_no), 60), 'recorded_by', auth.uid(), 'recorded_at', now()),
          now() + interval '3 months')
  returning id, ref into v_id, v_ref;
  insert into public.powertown_lead_events (lead_id, kind, channel, note) values (p_lead, 'beratung', p_talk_mode,
    'Kunde hat im Portal ' || p_partner || ' kontaktlos unterschrieben (Auftrag ' || left(trim(p_partner_order_no), 60) || ', Freigabe ' || v_ref || ')');
  return jsonb_build_object('id', v_id, 'ref', v_ref);
end $$;

-- Kunde unterschreibt auf dem Gerät des Beraters (nur Admin, solange Vertreter dafür nicht freigegeben sind)
create or replace function public.wm_approval_sign(p_id uuid, p_signature text) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare v_ref text;
begin
  if not public.is_admin() then raise exception 'nur Admin'; end if;
  if p_signature is null or p_signature !~ '^data:image/png;base64,[A-Za-z0-9+/=]+$' or length(p_signature) < 500 or length(p_signature) > 300000 then
    raise exception 'Bitte unterschreiben lassen.';
  end if;
  update public.wm_switch_approvals set confirmed_at = now(), confirm_method = 'unterschrift', signature = p_signature,
    valid_until = now() + interval '3 months', confirm_meta = jsonb_build_object('signed_with', auth.uid())
  where id = p_id and confirmed_at is null and revoked_at is null returning ref into v_ref;
  if v_ref is null then raise exception 'Freigabe nicht gefunden, schon bestätigt oder widerrufen.'; end if;
  return jsonb_build_object('ok', true, 'ref', v_ref);
end $$;

-- Widerruf: per Link durch den Kunden (anonym) oder durch Admin (z. B. nach Anruf/E-Mail)
create or replace function public.wm_approval_revoke(p_token text default null, p_id uuid default null, p_via text default null) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare v_ref text; v_lead uuid;
begin
  if p_id is not null and not public.is_admin() then raise exception 'nur Admin'; end if;
  if p_id is null and (p_token is null or p_token !~ '^[0-9a-f]{64}$') then return jsonb_build_object('ok', false); end if;
  update public.wm_switch_approvals set revoked_at = now(),
    revoked_via = case when p_id is null then 'Kunde (Link)' else left(coalesce(p_via, 'P² (eingetragen)'), 120) end
  where revoked_at is null and used_at is null
    and ((p_id is not null and id = p_id) or (p_id is null and token_hash = public.powertown_hash(p_token)))
  returning ref, lead_id into v_ref, v_lead;
  if v_ref is null then return jsonb_build_object('ok', false); end if;
  if v_lead is not null then
    insert into public.powertown_lead_events (lead_id, kind, note, created_by) values (v_lead, 'widerruf', 'Wechselfreigabe ' || v_ref || ' widerrufen', null);
    perform public.powertown_notify('widerruf', (select ref from public.powertown_leads where id = v_lead));
  end if;
  return jsonb_build_object('ok', true, 'ref', v_ref);
end $$;

-- Powertown: Lead auf "abgeschlossen" verbraucht die Freigabe
create or replace function public.powertown_mark_approval_used() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.status = 'abgeschlossen' and old.status is distinct from 'abgeschlossen' then
    update public.wm_switch_approvals set used_at = now()
    where lead_id = new.id and confirmed_at is not null and revoked_at is null and used_at is null;
  end if;
  return null;
end $$;
drop trigger if exists powertown_mark_approval_used on public.powertown_leads;
create trigger powertown_mark_approval_used after update on public.powertown_leads
  for each row execute function public.powertown_mark_approval_used();

-- Zugriff
alter table public.wm_switch_approvals enable row level security;
drop policy if exists "Admin lesen" on public.wm_switch_approvals;
create policy "Admin lesen" on public.wm_switch_approvals for select to authenticated using (public.is_admin());
revoke all on public.wm_switch_approvals from anon, authenticated;
grant select on public.wm_switch_approvals to authenticated;

revoke all on function public.wm_transfer_allowed(uuid), public.wm_approval_create(uuid,uuid,jsonb,timestamptz,text,text,text,text),
  public.wm_approval_view(text), public.wm_approval_confirm(text,text,text), public.wm_approval_sign(uuid,text),
  public.wm_approval_revoke(text,uuid,text), public.wm_orders_switch_lock(), public.wm_switch_approvals_guard(),
  public.powertown_mark_approval_used() from public, anon, authenticated;
revoke all on function public.wm_approval_record_portal(uuid,jsonb,timestamptz,text,text,text,text,timestamptz) from public, anon, authenticated;
grant execute on function public.wm_approval_record_portal(uuid,jsonb,timestamptz,text,text,text,text,timestamptz) to authenticated;
grant execute on function public.wm_approval_create(uuid,uuid,jsonb,timestamptz,text,text,text,text),
  public.wm_approval_sign(uuid,text), public.wm_transfer_allowed(uuid) to authenticated;
grant execute on function public.wm_approval_view(text), public.wm_approval_confirm(text,text,text), public.wm_approval_revoke(text,uuid,text) to anon, authenticated;
grant execute on function public.wm_transfer_allowed(uuid) to service_role;

-- =====================================================================================================
-- Abschlüsse beim Partner (Stromkreis, 4Motions/stromschalten.de, sonstige)
-- Der Kunde bleibt im MultiTool; je Abschluss werden Partner, Vertragsnummer, Laufzeit und Provision festgehalten.
-- Aus dem Laufzeitende entsteht die Wiedervorlage für den nächsten Wechsel (partnerunabhängig).
-- =====================================================================================================
create table if not exists public.powertown_contracts (
  id                  uuid primary key default gen_random_uuid(),
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  lead_id             uuid not null references public.powertown_leads(id) on delete cascade,
  approval_id         uuid not null references public.wm_switch_approvals(id),
  commodity           text not null check (commodity in ('strom','gas')),
  partner             text not null check (partner in ('stromkreis','4motions','sonstige')),
  partner_order_no    text check (partner_order_no is null or length(partner_order_no) <= 60),
  supplier            text not null check (length(trim(supplier)) > 0),
  tariff_name         text not null check (length(trim(tariff_name)) > 0),
  status              text not null default 'beantragt' check (status in ('beantragt','bestaetigt','beliefert','abgelehnt','storniert','gekuendigt')),
  delivery_start      date,
  term_end            date,
  notice_period_days  integer check (notice_period_days is null or notice_period_days between 0 and 365),
  provision_expected  numeric(10,2) check (provision_expected is null or provision_expected >= 0),
  provision_received  numeric(10,2) check (provision_received is null or provision_received >= 0),
  provision_paid_at   date,
  note                text check (note is null or length(note) <= 1000),
  created_by          uuid default auth.uid()
);
create index if not exists powertown_contracts_lead on public.powertown_contracts (lead_id);
create index if not exists powertown_contracts_end  on public.powertown_contracts (term_end) where term_end is not null;

create or replace function public.powertown_contracts_guard() returns trigger language plpgsql security definer set search_path to '' as $$
declare a public.wm_switch_approvals%rowtype;
begin
  new.updated_at := now();
  if tg_op = 'INSERT' or new.approval_id is distinct from old.approval_id or new.lead_id is distinct from old.lead_id then
    select * into a from public.wm_switch_approvals where id = new.approval_id;
    if not found or a.lead_id is distinct from new.lead_id or a.confirmed_at is null or a.revoked_at is not null then
      raise exception 'Ein Abschluss braucht eine vom Kunden bestätigte, nicht widerrufene Wechselfreigabe dieses Kunden.';
    end if;
    if new.supplier <> a.tariff->>'provider' or new.tariff_name <> a.tariff->>'name' then
      raise exception 'Versorger und Tarif müssen der bestätigten Freigabe entsprechen (%, %).', a.tariff->>'provider', a.tariff->>'name';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists powertown_contracts_guard on public.powertown_contracts;
create trigger powertown_contracts_guard before insert or update on public.powertown_contracts
  for each row execute function public.powertown_contracts_guard();

-- Laufzeitende → Vertragsende und Wiedervorlage am Lead (60 Tage vor Ablauf der Kündigungsfrist)
create or replace function public.powertown_contracts_followup() returns trigger language plpgsql security definer set search_path to '' as $$
declare v_end date; v_notice int;
begin
  select c.term_end, c.notice_period_days into v_end, v_notice from public.powertown_contracts c
  where c.lead_id = new.lead_id and c.term_end is not null and c.status in ('bestaetigt','beliefert','beantragt')
  order by c.term_end limit 1;
  if v_end is not null then
    update public.powertown_leads set contract_end = v_end, notice_period_days = coalesce(v_notice, notice_period_days),
      next_due = v_end - coalesce(v_notice, 30) - 60,
      next_action = 'Nächsten Wechsel vorbereiten (Vertrag endet ' || to_char(v_end, 'DD.MM.YYYY') || ')'
    where id = new.lead_id;
  end if;
  return null;
end $$;
drop trigger if exists powertown_contracts_followup on public.powertown_contracts;
create trigger powertown_contracts_followup after insert or update of term_end, notice_period_days, status on public.powertown_contracts
  for each row execute function public.powertown_contracts_followup();

alter table public.powertown_contracts enable row level security;
drop policy if exists "Admin alles" on public.powertown_contracts;
create policy "Admin alles" on public.powertown_contracts for all to authenticated using (public.is_admin()) with check (public.is_admin());
revoke all on public.powertown_contracts from anon, authenticated;
grant select, insert, update on public.powertown_contracts to authenticated;   -- kein Löschen: stornieren statt löschen
revoke all on function public.powertown_contracts_guard(), public.powertown_contracts_followup() from public, anon, authenticated;
