-- Administrator only. Run from SQL Editor, never from an untrusted client.
select to_timestamp(deadline) as resets_at, slot, nickname, enabled,
       last_sync, coalesce(last_sync>now()-interval '150 seconds',false) as recently_synced,
       tokens, round(charged,2) as estimated_weekly_points,
       round(greatest(0,100-baseline-3*charged),2) as personal_remaining_percent,
       round(greatest(0,charged-(100-baseline)/3),2) as estimated_overage,
       baseline as reserved_before_setup
from quota_private.dashboard order by deadline desc,slot;

select day, nickname, sum(tokens) as daily_tokens
from quota_private.samples join quota_private.members using(uid)
group by day,nickname order by day desc,nickname;
