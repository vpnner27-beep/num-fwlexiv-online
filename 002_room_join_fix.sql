-- Fix room re-entry and seat allocation.
-- Existing participants may reconnect to an active room; new participants may
-- fill a vacancy in an active room, but cannot exceed max_players.
create or replace function public.join_room(p_code text)
returns public.rooms
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.rooms;
  next_seat integer;
  player_count integer;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  select *
    into r
    from public.rooms
   where code = upper(trim(p_code))
   for update;

  if not found then
    raise exception 'ROOM_NOT_FOUND';
  end if;

  -- Make retries/reconnects idempotent, including after the room becomes active.
  if exists (
    select 1
      from public.room_players
     where room_id = r.id
       and user_id = auth.uid()
  ) then
    return r;
  end if;

  if r.status not in ('waiting', 'active') then
    raise exception 'ROOM_NOT_JOINABLE';
  end if;

  select count(*)
    into player_count
    from public.room_players
   where room_id = r.id;

  if player_count >= r.max_players then
    raise exception 'ROOM_FULL';
  end if;

  -- Reuse the first free seat. This handles a player leaving an active room.
  select s.seat
    into next_seat
    from generate_series(1, r.max_players) as s(seat)
   where not exists (
     select 1
       from public.room_players rp
      where rp.room_id = r.id
        and rp.seat = s.seat
   )
   order by s.seat
   limit 1;

  if next_seat is null then
    raise exception 'ROOM_FULL';
  end if;

  insert into public.room_players(room_id, user_id, seat)
  values (r.id, auth.uid(), next_seat);

  select count(*)
    into player_count
    from public.room_players
   where room_id = r.id;

  if player_count >= r.max_players then
    update public.rooms
       set status = 'active',
           state = jsonb_set(coalesce(state, '{}'::jsonb), '{phase}', '"active"'::jsonb, true),
           updated_at = now()
     where id = r.id
     returning * into r;
  else
    update public.rooms
       set updated_at = now()
     where id = r.id
     returning * into r;
  end if;

  return r;
end;
$$;

revoke all on function public.join_room(text) from public;
grant execute on function public.join_room(text) to authenticated;
