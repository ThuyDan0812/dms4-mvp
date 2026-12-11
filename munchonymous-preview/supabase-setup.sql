-- Munchonymous: realtime rooms, shared dish menus and private slash ballots.
-- Run the complete file in Supabase Dashboard -> SQL Editor.
-- Browser clients use ONLY the anon/publishable key. Never expose service_role.

create extension if not exists pgcrypto;

create table if not exists public.mn_rooms (
  code text primary key check (code ~ '^[A-HJ-NP-Z2-9]{6}$'),
  host_token text not null,
  group_size integer not null check (group_size between 2 and 12),
  phase text not null default 'lobby' check (phase in ('lobby','voting','complete','incomplete')),
  status text not null default 'open' check (status in ('open','completed','incomplete')),
  candidates jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '12 hours')
);

create table if not exists public.mn_participants (
  room_code text not null references public.mn_rooms(code) on delete cascade,
  token text not null,
  joined_at timestamptz not null default now(),
  primary key (room_code, token)
);

create table if not exists public.mn_menu_submissions (
  room_code text not null,
  participant_token text not null,
  dishes jsonb not null check (jsonb_typeof(dishes) = 'array'),
  submitted_at timestamptz not null default now(),
  primary key (room_code, participant_token),
  foreign key (room_code, participant_token)
    references public.mn_participants(room_code, token) on delete cascade
);

create table if not exists public.mn_ballots (
  room_code text not null,
  participant_token text not null,
  vetoed_ids jsonb not null default '[]'::jsonb check (jsonb_typeof(vetoed_ids) = 'array'),
  submitted_at timestamptz not null default now(),
  primary key (room_code, participant_token),
  foreign key (room_code, participant_token)
    references public.mn_participants(room_code, token) on delete cascade
);

-- Publicly readable events contain only candidate photos + anonymous aggregate counts.
-- Individual participants and individual ballots are never exposed by this table.
create table if not exists public.mn_room_events (
  id bigint generated always as identity primary key,
  room_code text not null references public.mn_rooms(code) on delete cascade,
  snapshot jsonb not null,
  created_at timestamptz not null default now()
);
create index if not exists mn_room_events_room_created_idx
  on public.mn_room_events(room_code, created_at desc);
create index if not exists mn_rooms_expiry_idx on public.mn_rooms(expires_at);

alter table public.mn_rooms enable row level security;
alter table public.mn_participants enable row level security;
alter table public.mn_menu_submissions enable row level security;
alter table public.mn_ballots enable row level security;
alter table public.mn_room_events enable row level security;

-- Public food-photo bucket. Upload access is scoped to a participant token in a live room.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('mn-food-photos','mn-food-photos',true,5242880,array['image/jpeg','image/png','image/webp'])
on conflict(id) do update set public=true,file_size_limit=5242880,allowed_mime_types=array['image/jpeg','image/png','image/webp'];

create or replace function public.mn_can_upload_photo(p_object_name text)
returns boolean language sql stable security definer set search_path = public
as $
  select exists(
    select 1
    from public.mn_participants p
    join public.mn_rooms r on r.code=p.room_code
    where p.room_code=split_part(p_object_name,'/',1)
      and p.token=split_part(p_object_name,'/',2)
      and r.phase='lobby'
      and r.expires_at > now()
  );
$;
revoke all on function public.mn_can_upload_photo(text) from public;
grant execute on function public.mn_can_upload_photo(text) to anon,authenticated;

drop policy if exists mn_food_photos_public_read on storage.objects;
create policy mn_food_photos_public_read on storage.objects
  for select to anon,authenticated using(bucket_id='mn-food-photos');
drop policy if exists mn_food_photos_participant_upload on storage.objects;
create policy mn_food_photos_participant_upload on storage.objects
  for insert to anon,authenticated
  with check(bucket_id='mn-food-photos' and public.mn_can_upload_photo(name));


revoke all on public.mn_rooms from anon, authenticated;
revoke all on public.mn_participants from anon, authenticated;
revoke all on public.mn_menu_submissions from anon, authenticated;
revoke all on public.mn_ballots from anon, authenticated;
revoke all on public.mn_room_events from anon, authenticated;
grant select on public.mn_room_events to anon, authenticated;

drop policy if exists mn_read_room_snapshots on public.mn_room_events;
create policy mn_read_room_snapshots on public.mn_room_events
  for select to anon, authenticated using (true);

create or replace function public.mn_ping()
returns jsonb language sql security definer set search_path = public
as $$ select jsonb_build_object('ok', true, 'service', 'munchonymous', 'checked_at', now()); $$;

create or replace function public.mn_build_snapshot(p_code text, p_token text default null)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_room public.mn_rooms%rowtype;
  v_participants integer := 0;
  v_menu_count integer := 0;
  v_ballot_count integer := 0;
  v_stats jsonb := '[]'::jsonb;
begin
  select * into v_room from public.mn_rooms where code = upper(trim(p_code));
  if not found or v_room.expires_at <= now() then raise exception 'Room not found or expired'; end if;
  if p_token is not null and not exists (
    select 1 from public.mn_participants where room_code=v_room.code and token=p_token
  ) then raise exception 'You are not a participant in this room'; end if;

  select count(*)::integer into v_participants from public.mn_participants where room_code=v_room.code;
  select count(*)::integer into v_menu_count from public.mn_menu_submissions where room_code=v_room.code;
  select count(*)::integer into v_ballot_count from public.mn_ballots where room_code=v_room.code;

  select coalesce(jsonb_agg(
    c.value || jsonb_build_object(
      'veto_count', stats.veto_count,
      'hp', greatest(0, 100 - stats.veto_count * 18)
    ) order by stats.veto_count, c.ordinality
  ), '[]'::jsonb) into v_stats
  from jsonb_array_elements(coalesce(v_room.candidates,'[]'::jsonb)) with ordinality as c(value,ordinality)
  cross join lateral (
    select count(*)::integer as veto_count
    from public.mn_ballots b
    cross join lateral jsonb_array_elements_text(b.vetoed_ids) as v(candidate_id)
    where b.room_code=v_room.code and v.candidate_id=c.value->>'id'
  ) as stats;

  return jsonb_strip_nulls(jsonb_build_object(
    'code',v_room.code,
    'group_size',v_room.group_size,
    'participant_count',v_participants,
    'menu_submitted_count',v_menu_count,
    'ballot_count',v_ballot_count,
    'phase',v_room.phase,
    'status',v_room.status,
    'candidates',case when v_room.phase in ('voting','complete') then v_room.candidates else '[]'::jsonb end,
    'stats',case when v_room.phase='complete' then v_stats else '[]'::jsonb end,
    'menu_ready',(v_menu_count >= v_room.group_size),
    'result_ready',(v_ballot_count >= v_room.group_size),
    'is_host',case when p_token is null then null else (p_token=v_room.host_token) end,
    'has_submitted_menu',case when p_token is null then null else exists(
      select 1 from public.mn_menu_submissions where room_code=v_room.code and participant_token=p_token
    ) end,
    'has_submitted_ballot',case when p_token is null then null else exists(
      select 1 from public.mn_ballots where room_code=v_room.code and participant_token=p_token
    ) end
  ));
end;
$$;

create or replace function public.mn_emit_event(p_code text)
returns void language plpgsql security definer set search_path = public
as $$
begin
  insert into public.mn_room_events(room_code,snapshot)
  values (upper(trim(p_code)),public.mn_build_snapshot(upper(trim(p_code)),null));
end;
$$;

create or replace function public.mn_create_room(p_code text,p_token text,p_group_size integer)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare v_code text := upper(trim(p_code));
begin
  if v_code !~ '^[A-HJ-NP-Z2-9]{6}$' then raise exception 'Invalid room code'; end if;
  if length(coalesce(p_token,'')) < 32 then raise exception 'Invalid participant token'; end if;
  if p_group_size < 2 or p_group_size > 12 then raise exception 'Group size must be between 2 and 12'; end if;
  insert into public.mn_rooms(code,host_token,group_size) values(v_code,p_token,p_group_size);
  insert into public.mn_participants(room_code,token) values(v_code,p_token);
  perform public.mn_emit_event(v_code);
  return public.mn_build_snapshot(v_code,p_token);
end;
$$;

create or replace function public.mn_join_room(p_code text,p_token text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare v_room public.mn_rooms%rowtype; v_count integer := 0; v_exists boolean := false;
begin
  if length(coalesce(p_token,'')) < 32 then raise exception 'Invalid participant token'; end if;
  select * into v_room from public.mn_rooms where code=upper(trim(p_code)) for update;
  if not found or v_room.expires_at <= now() then raise exception 'Room not found or expired'; end if;
  select exists(select 1 from public.mn_participants where room_code=v_room.code and token=p_token) into v_exists;
  if not v_exists then
    if v_room.status <> 'open' or v_room.phase <> 'lobby' then raise exception 'This room is no longer accepting participants'; end if;
    select count(*)::integer into v_count from public.mn_participants where room_code=v_room.code;
    if v_count >= v_room.group_size then raise exception 'This room is full'; end if;
    insert into public.mn_participants(room_code,token) values(v_room.code,p_token);
    perform public.mn_emit_event(v_room.code);
  end if;
  return public.mn_build_snapshot(v_room.code,p_token);
end;
$$;

create or replace function public.mn_get_room(p_code text,p_token text)
returns jsonb language sql security definer set search_path = public
as $$ select public.mn_build_snapshot(upper(trim(p_code)),p_token); $$;

create or replace function public.mn_submit_menu(p_code text,p_token text,p_dishes jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare v_room public.mn_rooms%rowtype; v_count integer := 0; v_candidates jsonb;
begin
  select * into v_room from public.mn_rooms where code=upper(trim(p_code)) for update;
  if not found or v_room.expires_at <= now() then raise exception 'Room not found or expired'; end if;
  if not exists(select 1 from public.mn_participants where room_code=v_room.code and token=p_token) then raise exception 'You are not in this room'; end if;
  if v_room.phase <> 'lobby' then raise exception 'Dish submission is closed'; end if;
  if jsonb_typeof(p_dishes) <> 'array' or jsonb_array_length(p_dishes) < 1 or jsonb_array_length(p_dishes) > 12 then raise exception 'Choose between 1 and 12 dishes'; end if;
  if exists(select 1 from jsonb_array_elements(p_dishes) d(value) where coalesce(d.value->>'id','')='' or coalesce(d.value->>'name','')='' or coalesce(d.value->>'photo','')='') then
    raise exception 'Every dish needs a name and a real photo';
  end if;
  insert into public.mn_menu_submissions(room_code,participant_token,dishes)
  values(v_room.code,p_token,p_dishes)
  on conflict(room_code,participant_token) do update set dishes=excluded.dishes,submitted_at=now();
  select count(*)::integer into v_count from public.mn_menu_submissions where room_code=v_room.code;
  if v_count >= v_room.group_size then
    select coalesce(jsonb_agg(dish order by dish->>'name'),'[]'::jsonb) into v_candidates
    from (
      select distinct on (lower(d.value->>'name')) d.value as dish
      from public.mn_menu_submissions m
      cross join lateral jsonb_array_elements(m.dishes) d(value)
      where m.room_code=v_room.code
      order by lower(d.value->>'name'),m.submitted_at
    ) deduped;
    update public.mn_rooms set candidates=v_candidates,phase='voting',updated_at=now() where code=v_room.code;
  end if;
  perform public.mn_emit_event(v_room.code);
  return public.mn_build_snapshot(v_room.code,p_token);
end;
$$;

create or replace function public.mn_submit_ballot(p_code text,p_token text,p_vetoed_ids jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare v_room public.mn_rooms%rowtype; v_count integer := 0;
begin
  select * into v_room from public.mn_rooms where code=upper(trim(p_code)) for update;
  if not found or v_room.expires_at <= now() then raise exception 'Room not found or expired'; end if;
  if not exists(select 1 from public.mn_participants where room_code=v_room.code and token=p_token) then raise exception 'You are not in this room'; end if;
  if v_room.phase <> 'voting' then raise exception 'Voting is not open'; end if;
  if jsonb_typeof(p_vetoed_ids) <> 'array' then raise exception 'Invalid slash list'; end if;
  if exists(
    select 1 from jsonb_array_elements_text(p_vetoed_ids) v(candidate_id)
    where not exists(select 1 from jsonb_array_elements(v_room.candidates) c(value) where c.value->>'id'=v.candidate_id)
  ) then raise exception 'Your ballot contains an unknown dish'; end if;
  insert into public.mn_ballots(room_code,participant_token,vetoed_ids)
  values(v_room.code,p_token,p_vetoed_ids)
  on conflict(room_code,participant_token) do nothing;
  select count(*)::integer into v_count from public.mn_ballots where room_code=v_room.code;
  if v_count >= v_room.group_size then
    update public.mn_rooms set phase='complete',status='completed',updated_at=now() where code=v_room.code;
  end if;
  perform public.mn_emit_event(v_room.code);
  return public.mn_build_snapshot(v_room.code,p_token);
end;
$$;

-- Restrict execution to the browser's public role; functions validate room tokens internally.
revoke all on function public.mn_ping() from public;
revoke all on function public.mn_build_snapshot(text,text) from public,anon,authenticated;
revoke all on function public.mn_emit_event(text) from public,anon,authenticated;
revoke all on function public.mn_create_room(text,text,integer) from public;
revoke all on function public.mn_join_room(text,text) from public;
revoke all on function public.mn_get_room(text,text) from public;
revoke all on function public.mn_submit_menu(text,text,jsonb) from public;
revoke all on function public.mn_submit_ballot(text,text,jsonb) from public;
grant execute on function public.mn_ping() to anon,authenticated;
grant execute on function public.mn_create_room(text,text,integer) to anon,authenticated;
grant execute on function public.mn_join_room(text,text) to anon,authenticated;
grant execute on function public.mn_get_room(text,text) to anon,authenticated;
grant execute on function public.mn_submit_menu(text,text,jsonb) to anon,authenticated;
grant execute on function public.mn_submit_ballot(text,text,jsonb) to anon,authenticated;

-- Enable live updates for room snapshot events.
do $$
begin
  if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='mn_room_events') then
    alter publication supabase_realtime add table public.mn_room_events;
  end if;
exception when undefined_object then
  raise notice 'supabase_realtime publication is unavailable; enable Realtime and run this block again.';
end $$;

-- Optional cleanup for expired rooms (run manually or schedule with Supabase Cron).
-- delete from public.mn_rooms where expires_at < now();
