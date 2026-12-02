-- P² Sales MultiTool: Vertriebsstufen, Teamleiter und Teamleiter-Bonus (Stand 02.12.2026).
-- Darf mehrfach ausgeführt werden. Löscht keine Daten.
--
-- Provisionsmodell (Florian, 02.12.2026):
--  * Jeder freie Vertreter hat eine Stufe: Stufe 1 = 60 %, Stufe 2 = 70 % der Provision, die P² erhält.
--    Die Prozentsätze stehen in hr_settings (stage1_pct, stage2_pct) und sind im Reiter „Einstellungen“ änderbar.
--    Ein eingetragener Sonder-Prozentsatz (hr_employees.commission_pct) geht der Stufe vor.
--  * Teamleiter: nur aus Stufe 2. Für jeden Vertrag eines Vertreters aus seinem Team bekommt er pauschal
--    team_bonus_eur (Standard 10 €) zusätzlich. Die Differenz bleibt bei P².
--  * Storno: Provision des Vertreters und Teamleiter-Bonus werden zurückgebucht. War schon ausgezahlt,
--    entsteht eine Rückforderung, die bei der nächsten Auszahlung verrechnet wird.
--  * Gilt für den Wechselmeister (wm_orders) und für die Door-to-Door-Abrechnung im Bereich „Personal“.
--
-- Sicht: Vertreter sehen nur ihren eigenen Betrag, Teamleiter zusätzlich ihren Bonus je Teamvertrag.
--        Die Provision von P² und die Differenz sieht nur der Admin.

-- 1) Mitarbeiter: Stufe, Teamleiter, Team-Zuordnung -----------------------------------------------------
alter table public.hr_employees
  add column if not exists stage        smallint not null default 1,
  add column if not exists is_team_lead boolean  not null default false,
  add column if not exists team_lead_id uuid references public.hr_employees(id) on delete set null;

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'hr_employees_stage_check') then
    alter table public.hr_employees add constraint hr_employees_stage_check check (stage in (1, 2));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'hr_employees_team_lead_stage') then
    alter table public.hr_employees add constraint hr_employees_team_lead_stage check (not is_team_lead or stage = 2);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'hr_employees_team_lead_self') then
    alter table public.hr_employees add constraint hr_employees_team_lead_self check (team_lead_id is distinct from id);
  end if;
end $$;
create index if not exists hr_employees_team_lead on public.hr_employees (team_lead_id);

-- Team-Zuordnung nur zu einem aktiven Teamleiter; ein Teamleiter gehört selbst keinem Team an.
create or replace function public.hr_employees_team_guard() returns trigger language plpgsql set search_path to '' as $$
begin
  if new.is_team_lead and new.team_lead_id is not null then
    raise exception 'Ein Teamleiter kann nicht selbst einem Team zugeordnet sein.';
  end if;
  if new.team_lead_id is not null and not exists (
       select 1 from public.hr_employees t where t.id = new.team_lead_id and t.is_team_lead and t.status = 'aktiv') then
    raise exception 'Bitte einen aktiven Teamleiter auswählen.';
  end if;
  return new;
end $$;
drop trigger if exists hr_employees_team_guard on public.hr_employees;
create trigger hr_employees_team_guard before insert or update on public.hr_employees
  for each row execute function public.hr_employees_team_guard();

-- Wer kein Teamleiter mehr ist (oder ausscheidet), gibt sein Team frei.
create or replace function public.hr_employees_team_release() returns trigger language plpgsql set search_path to '' as $$
begin
  if (old.is_team_lead and not new.is_team_lead) or (old.status = 'aktiv' and new.status <> 'aktiv') then
    update public.hr_employees set team_lead_id = null where team_lead_id = new.id;
  end if;
  return null;
end $$;
drop trigger if exists hr_employees_team_release on public.hr_employees;
create trigger hr_employees_team_release after update on public.hr_employees
  for each row execute function public.hr_employees_team_release();

-- 2) Einstellungen: Prozentsätze der Stufen und Teamleiter-Bonus (bestehende Werte bleiben erhalten)
update public.hr_settings
   set data = jsonb_build_object('stage1_pct', 60, 'stage2_pct', 70, 'team_bonus_eur', 10) || data
 where id = 1;

create or replace function public.p2_stage_pct(p_stage int) returns numeric language sql stable security definer set search_path to '' as $$
  select coalesce((select nullif(s.data ->> case when p_stage = 2 then 'stage2_pct' else 'stage1_pct' end, '')::numeric
                     from public.hr_settings s where s.id = 1),
                  case when p_stage = 2 then 70 else 60 end);
$$;
create or replace function public.p2_team_bonus() returns numeric language sql stable security definer set search_path to '' as $$
  select coalesce((select nullif(s.data ->> 'team_bonus_eur', '')::numeric from public.hr_settings s where s.id = 1), 10);
$$;
revoke all on function public.p2_stage_pct(int), public.p2_team_bonus() from public, anon;
grant execute on function public.p2_stage_pct(int), public.p2_team_bonus() to authenticated;

-- 3) Wechselmeister: Anteil des Vertreters kommt aus seiner Stufe im Bereich „Personal“ ---------------------
--    Reihenfolge: verknüpfter aktiver freier Mitarbeiter (Sonder-% vor Stufe) → alter Einzelanteil → Standard.
create or replace function public.wm_share_pct(p_agent uuid) returns numeric language sql stable security definer set search_path to '' as $$
  select coalesce(
    (select coalesce(e.commission_pct, public.p2_stage_pct(e.stage)) from public.hr_employees e
      where e.user_id = p_agent and e.status = 'aktiv' and e.contract_type = 'frei'
      order by e.created_at desc limit 1),
    (select a.share_pct from public.wm_agent_share a where a.agent_id = p_agent),
    (select s.default_share_pct from public.wm_settings s where s.id = 1), 0);
$$;

-- 4) Wechselmeister: Teamleiter-Bonus und Rückforderung je Auftrag ------------------------------------------
alter table public.wm_orders
  add column if not exists lead_id            uuid references auth.users(id) on delete set null,
  add column if not exists lead_name          text not null default '',
  add column if not exists lead_bonus_eur     numeric,
  add column if not exists lead_bonus_status  text,
  add column if not exists lead_bonus_paid_at timestamptz;

alter table public.wm_orders drop constraint if exists wm_orders_pstatus;
alter table public.wm_orders add constraint wm_orders_pstatus check (provision_status is null
  or provision_status in ('offen', 'freigegeben', 'ausgezahlt', 'storniert', 'rueckforderung', 'verrechnet'));
alter table public.wm_orders drop constraint if exists wm_orders_lead_status;
alter table public.wm_orders add constraint wm_orders_lead_status check (lead_bonus_status is null
  or lead_bonus_status in ('offen', 'freigegeben', 'ausgezahlt', 'storniert', 'rueckforderung', 'verrechnet'));
create index if not exists wm_orders_lead on public.wm_orders (lead_id);

-- Beim Anlegen eines Vertreter-Auftrags den Teamleiter und seinen Bonus festhalten (Stand zum Abschluss).
create or replace function public.wm_orders_team() returns trigger language plpgsql security definer set search_path to '' as $$
declare v_lead uuid; v_name text;
begin
  if new.agent_id is not null and new.provision_status is not null and new.lead_id is null then
    select tl.user_id, coalesce(nullif(trim(p.name), ''), p.email, '') into v_lead, v_name
      from public.hr_employees e
      join public.hr_employees tl on tl.id = e.team_lead_id and tl.is_team_lead and tl.status = 'aktiv' and tl.user_id is not null
      left join public.profiles p on p.id = tl.user_id
     where e.user_id = new.agent_id and e.status = 'aktiv'
     order by e.created_at desc limit 1;
    if v_lead is not null and v_lead <> new.agent_id then
      new.lead_id := v_lead; new.lead_name := left(coalesce(v_name, ''), 80);
      new.lead_bonus_eur := public.p2_team_bonus(); new.lead_bonus_status := 'offen';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists wm_orders_team on public.wm_orders;
create trigger wm_orders_team before insert on public.wm_orders for each row execute function public.wm_orders_team();

-- Status-Folgen (läuft nach wm_orders_plan): Bonus folgt dem Auftrag; Storno nach Auszahlung → Rückforderung.
create or replace function public.wm_orders_prov() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.status is distinct from old.status then
    if new.status in ('abgelehnt', 'storniert') then
      if new.provision_status = 'ausgezahlt' then new.provision_status := 'rueckforderung'; end if;
      if new.lead_bonus_status in ('offen', 'freigegeben') then new.lead_bonus_status := 'storniert';
      elsif new.lead_bonus_status = 'ausgezahlt' then new.lead_bonus_status := 'rueckforderung'; end if;
    elsif new.status = 'aktiv' and new.lead_bonus_status = 'offen' then
      new.lead_bonus_status := 'freigegeben';
    end if;
  end if;
  if new.lead_bonus_status = 'ausgezahlt' and old.lead_bonus_status is distinct from 'ausgezahlt' then
    new.lead_bonus_paid_at := coalesce(new.lead_bonus_paid_at, now());
  end if;
  return new;
end $$;
drop trigger if exists wm_orders_prov on public.wm_orders;
create trigger wm_orders_prov before update on public.wm_orders for each row execute function public.wm_orders_prov();

-- Teamleiter: Bonus je Vertrag aus seinem Team (ohne Kundendaten).
create or replace function public.wm_my_team_bonus()
returns table (ref text, created_at timestamptz, agent_name text, commodity text, status text,
               bonus_eur numeric, bonus_status text, paid_at timestamptz)
language sql stable security definer set search_path to '' as $$
  select o.ref, o.created_at, o.agent_name, o.commodity, o.status, o.lead_bonus_eur, o.lead_bonus_status, o.lead_bonus_paid_at
    from public.wm_orders o
   where o.lead_id = auth.uid() and public.is_active()
   order by o.created_at desc
   limit 500;
$$;
revoke all on function public.wm_my_team_bonus() from public, anon;
grant execute on function public.wm_my_team_bonus() to authenticated;

-- 5) Freigabe für Vertreter: Aufträge über den Tarifrechner erst, wenn der Admin sie freigibt ---------------
--    Serverseitig: Ohne Freigabe lehnt die Datenbank Vertreter-Aufträge ab (Admins dürfen testen).
alter table public.wm_settings add column if not exists agents_open boolean not null default false;

create or replace function public.wm_agents_open() returns boolean language sql stable security definer set search_path to '' as $$
  select coalesce((select s.agents_open from public.wm_settings s where s.id = 1), false);
$$;
revoke all on function public.wm_agents_open() from public, anon;
grant execute on function public.wm_agents_open() to authenticated;

create or replace function public.wm_orders_agents_gate() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.channel = 'vertreter' and not public.wm_agents_open() and not public.is_admin() then
    raise exception 'Der Tarifrechner ist für Vertreter noch nicht freigegeben.';
  end if;
  return new;
end $$;
drop trigger if exists wm_orders_agents_gate on public.wm_orders;
create trigger wm_orders_agents_gate before insert on public.wm_orders for each row execute function public.wm_orders_agents_gate();
