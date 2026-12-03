-- Lokale Tests für supabase/phase1_fundament.sql. NUR lokal ausführen.
\set ON_ERROR_STOP 1
create temp table t_res (name text, ok boolean);
grant all on t_res to public;
create or replace function pg_temp.ok(n text, c boolean) returns void language sql as $$ insert into t_res values (n, coalesce(c, false)) $$;
create or replace function pg_temp.as_user(u uuid) returns void language sql as $$ select set_config('request.jwt.claim.sub', coalesce(u::text, ''), false) $$;

select pg_temp.ok('Florian ist Geschäftsführer', exists (select 1 from public.user_roles where user_id = '00000000-0000-0000-0000-0000000000f1' and role_key = 'geschaeftsfuehrer'));
select pg_temp.ok('Admin2 nur Administrator', not exists (select 1 from public.user_roles where user_id = '00000000-0000-0000-0000-0000000000f2' and role_key = 'geschaeftsfuehrer')
  and exists (select 1 from public.user_roles where user_id = '00000000-0000-0000-0000-0000000000f2' and role_key = 'administrator'));
select pg_temp.ok('Mitglied ist Sales Partner', exists (select 1 from public.user_roles where user_id = '00000000-0000-0000-0000-0000000000a1' and role_key = 'sales_partner'));
select pg_temp.ok('Teamleiter übernommen', exists (select 1 from public.user_roles where user_id = '00000000-0000-0000-0000-0000000000a2' and role_key = 'teamleiter'));

-- Neuer Zugang startet gesperrt
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000e1', 'neu@x.de');
insert into public.profiles (id, email, name, role, active) values ('00000000-0000-0000-0000-0000000000e1', 'neu@x.de', 'Neu', 'admin', true);
select pg_temp.ok('neuer Zugang gesperrt und Mitglied', (select not active and role = 'member' from public.profiles where id = '00000000-0000-0000-0000-0000000000e1'));

-- Mitglied darf sich nicht selbst freischalten oder zum Admin machen
set role authenticated;
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
do $$ begin
  begin update public.profiles set role = 'admin' where id = '00000000-0000-0000-0000-0000000000a1'; perform set_config('t.x', 'offen', false);
  exception when others then perform set_config('t.x', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Mitglied kann sich nicht zum Admin machen', current_setting('t.x') = 'gesperrt' or (select role = 'member' from public.profiles where id = '00000000-0000-0000-0000-0000000000a1'));
-- Mitglied kann keine Rollen vergeben
do $$ begin
  begin insert into public.user_roles (user_id, role_key) values ('00000000-0000-0000-0000-0000000000a1', 'teamleiter'); perform set_config('t.y', 'offen', false);
  exception when others then perform set_config('t.y', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Mitglied kann keine Rollen vergeben', current_setting('t.y') = 'gesperrt');
select pg_temp.ok('Mitglied sieht nur eigene Rollen', (select count(*) = 1 from public.user_roles));
select pg_temp.ok('Mitglied sieht keine Pipeline', (select count(*) = 0 from public.p2_pipeline()));
select pg_temp.ok('Mitglied sieht kein Protokoll', (select count(*) = 0 from public.audit_log));

-- Administrator (nicht GF) kann keine Rollen vergeben
select pg_temp.as_user('00000000-0000-0000-0000-0000000000f2');
do $$ begin
  begin insert into public.user_roles (user_id, role_key) values ('00000000-0000-0000-0000-0000000000a1', 'teamleiter'); perform set_config('t.z', 'offen', false);
  exception when others then perform set_config('t.z', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Administrator ohne GF kann keine Rollen vergeben', current_setting('t.z') = 'gesperrt');

-- Geschäftsführer vergibt Rollen
select pg_temp.as_user('00000000-0000-0000-0000-0000000000f1');
insert into public.user_roles (user_id, role_key) values ('00000000-0000-0000-0000-0000000000a1', 'inside_sales');
select pg_temp.ok('GF vergibt Rolle mit Stempel', (select granted_by = '00000000-0000-0000-0000-0000000000f1' and granted_at is not null from public.user_roles where user_id = '00000000-0000-0000-0000-0000000000a1' and role_key = 'inside_sales'));
do $$ begin
  begin insert into public.user_roles (user_id, role_key) values ('00000000-0000-0000-0000-0000000000a1', 'administrator'); perform set_config('t.w', 'offen', false);
  exception when raise_exception then perform set_config('t.w', 'gesperrt', false); end;
end $$;
select pg_temp.ok('Admin-Rolle nur für Admin-Zugänge', current_setting('t.w') = 'gesperrt');
do $$ begin
  begin delete from public.user_roles where user_id = '00000000-0000-0000-0000-0000000000f1' and role_key = 'geschaeftsfuehrer'; perform set_config('t.v', 'offen', false);
  exception when raise_exception then perform set_config('t.v', 'gesperrt', false); end;
end $$;
select pg_temp.ok('letzter GF bleibt', current_setting('t.v') = 'gesperrt');
select pg_temp.ok('has_role für Mitglied', (select public.has_role('inside_sales') from (select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1')) s));
select pg_temp.as_user('00000000-0000-0000-0000-0000000000f1');

-- Admin schaltet neuen Zugang frei
update public.profiles set active = true where id = '00000000-0000-0000-0000-0000000000e1';
select pg_temp.ok('Admin schaltet frei', (select active from public.profiles where id = '00000000-0000-0000-0000-0000000000e1'));

-- Leads: Quelle, Pipeline, Dubletten
insert into public.leads (company, contact_name, phone, email, source) values ('Bäckerei Kim', 'Kim', '0211 123456', 'kim@x.de', 'Liste 1');
insert into public.powertown_leads (name, phone, email, source, status) values ('Kim Kunde', '+49 211 123456', 'KIM@x.de', 'powertown_instagram', 'neu');
update public.leads set lead_source = 'vibe_prospecting', quality = 'gut' where company = 'Bäckerei Kim';
select pg_temp.ok('Pipeline zeigt beide Quellen', (select count(*) = 2 from public.p2_pipeline()));
select pg_temp.ok('Powertown-Quelle zugeordnet', (select source = 'instagram' and stage = 'Neu' from public.p2_pipeline() where kind = 'powertown'));
select pg_temp.ok('Dublette per E-Mail und Telefon erkannt', (select count(*) = 2 from public.p2_duplicates()));
do $$ begin
  begin update public.leads set lead_source = 'tiktok'; perform set_config('t.u', 'offen', false);
  exception when foreign_key_violation then perform set_config('t.u', 'gesperrt', false); end;
end $$;
select pg_temp.ok('nur feste Leadquellen', current_setting('t.u') = 'gesperrt');

-- Protokoll
select pg_temp.ok('Protokoll: Rollenvergabe', exists (select 1 from public.audit_log where tbl = 'user_roles' and action = 'INSERT' and actor = '00000000-0000-0000-0000-0000000000f1'));
select pg_temp.ok('Protokoll: Freischaltung mit alt/neu', exists (select 1 from public.audit_log where tbl = 'profiles' and changes -> 'active' = '[false, true]'::jsonb));
select pg_temp.ok('Protokoll maskiert Telefon/E-Mail', exists (select 1 from public.audit_log where tbl = 'leads' and action = 'INSERT' and changes -> 'phone' ->> 1 = '***')
  and not exists (select 1 from public.audit_log where changes::text like '%123456%'));
select pg_temp.ok('Protokoll: Qualität geändert', exists (select 1 from public.audit_log where tbl = 'leads' and changes -> 'quality' = '["ungeprueft", "gut"]'::jsonb));
do $$ begin
  begin delete from public.audit_log; perform set_config('t.t', (select count(*) from public.audit_log)::text, false);
  exception when others then perform set_config('t.t', 'gesperrt', false); end;
end $$;
reset role;
select pg_temp.ok('Protokoll nicht löschbar', current_setting('t.t') = 'gesperrt' or (select count(*) > 0 from public.audit_log));

select case when bool_and(ok) then 'ALLE ' || count(*) || ' TESTS bestanden' else 'FEHLER: ' || string_agg(name, ', ') filter (where not ok) end from t_res;
