\set ON_ERROR_STOP 1
create temp table t_res (name text, ok boolean);
grant all on t_res to public;
create or replace function pg_temp.ok(n text, c boolean) returns void language sql as $$ insert into t_res values (n, coalesce(c, false)) $$;
create or replace function pg_temp.as_user(u uuid) returns void language sql as $$ select set_config('request.jwt.claim.sub', coalesce(u::text, ''), false) $$;
insert into public.hr_employees (id, name, contract_type, start_date, stage) values ('10000000-0000-0000-0000-000000000099', 'Test Vertreter', 'frei', '2026-01-01', 1);
select pg_temp.ok('7 Karrierestufen, Override offen', (select count(*) = 7 and bool_and(override_pct is null) from public.career_levels));
select pg_temp.ok('aktiv: ohne Teamleiter-Bonus; alt archiviert zum 03.12.', (select count(*) filter (where status = 'aktiv' and name like '%ohne Teamleiter-Bonus%' and valid_from = date '2026-12-04') = 1 and count(*) filter (where status = 'archiviert' and valid_to = date '2026-12-03') = 1 and count(*) filter (where status = 'entwurf') = 1 from public.comp_plans));
select pg_temp.ok('Teamleiter-Bonus 0 €', public.p2_team_bonus() = 0);
set role authenticated;
select pg_temp.as_user('00000000-0000-0000-0000-0000000000f1');
update public.hr_employees set career_level = 'sales_partner' where id = '10000000-0000-0000-0000-000000000099';
select public.hr_set_career('10000000-0000-0000-0000-000000000099', 'senior_sales_partner', 'gute Leistung');
select pg_temp.ok('Beförderung im Verlauf mit Grund', (select count(*) = 1 from public.career_changes where to_level = 'senior_sales_partner' and reason = 'gute Leistung' and by_user = '00000000-0000-0000-0000-0000000000f1'));
select pg_temp.ok('Provision unverändert (Stufe 1 = 60 %)', (select public.wm_share_pct(null) is not null) and (select stage = 1 from public.hr_employees where id = '10000000-0000-0000-0000-000000000099'));
do $$ begin
  begin update public.comp_plans set config = '{"x":1}' where status = 'aktiv'; perform set_config('t.a', 'offen', false);
  exception when raise_exception then perform set_config('t.a', 'gesperrt', false); end;
end $$;
select pg_temp.ok('aktives Modell unveränderlich', current_setting('t.a') = 'gesperrt');
insert into public.comp_plans (name, status, valid_from, config) values ('Test neu', 'aktiv', date '2027-01-01', '{}');
select pg_temp.ok('Freigabe archiviert altes Modell zum Vortag', (select status = 'archiviert' and valid_to = date '2026-12-31' from public.comp_plans where name like 'Stufenmodell%ohne%'));
do $$ begin
  begin delete from public.comp_plans where name like 'Stufenmodell%'; perform set_config('t.b', 'offen', false);
  exception when raise_exception then perform set_config('t.b', 'gesperrt', false); end;
end $$;
select pg_temp.ok('archiviertes Modell nicht löschbar', current_setting('t.b') = 'gesperrt');
select pg_temp.as_user('00000000-0000-0000-0000-0000000000f2');
do $$ begin
  begin insert into public.comp_plans (name, status, config) values ('Admin2 Versuch', 'entwurf', '{}'); perform set_config('t.c', 'offen', false);
  exception when insufficient_privilege then perform set_config('t.c', 'gesperrt', false); end;
end $$;
select pg_temp.ok('nur GF pflegt Modelle', current_setting('t.c') = 'gesperrt');
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
do $$ begin
  begin perform public.hr_set_career('10000000-0000-0000-0000-000000000099', 'teamleiter', 'x'); perform set_config('t.d', 'offen', false);
  exception when raise_exception then perform set_config('t.d', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Mitglied kann nicht befördern', current_setting('t.d') = 'gesperrt');
select pg_temp.ok('Mitglied sieht keine Modelle', (select count(*) = 0 from public.comp_plans));
reset role;
select case when bool_and(ok) then 'ALLE ' || count(*) || ' TESTS bestanden' else 'FEHLER: ' || string_agg(name, ', ') filter (where not ok) end from t_res;
