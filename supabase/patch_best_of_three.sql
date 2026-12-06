-- =============================================================
-- 패치: 3판 2선승제 (Best-of-3)
--
-- 설계 (방식 B — 기존 라운드 게임 재사용, 매치 단위 전적):
--  - games 에 매치 컬럼 추가: match_id, round_no, p1_round_wins, p2_round_wins, match_over
--  - 같은 매치의 라운드들은 match_id 를 공유(첫 라운드는 game.id = match_id).
--  - resolve_game:
--      * 라운드 승패만 판정하고 profiles 전적은 집계하지 않음(매치 종료 시 1회만).
--      * draw/void 는 승수 안 올림 -> 같은 매치로 다음 라운드 재경기.
--      * 한쪽이 2승 -> match_over=true, 그때만 profiles 전적 집계(매치 승자 +1승/패자 +1패).
--      * 2승 전 -> 다음 라운드 game 자동 생성(같은 match_id, round+1, 새 deadline, 승수 승계),
--        양쪽에게 다음 라운드 안내(resolved 이벤트에 next_game_id/score 포함).
--  - 봇전(클라이언트 봇)은 서버를 거치지 않으므로 이 로직과 무관(전적 미집계).
--
-- 적용: SQL Editor 에 붙여넣고 Run. 재실행 안전.
-- =============================================================

-- 1) games 테이블 확장 (이미 있으면 무시)
alter table public.games add column if not exists match_id uuid;
alter table public.games add column if not exists round_no integer not null default 1;
alter table public.games add column if not exists p1_round_wins integer not null default 0;
alter table public.games add column if not exists p2_round_wins integer not null default 0;
alter table public.games add column if not exists match_over boolean not null default true;
-- 기존 행(단판)은 match_id 를 자기 id 로, match_over=true 로 백필
update public.games set match_id = id where match_id is null;

create index if not exists games_match_idx on public.games (match_id, round_no);

-- 2) find_match: 첫 라운드 생성 시 매치 필드 초기화
create or replace function public.find_match()
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_a uuid;
  v_b uuid;
  v_game uuid;
begin
  select user_id into v_a
  from public.matchmaking_queue
  order by enqueued_at
  for update skip locked
  limit 1;
  if v_a is null then return null; end if;

  select user_id into v_b
  from public.matchmaking_queue
  where user_id <> v_a
  order by enqueued_at
  for update skip locked
  limit 1;
  if v_b is null then return null; end if;

  if exists (select 1 from public.game_participants where user_id in (v_a, v_b) and active) then
    delete from public.matchmaking_queue where user_id in (v_a, v_b)
      and user_id in (select user_id from public.game_participants where active);
    return null;
  end if;

  insert into public.games (player1, player2, status, started_at, deadline,
                            round_no, p1_round_wins, p2_round_wins, match_over)
  values (v_a, v_b, 'active', now(), now() + interval '15 seconds',
          1, 0, 0, false)
  returning id into v_game;

  -- 첫 라운드 game 의 id 를 매치 id 로 사용
  update public.games set match_id = v_game where id = v_game;

  insert into public.game_participants (game_id, user_id, active)
  values (v_game, v_a, true), (v_game, v_b, true);

  delete from public.matchmaking_queue where user_id in (v_a, v_b);

  perform realtime.send(
    jsonb_build_object('type','matched','game_id',v_game,
                       'deadline', (now()+interval '15 seconds')),
    'matched', 'user:' || v_a::text, true);
  perform realtime.send(
    jsonb_build_object('type','matched','game_id',v_game,
                       'deadline', (now()+interval '15 seconds')),
    'matched', 'user:' || v_b::text, true);

  return v_game;
end $$;

-- 3) resolve_game: 라운드 판정 + 매치 승수 + (매치 종료 시) 전적 1회 + 다음 라운드 자동 생성
create or replace function public.resolve_game(p_game_id uuid)
returns game_result
language plpgsql
security definer
set search_path = public
as $$
declare
  v_game   public.games;
  v_c1     rps_choice;
  v_c2     rps_choice;
  v_result game_result;
  v_winner uuid;
  v_p1w    integer;
  v_p2w    integer;
  v_match_over boolean := false;
  v_match_winner uuid;
  v_next_game uuid := null;
begin
  select * into v_game from public.games where id = p_game_id for update;
  if not found then raise exception 'game not found'; end if;

  if v_game.status in ('finished','void') then
    return v_game.result;
  end if;

  select choice into v_c1 from public.game_moves where game_id = p_game_id and user_id = v_game.player1;
  select choice into v_c2 from public.game_moves where game_id = p_game_id and user_id = v_game.player2;

  if now() <= v_game.deadline and (v_c1 is null or v_c2 is null) then
    return null;
  end if;

  -- 라운드 판정
  if v_c1 is not null and v_c2 is not null then
    if v_c1 = v_c2 then
      v_result := 'draw';
    elsif (v_c1='rock' and v_c2='scissors')
       or (v_c1='scissors' and v_c2='paper')
       or (v_c1='paper' and v_c2='rock') then
      v_result := 'p1_win'; v_winner := v_game.player1;
    else
      v_result := 'p2_win'; v_winner := v_game.player2;
    end if;
  elsif v_c1 is not null then
    v_result := 'p1_win'; v_winner := v_game.player1;
  elsif v_c2 is not null then
    v_result := 'p2_win'; v_winner := v_game.player2;
  else
    v_result := 'void';
  end if;

  -- 라운드 승수 누적 (draw/void 는 승수 변화 없음)
  v_p1w := v_game.p1_round_wins + (case when v_result='p1_win' then 1 else 0 end);
  v_p2w := v_game.p2_round_wins + (case when v_result='p2_win' then 1 else 0 end);

  -- 매치 종료 여부 (2선승)
  if v_p1w >= 2 then v_match_over := true; v_match_winner := v_game.player1;
  elsif v_p2w >= 2 then v_match_over := true; v_match_winner := v_game.player2;
  end if;

  -- 현재 라운드 종료 기록 (라운드 자체 결과)
  update public.games
     set status   = (case when v_result='void' then 'void' else 'finished' end)::game_status,
         result   = v_result,
         winner   = v_winner,
         ended_at = now(),
         p1_round_wins = v_p1w,
         p2_round_wins = v_p2w,
         match_over = v_match_over
   where id = p_game_id;

  if v_match_over then
    -- 매치 종료: 참가자 해제 + 전적 1회 집계 (매치 승자/패자)
    update public.game_participants set active = false where game_id = p_game_id;

    perform set_config('tmsi.allow_stats_write','on', true);
    update public.profiles
       set total_games = total_games + 1,
           total_wins  = total_wins + 1,
           current_win_streak = current_win_streak + 1,
           max_win_streak = greatest(max_win_streak, current_win_streak + 1)
     where user_id = v_match_winner;
    update public.profiles
       set total_games = total_games + 1,
           total_losses = total_losses + 1,
           current_win_streak = 0
     where user_id = case when v_match_winner = v_game.player1 then v_game.player2 else v_game.player1 end;
    perform set_config('tmsi.allow_stats_write','off', true);
  else
    -- 매치 진행 중: 다음 라운드 game 자동 생성 (참가자 active 유지, game_id 만 갱신)
    insert into public.games (match_id, player1, player2, status, started_at, deadline,
                              round_no, p1_round_wins, p2_round_wins, match_over)
    values (v_game.match_id, v_game.player1, v_game.player2, 'active', now(), now() + interval '15 seconds',
            v_game.round_no + 1, v_p1w, v_p2w, false)
    returning id into v_next_game;

    -- 활성 참가자 레코드를 새 라운드 game 으로 이동 (부분 UNIQUE 유지: 이전 라운드는 종료됐으나
    -- game_participants 는 game_id 단위라 이전 것을 비활성화하고 새 것을 활성으로)
    update public.game_participants set active = false where game_id = p_game_id;
    insert into public.game_participants (game_id, user_id, active)
    values (v_next_game, v_game.player1, true), (v_next_game, v_game.player2, true);
  end if;

  -- Realtime: 라운드 결과 + 매치 상태 알림
  perform realtime.send(
    jsonb_build_object(
      'type','resolved',
      'result', v_result,
      'match_over', v_match_over,
      'p1_wins', v_p1w,
      'p2_wins', v_p2w,
      'round_no', v_game.round_no,
      'next_game_id', v_next_game,
      'match_winner', v_match_winner
    ),
    'resolved', 'game:' || p_game_id::text, true);

  return v_result;
end $$;

-- 권한 재부여(함수 재정의로 소유자 바뀌지 않지만 안전상 유지)
revoke execute on function public.find_match()       from public;
revoke execute on function public.resolve_game(uuid) from public;
