-- P² Sales MultiTool – Phase 2 „Inside Sales und Kundenservice“ (Masterprompt 03.12.2026, Abschnitt 8).
-- Voraussetzung: phase1_fundament.sql. Darf mehrfach ausgeführt werden. Löscht keine Daten.
--
--  * Eigener geschützter Arbeitsbereich: Servicefälle (Kundenanfragen, Rückrufe, Beschwerden, Vertragsstatus …),
--    Gesprächsdokumentation, Wiedervorlagen, Eskalation an die Geschäftsführung, die 23 Telefonleitfäden.
--  * Sehen dürfen: Admins und freigegebene Rollen „Inside Sales“ / „Kundenservice“.
--  * Schreiben dürfen sie erst, wenn der Geschäftsführer es ausdrücklich freigibt (user_roles.can_write).
--  * Kundendaten aus Powertown sehen sie nur, wenn der Admin einen Lead ausdrücklich übergibt (pt_handover_service).
--  * Keine Vergütung, keine Provisionsänderung.

-- Schreibrecht je Rolle (nur der Geschäftsführer kann es setzen, siehe Policy „GF verwaltet Rollen“)
alter table public.user_roles add column if not exists can_write boolean not null default false;

create or replace function public.is_service() returns boolean language sql stable security definer set search_path to '' as $$
  select public.is_admin() or public.has_role('inside_sales') or public.has_role('kundenservice');
$$;
create or replace function public.can_service_write() returns boolean language sql stable security definer set search_path to '' as $$
  select public.is_admin() or exists (
    select 1 from public.user_roles r join public.profiles p on p.id = r.user_id and p.active
     where r.user_id = auth.uid() and r.role_key in ('inside_sales', 'kundenservice') and r.status = 'freigegeben' and r.can_write);
$$;
revoke all on function public.is_service(), public.can_service_write() from public, anon;
grant execute on function public.is_service(), public.can_service_write() to authenticated;

-- 1) Telefonleitfäden (Inhalt wörtlich; Änderungen nur durch Admins) ------------------------------------------
create table if not exists public.call_guides (
  nr            smallint primary key,
  title         text not null,
  say_text      text not null default '',
  internal_text text not null default '',
  active        boolean not null default true,
  updated_at    timestamptz not null default now()
);
alter table public.call_guides enable row level security;
drop policy if exists "Service liest Leitfäden" on public.call_guides;
drop policy if exists "Admin pflegt Leitfäden" on public.call_guides;
create policy "Service liest Leitfäden" on public.call_guides for select to authenticated using (public.is_service());
create policy "Admin pflegt Leitfäden" on public.call_guides for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.call_guides to authenticated;

-- 2) Servicefälle ---------------------------------------------------------------------------------------------
create table if not exists public.service_cases (
  id            uuid primary key default gen_random_uuid(),
  ref           text not null unique default upper(substr(md5(gen_random_uuid()::text), 1, 6)),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  created_by    uuid references auth.users(id) on delete set null,
  assigned_to   uuid references auth.users(id) on delete set null,
  source_kind   text not null default 'manuell' check (source_kind in ('manuell', 'powertown', 'telefon', 'auftrag', 'anruf')),
  source_id     uuid,
  name          text not null check (length(trim(name)) between 2 and 120),
  phone         text check (char_length(phone) <= 40),
  email         text check (char_length(email) <= 120),
  segment       text not null default 'privat' check (segment in ('privat', 'gewerbe', 'partner')),
  category      text not null default 'anfrage' check (category in ('anfrage', 'rueckruf', 'tarifpruefung', 'vertragsstatus', 'rechnung', 'beschwerde', 'termin', 'sonstiges')),
  subject       text not null default '' check (char_length(subject) <= 300),
  status        text not null default 'offen' check (status in ('offen', 'in_bearbeitung', 'warten_kunde', 'eskaliert', 'erledigt')),
  due_at        timestamptz,              -- Rückruf / Wiedervorlage
  escalated_at  timestamptz,
  escalation_note text not null default '' check (char_length(escalation_note) <= 1000),
  closed_at     timestamptz
);
create index if not exists service_cases_due on public.service_cases (status, due_at);

create or replace function public.service_cases_stamp() returns trigger language plpgsql set search_path to '' as $$
begin
  new.updated_at := now();
  if tg_op = 'INSERT' then new.created_by := coalesce(new.created_by, auth.uid()); end if;
  if new.status = 'eskaliert' and (tg_op = 'INSERT' or old.status is distinct from 'eskaliert') then new.escalated_at := now(); end if;
  if new.status = 'erledigt' and (tg_op = 'INSERT' or old.status is distinct from 'erledigt') then new.closed_at := now(); new.due_at := null; end if;
  if new.status <> 'erledigt' then new.closed_at := null; end if;
  return new;
end $$;
drop trigger if exists service_cases_stamp on public.service_cases;
create trigger service_cases_stamp before insert or update on public.service_cases for each row execute function public.service_cases_stamp();

alter table public.service_cases enable row level security;
drop policy if exists "Service liest Fälle" on public.service_cases;
drop policy if exists "Service legt Fälle an" on public.service_cases;
drop policy if exists "Service ändert Fälle" on public.service_cases;
drop policy if exists "Admin löscht Fälle" on public.service_cases;
create policy "Service liest Fälle"    on public.service_cases for select to authenticated using (public.is_service());
create policy "Service legt Fälle an"  on public.service_cases for insert to authenticated with check (public.can_service_write());
create policy "Service ändert Fälle"   on public.service_cases for update to authenticated using (public.can_service_write()) with check (public.can_service_write());
create policy "Admin löscht Fälle"     on public.service_cases for delete to authenticated using (public.is_admin());
grant select, insert, update, delete on public.service_cases to authenticated;

-- 3) Gesprächsdokumentation (unveränderlich; nur Admins dürfen löschen) ---------------------------------------
create table if not exists public.call_notes (
  id               uuid primary key default gen_random_uuid(),
  case_id          uuid not null references public.service_cases(id) on delete cascade,
  at               timestamptz not null default now(),
  by_user          uuid references auth.users(id) on delete set null,
  kind             text not null default 'notiz' check (kind in ('anruf_eingehend', 'anruf_ausgehend', 'nicht_erreicht', 'email', 'notiz', 'termin')),
  guide_nr         smallint references public.call_guides(nr),
  identity_checked boolean not null default false,  -- Leitfaden 01: Geburtsdatum und vollständige Adresse vom Kunden selbst genannt und abgeglichen
  summary          text not null check (char_length(summary) between 1 and 4000),
  next_step        text not null default '' check (char_length(next_step) <= 500)
);
create index if not exists call_notes_case on public.call_notes (case_id, at desc);
create or replace function public.call_notes_stamp() returns trigger language plpgsql set search_path to '' as $$
begin new.by_user := auth.uid(); new.at := now(); return new; end $$;
drop trigger if exists call_notes_stamp on public.call_notes;
create trigger call_notes_stamp before insert on public.call_notes for each row execute function public.call_notes_stamp();

alter table public.call_notes enable row level security;
drop policy if exists "Service liest Notizen" on public.call_notes;
drop policy if exists "Service schreibt Notizen" on public.call_notes;
drop policy if exists "Admin löscht Notizen" on public.call_notes;
create policy "Service liest Notizen"    on public.call_notes for select to authenticated using (public.is_service());
create policy "Service schreibt Notizen" on public.call_notes for insert to authenticated with check (public.can_service_write());
create policy "Admin löscht Notizen"     on public.call_notes for delete to authenticated using (public.is_admin());
grant select, insert, delete on public.call_notes to authenticated;

-- 4) Übergabe eines Powertown-Leads an Inside Sales (nur Admin, ausdrücklich je Lead) ---------------------------
create or replace function public.pt_handover_service(p_lead uuid, p_subject text, p_due timestamptz default null)
returns uuid language plpgsql security definer set search_path to '' as $$
declare l record; v uuid;
begin
  if not public.is_admin() then raise exception 'Nur Admins dürfen Leads übergeben.'; end if;
  select * into l from public.powertown_leads where id = p_lead;
  if not found then raise exception 'Lead nicht gefunden.'; end if;
  select id into v from public.service_cases where source_kind = 'powertown' and source_id = p_lead and status <> 'erledigt' limit 1;
  if v is not null then return v; end if;
  insert into public.service_cases (source_kind, source_id, name, phone, email, segment, category, subject, due_at)
  values ('powertown', l.id, l.name, l.phone, l.email, coalesce(l.segment, 'privat'), 'rueckruf', left(coalesce(nullif(trim(p_subject), ''), 'Rückruf zur Tarifprüfung'), 300), p_due)
  returning id into v;
  return v;
end $$;
revoke all on function public.pt_handover_service(uuid, text, timestamptz) from public, anon;
grant execute on function public.pt_handover_service(uuid, text, timestamptz) to authenticated;

-- 5) Änderungsprotokoll auch für Fälle, Leitfäden und Schreibrechte
do $$ declare t text; begin
  foreach t in array array['service_cases', 'call_guides'] loop
    execute format('drop trigger if exists p2_audit on public.%I', t);
    execute format('create trigger p2_audit after insert or update or delete on public.%I for each row execute function public.p2_audit()', t);
  end loop;
end $$;

-- 6) Telefonleitfäden einspielen (nur wenn noch nicht vorhanden; vorhandene Texte werden nie überschrieben)
-- Einleitung des Handbuchs (wörtlich):
insert into public.call_guides (nr, title, say_text, internal_text) values
  (0, 'Einleitung', $g$P² Sales – Dein Wechselmeister

Telefonhandbuch für Irena Inside Sales & Kundenservice · Dein Tarif. Dein Ansprechpartner. Deine Entscheidung.

Wir automatisieren Prozesse, aber keine Kundenbeziehungen. Leitfäden als Orientierung, nicht als starres Skript. Standardfälle eigenständig bearbeiten; komplexe Gewerbefälle, Sondervereinbarungen und eskalierte Beschwerden an die Geschäftsführung übergeben. Freigabe der Zuständigkeiten durch die Geschäftsführung erforderlich.$g$, '')
on conflict (nr) do nothing;
-- 23 Leitfäden (wörtlich aus P2_Sales_Telefonleitfaeden_Irena_aktualisiert.txt, Stand 04.12.2026):
insert into public.call_guides (nr, title, say_text, internal_text) values
  (1, $g$Begrüßung$g$, $g$„P² Sales, Dein Wechselmeister, mein Name ist Irena. Guten Tag! Wie kann ich Ihnen weiterhelfen?“

Identitätsprüfung bei Bestandskunden:
„Bevor ich Ihnen Auskunft zu Ihren Kundendaten geben darf, möchte ich aus Datenschutzgründen kurz Ihre Identität überprüfen. Bitte nennen Sie mir Ihr Geburtsdatum und Ihre vollständige Adresse.“$g$, $g$Intern: Vor jeder Auskunft zu personenbezogenen Kunden- oder Vertragsdaten muss der Kunde sein Geburtsdatum sowie seine vollständige Adresse (Straße, Hausnummer, PLZ und Ort) selbst nennen. Beide Angaben mit den hinterlegten Daten im P² Multitool abgleichen. Keine hinterlegten Angaben vorsagen oder bestätigen, bevor die Identität geprüft ist. Bei fehlenden oder abweichenden Angaben keine Kundendaten mitteilen und eine sichere alternative Identitätsprüfung veranlassen. Bei Zweifeln auch bei übereinstimmenden Angaben eine zusätzliche Prüfung vornehmen. Diese Regel gilt für alle nachfolgenden Gesprächsleitfäden.$g$),
  (2, $g$Neukunde / Tarifprüfung$g$, $g$„Sehr gerne! Wir schauen gemeinsam, ob Ihr aktueller Tarif noch zu Ihnen passt. Unsere Beratung ist kostenlos und unverbindlich. Haben Sie Ihre aktuelle Jahresabrechnung zur Hand?“$g$, $g$Intern: Anliegen und bevorzugten Kontaktweg erfassen.$g$),
  (3, $g$Was macht uns anders?$g$, $g$„Bei uns haben Sie einen persönlichen Ansprechpartner. Unsere Technik hilft bei der Analyse und erinnert an Vertragsfristen. Die Beratung bleibt persönlich. Sie entscheiden selbst.“$g$, $g$Intern: Nur tatsächlich verfügbare Leistungen zusagen.$g$),
  (4, $g$Warum kostenlos?$g$, $g$„Bei einem erfolgreichen Abschluss erhalten wir in der Regel eine Vermittlungsprovision vom Energieversorger. Für unsere Beratung stellen wir Ihnen keine separate Rechnung.“$g$, $g$Intern: Vermittlerrolle offenlegen.$g$),
  (5, $g$Abrechnung fehlt$g$, $g$„Kein Problem. Ich sende Ihnen gerne einen geschützten Upload-Link. Danach können wir einen Beratungstermin vereinbaren.“$g$, $g$Intern: Nur freigegebenen sicheren Upload nutzen.$g$),
  (6, $g$Florian gewünscht$g$, $g$„Herr Pfeufer ist gerade nicht erreichbar. Ich nehme gerne Ihr Anliegen auf und vereinbare einen Rückruf. Wann passt es Ihnen?“$g$, $g$Intern: Verfügbarkeit prüfen; Termin und Anliegen dokumentieren.$g$),
  (7, $g$Tarifberatung$g$, $g$„Was ist Ihnen besonders wichtig: Preis, Planungssicherheit, Flexibilität oder Ökostrom?“$g$, $g$Intern: Verbrauch, Arbeits- und Grundpreis, Laufzeit, Kündigung, Preisgarantie, Boni und Jahreskosten prüfen.$g$),
  (8, $g$Ersparnis erklären$g$, $g$„Auf Grundlage Ihres bisherigen Verbrauchs ergibt sich eine voraussichtliche Ersparnis von [Betrag] Euro im Jahr. Ich erkläre Ihnen gerne die Berechnung.“$g$, $g$Intern: Annahmen und einmalige Boni transparent ausweisen.$g$),
  (9, $g$Bedenkzeit$g$, $g$„Selbstverständlich. Sie sollen sich mit Ihrer Entscheidung wohlfühlen. Möchten Sie, dass ich mich zu einem vereinbarten Zeitpunkt erneut melde?“$g$, $g$Intern: Rückruf nur nach Zustimmung.$g$),
  (10, $g$Angst vor Wechsel$g$, $g$„Das verstehe ich. Wir begleiten Sie durch den Wechsel. Ein regulärer Anbieterwechsel unterbricht grundsätzlich nicht die Energieversorgung.“$g$, $g$Intern: Keine Garantie für Bearbeitungszeiten geben.$g$),
  (11, $g$Vergleichsportal$g$, $g$„Das ist vollkommen in Ordnung. Bei uns stehen persönliche Betreuung, Vertragsbedingungen und Ihre individuelle Situation im Mittelpunkt.“$g$, $g$Intern: Keine unbelegten Aussagen über Wettbewerber.$g$),
  (12, $g$Zufrieden mit Anbieter$g$, $g$„Das freut mich. Ein Wechsel ist nicht zwingend notwendig. Wenn Ihr aktueller Tarif gut ist, sagen wir Ihnen das auch.“$g$, $g$Intern: Bestehenden Tarif fair vergleichen.$g$),
  (13, $g$Abschluss$g$, $g$„Wir gehen noch einmal alle wichtigen Vertragsbedingungen durch. Danach erhalten Sie die Unterlagen zur Bestätigung.“$g$, $g$Intern: Haushaltskundenverträge in Textform; keine bloß mündliche Zusage als Abschluss erfassen.$g$),
  (14, $g$Beschwerde$g$, $g$„Das tut mir leid. Ich verstehe, dass das ärgerlich ist. Lassen Sie mich den Vorgang nachvollziehen und eine Lösung mit Ihnen abstimmen.“$g$, $g$Intern: Ticket, Frist und Zuständigkeit erfassen; bei Bedarf eskalieren.$g$),
  (15, $g$Vertragsbestätigung fehlt$g$, $g$„Ich prüfe gerne den Bearbeitungsstand. Falls noch keine Rückmeldung vorliegt, klären wir das und vereinbaren eine Rückmeldung.“$g$, $g$Intern: Keine Bestätigung vortäuschen.$g$),
  (16, $g$Fehlerhafte Rechnung$g$, $g$„Senden Sie uns die Abrechnung bitte über unseren geschützten Upload-Link. Wir prüfen die Angaben und unterstützen Sie bei der Klärung.“$g$, $g$Intern: Keine Rechtsberatung oder Erstattung garantieren.$g$),
  (17, $g$Vertragsende / Wiedervorlage$g$, $g$„Wir haben Sie bei Ihrem letzten Energievertrag begleitet. Möchten Sie rechtzeitig vor Ihrer Kündigungsfrist erneut eine kostenlose Tarifprüfung?“$g$, $g$Intern: Werbliche Anrufe nur mit dokumentierter Einwilligung; Frist prüfen.$g$),
  (18, $g$Telefonische Akquise$g$, $g$„Guten Tag, hier ist Irena von P² Sales. Sie hatten einer telefonischen Kontaktaufnahme zur Energieberatung zugestimmt. Darf ich Ihnen kurz unsere Tarifprüfung erklären?“$g$, $g$Intern: Bei Privatkunden vorherige ausdrückliche Werbeeinwilligung prüfen; Ablehnung respektieren.$g$),
  (19, $g$Empfehlungen$g$, $g$„Wenn Sie jemanden kennen, der Unterstützung bei Energiekosten benötigt, geben Sie gerne unsere Kontaktdaten weiter.“$g$, $g$Intern: Keine fremden Telefonnummern ohne passende Berechtigung anrufen.$g$),
  (20, $g$Google-Bewertung$g$, $g$„Wir freuen uns über eine ehrliche Google-Bewertung Ihrer persönlichen Erfahrungen mit P² Sales.“$g$, $g$Intern: Neutral fragen, keine Vorgaben, Anreize oder Auswahl nur positiver Stimmen.$g$),
  (21, $g$Anrufbeantworter$g$, $g$„Willkommen bei P² Sales, Ihrem Wechselmeister. Momentan sind wir nicht persönlich erreichbar. Hinterlassen Sie gerne Ihren Namen, Ihre Telefonnummer und Ihr Anliegen. Vielen Dank.“$g$, $g$Intern: Keine sensiblen Daten auf dem Anrufbeantworter erbitten.$g$),
  (22, $g$Verabschiedung$g$, $g$„Vielen Dank für das nette Gespräch. Sollten Fragen auftreten, melden Sie sich gerne bei uns. Ich wünsche Ihnen einen schönen Tag.“$g$, $g$Intern: Nächsten Schritt und zugesagte Frist bestätigen.$g$),
  (23, $g$Interne Gesprächsregeln$g$, $g$„Wir beraten ohne Druck, hören zu und versprechen nur, was wir einhalten können.“$g$, $g$Intern: Keine Aufzeichnung ohne erforderliche Einwilligungen; keine erfundenen Tarifdaten; Datenschutz beachten; Rückrufe dokumentieren.$g$)
on conflict (nr) do nothing;
