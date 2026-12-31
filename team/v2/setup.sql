-- Dedicated project. Replace the UUID before running in the SQL editor.
begin;
create schema if not exists quota_v2;
revoke all on schema quota_v2 from public,anon,authenticated;
create table if not exists quota_v2.owner (
 singleton boolean primary key default true check(singleton),
 uid uuid not null references auth.users(id)
);
insert into quota_v2.owner(uid) values ('ADMIN_UUID') on conflict do nothing;
create table if not exists quota_v2.people(
 uid uuid primary key references auth.users(id), managed boolean not null default false,
 pending boolean not null default false, enabled boolean not null default true
);
insert into quota_v2.people(uid) select uid from quota_v2.owner on conflict do nothing;
create table if not exists quota_v2.pools(
 scope text primary key check(scope ~ '^[a-f0-9]{64}$'), roster uuid[] not null,
 check(cardinality(roster) in (2,3))
);
create table if not exists quota_v2.weeks(
 scope text references quota_v2.pools, deadline bigint, baseline numeric not null, used numeric not null,
 primary key(scope,deadline)
);
create table if not exists quota_v2.samples(
 scope text,deadline bigint,uid uuid references quota_v2.people,client uuid,day date,
 tokens bigint not null,seen timestamptz not null default now(),
 primary key(scope,deadline,uid,client,day),foreign key(scope,deadline) references quota_v2.weeks
);

-- Called only by the server function after Auth verifies the caller.
create or replace function public.quota_manage(actor uuid, op text, target uuid default null,
 pool text default null, seats uuid[] default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare boss uuid; result jsonb;
begin
 select uid into strict boss from quota_v2.owner for update;
 if op='change' and actor is not null then
   update quota_v2.people set pending=false where uid=actor and enabled and managed;
   if not found then raise exception 'Forbidden'; end if;
   return '{}'::jsonb;
 end if;
 if actor is distinct from boss then raise exception 'Forbidden'; end if;
 if op='register' then
   insert into quota_v2.people(uid,managed,pending) values(target,true,true);
 elsif op='import' then
   -- Existing users retain their own passwords and cannot be reset by this console.
   insert into quota_v2.people(uid) select id from auth.users where id=target and email_confirmed_at is not null;
   if not found then raise exception 'Unknown user'; end if;
 elsif op='reset' then
   update quota_v2.people set pending=true where uid=target and managed and enabled and uid<>boss;
   if not found then raise exception 'Forbidden'; end if;
 elsif op in ('disable','enable') then
   update quota_v2.people set enabled=(op='enable') where uid=target and uid<>boss;
   if not found then raise exception 'Forbidden'; end if;
 elsif op='pool' then
   if cardinality(seats) not in (2,3) or seats is null or
      (select count(*) from quota_v2.people where enabled and uid=any(seats))<>cardinality(seats)
      then raise exception 'Invalid roster'; end if;
   perform 1 from quota_v2.pools where scope=pool for update;
   if exists(select from quota_v2.weeks where scope=pool and deadline>extract(epoch from now()))
    and exists(select from quota_v2.pools where scope=pool and not (roster @> seats and roster <@ seats))
    then raise exception 'Week active'; end if;
   insert into quota_v2.pools values(pool,seats) on conflict(scope) do update set roster=excluded.roster;
 elsif op<>'list' or op is null then raise exception 'Forbidden';
 end if;
 select jsonb_build_object('people',jsonb_agg(jsonb_build_object('id',p.uid,'email',u.email,
 'admin',p.uid=boss,'managed',p.managed,'enabled',p.enabled,'pending',p.pending) order by p.uid=boss desc,u.email),
 'pools',(select jsonb_object_agg(scope,roster) from quota_v2.pools)) into result
 from quota_v2.people p join auth.users u on u.id=p.uid;
 return result;
end $$;
revoke all on function public.quota_manage(uuid,text,uuid,text,uuid[]) from public,anon,authenticated;
grant execute on function public.quota_manage(uuid,text,uuid,text,uuid[]) to service_role;

create or replace function public.quota_sync_v2(p_scope text,p_deadline bigint,p_used numeric,
 p_client uuid,p_day date,p_tokens bigint)
returns jsonb language plpgsql security definer set search_path='' as $$
declare me uuid:=auth.uid(); today date:=(now() at time zone 'utc')::date;
 epoch bigint:=floor(extract(epoch from now())); ids uuid[]; result jsonb;
begin
 if not exists(select from quota_v2.people where uid=me and enabled) then raise exception 'Not a team member'; end if;
 if exists(select from quota_v2.people where uid=me and pending) then raise exception 'Change initial password'; end if;
 select roster into ids from quota_v2.pools where scope=p_scope for update;
 if ids is null or not(me=any(ids)) then raise exception 'Pool unavailable'; end if;
 if p_deadline is null or p_deadline<=epoch or p_deadline>epoch+604860 or p_used is null or p_used not between 0 and 100
 or p_tokens is null or p_tokens not between 0 and 1000000000000 or p_client is null or p_day is null
 or p_day not between today-7 and today+1 then raise exception 'Invalid sample'; end if;
 if exists(select from quota_v2.weeks where scope=p_scope and deadline>epoch and deadline<>p_deadline)
 then raise exception 'Weekly reset mismatch'; end if;
 insert into quota_v2.weeks as w values(p_scope,p_deadline,p_used,p_used)
 on conflict(scope,deadline) do update set used=greatest(w.used,excluded.used);
 insert into quota_v2.samples as s values(p_scope,p_deadline,me,p_client,p_day,p_tokens,now())
 on conflict(scope,deadline,uid,client,day) do update set tokens=greatest(s.tokens,excluded.tokens),seen=now();
 with totals as (
 select p.uid,case when p.enabled then u.email else '已停用' end label,
 coalesce(sum(s.tokens),0) tokens,max(s.seen) seen
 from quota_v2.people p join auth.users u on p.uid=u.id
 left join quota_v2.samples s on s.scope=p_scope and s.deadline=p_deadline and s.uid=p.uid
 where p.uid=any(ids) group by p.uid,u.email
 ), balances as (
 select t.*,greatest(0,100-w.baseline-cardinality(ids)*coalesce((w.used-w.baseline)*t.tokens/nullif(sum(t.tokens) over(),0),0)) remaining
 from totals t join quota_v2.weeks w on w.scope=p_scope and w.deadline=p_deadline
 )
 select jsonb_build_object('size',cardinality(ids),'name','我','tokens',max(tokens) filter(where uid=me),
 'remaining',max(remaining) filter(where uid=me),'members',jsonb_agg(jsonb_build_object('mine',uid=me,
 'label',label,'tokens',tokens,'remaining',remaining,'synced',floor(extract(epoch from seen))) order by uid=me desc,label)) into result from balances;
 return result;
end $$;
revoke all on function public.quota_sync_v2(text,bigint,numeric,uuid,date,bigint) from public,anon;
grant execute on function public.quota_sync_v2(text,bigint,numeric,uuid,date,bigint) to authenticated;
commit;
