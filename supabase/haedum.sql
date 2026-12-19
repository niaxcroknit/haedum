-- 해둠(com.nia.haedum) 가족 공유. Supabase 프로젝트 trip-agree 에 적용됨 (마이그레이션: haedum_family_sharing, haedum_history_limit_fix, haedum_rename_updates_history, haedum_web_push, haedum_push_family, haedum_push_day_before, haedum_push_one_day_left, haedum_push_daily_and_mute, haedum_push_result_keep_today)
-- 테이블은 직접 접근 불가. 앱은 haedum_* 함수만 호출한다.

create table public.haedum_families (
  code        text primary key check (code ~ '^[A-Z2-9]{6}$'),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create table public.haedum_members (
  id          uuid primary key default gen_random_uuid(),
  family_code text not null references public.haedum_families(code) on delete cascade,
  token_hash  text not null unique,
  nickname    text not null check (char_length(nickname) between 1 and 20),
  joined_at   timestamptz not null default now(),
  last_seen   timestamptz not null default now()
);
create index haedum_members_family_idx on public.haedum_members(family_code);
create table public.haedum_chores (
  family_code text not null references public.haedum_families(code) on delete cascade,
  id          text not null check (char_length(id) between 1 and 40),
  name        text not null check (char_length(name) between 1 and 30),
  emoji       text check (char_length(emoji) <= 16),
  color       text check (char_length(color) <= 16),
  cycle       int  check (cycle is null or cycle between 1 and 365),
  last        date not null,
  last_by     text,
  history     jsonb not null default '[]'::jsonb,   -- [{ "d": "YYYY-MM-DD", "by": "엄마" }] 최근 30개
  updated_at  timestamptz not null default now(),
  updated_by  uuid,
  primary key (family_code, id)
);
alter table public.haedum_families enable row level security;
alter table public.haedum_members  enable row level security;
alter table public.haedum_chores   enable row level security;
revoke all on public.haedum_families, public.haedum_members, public.haedum_chores from anon, authenticated;

create or replace function public.haedum_hash(p_token text) returns text
language sql immutable set search_path = public, extensions as $$
  select encode(extensions.digest(p_token, 'sha256'), 'hex')
$$;

create or replace function public.haedum_me(p_code text, p_token text)
returns public.haedum_members
language plpgsql security definer set search_path = public, extensions as $$
declare m public.haedum_members;
begin
  if p_token is null or char_length(p_token) < 32 then raise exception 'bad_token'; end if;
  select * into m from public.haedum_members
   where family_code = upper(p_code) and token_hash = public.haedum_hash(p_token);
  if not found then raise exception 'not_member'; end if;
  update public.haedum_members set last_seen = now() where id = m.id;
  return m;
end $$;

create or replace function public.haedum_chore_json(c public.haedum_chores) returns jsonb
language sql stable set search_path = public as $$
  select jsonb_build_object('id', c.id, 'name', c.name, 'emoji', c.emoji, 'color', c.color,
    'cycle', c.cycle, 'last', to_char(c.last, 'YYYY-MM-DD'), 'lastBy', c.last_by,
    'history', c.history, 'updatedAt', c.updated_at)
$$;

create or replace function public.haedum_put(p_code text, p_member uuid, p_c jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare h jsonb;
begin
  select coalesce(jsonb_agg(x order by x->>'d' desc), '[]'::jsonb) into h from (
    select e as x from (
      select distinct on (e->>'d') e from (
        select case when jsonb_typeof(v) = 'string' then jsonb_build_object('d', v #>> '{}', 'by', null)
                    else jsonb_build_object('d', v->>'d', 'by', v->'by') end as e
          from jsonb_array_elements(coalesce(p_c->'history', '[]'::jsonb)) v
      ) s where e->>'d' ~ '^\d{4}-\d{2}-\d{2}$'
      order by e->>'d', (e->>'by') is null, e->>'by'
    ) u order by e->>'d' desc limit 30
  ) t;
  insert into public.haedum_chores as c (family_code, id, name, emoji, color, cycle, last, last_by, history, updated_at, updated_by)
  values (p_code, p_c->>'id', left(p_c->>'name', 30), left(p_c->>'emoji', 16), left(p_c->>'color', 16),
          nullif((p_c->>'cycle')::int, 0), (p_c->>'last')::date, left(p_c->>'lastBy', 20), h, now(), p_member)
  on conflict (family_code, id) do update set
    name = excluded.name, emoji = excluded.emoji, color = excluded.color, cycle = excluded.cycle,
    last = excluded.last, last_by = excluded.last_by, history = excluded.history,
    updated_at = now(), updated_by = p_member;
end $$;

create or replace function public.haedum_create_family(p_token text, p_nickname text, p_chores jsonb default '[]'::jsonb)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_code text; v_member uuid; c jsonb; tries int := 0;
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
begin
  if p_token is null or char_length(p_token) < 32 then raise exception 'bad_token'; end if;
  if coalesce(btrim(p_nickname), '') = '' then raise exception 'bad_nickname'; end if;
  loop
    v_code := '';
    for i in 1..6 loop
      v_code := v_code || substr(alphabet, 1 + (get_byte(extensions.gen_random_bytes(1), 0) % 32), 1);
    end loop;
    exit when not exists (select 1 from public.haedum_families where code = v_code);
    tries := tries + 1; if tries > 20 then raise exception 'no_code'; end if;
  end loop;
  delete from public.haedum_members where token_hash = public.haedum_hash(p_token);   -- 한 기기는 한 가족에만
  insert into public.haedum_families(code) values (v_code);
  insert into public.haedum_members(family_code, token_hash, nickname)
    values (v_code, public.haedum_hash(p_token), left(btrim(p_nickname), 20)) returning id into v_member;
  for c in select * from jsonb_array_elements(coalesce(p_chores, '[]'::jsonb)) loop
    perform public.haedum_put(v_code, v_member, c);
  end loop;
  return jsonb_build_object('code', v_code, 'memberId', v_member);
end $$;

create or replace function public.haedum_join_family(p_code text, p_token text, p_nickname text)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare v_code text := upper(btrim(p_code)); v_member uuid;
begin
  if p_token is null or char_length(p_token) < 32 then raise exception 'bad_token'; end if;
  if coalesce(btrim(p_nickname), '') = '' then raise exception 'bad_nickname'; end if;
  if not exists (select 1 from public.haedum_families where code = v_code) then raise exception 'no_family'; end if;
  if (select count(*) from public.haedum_members where family_code = v_code) >= 12 then raise exception 'family_full'; end if;
  select id into v_member from public.haedum_members where family_code = v_code and token_hash = public.haedum_hash(p_token);
  if found then
    update public.haedum_members set nickname = left(btrim(p_nickname), 20), last_seen = now() where id = v_member;
  else
    delete from public.haedum_members where token_hash = public.haedum_hash(p_token);
    insert into public.haedum_members(family_code, token_hash, nickname)
      values (v_code, public.haedum_hash(p_token), left(btrim(p_nickname), 20)) returning id into v_member;
  end if;
  return jsonb_build_object('code', v_code, 'memberId', v_member);
end $$;

create or replace function public.haedum_get(p_code text, p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare m public.haedum_members := public.haedum_me(p_code, p_token);
begin
  return jsonb_build_object(
    'code', m.family_code,
    'me', jsonb_build_object('id', m.id, 'nickname', m.nickname),
    'members', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'nickname', nickname) order by joined_at), '[]'::jsonb)
                  from public.haedum_members where family_code = m.family_code),
    'chores', (select coalesce(jsonb_agg(public.haedum_chore_json(c) order by c.id), '[]'::jsonb)
                 from public.haedum_chores c where c.family_code = m.family_code));
end $$;

create or replace function public.haedum_upsert_chore(p_code text, p_token text, p_chore jsonb) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare m public.haedum_members := public.haedum_me(p_code, p_token);
begin
  if (select count(*) from public.haedum_chores where family_code = m.family_code) >= 200
     and not exists (select 1 from public.haedum_chores where family_code = m.family_code and id = p_chore->>'id')
  then raise exception 'too_many'; end if;
  perform public.haedum_put(m.family_code, m.id, p_chore);
  update public.haedum_families set updated_at = now() where code = m.family_code;
end $$;

create or replace function public.haedum_mark_done(p_code text, p_token text, p_id text, p_date date) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare m public.haedum_members := public.haedum_me(p_code, p_token);
  d text := to_char(p_date, 'YYYY-MM-DD');
begin
  update public.haedum_chores c set
    history = (select coalesce(jsonb_agg(x order by x->>'d' desc), '[]'::jsonb) from (
                 select x from (
                   select x from jsonb_array_elements(c.history) x where x->>'d' <> d
                   union all select jsonb_build_object('d', d, 'by', m.nickname)
                 ) a order by x->>'d' desc limit 30) s),
    last_by = case when p_date >= c.last then m.nickname else c.last_by end,
    last = greatest(c.last, p_date),
    updated_at = now(), updated_by = m.id
  where c.family_code = m.family_code and c.id = p_id;
  update public.haedum_families set updated_at = now() where code = m.family_code;
end $$;

create or replace function public.haedum_delete_chore(p_code text, p_token text, p_id text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare m public.haedum_members := public.haedum_me(p_code, p_token);
begin
  delete from public.haedum_chores where family_code = m.family_code and id = p_id;
  update public.haedum_families set updated_at = now() where code = m.family_code;
end $$;

CREATE OR REPLACE FUNCTION public.haedum_set_nickname(p_code text, p_token text, p_nickname text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare m public.haedum_members := public.haedum_me(p_code, p_token);
  v_old text := m.nickname; v_new text := left(btrim(coalesce(p_nickname, '')), 20);
begin
  if v_new = '' then raise exception 'bad_nickname'; end if;
  update public.haedum_members set nickname = v_new where id = m.id;
  if v_old <> v_new and not exists (
       select 1 from public.haedum_members where family_code = m.family_code and id <> m.id and nickname = v_old) then
    update public.haedum_chores c set
      last_by = case when c.last_by = v_old then v_new else c.last_by end,
      history = (select coalesce(jsonb_agg(case when x->>'by' = v_old then jsonb_set(x, '{by}', to_jsonb(v_new)) else x end
                                            order by x->>'d' desc), '[]'::jsonb)
                   from jsonb_array_elements(c.history) x)
    where c.family_code = m.family_code
      and (c.last_by = v_old or c.history @> jsonb_build_array(jsonb_build_object('by', v_old)));
    update public.haedum_families set updated_at = now() where code = m.family_code;
  end if;
end $function$;

create or replace function public.haedum_leave(p_code text, p_token text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare m public.haedum_members := public.haedum_me(p_code, p_token);
begin
  delete from public.haedum_members where id = m.id;
  if not exists (select 1 from public.haedum_members where family_code = m.family_code) then
    delete from public.haedum_families where code = m.family_code;
  end if;
end $$;

revoke all on function public.haedum_hash(text), public.haedum_me(text, text),
  public.haedum_chore_json(public.haedum_chores), public.haedum_put(text, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.haedum_create_family(text, text, jsonb), public.haedum_join_family(text, text, text),
  public.haedum_get(text, text), public.haedum_upsert_chore(text, text, jsonb), public.haedum_mark_done(text, text, text, date),
  public.haedum_delete_chore(text, text, text), public.haedum_set_nickname(text, text, text), public.haedum_leave(text, text) from public;
grant execute on function public.haedum_create_family(text, text, jsonb), public.haedum_join_family(text, text, text),
  public.haedum_get(text, text), public.haedum_upsert_chore(text, text, jsonb), public.haedum_mark_done(text, text, text, date),
  public.haedum_delete_chore(text, text, text), public.haedum_set_nickname(text, text, text), public.haedum_leave(text, text) to anon, authenticated;


-- ============ 웹 알림 (웹앱에서 알림 켠 기기만) ============
-- 매시간 pg_cron 이 Edge Function haedum-push 를 부르고, 함수가 haedum_push_due() 로 보낼 대상을 받아 Web Push 를 보낸다.
-- 비밀값(Vault): haedum_vapid_jwk (VAPID 개인키 JWK), haedum_cron_secret (cron → 함수 호출용). 여기에는 적지 않음.
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

create table public.haedum_push_subs (
  token_hash   text primary key,
  endpoint     text not null unique,
  p256dh       text not null,
  auth         text not null,
  tz           text not null default 'Asia/Seoul',
  chores       jsonb not null default '[]'::jsonb,   -- [{id,name,emoji,last,cycle}] 혼자 쓰는 기기용
  family_code  text,                                  -- 가족 공유 중이면 서버의 가족 목록을 봄
  muted        jsonb not null default '[]'::jsonb,   -- 알림 끈 집안일 id (이 기기만)
  sent         jsonb not null default '{}'::jsonb,   -- {chore id: 알림 보낸 현지 날짜} 하루 한 번
  fail_count   int not null default 0,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  last_sent_at timestamptz
);
alter table public.haedum_push_subs enable row level security;
revoke all on public.haedum_push_subs from anon, authenticated;

CREATE OR REPLACE FUNCTION public.haedum_push_save(p_token text, p_endpoint text, p_p256dh text, p_auth text, p_tz text, p_chores jsonb, p_code text DEFAULT NULL::text, p_muted jsonb DEFAULT '[]'::jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare v_tz text := coalesce(nullif(btrim(p_tz), ''), 'Asia/Seoul'); v_chores jsonb; v_code text; v_muted jsonb;
begin
  if p_token is null or char_length(p_token) < 32 then raise exception 'bad_token'; end if;
  if p_endpoint is null or char_length(p_endpoint) > 1000 or p_endpoint !~
     '^https://([a-z0-9-]+\.)*(push\.apple\.com|fcm\.googleapis\.com|push\.services\.mozilla\.com|notify\.windows\.com)/'
  then raise exception 'bad_endpoint'; end if;
  if char_length(coalesce(p_p256dh, '')) not between 80 and 100 or char_length(coalesce(p_auth, '')) not between 16 and 30 then raise exception 'bad_keys'; end if;
  if not exists (select 1 from pg_timezone_names where name = v_tz) then v_tz := 'Asia/Seoul'; end if;
  select m.family_code into v_code from public.haedum_members m
   where m.family_code = upper(btrim(p_code)) and m.token_hash = public.haedum_hash(p_token);
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', left(e->>'id', 40), 'name', left(e->>'name', 30), 'emoji', left(coalesce(e->>'emoji', ''), 16),
           'last', e->>'last', 'cycle', (e->>'cycle')::int)), '[]'::jsonb)
    into v_chores
    from (select e from jsonb_array_elements(coalesce(p_chores, '[]'::jsonb)) e
           where (e->>'last') ~ '^\d{4}-\d{2}-\d{2}$' and coalesce((e->>'cycle')::int, 0) between 1 and 365
           limit 200) s;
  select coalesce(jsonb_agg(left(x, 40)), '[]'::jsonb) into v_muted
    from (select x from jsonb_array_elements_text(case when jsonb_typeof(p_muted) = 'array' then p_muted else '[]'::jsonb end) x limit 200) m;
  delete from public.haedum_push_subs where endpoint = p_endpoint and token_hash <> public.haedum_hash(p_token);
  insert into public.haedum_push_subs as s (token_hash, endpoint, p256dh, auth, tz, chores, family_code, muted, updated_at)
  values (public.haedum_hash(p_token), p_endpoint, p_p256dh, p_auth, v_tz, v_chores, v_code, v_muted, now())
  on conflict (token_hash) do update set endpoint = excluded.endpoint, p256dh = excluded.p256dh, auth = excluded.auth,
    tz = excluded.tz, chores = excluded.chores, family_code = excluded.family_code, muted = excluded.muted, updated_at = now(), fail_count = 0;
end $function$
;

CREATE OR REPLACE FUNCTION public.haedum_push_remove(p_token text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
begin
  if p_token is null or char_length(p_token) < 32 then raise exception 'bad_token'; end if;
  delete from public.haedum_push_subs where token_hash = public.haedum_hash(p_token);
end $function$
;

CREATE OR REPLACE FUNCTION public.haedum_push_due()
 RETURNS TABLE(token_hash text, endpoint text, p256dh text, auth text, due jsonb)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with src as (
    select s.token_hash, c.id, c.name, coalesce(c.emoji, '') emoji, c.last, c.cycle
      from public.haedum_push_subs s
      join public.haedum_members m on m.family_code = s.family_code and m.token_hash = s.token_hash
      join public.haedum_chores c on c.family_code = s.family_code
     where c.cycle between 1 and 365
    union all
    select s.token_hash, e->>'id', e->>'name', coalesce(e->>'emoji', ''), (e->>'last')::date, (e->>'cycle')::int
      from public.haedum_push_subs s, jsonb_array_elements(s.chores) e
     where not exists (select 1 from public.haedum_members m where m.family_code = s.family_code and m.token_hash = s.token_hash)
  )
  select s.token_hash, s.endpoint, s.p256dh, s.auth,
         jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'emoji', x.emoji, 'last', to_char(x.last, 'YYYY-MM-DD'), 'cycle', x.cycle,
                   'left', (x.last + x.cycle) - (now() at time zone s.tz)::date)            -- 1 내일까지, 0 오늘까지, -n n일 지남
                   order by (x.last + x.cycle), x.name)
    from public.haedum_push_subs s join src x on x.token_hash = s.token_hash
   where (now() at time zone s.tz)::time >= time '09:00'
     and (now() at time zone s.tz)::date >= x.last + greatest(x.cycle - 1, 1)                  -- '1일 남음' 날부터 할 때까지
     and not (s.muted ? x.id)
     and (s.sent->>x.id) is distinct from to_char((now() at time zone s.tz)::date, 'YYYY-MM-DD') -- 하루 한 번
   group by s.token_hash, s.endpoint, s.p256dh, s.auth
$function$
;

CREATE OR REPLACE FUNCTION public.haedum_push_result(p_token_hash text, p_status integer, p_due jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if p_status in (404, 410) then
    delete from public.haedum_push_subs where token_hash = p_token_hash;
  elsif p_status between 200 and 299 then
    -- 오늘 보낸 것만 남기고(옛 날짜는 정리) 이번에 보낸 것을 더함
    update public.haedum_push_subs s set
      sent = coalesce((select jsonb_object_agg(k, v) from jsonb_each_text(s.sent) t(k, v)
                        where v = to_char((now() at time zone s.tz)::date, 'YYYY-MM-DD')), '{}'::jsonb)
          || (select coalesce(jsonb_object_agg(d->>'id', to_char((now() at time zone s.tz)::date, 'YYYY-MM-DD')), '{}'::jsonb)
                from jsonb_array_elements(p_due) d),
      last_sent_at = now(), fail_count = 0
    where s.token_hash = p_token_hash;
  else
    update public.haedum_push_subs set fail_count = fail_count + 1 where token_hash = p_token_hash;
    delete from public.haedum_push_subs where token_hash = p_token_hash and fail_count >= 20;
  end if;
end $function$
;

CREATE OR REPLACE FUNCTION public.haedum_push_config()
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'vault'
AS $function$
  select jsonb_build_object(
    'jwk', (select decrypted_secret::jsonb from vault.decrypted_secrets where name = 'haedum_vapid_jwk'),
    'cron', (select decrypted_secret from vault.decrypted_secrets where name = 'haedum_cron_secret'))
$function$
;

revoke all on function public.haedum_push_save(text, text, text, text, text, jsonb, text, jsonb), public.haedum_push_remove(text) from public;
grant execute on function public.haedum_push_save(text, text, text, text, text, jsonb, text, jsonb), public.haedum_push_remove(text) to anon, authenticated;
revoke all on function public.haedum_push_due(), public.haedum_push_result(text, int, jsonb), public.haedum_push_config() from public, anon, authenticated;
grant execute on function public.haedum_push_due(), public.haedum_push_result(text, int, jsonb), public.haedum_push_config() to service_role;

-- 매시 5분 (함수가 사람마다 현지 9시 이후인지 판단)
select cron.schedule('haedum-push', '5 * * * *', $$
  select net.http_post(
    url := 'https://ofddzgicbvogshfzfmbo.supabase.co/functions/v1/haedum-push',
    headers := jsonb_build_object('Content-Type','application/json','x-cron-secret',(select decrypted_secret from vault.decrypted_secrets where name='haedum_cron_secret')),
    body := '{}'::jsonb, timeout_milliseconds := 60000)
$$);
