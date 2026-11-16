-- =============================================================
-- 전체 초기화: 모든 계정 + 모든 게임/방명록 기록 삭제
--
-- 목적: 테스트하며 쌓인 유령/중복 계정과 데이터를 완전히 비워
--       깨끗한 상태에서 수정된 회원가입 플로우를 검증한다.
--
-- 범위:
--   - auth.users 삭제 -> FK on delete cascade 로 profiles,
--     matchmaking_queue, games, game_participants, game_moves 자동 정리
--   - guestbook(익명, auth 무관)은 별도로 비움
--
-- 주의: 되돌릴 수 없음. 실제 유저가 없는 개발/수업 단계 전용.
-- 적용: SQL Editor 에 붙여넣고 Run.
-- =============================================================

-- 1) 게임 진행 데이터 (FK cascade 로도 지워지지만 명시적으로 먼저 정리)
delete from public.game_moves;
delete from public.game_participants;
delete from public.matchmaking_queue;
delete from public.games;

-- 2) 방명록 (익명, auth 와 무관하므로 직접 삭제)
delete from public.guestbook;

-- 3) 모든 인증 계정 삭제 -> profiles 는 on delete cascade 로 함께 삭제
delete from auth.users;

-- 확인용:
--   select count(*) as users    from auth.users;
--   select count(*) as profiles from public.profiles;
--   select count(*) as games    from public.games;
--   select count(*) as guestbook from public.guestbook;
--   (모두 0 이어야 함)
