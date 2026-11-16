-- Stands in for what a Supabase project already has, so migrations can run on plain Postgres:
-- the three API roles, auth.users, and Supabase's habit of granting every new table in
-- `public` to all three roles. The migrations have to hold up against those grants.
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;

create schema auth;
create table auth.users (id uuid primary key default gen_random_uuid());

grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
