-- Headspace as a connector: who allowed which AI app to use which planner.
-- Safe to run while everyone is using the app: it adds a private schema and functions only
-- the server may call. No existing table, row or function is changed by running it.
-- Codes and tokens are stored as hashes. Only connect_add ever writes to a planner, and it
-- can only put ONE new appointment in: no function here can edit or remove anything.
create schema if not exists connect;
revoke all on schema connect from public, anon, authenticated;
create table if not exists connect.link (
  id uuid primary key default gen_random_uuid(),
  sync_key text not null, app text not null, tz text not null, can_add boolean not null,
  client text not null, redirect text not null, challenge text not null, code text unique,
  ready boolean not null default false,
  made timestamptz not null default now(), used timestamptz not null default now(),
  day date not null default current_date, adds int not null default 0
);
create index if not exists link_key on connect.link (sync_key);
create table if not exists connect.token (
  hash text primary key, link uuid not null references connect.link on delete cascade,
  kind text not null check (kind in ('access', 'refresh')), until timestamptz not null
);
create index if not exists token_link on connect.token (link);
-- what was just added, for ten minutes, so an add can be put back if a device that had read
-- the planner a moment earlier writes its own copy over it
create table if not exists connect.added (
  link uuid not null references connect.link on delete cascade, id text not null,
  entry jsonb not null, at timestamptz not null default now(), primary key (link, id)
);
alter table connect.link enable row level security;
alter table connect.token enable row level security;
alter table connect.added enable row level security;

-- the person pressed Allow. False when no planner is under that key
create or replace function public.connect_allow(p_key text, p_code text, p_client text, p_redirect text,
  p_challenge text, p_app text, p_tz text, p_add boolean) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.planner where sync_key = p_key and length(btrim(p_key)) > 0) then return false; end if;
  delete from connect.link where not ready and made < now() - interval '10 minutes';
  delete from connect.token where until < now();
  delete from connect.link l where l.ready and l.made < now() - interval '10 minutes'
    and not exists (select 1 from connect.token t where t.link = l.id);
  insert into connect.link (sync_key, app, tz, can_add, client, redirect, challenge, code)
    values (p_key, p_app, p_tz, p_add, p_client, p_redirect, p_challenge, p_code);
  return true;
end $$;

-- a code works once and for five minutes, whatever the answer turns out to be
create or replace function public.connect_code(p_code text)
returns table (id uuid, client text, redirect text, challenge text)
language sql security definer set search_path = '' as $$
  update connect.link l set code = null
  where l.code = p_code and l.made > now() - interval '5 minutes'
  returning l.id, l.client, l.redirect, l.challenge
$$;
create or replace function public.connect_issue(p_link uuid, p_access text, p_refresh text) returns void
language sql security definer set search_path = '' as $$
  insert into connect.token (hash, link, kind, until) values
    (p_access, p_link, 'access', now() + interval '1 hour'),
    (p_refresh, p_link, 'refresh', now() + interval '90 days');
  update connect.link set ready = true, used = now() where id = p_link;
$$;
-- a refresh token is swapped for a new one; the old one has a minute left, for an answer lost on the way
create or replace function public.connect_refresh(p_old text, p_client text, p_access text, p_refresh text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare k uuid;
begin
  select t.link into k from connect.token t join connect.link l on l.id = t.link
    where t.hash = p_old and t.kind = 'refresh' and t.until > now() and l.client = p_client for update of t;
  if k is null then return false; end if;
  update connect.token set until = least(until, now() + interval '1 minute') where hash = p_old;
  delete from connect.token where link = k and until < now();
  perform public.connect_issue(k, p_access, p_refresh);
  return true;
end $$;

-- who is calling, and the planner they were given
create or replace function public.connect_who(p_access text)
returns table (id uuid, tz text, can_add boolean)
language sql security definer set search_path = '' as $$
  update connect.link l set used = now() from connect.token t
  where t.hash = p_access and t.kind = 'access' and t.until > now() and l.id = t.link and l.ready
  returning l.id, l.tz, l.can_add
$$;
create or replace function public.connect_read(p_link uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select to_jsonb(p.data) from connect.link l join public.planner p on p.sync_key = l.sync_key where l.id = p_link
$$;

-- puts recent adds back where the id is missing altogether. A deleted appointment keeps its
-- id in the planner, so this can never bring back something a person deleted
create or replace function public.connect_mend(p_link uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare k text; have jsonb; lost jsonb;
begin
  delete from connect.added where at < now() - interval '10 minutes';
  if not exists (select 1 from connect.added where link = p_link) then return 0; end if;
  select l.sync_key into k from connect.link l where l.id = p_link;
  select to_jsonb(p.data) into have from public.planner p where p.sync_key = k for update;
  if have is null then return 0; end if;
  if jsonb_typeof(have->'appts') is distinct from 'object' then have := jsonb_set(have, '{appts}', '{}'); end if;
  select jsonb_object_agg(a.id, a.entry) into lost from connect.added a where a.link = p_link and not (have->'appts') ? a.id;
  if lost is null then return 0; end if;
  update public.planner set data = jsonb_set(have, '{appts}', (have->'appts') || lost), updated_at = now() where sync_key = k;
  return (select count(*) from jsonb_object_keys(lost));
end $$;
-- one new appointment. 'no' not allowed, 'limit' 50 in a day, 'gone' no planner, 'ok'
create or replace function public.connect_add(p_link uuid, p_id text, p_entry jsonb) returns text
language plpgsql security definer set search_path = '' as $$
declare l connect.link;
begin
  select * into l from connect.link where id = p_link and ready for update;
  if l.id is null or not l.can_add then return 'no'; end if;
  if l.day = current_date and l.adds >= 50 then return 'limit'; end if;
  if p_id !~ '^[a-z0-9]{8,20}$' or jsonb_typeof(p_entry) <> 'object' or length(p_entry::text) > 6000 then return 'no'; end if;
  if not exists (select 1 from public.planner where sync_key = l.sync_key) then return 'gone'; end if;
  insert into connect.added (link, id, entry) values (p_link, p_id, p_entry);
  perform public.connect_mend(p_link);
  update connect.link set adds = case when day = current_date then adds + 1 else 1 end, day = current_date where id = p_link;
  return 'ok';
end $$;

-- the connected apps of one planner, for whoever holds its key
create or replace function public.connect_list(p_key text)
returns table (id uuid, app text, can_add boolean, made timestamptz, used timestamptz)
language sql stable security definer set search_path = '' as $$
  select l.id, l.app, l.can_add, l.made, l.used from connect.link l
  where l.sync_key = p_key and l.ready and exists (select 1 from connect.token t where t.link = l.id and t.until > now())
  order by l.made desc
$$;
create or replace function public.connect_drop(p_key text, p_id uuid) returns void
language sql security definer set search_path = '' as $$ delete from connect.link where sync_key = p_key and id = p_id $$;

do $$ declare f text; begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname like 'connect\_%' loop
    execute 'revoke all on function ' || f || ' from public, anon, authenticated';
    execute 'grant execute on function ' || f || ' to service_role';
  end loop;
end $$;
notify pgrst, 'reload schema';

-- To take it all back out: drop schema connect cascade; then drop the public.connect_ functions.
