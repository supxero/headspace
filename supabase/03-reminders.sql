-- Reminders while the app is closed. Adds its own private tables; touches no planner.
-- What is stored: the browser's push address, and the title and time of tasks due in the
-- next two weeks on a device that switched Reminders on. Each line is deleted when sent.
-- Before this: turn on the pg_net extension. After it: deploy functions/remind, then
-- run the last block (the schedule).

create schema if not exists remind;
revoke all on schema remind from public, anon, authenticated;
create table if not exists remind.config (
  one boolean primary key default true check (one),
  public_key text, private_key text,
  secret text not null default gen_random_uuid()::text || gen_random_uuid()::text
);
insert into remind.config (one) values (true) on conflict do nothing;
create table if not exists remind.device (
  endpoint text primary key, sub jsonb not null, seen timestamptz not null default now()
);
create table if not exists remind.item (
  endpoint text not null references remind.device on delete cascade,
  id text not null, due timestamptz not null, title text not null, body text not null,
  primary key (endpoint, id)
);
create index if not exists item_due on remind.item (due);
alter table remind.config enable row level security;
alter table remind.device enable row level security;
alter table remind.item enable row level security;

-- the app calls these two
create or replace function public.reminder_key() returns text
language sql stable security definer set search_path = ''
as $$ select public_key from remind.config $$;

-- replaces the whole list for one device; an empty list forgets the device
create or replace function public.reminder_save(p_sub jsonb, p_items jsonb) returns void
language plpgsql security definer set search_path = ''
as $$
declare e text := p_sub->>'endpoint';
begin
  -- only real push services, so this can never be aimed at some other server
  if e is null or length(e) > 1000 or e !~ '^https://([a-z0-9-]+\.)*(fcm\.googleapis\.com|push\.services\.mozilla\.com|push\.apple\.com|notify\.windows\.com)/' then
    raise exception 'That is not a push address';
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 100 or length(p_sub::text) > 3000 then
    raise exception 'That is not a reminder list';
  end if;
  if jsonb_array_length(p_items) = 0 then
    delete from remind.device where endpoint = e; return;
  end if;
  insert into remind.device (endpoint, sub) values (e, p_sub)
    on conflict (endpoint) do update set sub = excluded.sub, seen = now();
  delete from remind.item where endpoint = e;
  insert into remind.item (endpoint, id, due, title, body)
    select e, left(x->>'id', 60), (x->>'due')::timestamptz, left(x->>'title', 140), left(coalesce(x->>'body',''), 80)
    from jsonb_array_elements(p_items) x
    where x->>'id' is not null and x->>'title' is not null
      and (x->>'due')::timestamptz between now() - interval '1 minute' and now() + interval '15 days'
    on conflict do nothing;
end $$;

-- only the server function calls these
create or replace function public.remind_config() returns table (public_key text, private_key text, secret text)
language sql stable security definer set search_path = '' as $$ select public_key, private_key, secret from remind.config $$;
create or replace function public.remind_config_set(p_public text, p_private text) returns void
language sql security definer set search_path = ''
as $$ update remind.config set public_key = p_public, private_key = p_private where public_key is null $$;
create or replace function public.remind_take() returns table (sub jsonb, id text, title text, body text)
language sql security definer set search_path = ''
as $$
  with gone as (delete from remind.item i where i.due <= now() returning i.*)
  select d.sub, g.id, g.title, g.body from gone g join remind.device d using (endpoint)
  where g.due > now() - interval '15 minutes'
$$;
create or replace function public.remind_forget(p_endpoint text) returns void
language sql security definer set search_path = '' as $$ delete from remind.device where endpoint = p_endpoint $$;

revoke all on function public.reminder_key(), public.reminder_save(jsonb, jsonb), public.remind_config(),
  public.remind_config_set(text, text), public.remind_take(), public.remind_forget(text) from public, anon, authenticated;
grant execute on function public.reminder_key(), public.reminder_save(jsonb, jsonb) to anon, authenticated;
grant execute on function public.remind_config(), public.remind_config_set(text, text), public.remind_take(),
  public.remind_forget(text) to service_role;
notify pgrst, 'reload schema';

-- THE SCHEDULE, last. First make the push keys, by calling the function once:
--   select net.http_post(url := 'https://yldpazejxahvvhernprq.supabase.co/functions/v1/remind',
--     headers := jsonb_build_object('x-remind-secret', (select secret from remind.config)));
-- Then once a minute, and only when something is due:
-- select cron.schedule('headspace-reminders', '* * * * *', $$
--   select net.http_post(
--     url := 'https://yldpazejxahvvhernprq.supabase.co/functions/v1/remind',
--     headers := jsonb_build_object('x-remind-secret', (select secret from remind.config)))
--   where exists (select 1 from remind.item where due <= now())
-- $$);
