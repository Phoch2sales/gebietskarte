-- Lokale Tests für supabase/vertrieb_stufen.sql. NUR lokal ausführen.
\set ON_ERROR_STOP 1
create temp table t_res (name text, ok boolean);
create or replace function pg_temp.ok(n text, c boolean) returns void language sql as $$ insert into t_res values (n, coalesce(c, false)) $$;
create or replace function pg_temp.as_user(u uuid) returns void language sql as $$ select set_config('request.jwt.claim.sub', coalesce(u::text, ''), false) $$;

-- Nutzer: Admin, Vertreter A (Stufe 1), Teamleiter T (Stufe 2), Vertreter B (Stufe 2, ohne Team), Fremder X (ohne Mitarbeiterdaten)
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'admin@x.de'), ('00000000-0000-0000-0000-0000000000a1', 'a@x.de'),
  ('00000000-0000-0000-0000-0000000000b1', 't@x.de'), ('00000000-0000-0000-0000-0000000000c1', 'b@x.de'), ('00000000-0000-0000-0000-0000000000d1', 'x@x.de');
insert into public.profiles (id, email, name, role) values
  ('00000000-0000-0000-0000-00000000000a', 'admin@x.de', 'Admin', 'admin'), ('00000000-0000-0000-0000-0000000000a1', 'a@x.de', 'Anna', 'member'),
  ('00000000-0000-0000-0000-0000000000b1', 't@x.de', 'Tom Teamleiter', 'member'), ('00000000-0000-0000-0000-0000000000c1', 'b@x.de', 'Ben', 'member'),
  ('00000000-0000-0000-0000-0000000000d1', 'x@x.de', 'Xaver', 'member');

insert into public.hr_employees (id, name, contract_type, start_date, user_id, stage, is_team_lead) values
  ('10000000-0000-0000-0000-0000000000b1', 'Tom', 'frei', '2026-01-01', '00000000-0000-0000-0000-0000000000b1', 2, true),
  ('10000000-0000-0000-0000-0000000000c1', 'Ben', 'frei', '2026-01-01', '00000000-0000-0000-0000-0000000000c1', 2, false);
insert into public.hr_employees (id, name, contract_type, start_date, user_id, stage, team_lead_id) values
  ('10000000-0000-0000-0000-0000000000a1', 'Anna', 'frei', '2026-01-01', '00000000-0000-0000-0000-0000000000a1', 1, '10000000-0000-0000-0000-0000000000b1');

select pg_temp.ok('Stufe 1 = 60 %', public.wm_share_pct('00000000-0000-0000-0000-0000000000a1') = 60);
select pg_temp.ok('Stufe 2 = 70 %', public.wm_share_pct('00000000-0000-0000-0000-0000000000c1') = 70);
select pg_temp.ok('ohne Mitarbeiterdaten = Standard 60 %', public.wm_share_pct('00000000-0000-0000-0000-0000000000d1') = 60);
update public.hr_settings set data = data || '{"stage2_pct": 72}' where id = 1;
select pg_temp.ok('Prozentsatz der Stufe aus Einstellungen', public.wm_share_pct('00000000-0000-0000-0000-0000000000c1') = 72);
update public.hr_settings set data = data || '{"stage2_pct": 70}' where id = 1;
update public.hr_employees set commission_pct = 65 where id = '10000000-0000-0000-0000-0000000000c1';
select pg_temp.ok('Sonder-% geht der Stufe vor', public.wm_share_pct('00000000-0000-0000-0000-0000000000c1') = 65);
update public.hr_employees set commission_pct = null where id = '10000000-0000-0000-0000-0000000000c1';

-- Regeln für Teamleiter
do $$ begin
  begin update public.hr_employees set stage = 1 where id = '10000000-0000-0000-0000-0000000000b1'; perform pg_temp.ok('Teamleiter muss Stufe 2 sein', false);
  exception when check_violation then perform pg_temp.ok('Teamleiter muss Stufe 2 sein', true); end;
  begin update public.hr_employees set team_lead_id = '10000000-0000-0000-0000-0000000000c1' where id = '10000000-0000-0000-0000-0000000000a1'; perform pg_temp.ok('Team nur bei Teamleiter', false);
  exception when raise_exception then perform pg_temp.ok('Team nur bei Teamleiter', true); end;
  begin update public.hr_employees set team_lead_id = '10000000-0000-0000-0000-0000000000b1' where id = '10000000-0000-0000-0000-0000000000b1'; perform pg_temp.ok('nicht sich selbst zuordnen', false);
  exception when others then perform pg_temp.ok('nicht sich selbst zuordnen', true); end;
end $$;

-- Tarif mit 100 € Provision für P²
insert into public.wm_tariffs (id, commodity, name, arbeitspreis_ct) values ('20000000-0000-0000-0000-000000000001', 'strom', 'Test Strom', 30);
insert into public.wm_tariff_provision (tariff_id, provision_eur) values ('20000000-0000-0000-0000-000000000001', 100);

-- Freigabe: ohne Freigabe keine Vertreter-Aufträge
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
do $$ begin
  begin perform public.wm_create_order(jsonb_build_object('channel', 'vertreter', 'commodity', 'strom', 'tariff_id', '20000000-0000-0000-0000-000000000001',
    'plz', '40212', 'consumption', 2500, 'first_name', 'Zoe', 'last_name', 'Kunde', 'email', 'zoe@x.de', 'consent_privacy', true, 'consent_order', true));
    perform pg_temp.ok('ohne Freigabe gesperrt', false);
  exception when raise_exception then perform pg_temp.ok('ohne Freigabe gesperrt', true); end;
end $$;
select pg_temp.ok('Freigabe-Status sichtbar (zu)', public.wm_agents_open() = false);
select pg_temp.as_user(null);
update public.wm_settings set agents_open = true where id = 1;

-- Vertreter A schließt ab
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
create temp table t_o as select public.wm_create_order(jsonb_build_object('channel', 'vertreter', 'commodity', 'strom', 'tariff_id', '20000000-0000-0000-0000-000000000001',
  'plz', '40212', 'consumption', 2500, 'first_name', 'Kim', 'last_name', 'Kunde', 'email', 'kim@x.de', 'consent_privacy', true, 'consent_order', true)) r;
select pg_temp.ok('Vertreter sieht 60 €', (select (r ->> 'provision_eur')::numeric = 60 from t_o));
select pg_temp.as_user(null);
select pg_temp.ok('Auftrag: P² 100 €, Vertreter 60 €, Teamleiter 10 €', (select provision_total = 100 and provision_eur = 60 and lead_bonus_eur = 10
  and lead_id = '00000000-0000-0000-0000-0000000000b1' and lead_name = 'Tom Teamleiter' and lead_bonus_status = 'offen'
  from public.wm_orders where email = 'kim@x.de'));

-- Teamleiter sieht seinen Bonus, Vertreter A sieht keinen Teambonus, Fremder sieht nichts
select pg_temp.as_user('00000000-0000-0000-0000-0000000000b1');
select pg_temp.ok('Teamleiter sieht 10 € Bonus', (select count(*) = 1 and min(bonus_eur) = 10 from public.wm_my_team_bonus()));
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
select pg_temp.ok('Vertreter sieht keinen Teambonus', (select count(*) = 0 from public.wm_my_team_bonus()));
select pg_temp.ok('Vertreter sieht seine 60 €', (select count(*) = 1 and min(provision_eur) = 60 from public.wm_my_orders()));
select pg_temp.as_user(null);

-- Teamleiter selbst und Vertreter ohne Team bekommen keinen Bonus-Eintrag
select pg_temp.as_user('00000000-0000-0000-0000-0000000000b1');
select public.wm_create_order(jsonb_build_object('channel', 'vertreter', 'commodity', 'strom', 'tariff_id', '20000000-0000-0000-0000-000000000001',
  'plz', '40212', 'consumption', 2500, 'first_name', 'Lea', 'last_name', 'Kunde', 'email', 'lea@x.de', 'consent_privacy', true, 'consent_order', true));
select pg_temp.as_user(null);
select pg_temp.ok('Teamleiter-Abschluss: 70 €, kein Bonus', (select provision_eur = 70 and lead_id is null and lead_bonus_eur is null from public.wm_orders where email = 'lea@x.de'));

-- Ablauf: aktiv → freigegeben (beides), ausgezahlt, dann Storno → Rückforderung (beides)
select pg_temp.as_user('00000000-0000-0000-0000-00000000000a');
update public.wm_orders set status = 'aktiv' where email = 'kim@x.de';
select pg_temp.ok('aktiv: Provision und Bonus freigegeben', (select provision_status = 'freigegeben' and lead_bonus_status = 'freigegeben' from public.wm_orders where email = 'kim@x.de'));
update public.wm_orders set provision_status = 'ausgezahlt', lead_bonus_status = 'ausgezahlt' where email = 'kim@x.de';
select pg_temp.ok('ausgezahlt mit Datum', (select provision_paid_at is not null and lead_bonus_paid_at is not null from public.wm_orders where email = 'kim@x.de'));
update public.wm_orders set status = 'storniert' where email = 'kim@x.de';
select pg_temp.ok('Storno nach Auszahlung: Rückforderung', (select provision_status = 'rueckforderung' and lead_bonus_status = 'rueckforderung' from public.wm_orders where email = 'kim@x.de'));

-- Storno vor Auszahlung: beides storniert
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
select public.wm_create_order(jsonb_build_object('channel', 'vertreter', 'commodity', 'strom', 'tariff_id', '20000000-0000-0000-0000-000000000001',
  'plz', '40212', 'consumption', 2500, 'first_name', 'Max', 'last_name', 'Kunde', 'email', 'max@x.de', 'consent_privacy', true, 'consent_order', true));
select pg_temp.as_user('00000000-0000-0000-0000-00000000000a');
update public.wm_orders set status = 'storniert' where email = 'max@x.de';
select pg_temp.ok('Storno vor Auszahlung: beides storniert', (select provision_status = 'storniert' and lead_bonus_status = 'storniert' from public.wm_orders where email = 'max@x.de'));
select pg_temp.as_user(null);

-- Teamleiter wird zurückgestuft: Team wird freigegeben; neue Abschlüsse ohne Bonus
update public.hr_employees set is_team_lead = false where id = '10000000-0000-0000-0000-0000000000b1';
select pg_temp.ok('Team freigegeben', (select team_lead_id is null from public.hr_employees where id = '10000000-0000-0000-0000-0000000000a1'));
select pg_temp.as_user('00000000-0000-0000-0000-0000000000a1');
select public.wm_create_order(jsonb_build_object('channel', 'vertreter', 'commodity', 'strom', 'tariff_id', '20000000-0000-0000-0000-000000000001',
  'plz', '40212', 'consumption', 2500, 'first_name', 'Ida', 'last_name', 'Kunde', 'email', 'ida@x.de', 'consent_privacy', true, 'consent_order', true));
select pg_temp.as_user(null);
select pg_temp.ok('ohne Teamleiter kein Bonus', (select lead_id is null from public.wm_orders where email = 'ida@x.de'));
select pg_temp.ok('alter Bonus bleibt erhalten', (select lead_bonus_eur = 10 from public.wm_orders where email = 'kim@x.de'));

-- Anon darf die neuen Funktionen nicht aufrufen
set role anon;
do $$ begin
  begin perform public.wm_my_team_bonus(); perform set_config('t.anon', 'offen', false);
  exception when insufficient_privilege then perform set_config('t.anon', 'gesperrt', false); end;
end $$;
reset role;
select pg_temp.ok('anon gesperrt', current_setting('t.anon', true) = 'gesperrt');

select case when bool_and(ok) then 'ALLE ' || count(*) || ' TESTS bestanden' else 'FEHLER: ' || string_agg(name, ', ') filter (where not ok) end from t_res;
