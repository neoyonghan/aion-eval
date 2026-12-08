-- =====================================================================
-- AI:ON 2026 경진대회 평가시스템 · Supabase 스키마 (프로젝트 AION_2026 전용)
--  - 위원(익명): 표에 직접 접근 불가. RPC(성명+전화번호 → 12시간 세션)로
--    참가팀 목록과 "자기 점수"만 읽고 씀
--  - 관리자: Supabase Auth 계정 중 admins 표에 있는 사람. 전체 읽기·쓰기
--  - 단계 마감·점수 범위·동시 저장 검사는 모두 서버에서
-- =====================================================================
create extension if not exists pgcrypto with schema extensions;

create table if not exists settings (
  id         boolean primary key default true check (id),
  config     jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
insert into settings(id, config) values (true, jsonb_build_object(
  'title','AI:ON 2026 경진대회','year',2026,'awardDate','2026-12-18','issuer','명지전문대학총장',
  'quota', jsonb_build_object('대상',1,'금상',4,'은상',8,'동상',12,'장려상',15),
  'prize', jsonb_build_object('대상',1100000,'금상',700000,'은상',500000,'동상',300000,'장려상',100000),
  'lock1',false,'open2',false,'lock2',false,'excludeAbsent',false))
on conflict (id) do nothing;

create table if not exists judges (
  id         text primary key check (id ~ '^j[0-9]{1,2}$'),
  name       text not null check (char_length(name) between 1 and 40),
  org        text not null default '' check (char_length(org) <= 80),
  type       text not null default '외부' check (type in ('외부','내부')),
  phone_hash text,
  active     boolean not null default true,
  sort       smallint not null default 0
);

create table if not exists teams (
  no   text primary key check (no ~ '^[0-9]{2,3}$'),
  data jsonb not null default '{}'::jsonb
);

create table if not exists scores (
  judge_id   text not null references judges(id) on delete cascade,
  no         text not null references teams(no) on delete cascade,
  s1         smallint[] check (s1 is null or (array_length(s1,1) = 5
               and s1[1] between 0 and 20 and s1[2] between 0 and 20 and s1[3] between 0 and 25
               and s1[4] between 0 and 10 and s1[5] between 0 and 10)),
  s2         smallint check (s2 between 0 and 15),
  absent2    boolean not null default false,
  memo       text not null default '' check (char_length(memo) <= 500),
  s1_at      timestamptz,
  s2_at      timestamptz,
  rev        integer not null default 1,
  updated_at timestamptz not null default now(),
  updated_by text,
  via        text not null default 'judge' check (via in ('judge','admin')),
  primary key (judge_id, no)
);

create table if not exists score_history (
  id         bigint generated always as identity primary key,
  judge_id   text not null,
  no         text not null,
  s1         smallint[], s2 smallint, absent2 boolean, memo text, rev integer,
  updated_at timestamptz, via text,
  changed_at timestamptz not null default now(),
  changed_by text,
  action     text not null
);
create index if not exists score_history_no on score_history (no, changed_at);

create table if not exists judge_sessions (
  token      uuid primary key default gen_random_uuid(),
  judge_id   text not null references judges(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '12 hours'
);

create table if not exists login_attempts (
  id      bigint generated always as identity primary key,
  name_key text not null,
  device  text not null default '',
  ok      boolean not null,
  at      timestamptz not null default now()
);
create index if not exists login_attempts_recent on login_attempts (name_key, at);

create table if not exists admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  note    text
);

-- 상장 직인 등 비공개 자료 (관리자만)
create table if not exists assets (
  key        text primary key,
  data       text not null check (char_length(data) <= 600000),
  updated_at timestamptz not null default now()
);

-- ---------- 이력 트리거 ----------
create or replace function trg_scores_history() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into score_history(judge_id, no, s1, s2, absent2, memo, rev, updated_at, via, changed_by, action)
  values (old.judge_id, old.no, old.s1, old.s2, old.absent2, old.memo, old.rev, old.updated_at, old.via,
          case when tg_op = 'UPDATE' then new.updated_by else coalesce(auth.uid()::text, old.updated_by) end, lower(tg_op));
  return coalesce(new, old);
end $$;
drop trigger if exists scores_history on scores;
create trigger scores_history after update or delete on scores
  for each row execute function trg_scores_history();

-- ---------- 권한(RLS): 관리자만 표에 직접 접근 ----------
create or replace function is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins where user_id = auth.uid());
$$;

do $$ declare t text; begin
  foreach t in array array['settings','judges','teams','scores','score_history','judge_sessions','login_attempts','admins','assets'] loop
    execute format('alter table %I enable row level security', t);
    execute format('drop policy if exists admin_all on %I', t);
    execute format('create policy admin_all on %I for all to authenticated using ((select is_admin())) with check ((select is_admin()))', t);
    execute format('revoke all on %I from anon', t);
  end loop;
end $$;

-- ---------- 공개: 로그인 화면용 행사 정보 ----------
create or replace function event_info() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('title', config->>'title', 'year', (config->>'year')::int, 'awardDate', config->>'awardDate')
    from settings limit 1;
$$;

-- ---------- 위원 로그인 (기기별 10분 5회, 이름별 10분 30회 실패 시 잠금) ----------
create or replace function judge_login(p_name text, p_phone text, p_device text default '')
returns json language plpgsql security definer set search_path = public, extensions as $$
declare k  text := regexp_replace(coalesce(p_name,''), '\s', '', 'g');
        d  text := regexp_replace(coalesce(p_phone,''), '\D', '', 'g');
        dv text := left(regexp_replace(coalesce(p_device,''), '[^A-Za-z0-9-]', '', 'g'), 64);
        j judges; tok uuid;
begin
  if k = '' or length(d) not between 10 and 11 then
    return json_build_object('ok', false, 'error', '성명과 전화번호(숫자 10~11자리)를 입력하세요.');
  end if;
  if (select count(*) from login_attempts where name_key = k and device = dv and not ok and at > now() - interval '10 minutes') >= 5 then
    return json_build_object('ok', false, 'error', '이 기기에서 입력이 여러 번 틀려 10분 동안 잠겼습니다. 운영본부에 해제를 요청하거나 10분 뒤 다시 시도하세요.');
  end if;
  if (select count(*) from login_attempts where name_key = k and not ok and at > now() - interval '10 minutes') >= 30 then
    return json_build_object('ok', false, 'error', '이 위원의 로그인이 잠겼습니다. 운영본부에 해제를 요청하세요.');
  end if;
  select * into j from judges
   where active and regexp_replace(name, '\s', '', 'g') = k
     and phone_hash is not null and phone_hash = crypt(d, phone_hash)
   limit 1;
  insert into login_attempts(name_key, ok, device) values (k, j.id is not null, dv);
  if j.id is null then
    return json_build_object('ok', false, 'error', '성명 또는 전화번호가 맞지 않습니다.');
  end if;
  delete from judge_sessions where expires_at < now();
  insert into judge_sessions(judge_id) values (j.id) returning token into tok;
  return json_build_object('ok', true, 'token', tok, 'judge_id', j.id, 'name', j.name);
end $$;

create or replace function session_judge(p_token uuid) returns judges
language plpgsql stable security definer set search_path = public as $$
declare j judges;
begin
  select jd.* into j from judge_sessions s join judges jd on jd.id = s.judge_id
   where s.token = p_token and s.expires_at > now() and jd.active;
  if j.id is null then raise exception '로그인이 만료되었습니다. 다시 로그인하세요.'; end if;
  return j;
end $$;

create or replace function judge_logout(p_token uuid) returns void
language sql security definer set search_path = public as $$
  delete from judge_sessions where token = p_token;
$$;

-- 위원 화면: 참가팀 전체 + 내 점수만
create or replace function judge_sheet(p_token uuid)
returns json language plpgsql stable security definer set search_path = public as $$
declare j judges := session_judge(p_token); c jsonb := (select config from settings limit 1);
begin
  return json_build_object(
    'judge',  json_build_object('id', j.id, 'name', j.name, 'org', j.org, 'type', j.type),
    'config', jsonb_build_object('title', c->'title', 'year', c->'year', 'awardDate', c->'awardDate',
                                 'lock1', coalesce(c->'lock1','false'), 'open2', coalesce(c->'open2','false'), 'lock2', coalesce(c->'lock2','false')),
    'teams',  coalesce((select json_agg(json_build_object('no', t.no, 'data', t.data) order by t.no) from teams t), '[]'::json),
    'scores', coalesce((select json_agg(json_build_object('no', s.no, 's1', s.s1, 's2', s.s2, 'absent2', s.absent2, 'memo', s.memo,
                          's1_at', s.s1_at, 's2_at', s.s2_at, 'rev', s.rev, 'updated_at', s.updated_at, 'via', s.via))
                        from scores s where s.judge_id = j.id), '[]'::json));
end $$;

-- 점수 저장 공통부: 단계 마감·범위·동시 저장(rev) 검사 (직접 호출 불가)
create or replace function _save_score(p_judge text, p_no text, p_s1 smallint[], p_s2 smallint, p_absent2 boolean,
                                       p_memo text, p_base_rev integer, p_by text, p_via text)
returns json language plpgsql security definer set search_path = public as $$
declare c jsonb := (select config from settings limit 1); cur scores;
        l1 boolean := coalesce((c->>'lock1')::boolean, false);
        o2 boolean := coalesce((c->>'open2')::boolean, false);
        l2 boolean := coalesce((c->>'lock2')::boolean, false);
        can1 boolean; can2 boolean; n1 smallint[]; n2 smallint; na boolean; mx int[] := array[20,20,25,10,10]; i int;
begin
  can1 := not l1 and not l2; can2 := o2 and not l2;
  if not can1 and not can2 then raise exception '심사가 마감되어 제출할 수 없습니다.'; end if;
  if not exists (select 1 from teams where no = p_no) then raise exception '없는 팀입니다: %', p_no; end if;
  select * into cur from scores where judge_id = p_judge and no = p_no for update;
  if coalesce(cur.rev, 0) <> coalesce(p_base_rev, 0) then
    raise exception 'conflict: 다른 기기에서 먼저 저장되었습니다 (현재 rev %).', coalesce(cur.rev, 0);
  end if;
  if can1 and p_s1 is not null then
    if array_length(p_s1, 1) is distinct from 5 then raise exception '1단계 다섯 항목을 모두 입력하세요.'; end if;
    for i in 1..5 loop
      if p_s1[i] is null or p_s1[i] < 0 or p_s1[i] > mx[i] then raise exception '1단계 % 항목은 0~%점입니다.', i, mx[i]; end if;
    end loop;
  end if;
  n1 := case when can1 then coalesce(p_s1, cur.s1) else cur.s1 end;
  if can2 then
    na := coalesce(p_absent2, false);
    n2 := case when na then null else p_s2 end;
    if n2 is not null and (n2 < 0 or n2 > 15) then raise exception '⑥ 발표·시연 역량은 0~15점입니다.'; end if;
  else na := coalesce(cur.absent2, false); n2 := cur.s2; end if;
  insert into scores(judge_id, no, s1, s2, absent2, memo, s1_at, s2_at, rev, updated_at, updated_by, via)
  values (p_judge, p_no, n1, n2, na, left(coalesce(p_memo,''), 500),
          case when n1 is not null then now() end, case when n2 is not null or na then now() end, 1, now(), p_by, p_via)
  on conflict (judge_id, no) do update
     set s1 = excluded.s1, s2 = excluded.s2, absent2 = excluded.absent2, memo = excluded.memo,
         s1_at = case when scores.s1 is distinct from excluded.s1 then excluded.s1_at else scores.s1_at end,
         s2_at = case when scores.s2 is distinct from excluded.s2 or scores.absent2 is distinct from excluded.absent2 then excluded.s2_at else scores.s2_at end,
         rev = scores.rev + 1, updated_at = now(), updated_by = excluded.updated_by, via = excluded.via
  returning * into cur;
  return json_build_object('no', cur.no, 'rev', cur.rev, 'updated_at', cur.updated_at);
end $$;

create or replace function submit_score(p_token uuid, p_no text, p_s1 smallint[], p_s2 smallint, p_absent2 boolean, p_memo text, p_base_rev integer)
returns json language plpgsql security definer set search_path = public as $$
declare j judges := session_judge(p_token);
begin
  return _save_score(j.id, p_no, p_s1, p_s2, p_absent2, p_memo, p_base_rev, 'judge:' || j.id, 'judge');
end $$;

-- ---------- 관리자 RPC ----------
create or replace function admin_submit_score(p_judge text, p_no text, p_s1 smallint[], p_s2 smallint, p_absent2 boolean, p_memo text, p_base_rev integer)
returns json language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception '관리자만 할 수 있습니다.'; end if;
  if not exists (select 1 from judges where id = p_judge) then raise exception '없는 위원입니다: %', p_judge; end if;
  return _save_score(p_judge, p_no, p_s1, p_s2, p_absent2, p_memo, p_base_rev, 'admin:' || auth.uid(), 'admin');
end $$;

create or replace function admin_set_phone(p_judge text, p_phone text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare d text := regexp_replace(coalesce(p_phone,''), '\D', '', 'g');
begin
  if not is_admin() then raise exception '관리자만 할 수 있습니다.'; end if;
  if length(d) not between 10 and 11 then raise exception '전화번호는 숫자 10~11자리로 입력하세요.'; end if;
  update judges set phone_hash = crypt(d, gen_salt('bf', 10)) where id = p_judge;
  if not found then raise exception '없는 위원입니다: %', p_judge; end if;
  delete from judge_sessions where judge_id = p_judge;   -- 번호를 바꾸면 기존 로그인 끊기
end $$;

create or replace function admin_login_locks() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception '관리자만 할 수 있습니다.'; end if;
  return coalesce((select json_agg(x order by x.judge_id) from (
      select j.id as judge_id, j.name, count(a.id)::int as fails, count(a.id) >= 30 as locked
        from judges j left join login_attempts a on a.name_key = regexp_replace(j.name, '\s', '', 'g')
                                               and not a.ok and a.at > now() - interval '10 minutes'
       where j.active group by j.id, j.name) x), '[]'::json);
end $$;

create or replace function admin_unlock_judge(p_judge text) returns integer
language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  if not is_admin() then raise exception '관리자만 할 수 있습니다.'; end if;
  delete from login_attempts where not ok and name_key = (select regexp_replace(name, '\s', '', 'g') from judges where id = p_judge);
  get diagnostics n = row_count; return n;
end $$;

-- ---------- 함수 실행 권한: 필요한 것만 공개 ----------
revoke all on function event_info(), judge_login(text,text,text), session_judge(uuid), judge_logout(uuid), judge_sheet(uuid),
  _save_score(text,text,smallint[],smallint,boolean,text,integer,text,text),
  submit_score(uuid,text,smallint[],smallint,boolean,text,integer),
  admin_submit_score(text,text,smallint[],smallint,boolean,text,integer), admin_set_phone(text,text),
  admin_login_locks(), admin_unlock_judge(text), is_admin() from public, anon, authenticated;
revoke all on function trg_scores_history() from public, anon, authenticated;
grant execute on function event_info(), judge_login(text,text,text), judge_logout(uuid), judge_sheet(uuid),
  submit_score(uuid,text,smallint[],smallint,boolean,text,integer) to anon, authenticated;
grant execute on function is_admin() to authenticated;
grant execute on function admin_submit_score(text,text,smallint[],smallint,boolean,text,integer), admin_set_phone(text,text),
  admin_login_locks(), admin_unlock_judge(text) to authenticated;

-- ---------- 관리자 지정 (migration: admin_bootstrap) ----------
create table if not exists admin_emails (email text primary key);
alter table admin_emails enable row level security;
drop policy if exists admin_all on admin_emails;
create policy admin_all on admin_emails for all to authenticated using ((select is_admin())) with check ((select is_admin()));
revoke all on admin_emails from anon;
-- insert into admin_emails(email) values ('관리자 이메일');
create or replace function trg_auth_admin() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.email_confirmed_at is not null and exists (select 1 from admin_emails where lower(email) = lower(new.email)) then
    insert into admins(user_id, note) values (new.id, new.email) on conflict do nothing;
  end if;
  return new;
end $$;
revoke all on function trg_auth_admin() from public, anon, authenticated;
drop trigger if exists auth_admin_bootstrap on auth.users;
create trigger auth_admin_bootstrap after insert or update of email_confirmed_at on auth.users
  for each row execute function trg_auth_admin();

-- ---------- 임시 비밀번호 변경 강제 (migration: admin_must_change_password) ----------
alter table admins add column if not exists must_change boolean not null default true;
create or replace function admin_password_changed() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception '관리자만 할 수 있습니다.'; end if;
  update admins set must_change = false where user_id = auth.uid();
end $$;
create or replace function admin_must_change() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select must_change from admins where user_id = auth.uid()), false);
$$;
revoke all on function admin_password_changed(), admin_must_change() from public, anon, authenticated;
grant execute on function admin_password_changed(), admin_must_change() to authenticated;
