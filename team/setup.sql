-- Dedicated Supabase project, one team per project. Run as the database owner.
begin;
create schema if not exists quota_private;
revoke all on schema quota_private from public, anon, authenticated;
create table if not exists quota_private.members (
  slot smallint primary key check (slot between 1 and 3),
  uid uuid unique not null references auth.users(id),
  nickname text not null unique,
  enabled boolean not null default true
);
create table if not exists quota_private.weeks (
  deadline bigint primary key, baseline numeric not null, used numeric not null
);
create table if not exists quota_private.samples (
  deadline bigint references quota_private.weeks, uid uuid not null,
  client uuid not null, day date not null, tokens bigint not null,
  seen timestamptz not null default now(), primary key(deadline,uid,client,day)
);
create or replace view quota_private.dashboard as
with totals as (
  select w.deadline, w.used,w.baseline,m.uid,m.nickname,m.slot,m.enabled,
         coalesce(sum(s.tokens),0) tokens, max(s.seen) last_sync
  from quota_private.weeks w cross join quota_private.members m
  left join quota_private.samples s on s.deadline=w.deadline and s.uid=m.uid
  group by w.deadline,m.uid,m.nickname,m.slot,m.enabled
), shares as (
  select *,sum(tokens) over(partition by deadline) all_tokens from totals
)
select *, case when all_tokens>0 then (used-baseline)*tokens/all_tokens else 0 end charged
from shares;

create or replace function public.quota_sync(p_deadline bigint,p_used numeric,
 p_client uuid,p_day date,p_tokens bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  me uuid := auth.uid();
  today date := (now() at time zone 'utc')::date;
  epoch bigint := floor(extract(epoch from now()));
  result jsonb;
begin
  if not exists(select from quota_private.members where uid=me and enabled) then
    raise exception 'Not a team member' using errcode='42501';
  end if;
  if p_deadline is null or p_deadline<=epoch or p_deadline>epoch+604860
     or p_used is null or p_used not between 0 and 100
     or p_tokens is null or p_tokens not between 0 and 1000000000000
     or p_day is null or p_day not between today-7 and today+1 or p_client is null then
    raise exception 'Invalid sample';
  end if;
  perform pg_advisory_xact_lock(478152);
  if exists(select from quota_private.weeks where deadline>epoch and deadline<>p_deadline) then
    raise exception 'Weekly reset mismatch';
  end if;
  insert into quota_private.weeks as w values(p_deadline,p_used,p_used)
    on conflict(deadline) do update set used=greatest(w.used,excluded.used);
  insert into quota_private.samples as s values(p_deadline,me,p_client,p_day,p_tokens,now())
    on conflict(deadline,uid,client,day) do update
      set tokens=greatest(s.tokens,excluded.tokens),seen=now();
  select jsonb_build_object('name',nickname,'tokens',tokens,'charged',charged,
    'remaining',greatest(0,100-baseline-3*charged),'unassigned',
    baseline+case when all_tokens=0 then used-baseline else 0 end)
  into result from quota_private.dashboard where uid=me and deadline=p_deadline;
  return result || jsonb_build_object('members', (
    select jsonb_agg(jsonb_build_object(
      'label',(select u.email from auth.users u where u.id=d.uid), 'mine',uid=me, 'tokens',tokens,
      'remaining',greatest(0,100-baseline-3*charged),
      'synced',floor(extract(epoch from last_sync))) order by slot)
    from quota_private.dashboard d where deadline=p_deadline and enabled
  ));
end $$;
revoke all on function public.quota_sync(bigint,numeric,uuid,date,bigint) from public,anon;
grant execute on function public.quota_sync(bigint,numeric,uuid,date,bigint) to authenticated;
commit;
