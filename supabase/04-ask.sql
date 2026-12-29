-- AI navigation: who may ask, and how often. Only a sync key that already holds a
-- planner may ask, 40 times a day each and 400 a day for everyone together, so nobody
-- can run up the bill. Stores counts only, never the question.
create schema if not exists ask;
revoke all on schema ask from public, anon, authenticated;
create table if not exists ask.used (day date not null, who text not null, n int not null default 0, primary key (day, who));
alter table ask.used enable row level security;
create or replace function public.ask_allow(p_key text) returns boolean
language plpgsql security definer set search_path = ''
as $$
declare w text := encode(sha256(convert_to(coalesce(p_key, ''), 'UTF8')), 'hex'); mine int; everyone int;
begin
  if not exists (select 1 from public.planner where sync_key = p_key) then return false; end if;
  perform pg_advisory_xact_lock(7340);
  delete from ask.used where day < current_date - 7;
  select coalesce(sum(n), 0), coalesce(sum(n) filter (where who = w), 0) into everyone, mine
    from ask.used where day = current_date;
  if mine >= 40 or everyone >= 400 then return false; end if;
  insert into ask.used values (current_date, w, 1) on conflict (day, who) do update set n = ask.used.n + 1;
  return true;
end $$;
revoke all on function public.ask_allow(text) from public, anon, authenticated;
grant execute on function public.ask_allow(text) to service_role;
notify pgrst, 'reload schema';
