-- Orbit Guardian 360 leaderboard
-- Run once in Supabase: SQL Editor -> New query -> paste everything -> Run

-- 1) score table ------------------------------------------------------------
create table if not exists public.scores (
  id          bigint generated always as identity primary key,
  mode        text        not null check (mode in ('wave','endless')),
  name        text        not null check (char_length(name) between 2 and 10),
  device      text        not null check (device ~ '^[a-z0-9]{12,40}$'),
  score       integer     not null check (score between 0 and 10000000),
  wave        smallint             check (wave between 1 and 20),
  cleared     boolean     not null default false,
  play_sec    integer     not null check (play_sec between 0 and 86400),
  created_at  timestamptz not null default now()
);
create index if not exists scores_mode_score on public.scores (mode, score desc);
create index if not exists scores_device_time on public.scores (device, created_at desc);

-- Nobody reads or writes the table directly; everything goes through the two functions below.
alter table public.scores enable row level security;
revoke all on public.scores from anon, authenticated;

-- 2) submit a score ---------------------------------------------------------
create or replace function public.submit_score(
  p_mode text, p_name text, p_device text, p_score integer,
  p_wave integer, p_cleared boolean, p_secs integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_name text := btrim(regexp_replace(coalesce(p_name,''), '\s+', ' ', 'g'));
  v_wave integer := case when p_mode = 'wave' then p_wave else null end;
  v_best integer;
  v_rank integer;
  v_total integer;
begin
  if p_mode not in ('wave','endless') then raise exception 'bad_mode'; end if;
  if char_length(v_name) not between 2 and 10
     or v_name !~ '^[0-9A-Za-z가-힣ㄱ-ㅎㅏ-ㅣ _.-]+$' then raise exception 'bad_name'; end if;
  if coalesce(p_device,'') !~ '^[a-z0-9]{12,40}$' then raise exception 'bad_device'; end if;
  if p_secs is null or p_secs < 5 or p_secs > 86400 then raise exception 'bad_time'; end if;
  -- light sanity checks: points can't outrun play time, waves can't outrun the clock
  if p_score is null or p_score < 0 or p_score > p_secs * 300 + 80000 then raise exception 'bad_score'; end if;
  if p_mode = 'wave' then
    if v_wave is null or v_wave not between 1 and 20 then raise exception 'bad_wave'; end if;
    if coalesce(p_cleared,false) and v_wave <> 20 then raise exception 'bad_wave'; end if;
    if p_secs < (v_wave - 1) * 15 then raise exception 'bad_time'; end if;
  end if;
  -- one submission per device every 8 seconds
  if exists (select 1 from public.scores s
             where s.device = p_device and s.created_at > now() - interval '8 seconds') then
    raise exception 'too_fast';
  end if;

  insert into public.scores (mode, name, device, score, wave, cleared, play_sec)
  values (p_mode, v_name, p_device, p_score, v_wave,
          coalesce(p_cleared,false) and p_mode = 'wave', p_secs);

  -- rank among each player's best (player = name + device)
  with best as (
    select distinct on (s.name, s.device) s.name, s.device, s.score, s.created_at
    from public.scores s where s.mode = p_mode
    order by s.name, s.device, s.score desc, s.created_at asc
  ), ranked as (
    select b.name, b.device, b.score, rank() over (order by b.score desc, b.created_at asc) as r from best b
  )
  select r.score, r.r, (select count(*) from best)
    into v_best, v_rank, v_total
  from ranked r where r.name = v_name and r.device = p_device;

  return jsonb_build_object('rank', v_rank, 'total', v_total, 'best', v_best,
                            'new_best', v_best = p_score);
end $$;

-- 3) read the board: top N players (best score each) + my own row if I'm outside the top N
create or replace function public.get_leaderboard(p_mode text, p_device text default null, p_limit integer default 50)
returns table (rank integer, name text, score integer, wave smallint, cleared boolean, is_me boolean)
language sql
stable
security definer
set search_path = ''
as $$
  with best as (
    select distinct on (s.name, s.device) s.name, s.device, s.score, s.wave, s.cleared, s.created_at
    from public.scores s where s.mode = p_mode
    order by s.name, s.device, s.score desc, s.created_at asc
  ), ranked as (
    select (rank() over (order by b.score desc, b.created_at asc))::integer as rank,
           b.name, b.score, b.wave, b.cleared, (b.device = p_device) as is_me
    from best b
  )
  select r.rank, r.name, r.score, r.wave, r.cleared, coalesce(r.is_me,false)
  from ranked r
  where r.rank <= least(greatest(coalesce(p_limit,50),1),100) or r.is_me
  order by r.rank;
$$;

-- 4) let the game (publishable key) call only these two functions
revoke all on function public.submit_score(text,text,text,integer,integer,boolean,integer) from public;
revoke all on function public.get_leaderboard(text,text,integer) from public;
grant execute on function public.submit_score(text,text,text,integer,integer,boolean,integer) to anon, authenticated;
grant execute on function public.get_leaderboard(text,text,integer) to anon, authenticated;
