-- Num.FwlexIV GAME: online foundation (Supabase PostgreSQL)
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique check (char_length(username) between 3 and 16),
  coins bigint not null default 100 check (coins >= 0),
  wins integer not null default 0 check (wins >= 0),
  losses integer not null default 0 check (losses >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  kind text not null check (kind in ('case_battle','tuzer')),
  status text not null default 'waiting' check (status in ('waiting','active','finished','cancelled')),
  host_id uuid not null references public.profiles(id),
  max_players smallint not null default 2 check (max_players between 2 and 8),
  config jsonb not null default '{}'::jsonb,
  state jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.room_players (
  room_id uuid not null references public.rooms(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  seat smallint not null,
  score bigint not null default 0,
  ready boolean not null default false,
  joined_at timestamptz not null default now(),
  primary key(room_id,user_id),
  unique(room_id,seat)
);

create table if not exists public.room_events (
  id bigint generated always as identity primary key,
  room_id uuid not null references public.rooms(id) on delete cascade,
  actor_id uuid not null references public.profiles(id),
  event_type text not null check (event_type in ('ready','case_open','poker_action','chat','finish')),
  payload jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists room_events_room_id_id_idx on public.room_events(room_id,id);

alter table public.profiles enable row level security;
alter table public.rooms enable row level security;
alter table public.room_players enable row level security;
alter table public.room_events enable row level security;

drop policy if exists "profiles readable" on public.profiles;
create policy "profiles readable" on public.profiles for select using (true);
drop policy if exists "profile self update" on public.profiles;
-- Do not allow browser clients to write balances or statistics directly.
revoke update on public.profiles from anon, authenticated;
drop policy if exists "rooms readable" on public.rooms;
create policy "rooms readable" on public.rooms for select using (true);
drop policy if exists "room players readable" on public.room_players;
create policy "room players readable" on public.room_players for select using (true);
drop policy if exists "room events readable by participants" on public.room_events;
create policy "room events readable by participants" on public.room_events for select using (
  exists(select 1 from public.room_players rp where rp.room_id = room_events.room_id and rp.user_id = auth.uid())
);

create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
declare base_name text; candidate text; n integer := 0;
begin
  base_name := coalesce(nullif(new.raw_user_meta_data->>'username',''), 'Player');
  base_name := regexp_replace(base_name, '[^A-Za-z0-9_.-]', '', 'g');
  base_name := left(base_name,16);
  if char_length(base_name)<3 then base_name := 'Player'; end if;
  candidate := base_name;
  while exists(select 1 from public.profiles where username= candidate) loop
    n := n+1; candidate := left(base_name, greatest(3, 16-char_length(n::text)-1)) || '_' || n::text;
  end loop;
  insert into public.profiles(id,username) values(new.id,candidate);
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users for each row execute procedure public.handle_new_user();

create or replace view public.leaderboard as
 select id, username, coins, wins, losses, (wins+losses) as games_played,
        row_number() over(order by wins desc, coins desc, updated_at asc) as rank
 from public.profiles;

create or replace function public.create_room(p_kind text, p_max_players int default 2, p_config jsonb default '{}'::jsonb)
returns public.rooms language plpgsql security definer set search_path=public as $$
declare r public.rooms; c text;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 if p_kind not in ('case_battle','tuzer') then raise exception 'INVALID_KIND'; end if;
 if p_max_players < 2 or p_max_players > 8 then raise exception 'INVALID_PLAYER_COUNT'; end if;
 c := upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));
 insert into public.rooms(code,kind,host_id,max_players,config,state)
 values(c,p_kind,auth.uid(),p_max_players,coalesce(p_config,'{}'::jsonb), jsonb_build_object('phase','waiting','turn',0,'log','[]'::jsonb)) returning * into r;
 insert into public.room_players(room_id,user_id,seat) values(r.id,auth.uid(),1);
 return r;
end $$;

create or replace function public.join_room(p_code text)
returns public.rooms language plpgsql security definer set search_path=public as $$
declare r public.rooms; next_seat int;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 select * into r from public.rooms where code=upper(trim(p_code)) for update;
 if not found then raise exception 'ROOM_NOT_FOUND'; end if;
 if r.status <> 'waiting' then raise exception 'ROOM_NOT_JOINABLE'; end if;
 if exists(select 1 from public.room_players where room_id=r.id and user_id=auth.uid()) then return r; end if;
 select coalesce(max(seat),0)+1 into next_seat from public.room_players where room_id=r.id;
 if next_seat > r.max_players then raise exception 'ROOM_FULL'; end if;
 insert into public.room_players(room_id,user_id,seat) values(r.id,auth.uid(),next_seat);
 if next_seat = r.max_players then update public.rooms set status='active',state=jsonb_set(state,'{phase}','"active"'),updated_at=now() where id=r.id returning * into r; end if;
 return r;
end $$;

create or replace function public.room_action(p_room uuid, p_type text, p_payload jsonb default '{}'::jsonb)
returns public.room_events language plpgsql security definer set search_path=public as $$
declare e public.room_events; r public.rooms;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 select * into r from public.rooms where id=p_room for update;
 if not found then raise exception 'ROOM_NOT_FOUND'; end if;
 if not exists(select 1 from public.room_players where room_id=p_room and user_id=auth.uid()) then raise exception 'NOT_A_PLAYER'; end if;
 if r.status not in ('waiting','active') then raise exception 'ROOM_CLOSED'; end if;
 if p_type not in ('ready','case_open','poker_action','chat','finish') then raise exception 'INVALID_EVENT'; end if;
 if p_type='chat' and length(coalesce(p_payload->>'text','')) not between 1 and 240 then raise exception 'INVALID_CHAT'; end if;
 if octet_length(coalesce(p_payload,'{}'::jsonb)::text) > 2048 then raise exception 'PAYLOAD_TOO_LARGE'; end if;
 if p_type in ('case_open','poker_action') and r.status <> 'active' then raise exception 'GAME_NOT_ACTIVE'; end if;
 if p_type='ready' then
   update public.room_players set ready=coalesce((p_payload->>'ready')::boolean,true)
   where room_id=p_room and user_id=auth.uid();
 end if;
 insert into public.room_events(room_id,actor_id,event_type,payload) values(p_room,auth.uid(),p_type,coalesce(p_payload,'{}'::jsonb)) returning * into e;
 update public.rooms set updated_at=now(), state=jsonb_set(state,'{last_event}',to_jsonb(e.id),true) where id=p_room;
 if p_type='finish' then update public.rooms set status='finished' where id=p_room; end if;
 return e;
end $$;

revoke all on function public.create_room(text,int,jsonb) from public;
revoke all on function public.join_room(text) from public;
revoke all on function public.room_action(uuid,text,jsonb) from public;
grant execute on function public.create_room(text,int,jsonb) to authenticated;
grant execute on function public.join_room(text) to authenticated;
grant execute on function public.room_action(uuid,text,jsonb) to authenticated;
grant select on public.leaderboard to anon, authenticated;

-- Enable Realtime on room state/event tables in Supabase Dashboard if not already enabled.


-- A player can leave a lobby cleanly. The host closing a room cancels it.
create or replace function public.leave_room(p_room uuid)
returns void language plpgsql security definer set search_path=public as $$
declare r public.rooms;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 select * into r from public.rooms where id=p_room for update;
 if not found then raise exception 'ROOM_NOT_FOUND'; end if;
 if not exists(select 1 from public.room_players where room_id=p_room and user_id=auth.uid()) then raise exception 'NOT_A_PLAYER'; end if;
 insert into public.room_events(room_id,actor_id,event_type,payload)
 values(p_room,auth.uid(),'chat',jsonb_build_object('text','Игрок покинул комнату'));
 if r.host_id=auth.uid() then
   update public.rooms set status='cancelled',updated_at=now() where id=p_room;
 else
   delete from public.room_players where room_id=p_room and user_id=auth.uid();
   if not exists(select 1 from public.room_players where room_id=p_room) then
     update public.rooms set status='cancelled',updated_at=now() where id=p_room;
   end if;
 end if;
end $$;
revoke all on function public.leave_room(uuid) from public;
grant execute on function public.leave_room(uuid) to authenticated;

-- Explicit read grants used by the browser UI; RLS still filters private room events.
grant select on public.profiles, public.rooms, public.room_players, public.room_events to authenticated;
grant select on public.leaderboard to anon, authenticated;

-- Add the tables to Supabase Realtime only if they are not already published.
do $$
begin
  if exists (select 1 from pg_publication where pubname='supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='rooms') then
      alter publication supabase_realtime add table public.rooms;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_players') then
      alter publication supabase_realtime add table public.room_players;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='room_events') then
      alter publication supabase_realtime add table public.room_events;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='profiles') then
      alter publication supabase_realtime add table public.profiles;
    end if;
  end if;
end $$;
