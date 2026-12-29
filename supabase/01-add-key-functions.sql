-- STEP 1 of 2. Safe to run while everyone is still on the old version.
-- Adds two functions and changes nothing that exists: no row, table or rule is touched.
-- Each one needs the exact sync key and only ever reaches the row under that key,
-- so there is no way to list planners or to read one without knowing its key.

create or replace function public.planner_get(p_key text)
returns table (data jsonb, updated_at timestamptz)
language sql stable security definer set search_path = ''
as $$
  select to_jsonb(p.data), p.updated_at::timestamptz
  from public.planner p
  where p.sync_key = p_key and length(btrim(p_key)) > 0
  limit 1
$$;

create or replace function public.planner_put(p_key text, p_data jsonb, p_updated_at timestamptz)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if p_key is null or length(btrim(p_key)) = 0 then
    raise exception 'A sync key is needed';
  end if;
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    raise exception 'That is not a planner';
  end if;
  insert into public.planner as p (sync_key, data, updated_at)
  values (p_key, p_data, p_updated_at)
  on conflict (sync_key) do update
    set data = excluded.data, updated_at = excluded.updated_at;
end
$$;

revoke all on function public.planner_get(text) from public;
revoke all on function public.planner_put(text, jsonb, timestamptz) from public;
grant execute on function public.planner_get(text) to anon, authenticated;
grant execute on function public.planner_put(text, jsonb, timestamptz) to anon, authenticated;
notify pgrst, 'reload schema';

-- To take step 1 back out (only while the app is not using it):
--   drop function public.planner_get(text);
--   drop function public.planner_put(text, jsonb, timestamptz);
