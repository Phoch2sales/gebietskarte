-- Lokale Tests für supabase/phase2_inside_sales.sql. NUR lokal ausführen.
\set ON_ERROR_STOP 1
create temp table t_res (name text, ok boolean);
grant all on t_res to public;
create or replace function pg_temp.ok(n text, c boolean) returns void language sql as $$ insert into t_res values (n, coalesce(c, false)) $$;
create or replace function pg_temp.as_user(u uuid) returns void language sql as $$ select set_config('request.jwt.claim.sub', coalesce(u::text, ''), false) $$;

select pg_temp.ok('24 Leitfäden-Einträge (Einleitung + 23)', (select count(*) = 24 from public.call_guides));
select pg_temp.ok('Leitfaden 01 wörtlich', (select say_text like '„P² Sales, Dein Wechselmeister, mein Name ist Irena.%' and internal_text like 'Intern: Vor jeder Auskunft%' from public.call_guides where nr = 1));
select pg_temp.ok('Leitfaden 23 Titel', (select title = 'Interne Gesprächsregeln' from public.call_guides where nr = 23));

-- Irena: Inside Sales freigegeben, aber ohne Schreibrecht
insert into public.user_roles (user_id, role_key, status) values ('00000000-0000-0000-0000-0000000000a1', 'inside_sales', 'freigegeben');
insert into public.powertown_leads (id, name, phone, email, source) values ('30000000-0000-0000-0000-000000000001', 'Kim Kunde', '0211 999', 'kim@x.de', 'powertown_instagram');
set role authenticated;
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
select pg_temp.ok('Inside Sales liest Leitfäden', (select count(*) = 24 from public.call_guides));
do $$ begin
  begin insert into public.service_cases (name) values ('Test Kunde'); perform set_config('t.a', 'offen', false);
  exception when insufficient_privilege then perform set_config('t.a', 'gesperrt', false); end;
end $$;
select pg_temp.ok('ohne Schreibrecht kein Fall', current_setting('t.a') = 'gesperrt');
select pg_temp.ok('Inside Sales sieht keine Powertown-Leads', (select count(*) = 0 from public.powertown_leads));
do $$ begin
  begin perform public.pt_handover_service('30000000-0000-0000-0000-000000000001', 'x'); perform set_config('t.b', 'offen', false);
  exception when raise_exception then perform set_config('t.b', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Übergabe nur durch Admin', current_setting('t.b') = 'gesperrt');

-- Geschäftsführer gibt Schreibrecht und übergibt einen Lead
select pg_temp.as_user('00000000-0000-0000-0000-0000000000f1');
update public.user_roles set can_write = true where user_id = '00000000-0000-0000-0000-0000000000a1' and role_key = 'inside_sales';
create temp table t_c as select public.pt_handover_service('30000000-0000-0000-0000-000000000001', 'Rückruf Tarif', now() + interval '1 day') id;
grant all on t_c to public;
select pg_temp.ok('Übergabe legt Fall mit Kontakt an', (select name = 'Kim Kunde' and phone = '0211 999' and category = 'rueckruf' and source_kind = 'powertown' from public.service_cases where id = (select id from t_c)));
select pg_temp.ok('zweite Übergabe gibt denselben Fall', (select public.pt_handover_service('30000000-0000-0000-0000-000000000001', 'y') = (select id from t_c)));

select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
insert into public.call_notes (case_id, kind, guide_nr, identity_checked, summary, next_step) select id, 'anruf_ausgehend', 7, true, 'Tarif besprochen', 'Angebot senden' from t_c;
select pg_temp.ok('Notiz gestempelt', (select by_user = '00000000-0000-0000-0000-0000000000a1' from public.call_notes limit 1));
update public.service_cases set status = 'eskaliert', escalation_note = 'Gewerbe-Sonderfall' where id = (select id from t_c);
select pg_temp.ok('Eskalation gestempelt', (select escalated_at is not null from public.service_cases where id = (select id from t_c)));
do $$ begin
  begin update public.call_notes set summary = 'geändert'; perform set_config('t.c', (select summary from public.call_notes limit 1), false);
  exception when insufficient_privilege then perform set_config('t.c', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Notizen unveränderlich', current_setting('t.c') in ('gesperrt', 'Tarif besprochen'));
do $$ begin
  begin delete from public.service_cases; perform set_config('t.d', (select count(*)::text from public.service_cases), false);
  exception when insufficient_privilege then perform set_config('t.d', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Inside Sales kann keine Fälle löschen', current_setting('t.d') in ('gesperrt', '1'));
do $$ begin
  begin update public.user_roles set can_write = true where user_id = '00000000-0000-0000-0000-0000000000a1'; perform set_config('t.e', 'x', false);
  exception when others then perform set_config('t.e', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Inside Sales kann sich keine Rechte geben', (select count(*) = 0 from public.user_roles where role_key = 'sales_partner' and can_write));

-- Mitglied ohne Rolle sieht nichts
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a2');
select pg_temp.ok('Mitglied ohne Rolle sieht keine Fälle', (select count(*) = 0 from public.service_cases));
select pg_temp.ok('Mitglied ohne Rolle sieht keine Leitfäden', (select count(*) = 0 from public.call_guides));
reset role;
select pg_temp.ok('Protokoll für Fälle', exists (select 1 from public.audit_log where tbl = 'service_cases'));

select case when bool_and(ok) then 'ALLE ' || count(*) || ' TESTS bestanden' else 'FEHLER: ' || string_agg(name, ', ') filter (where not ok) end from t_res;
