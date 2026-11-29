-- NUR FÜR LOKALE TESTS. Bildet die Teile von Supabase nach, die die Powertown-Skripte voraussetzen.
-- Niemals in Supabase ausführen.
create extension if not exists pgcrypto;
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then create role service_role nologin bypassrls; end if;
end $$;
grant usage on schema public to anon, authenticated, service_role;

create schema if not exists auth;
grant usage on schema auth to anon, authenticated, service_role;
create table if not exists auth.users (id uuid primary key default gen_random_uuid(), email text);
create or replace function auth.uid() returns uuid language sql stable as
$$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
grant execute on function auth.uid() to anon, authenticated, service_role;

create schema if not exists storage;
grant usage on schema storage to anon, authenticated, service_role;
create table if not exists storage.buckets (id text primary key, name text, public boolean default false,
  file_size_limit bigint, allowed_mime_types text[]);
create table if not exists storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text, name text,
  owner uuid, created_at timestamptz default now());
alter table storage.objects enable row level security;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade, email text, name text,
  role text not null default 'member' check (role in ('admin','member')), active boolean not null default true,
  created_at timestamptz not null default now());
create or replace function public.is_admin() returns boolean language sql stable security definer set search_path to '' as
$$ select exists (select 1 from public.profiles where id = auth.uid() and active and role = 'admin') $$;
create or replace function public.is_active() returns boolean language sql stable security definer set search_path to '' as
$$ select exists (select 1 from public.profiles where id = auth.uid() and active) $$;
grant execute on function public.is_admin(), public.is_active() to anon, authenticated;
-- Wie in Supabase: Service-Rolle hat volle Tabellenrechte (RLS wird umgangen)
alter default privileges in schema public grant all on tables to service_role;
alter default privileges in schema public grant all on sequences to service_role;
