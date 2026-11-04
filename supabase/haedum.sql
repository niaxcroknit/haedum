-- 해둠(com.nia.haedum) 가족 공유. Supabase 프로젝트 trip-agree 에 적용됨 (마이그레이션: haedum_family_sharing, haedum_history_limit_fix)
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

create or replace function public.haedum_set_nickname(p_code text, p_token text, p_nickname text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare m public.haedum_members := public.haedum_me(p_code, p_token);
begin
  if coalesce(btrim(p_nickname), '') = '' then raise exception 'bad_nickname'; end if;
  update public.haedum_members set nickname = left(btrim(p_nickname), 20) where id = m.id;
end $$;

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
