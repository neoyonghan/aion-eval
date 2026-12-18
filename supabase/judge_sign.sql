-- 심사위원 본인 서명 등록 (위원 로그인 토큰으로만 호출)
-- 저장 위치: assets 테이블 key = 'sign_' || 위원ID (관리자 화면의 '심사위원 서명'과 같은 자리)
-- 위원은 자기 서명의 '등록 여부'만 알 수 있고, 이미지는 관리자만 읽을 수 있음
create or replace function public.judge_sign_status(p_token uuid) returns json
language plpgsql stable security definer set search_path = public as $$
declare j judges := session_judge(p_token);
begin
  return json_build_object('has', exists(select 1 from assets where key = 'sign_' || j.id),
                           'at',  (select updated_at from assets where key = 'sign_' || j.id));
end $$;

create or replace function public.judge_set_sign(p_token uuid, p_data text) returns json
language plpgsql security definer set search_path = public as $$
declare j judges := session_judge(p_token);
begin
  if p_data is null or p_data !~ '^data:image/(png|jpeg);base64,[A-Za-z0-9+/=]+$' then
    raise exception '서명 이미지 형식이 올바르지 않습니다.'; end if;
  if char_length(p_data) > 300000 then raise exception '서명 이미지가 너무 큽니다.'; end if;
  insert into assets(key, data, updated_at) values ('sign_' || j.id, p_data, now())
    on conflict (key) do update set data = excluded.data, updated_at = excluded.updated_at;
  return json_build_object('ok', true, 'at', now());
end $$;

revoke all on function public.judge_sign_status(uuid), public.judge_set_sign(uuid, text) from public;
grant execute on function public.judge_sign_status(uuid), public.judge_set_sign(uuid, text) to anon, authenticated;
