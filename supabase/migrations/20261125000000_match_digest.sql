-- "New matches" digest push: every 15 minutes, attendees with notifications on hear about people
-- who joined since their last digest and share an interest ("3 new people share your interests").
-- At most one an hour per attendee, only while the event is running or upcoming, only
-- between 08:00 and 21:00 in the event's time zone, and never when there's no one new.
-- Attendees can turn it off per event (attendees.match_digest).

set lock_timeout = '5s';
set statement_timeout = '60s';

-- Constant default: no table rewrite.
-- squawk-ignore adding-not-nullable-field
alter table public.attendees add column match_digest boolean not null default true;
alter table public.attendees add column digest_sent_at timestamptz;
grant update (match_digest) on public.attendees to authenticated;

-- New matches for one attendee since p_since: completed, visible people still in the event who share
-- a visible interest, aren't blocked either way, and have no request with them yet. Newest first.
create function private.new_matches_since(p_attendee uuid, p_since timestamptz)
returns table (attendee_id uuid, full_name text, completed_at timestamptz, shared_tags text[])
language sql
stable
security definer
set search_path = ''
as $$
  select o.id, ac.full_name, o.completed_at, array_agg(distinct t.label order by t.label)
    from public.attendee_interests mi
    join public.interest_tags t on t.id = mi.tag_id and not t.hidden
    join public.attendee_interests oi on oi.tag_id = mi.tag_id and oi.attendee_id <> mi.attendee_id
    join public.attendees o on o.id = oi.attendee_id
    join public.accounts ac on ac.user_id = o.user_id
   where mi.attendee_id = p_attendee
     and o.completed_at > p_since
     and o.visibility = 'visible' and o.left_at is null and o.banned_at is null
     and not exists (select 1 from public.blocks b
                      where (b.blocker_attendee = p_attendee and b.blocked_attendee = o.id)
                         or (b.blocker_attendee = o.id and b.blocked_attendee = p_attendee))
     and not exists (select 1 from public.connection_requests r
                      where (r.from_attendee = p_attendee and r.to_attendee = o.id)
                         or (r.from_attendee = o.id and r.to_attendee = p_attendee))
   group by o.id, ac.full_name, o.completed_at
   order by o.completed_at desc, o.id;
$$;

-- "Ada Lovelace", "Ada Lovelace and Bo Chen", "Ada Lovelace, Bo Chen and 3 more".
create function private.digest_names(p_names text[], p_total integer)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_total <= 1 then p_names[1]
    when p_total = 2 then p_names[1] || ' and ' || p_names[2]
    else p_names[1] || ', ' || p_names[2] || ' and ' || (p_total - 2) || ' more'
  end;
$$;

create function private.send_match_digests(p_now timestamptz default now())
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  r       record;
  v_n     integer;
  v_names text[];
  v_tags  text[];
  v_sent  integer := 0;
begin
  for r in
    select a.id, a.user_id, a.event_id, coalesce(a.digest_sent_at, a.completed_at) as since
      from public.attendees a
      join public.events e on e.id = a.event_id
     where a.match_digest and a.completed_at is not null and a.left_at is null and a.banned_at is null
       and e.status = 'published' and e.deleted_at is null and p_now < e.ends_at
       and extract(hour from p_now at time zone e.timezone) between 8 and 20
       and (a.digest_sent_at is null or a.digest_sent_at <= p_now - interval '1 hour')
       -- Only people who can receive it; others keep their backlog until they turn notifications on.
       and exists (select 1 from public.push_subscription_events pse
                     join public.push_subscriptions s on s.id = pse.subscription_id
                    where pse.event_id = a.event_id and s.user_id = a.user_id)
     order by a.digest_sent_at nulls first, a.id
     limit 5000
     for update of a skip locked
  loop
    select count(*)::integer, (array_agg(m.full_name order by m.completed_at desc, m.attendee_id))[1:2]
      into v_n, v_names
      from private.new_matches_since(r.id, r.since) m;
    continue when v_n = 0;
    -- Interests shared with the most of them first.
    select array_agg(tag order by n desc, tag) into v_tags
      from (select tag, count(*) as n
              from private.new_matches_since(r.id, r.since) m, unnest(m.shared_tags) as tag
             group by tag) s;

    perform private.enqueue_push(
      'digest', r.event_id, r.user_id,
      case when v_n = 1 then '1 new person shares your interests'
           else v_n || ' new people share your interests' end,
      private.digest_names(v_names, v_n) || ' · ' || array_to_string(v_tags[1:3], ', '),
      '/home',
      'digest-' || r.event_id);  -- same tag: a newer digest replaces the old one on the lock screen
    update public.attendees set digest_sent_at = p_now where id = r.id;
    v_sent := v_sent + 1;
  end loop;
  return v_sent;
end;
$$;

revoke execute on function private.new_matches_since(uuid, timestamptz), private.digest_names(text[], integer),
                          private.send_match_digests(timestamptz)
  from public, anon, authenticated;

select cron.schedule('send-match-digests', '*/15 * * * *', $$select private.send_match_digests()$$);
