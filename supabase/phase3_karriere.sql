-- P² Sales MultiTool – Phase 3 „Karriereplan – Grundgerüst“ (Masterprompt Abschnitt 7; Entscheidung Florian 04.12.2026).
-- Voraussetzung: phase1_fundament.sql, vertrieb_stufen.sql. Darf mehrfach ausgeführt werden. Löscht keine Daten.
--
-- Entscheidung 04.12.2026: Ausgezahlt wird weiter nach dem Stufenmodell (Stufe 1 = 60 %, Stufe 2 = 70 %, Teamleiter 10 €).
-- Die Override-Struktur des Karriereplans ist bewusst offen. Dieses Gerüst ändert KEINE Provision:
--  * Karrierestufen (7) mit Feldern für Override-Prozent und Beförderungskriterien – leer = noch nicht entschieden.
--  * Karrierestufe je Mitarbeiter + Verlauf jeder Beförderung (wer, wann, von → nach, Grund).
--  * Provisionsmodelle als Versionen mit Gültigkeitsdatum und Freigabe; aktiv ist genau eines.
--    Nur der Geschäftsführer kann ein Modell freigeben; ein neues Modell wirkt erst, wenn die Abrechnung es ausdrücklich nutzt.

-- 1) Karrierestufen ------------------------------------------------------------------------------------------
create table if not exists public.career_levels (
  key          text primary key,
  label        text not null,
  sort         smallint not null,
  override_pct numeric check (override_pct is null or override_pct between 0 and 100),  -- leer = offen
  criteria     text not null default '' check (char_length(criteria) <= 1000),          -- Beförderungskriterien (offen)
  note         text not null default ''
);
insert into public.career_levels (key, label, sort, note) values
  ('tippgeber',            'Tippgeber',                    1, 'P² PartnerConnect – eigene Vergütung, nicht Teil der Handelsvertreterprovision'),
  ('sales_partner',        'Sales Partner',                2, ''),
  ('senior_sales_partner', 'Senior Sales Partner',         3, ''),
  ('teamleiter',           'Teamleiter',                   4, ''),
  ('standortleiter',       'Standortleiter',               5, ''),
  ('regionalleiter',       'Regionalleiter',               6, ''),
  ('vertriebsleiter',      'Bundesweiter Vertriebsleiter', 7, '')
on conflict (key) do update set label = excluded.label, sort = excluded.sort;
alter table public.career_levels enable row level security;
drop policy if exists "Stufen lesen" on public.career_levels;
drop policy if exists "GF pflegt Stufen" on public.career_levels;
create policy "Stufen lesen" on public.career_levels for select to authenticated using (public.is_active());
create policy "GF pflegt Stufen" on public.career_levels for update to authenticated using (public.is_gf()) with check (public.is_gf());
grant select, update on public.career_levels to authenticated;

-- 2) Karrierestufe je Mitarbeiter und Verlauf ----------------------------------------------------------------
alter table public.hr_employees
  add column if not exists career_level text references public.career_levels(key),
  add column if not exists career_since date;
update public.hr_employees set career_level = case when is_team_lead then 'teamleiter' else 'sales_partner' end, career_since = coalesce(start_date, current_date)
 where career_level is null and contract_type = 'frei';

create table if not exists public.career_changes (
  id          uuid primary key default gen_random_uuid(),
  employee_id uuid not null references public.hr_employees(id) on delete cascade,
  at          timestamptz not null default now(),
  by_user     uuid references auth.users(id) on delete set null,
  from_level  text,
  to_level    text,
  reason      text not null default '' check (char_length(reason) <= 500)
);
create index if not exists career_changes_emp on public.career_changes (employee_id, at desc);
alter table public.career_changes enable row level security;
drop policy if exists "Admin liest Karriereverlauf" on public.career_changes;
create policy "Admin liest Karriereverlauf" on public.career_changes for select to authenticated using (public.is_admin());
grant select on public.career_changes to authenticated;  -- geschrieben nur über den Trigger

create or replace function public.hr_career_log() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if new.career_level is distinct from old.career_level then
    new.career_since := current_date;
    insert into public.career_changes (employee_id, by_user, from_level, to_level, reason)
    values (new.id, auth.uid(), old.career_level, new.career_level, left(coalesce(current_setting('p2.career_reason', true), ''), 500));
  end if;
  return new;
end $$;
drop trigger if exists hr_career_log on public.hr_employees;
create trigger hr_career_log before update on public.hr_employees for each row execute function public.hr_career_log();

-- Karrierestufe mit Begründung setzen (nur Admin; Begründung landet im Verlauf)
create or replace function public.hr_set_career(p_employee uuid, p_level text, p_reason text default '')
returns void language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_admin() then raise exception 'Nur Admins dürfen Karrierestufen ändern.'; end if;
  perform set_config('p2.career_reason', coalesce(p_reason, ''), true);
  update public.hr_employees set career_level = p_level where id = p_employee;
  if not found then raise exception 'Mitarbeiter nicht gefunden.'; end if;
end $$;
revoke all on function public.hr_set_career(uuid, text, text) from public, anon;
grant execute on function public.hr_set_career(uuid, text, text) to authenticated;

-- 3) Provisionsmodelle als Versionen ---------------------------------------------------------------------------
create table if not exists public.comp_plans (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 3 and 120),
  status      text not null default 'entwurf' check (status in ('entwurf', 'aktiv', 'archiviert')),
  valid_from  date,
  valid_to    date,
  description text not null default '' check (char_length(description) <= 4000),
  config      jsonb not null default '{}',
  approved_by uuid references auth.users(id) on delete set null,
  approved_at timestamptz,
  created_at  timestamptz not null default now()
);
create unique index if not exists comp_plans_one_active on public.comp_plans (status) where status = 'aktiv';
alter table public.comp_plans enable row level security;
drop policy if exists "Admin liest Modelle" on public.comp_plans;
drop policy if exists "GF pflegt Modelle" on public.comp_plans;
create policy "Admin liest Modelle" on public.comp_plans for select to authenticated using (public.is_admin());
create policy "GF pflegt Modelle"   on public.comp_plans for all to authenticated using (public.is_gf()) with check (public.is_gf());
grant select, insert, update, delete on public.comp_plans to authenticated;

create or replace function public.comp_plans_guard() returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if tg_op = 'DELETE' then
    if old.status <> 'entwurf' then raise exception 'Nur Entwürfe können gelöscht werden; aktive und archivierte Modelle bleiben als Nachweis.'; end if;
    return old;
  end if;
  if tg_op = 'UPDATE' and old.status = 'archiviert' then raise exception 'Archivierte Modelle sind unveränderlich.'; end if;
  if tg_op = 'UPDATE' and old.status = 'aktiv' and new.status = 'aktiv'
     and (new.config is distinct from old.config or new.valid_from is distinct from old.valid_from) then
    raise exception 'Ein aktives Modell wird nicht verändert. Bitte ein neues Modell als Entwurf anlegen und freigeben.';
  end if;
  if new.status = 'aktiv' and (tg_op = 'INSERT' or old.status <> 'aktiv') then
    if new.valid_from is null then raise exception 'Bitte ein Gültigkeitsdatum angeben.'; end if;
    new.approved_by := coalesce(auth.uid(), new.approved_by); new.approved_at := now();
    -- das bisher aktive Modell endet am Vortag und wird archiviert
    update public.comp_plans set status = 'archiviert', valid_to = new.valid_from - 1 where status = 'aktiv' and id <> new.id;
  end if;
  return new;
end $$;
drop trigger if exists comp_plans_guard on public.comp_plans;
create trigger comp_plans_guard before insert or update or delete on public.comp_plans for each row execute function public.comp_plans_guard();

-- Bestehendes Modell dokumentieren (live seit 02.12.2026) und den Karriereplan als Entwurf anlegen
insert into public.comp_plans (name, status, valid_from, description, config)
select 'Stufenmodell 60/70 % + Teamleiter 10 €', 'aktiv', date '2026-12-02',
       'Stufe 1 = 60 %, Stufe 2 = 70 % der P²-Provision; Teamleiter (aus Stufe 2) erhält 10 € je Vertrag seines Teams. Storno wird zurückgebucht, nach Auszahlung als Rückforderung verrechnet. Prozentsätze und Bonus stehen unter Personal → Einstellungen.',
       jsonb_build_object('typ', 'stufen', 'stage1_pct', 60, 'stage2_pct', 70, 'team_bonus_eur', 10)
where not exists (select 1 from public.comp_plans);
insert into public.comp_plans (name, status, description, config)
select 'Karriereplan (Entwurf)', 'entwurf',
       'Karrierestufen Tippgeber bis Bundesweiter Vertriebsleiter. Override-Verteilung, eigene Verträge von Führungskräften, unbesetzte Ebenen und Beförderungskriterien sind noch offen (Entscheidung 04.12.2026). Diskussionsmodell aus dem Masterprompt (bei 150 € Nettoprovision): Sales Partner 50 %, Senior 5 %, Teamleiter 5 %, Standortleiter 3 %, Regionalleiter 2 %, Vertriebsleiter 1 %, P² 34 % – nicht freigegeben.',
       jsonb_build_object('typ', 'karriere', 'overrides', 'offen')
where not exists (select 1 from public.comp_plans where config ->> 'typ' = 'karriere');

-- 4) Änderungsprotokoll
do $$ declare t text; begin
  foreach t in array array['career_levels', 'comp_plans'] loop
    execute format('drop trigger if exists p2_audit on public.%I', t);
    execute format('create trigger p2_audit after insert or update or delete on public.%I for each row execute function public.p2_audit()', t);
  end loop;
end $$;

-- 5) Entscheidung Florian 04.12.2026: Teamleiter-Bonus vorerst entfernt (0 €), Overrides offen ----------------
--    Neue Modellversion ab 04.12.2026; die bisherige (mit 10 €) wird zum 03.12.2026 archiviert und bleibt als Nachweis.
update public.hr_settings set data = data || '{"team_bonus_eur": 0}' where id = 1 and coalesce((data ->> 'team_bonus_eur')::numeric, 10) <> 0
  and not exists (select 1 from public.comp_plans where name = 'Stufenmodell 60/70 % (ohne Teamleiter-Bonus)');
insert into public.comp_plans (name, status, valid_from, description, config)
select 'Stufenmodell 60/70 % (ohne Teamleiter-Bonus)', 'aktiv', date '2026-12-04',
       'Stufe 1 = 60 %, Stufe 2 = 70 % der P²-Provision. Kein Teamleiter-Bonus (entfernt am 04.12.2026); Overrides für Führungskräfte werden gesondert entschieden. Storno wird zurückgebucht, nach Auszahlung als Rückforderung verrechnet.',
       jsonb_build_object('typ', 'stufen', 'stage1_pct', 60, 'stage2_pct', 70, 'team_bonus_eur', 0)
where not exists (select 1 from public.comp_plans where name = 'Stufenmodell 60/70 % (ohne Teamleiter-Bonus)');

-- Wechselmeister: Teamleiter nur festhalten, wenn ein Bonus > 0 gilt (sonst keine 0-€-Einträge)
create or replace function public.wm_orders_team() returns trigger language plpgsql security definer set search_path to '' as $$
declare v_lead uuid; v_name text; v_bonus numeric := public.p2_team_bonus();
begin
  if v_bonus > 0 and new.agent_id is not null and new.provision_status is not null and new.lead_id is null then
    select tl.user_id, coalesce(nullif(trim(p.name), ''), p.email, '') into v_lead, v_name
      from public.hr_employees e
      join public.hr_employees tl on tl.id = e.team_lead_id and tl.is_team_lead and tl.status = 'aktiv' and tl.user_id is not null
      left join public.profiles p on p.id = tl.user_id
     where e.user_id = new.agent_id and e.status = 'aktiv'
     order by e.created_at desc limit 1;
    if v_lead is not null and v_lead <> new.agent_id then
      new.lead_id := v_lead; new.lead_name := left(coalesce(v_name, ''), 80);
      new.lead_bonus_eur := v_bonus; new.lead_bonus_status := 'offen';
    end if;
  end if;
  return new;
end $$;
