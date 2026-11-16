-- =============================================================
-- 패치: 닉네임 사용 가능 여부 확인 RPC (회원가입 전 선체크)
--
-- 원인: signUp 은 이메일만 검사하고 계정을 먼저 만든 뒤
--       set_nickname 에서야 닉네임 중복이 걸림 -> "일단 가입된 뒤
--       닉네임 수정" 상태 발생.
-- 해결: 가입 전에 닉네임 가용 여부를 bool 로만 확인(다른 정보 노출 X).
--       anon 도 호출 가능해야 가입 화면에서 선체크 가능.
--       (최종 방어선은 여전히 profiles UNIQUE + set_nickname.)
--
-- 적용: SQL Editor 에 붙여넣고 Run.
-- =============================================================

create or replace function public.nickname_available(p_nickname text)
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select case
    when char_length(btrim(coalesce(p_nickname,''))) between 2 and 20
    then not exists (
      select 1 from public.profiles
      where lower(nickname) = lower(btrim(p_nickname))
    )
    else false   -- 형식 불량이면 사용 불가로 처리
  end;
$$;

revoke execute on function public.nickname_available(text) from public;
grant execute on function public.nickname_available(text) to anon, authenticated;
