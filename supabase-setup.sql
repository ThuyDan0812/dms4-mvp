-- Ăn't / online room realtime backend
-- Run this whole file once in Supabase Dashboard -> SQL Editor.
-- Individual ballots are stored privately. Clients receive only anonymous totals + HP.

create extension if not exists pgcrypto;

create table if not exists public.an_t_rooms (
  code text primary key,
  host_token text not null,
  group_size integer not null check (group_size between 2 and 12),
  phase text not null default 'lobby' check (phase in ('lobby', 'voting', 'complete', 'incomplete')),
  status text not null default 'open' check (status in ('open', 'completed', 'incomplete')),
  candidates jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '12 hours')
);

create table if not exists public.an_t_participants (
  room_code text not null references public.an_t_rooms(code) on delete cascade,
  token text not null,
  joined_at timestamptz not null default now(),
  primary key (room_code, token)
);

create table if not exists public.an_t_ballots (
  room_code text not null references public.an_t_rooms(code) on delete cascade,
  participant_token text not null,
  vetoed_ids jsonb not null default '[]'::jsonb check (jsonb_typeof(vetoed_ids) = 'array'),
  submitted_at timestamptz not null default now(),
  primary key (room_code, participant_token),
  foreign key (room_code, participant_token)
    references public.an_t_participants(room_code, token) on delete cascade
);

-- This event table contains only a safe, aggregated snapshot, never individual ballots.
create table if not exists public.an_t_room_events (
  id bigint generated always as identity primary key,
  room_code text not null references public.an_t_rooms(code) on delete cascade,
  snapshot jsonb not null,
  created_at timestamptz not null default now()
);

create index if not exists an_t_room_events_room_created_idx
  on public.an_t_room_events(room_code, created_at desc);
create index if not exists an_t_rooms_expiry_idx
  on public.an_t_rooms(expires_at);

alter table public.an_t_rooms enable row level security;
alter table public.an_t_participants enable row level security;
alter table public.an_t_ballots enable row level security;
alter table public.an_t_room_events enable row level security;

-- Remove direct table access; all writes/reads of private data go through RPC functions.
revoke all on public.an_t_rooms from anon, authenticated;
revoke all on public.an_t_participants from anon, authenticated;
revoke all on public.an_t_ballots from anon, authenticated;
revoke all on public.an_t_room_events from anon, authenticated;
grant select on public.an_t_room_events to anon, authenticated;

do $$
begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'public'
      and tablename = 'an_t_room_events'
      and policyname = 'an_t_read_public_room_snapshots'
  ) then
    create policy an_t_read_public_room_snapshots
      on public.an_t_room_events
      for select
      to anon, authenticated
      using (true);
  end if;
end $$;

create or replace function public.an_t_build_snapshot(
  p_code text,
  p_token text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.an_t_rooms%rowtype;
  v_participants integer := 0;
  v_submitted integer := 0;
  v_stats jsonb := '[]'::jsonb;
  v_result_ready boolean := false;
begin
  select * into v_room
  from public.an_t_rooms
  where code = upper(p_code);

  if not found then
    raise exception 'Room not found or expired';
  end if;
  if v_room.expires_at <= now() then
    raise exception 'This room has expired';
  end if;

  if p_token is not null and not exists (
    select 1 from public.an_t_participants
    where room_code = v_room.code and token = p_token
  ) then
    raise exception 'You are not a participant in this room';
  end if;

  select count(*)::integer into v_participants
  from public.an_t_participants where room_code = v_room.code;

  select count(*)::integer into v_submitted
  from public.an_t_ballots where room_code = v_room.code;

  select coalesce(
    jsonb_agg(
      c.value || jsonb_build_object(
        'veto_count', stats.veto_count,
        'hp', greatest(0, 100 - stats.veto_count * 18)
      ) order by stats.veto_count desc, c.ordinality
    ),
    '[]'::jsonb
  ) into v_stats
  from jsonb_array_elements(coalesce(v_room.candidates, '[]'::jsonb)) with ordinality as c(value, ordinality)
  cross join lateral (
    select count(*)::integer as veto_count
    from public.an_t_ballots b
    cross join lateral jsonb_array_elements_text(b.vetoed_ids) as voted(candidate_id)
    where b.room_code = v_room.code
      and voted.candidate_id = c.value ->> 'id'
  ) as stats;

  v_result_ready := (v_submitted >= v_room.group_size);

  return jsonb_strip_nulls(jsonb_build_object(
    'code', v_room.code,
    'group_size', v_room.group_size,
    'participant_count', v_participants,
    'submitted_count', v_submitted,
    'phase', v_room.phase,
    'status', v_room.status,
    'candidates', v_room.candidates,
    'stats', v_stats,
    'result_ready', v_result_ready,
    'is_host', case when p_token is null then null else (p_token = v_room.host_token) end,
    'has_submitted', case when p_token is null then null else exists (
      select 1 from public.an_t_ballots
      where room_code = v_room.code and participant_token = p_token
    ) end
  ));
end;
$$;

create or replace function public.an_t_emit_room_event(p_code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.an_t_room_events(room_code, snapshot)
  values (upper(p_code), public.an_t_build_snapshot(upper(p_code), null));
end;
$$;

create or replace function public.an_t_create_room(
  p_code text,
  p_token text,
  p_group_size integer
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_code text := upper(trim(p_code));
begin
  if v_code !~ '^[A-HJ-NP-Z2-9]{6}$' then
    raise exception 'Invalid room code';
  end if;
  if length(coalesce(p_token, '')) < 32 then
    raise exception 'Invalid participant token';
  end if;
  if p_group_size < 2 or p_group_size > 12 then
    raise exception 'Group size must be between 2 and 12';
  end if;

  insert into public.an_t_rooms(code, host_token, group_size)
  values (v_code, p_token, p_group_size);

  insert into public.an_t_participants(room_code, token)
  values (v_code, p_token);

  perform public.an_t_emit_room_event(v_code);
  return public.an_t_build_snapshot(v_code, p_token);
end;
$$;

create or replace function public.an_t_join_room(
  p_code text,
  p_token text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.an_t_rooms%rowtype;
  v_exists boolean := false;
  v_count integer := 0;
  v_code text := upper(trim(p_code));
begin
  if length(coalesce(p_token, '')) < 32 then
    raise exception 'Invalid participant token';
  end if;

  select * into v_room
  from public.an_t_rooms
  where code = v_code
  for update;

  if not found or v_room.expires_at <= now() then
    raise exception 'Room not found or expired';
  end if;

  select exists (
    select 1 from public.an_t_participants
    where room_code = v_code and token = p_token
  ) into v_exists;

  if not v_exists then
    if v_room.status <> 'open' then
      raise exception 'This room is closed';
    end if;
    select count(*)::integer into v_count
    from public.an_t_participants where room_code = v_code;
    if v_count >= v_room.group_size then
      raise exception 'This room is full';
    end if;
    insert into public.an_t_participants(room_code, token)
    values (v_code, p_token);
    perform public.an_t_emit_room_event(v_code);
  end if;

  return public.an_t_build_snapshot(v_code, p_token);
end;
$$;

create or replace function public.an_t_get_room(
  p_code text,
  p_token text
)
returns jsonb
language sql
security definer
set search_path = public
as $$
  select public.an_t_build_snapshot(upper(trim(p_code)), p_token);
$$;

create or replace function public.an_t_update_group_size(
  p_code text,
  p_token text,
  p_group_size integer
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.an_t_rooms%rowtype;
  v_count integer := 0;
begin
  if p_group_size < 2 or p_group_size > 12 then
    raise exception 'Group size must be between 2 and 12';
  end if;
  select * into v_room from public.an_t_rooms where code = upper(p_code) for update;
  if not found or v_room.host_token <> p_token then
    raise exception 'Only the room host can change the group size';
  end if;
  if v_room.phase <> 'lobby' then
    raise exception 'Group size cannot be changed after voting starts';
  end if;
  select count(*)::integer into v_count from public.an_t_participants where room_code = v_room.code;
  if p_group_size < v_count then
    raise exception 'Group size cannot be smaller than the number already joined';
  end if;
  update public.an_t_rooms set group_size = p_group_size, updated_at = now() where code = v_room.code;
  perform public.an_t_emit_room_event(v_room.code);
  return public.an_t_build_snapshot(v_room.code, p_token);
end;
$$;

create or replace function public.an_t_publish_candidates(
  p_code text,
  p_token text,
  p_candidates jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.an_t_rooms%rowtype;
  v_candidate_count integer;
  v_joined integer := 0;
begin
  select * into v_room from public.an_t_rooms where code = upper(p_code) for update;
  if not found or v_room.host_token <> p_token then
    raise exception 'Only the room host can publish the shortlist';
  end if;
  if v_room.status <> 'open' then
    raise exception 'This room is closed';
  end if;
  select count(*)::integer into v_joined
  from public.an_t_participants where room_code = v_room.code;
  if v_joined < v_room.group_size then
    raise exception 'Waiting for participants: % of % have joined', v_joined, v_room.group_size;
  end if;
  if jsonb_typeof(p_candidates) <> 'array' then
    raise exception 'Candidates must be a JSON array';
  end if;
  v_candidate_count := jsonb_array_length(p_candidates);
  if v_candidate_count < 1 or v_candidate_count > 20 then
    raise exception 'Choose between 1 and 20 dishes';
  end if;

  delete from public.an_t_ballots where room_code = v_room.code;
  update public.an_t_rooms
  set candidates = p_candidates,
      phase = 'voting',
      status = 'open',
      updated_at = now()
  where code = v_room.code;

  perform public.an_t_emit_room_event(v_room.code);
  return public.an_t_build_snapshot(v_room.code, p_token);
end;
$$;

create or replace function public.an_t_submit_ballot(
  p_code text,
  p_token text,
  p_vetoed_ids jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.an_t_rooms%rowtype;
  v_submitted integer := 0;
begin
  select * into v_room from public.an_t_rooms where code = upper(p_code) for update;
  if not found or v_room.expires_at <= now() then
    raise exception 'Room not found or expired';
  end if;
  if not exists (
    select 1 from public.an_t_participants
    where room_code = v_room.code and token = p_token
  ) then
    raise exception 'You are not a participant in this room';
  end if;
  if v_room.phase <> 'voting' then
    raise exception 'Voting is not open';
  end if;
  if jsonb_typeof(p_vetoed_ids) <> 'array' then
    raise exception 'Veto list must be a JSON array';
  end if;
  if exists (
    select 1
    from jsonb_array_elements_text(p_vetoed_ids) as selected(candidate_id)
    where not exists (
      select 1 from jsonb_array_elements(v_room.candidates) as candidate(value)
      where candidate.value ->> 'id' = selected.candidate_id
    )
  ) then
    raise exception 'Your ballot contains a dish that is not in this room';
  end if;

  insert into public.an_t_ballots(room_code, participant_token, vetoed_ids)
  values (v_room.code, p_token, p_vetoed_ids)
  on conflict (room_code, participant_token) do nothing;

  select count(*)::integer into v_submitted
  from public.an_t_ballots where room_code = v_room.code;

  if v_submitted >= v_room.group_size then
    update public.an_t_rooms
    set phase = 'complete', status = 'completed', updated_at = now()
    where code = v_room.code;
  end if;

  perform public.an_t_emit_room_event(v_room.code);
  return public.an_t_build_snapshot(v_room.code, p_token);
end;
$$;

create or replace function public.an_t_close_room(
  p_code text,
  p_token text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room public.an_t_rooms%rowtype;
begin
  select * into v_room from public.an_t_rooms where code = upper(p_code) for update;
  if not found or v_room.host_token <> p_token then
    raise exception 'Only the room host can close this room';
  end if;
  update public.an_t_rooms
  set phase = 'incomplete', status = 'incomplete', updated_at = now()
  where code = v_room.code;
  perform public.an_t_emit_room_event(v_room.code);
  return public.an_t_build_snapshot(v_room.code, p_token);
end;
$$;

-- Keep all implementation helpers private; expose only the RPC endpoints used by the page.
revoke all on function public.an_t_build_snapshot(text, text) from public, anon, authenticated;
revoke all on function public.an_t_emit_room_event(text) from public, anon, authenticated;
revoke all on function public.an_t_create_room(text, text, integer) from public;
revoke all on function public.an_t_join_room(text, text) from public;
revoke all on function public.an_t_get_room(text, text) from public;
revoke all on function public.an_t_update_group_size(text, text, integer) from public;
revoke all on function public.an_t_publish_candidates(text, text, jsonb) from public;
revoke all on function public.an_t_submit_ballot(text, text, jsonb) from public;
revoke all on function public.an_t_close_room(text, text) from public;

grant execute on function public.an_t_create_room(text, text, integer) to anon, authenticated;
grant execute on function public.an_t_join_room(text, text) to anon, authenticated;
grant execute on function public.an_t_get_room(text, text) to anon, authenticated;
grant execute on function public.an_t_update_group_size(text, text, integer) to anon, authenticated;
grant execute on function public.an_t_publish_candidates(text, text, jsonb) to anon, authenticated;
grant execute on function public.an_t_submit_ballot(text, text, jsonb) to anon, authenticated;
grant execute on function public.an_t_close_room(text, text) to anon, authenticated;

-- Enable Supabase Realtime for the public-safe event snapshots.
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'an_t_room_events'
  ) then
    alter publication supabase_realtime add table public.an_t_room_events;
  end if;
exception when undefined_object then
  raise notice 'supabase_realtime publication not found; enable Realtime and rerun this section.';
end $$;

-- Optional cleanup. Run manually or schedule with Supabase Cron to remove expired rooms.
-- delete from public.an_t_rooms where expires_at < now();