begin;
select plan(22);

create temp table k (name text primary key, id uuid);
grant select on k to authenticated;
create function pg_temp.k(p text) returns uuid language sql as $$ select id from k where name = p $$;
grant execute on function pg_temp.k(text) to authenticated;
-- T0 = noon UTC two days ago; the event runs in UTC and ends tomorrow, so every test time is before the end.
create function pg_temp.t(p_hours numeric) returns timestamptz language sql as $$
  select (date_trunc('day', now() at time zone 'UTC') - interval '2 days' + interval '12 hours') at time zone 'UTC'
         + make_interval(secs => p_hours * 3600)
$$;
-- Digest jobs queued for one attendee's user.
create function pg_temp.digests(p_name text) returns setof jsonb language sql as $$
  select message from pgmq.q_push_jobs
   where message ->> 'kind' = 'digest' and message ->> 'user_id' = (select id::text from k where name = 'u_' || p_name)
   order by msg_id
$$;
create function pg_temp.mk(p_name text, p_full text, p_tags text[], p_completed numeric, p_subscribed boolean default false)
returns void language plpgsql as $$
declare v_user uuid := gen_random_uuid(); v_att uuid;
begin
  insert into auth.users (id, email, aud, role, raw_user_meta_data)
  values (v_user, v_user || '@d15.test', 'authenticated', 'authenticated', json_build_object('full_name', p_full));
  insert into public.attendees (event_id, user_id, joined_via, completed_at)
  values (pg_temp.k('e'), v_user, 'link', pg_temp.t(p_completed)) returning id into v_att;
  insert into public.attendee_interests (attendee_id, tag_id, event_id)
  select v_att, t.id, pg_temp.k('e') from public.interest_tags t where t.event_id = pg_temp.k('e') and t.label = any(p_tags);
  insert into k values ('u_' || p_name, v_user), (p_name, v_att);
  if p_subscribed then
    with s as (insert into public.push_subscriptions (user_id, endpoint, p256dh, auth)
               values (v_user, 'https://push.example/' || v_user, 'k', 'a') returning id)
    insert into public.push_subscription_events select s.id, pg_temp.k('e') from s;
  end if;
end $$;

with o as (insert into public.organizations (name, slug) values ('Org15', 'org-digest') returning id)
insert into k select 'org', id from o;
with e as (insert into public.events (org_id, slug, name, starts_at, ends_at, timezone, status, published_at)
           values (pg_temp.k('org'), 'digest-ev', 'D', now() - interval '1 day', now() + interval '1 day', 'UTC', 'published', now())
           returning id)
insert into k select 'e', id from e;
insert into public.interest_tags (event_id, label, is_official) values
  (pg_temp.k('e'), 'Rust', true), (pg_temp.k('e'), 'Go', true), (pg_temp.k('e'), 'Elm', true);
-- Started before everyone joined (events last at most 31 days).
update public.events set starts_at = pg_temp.t(-48), ends_at = now() + interval '1 day' where id = pg_temp.k('e');

select pg_temp.mk('me',   'Mia Me',        array['Rust', 'Go'], -4, true);
select pg_temp.mk('old',  'Oli Earlier',   array['Rust'],       -5);        -- joined before me: not new
select pg_temp.mk('ada',  'Ada Lovelace',  array['Rust'],       -2);
select pg_temp.mk('bo',   'Bo Chen',       array['Rust', 'Go'], -1);
select pg_temp.mk('cy',   'Cy Elm',        array['Elm'],        -1);        -- nothing in common
select pg_temp.mk('hid',  'Hal Hidden',    array['Rust'],       -1);
update public.attendees set visibility = 'hidden' where id = pg_temp.k('hid');
select pg_temp.mk('blk',  'Bea Blocked',   array['Rust'],       -1);
insert into public.blocks (blocker_attendee, blocked_attendee, event_id) values (pg_temp.k('blk'), pg_temp.k('me'), pg_temp.k('e'));
select pg_temp.mk('req',  'Rex Requested', array['Rust'],       -1);
insert into public.connection_requests (event_id, from_attendee, to_attendee) values (pg_temp.k('e'), pg_temp.k('req'), pg_temp.k('me'));
select pg_temp.mk('nosub', 'Nat NoPush',   array['Rust'],       -4);        -- no notifications on

-- ---------------------------------------------------------------- the first digest
select is((select array_agg(full_name order by completed_at desc) from private.new_matches_since(pg_temp.k('me'), pg_temp.t(-4))),
          array['Bo Chen', 'Ada Lovelace'], 'new matches: newer than me, share an interest, visible, not blocked, no request');
select private.send_match_digests(pg_temp.t(0));
select is((select count(*)::int from pg_temp.digests('me')), 1, 'one digest');
select is((select m ->> 'title' from pg_temp.digests('me') m), '2 new people share your interests', 'title counts them');
select is((select m ->> 'body' from pg_temp.digests('me') m), 'Bo Chen and Ada Lovelace · Rust, Go',
          'body: newest names first, then interests shared with the most of them');
select is((select m ->> 'url' from pg_temp.digests('me') m), '/home', 'opens Matches');
select is((select m ->> 'tag' from pg_temp.digests('me') m), 'digest-' || pg_temp.k('e'), 'one notification slot per event');
select is((select digest_sent_at from public.attendees where id = pg_temp.k('me')), pg_temp.t(0), 'sent time recorded');
select is((select count(*)::int from pg_temp.digests('nosub')), 0, 'nothing for someone without notifications');
select is((select digest_sent_at from public.attendees where id = pg_temp.k('nosub')), null,
          'and their backlog is kept for when they turn them on');

-- ---------------------------------------------------------------- pacing
select pg_temp.mk('dan', 'Dan Dee', array['Rust'], 0.25);
select private.send_match_digests(pg_temp.t(0.75));
select is((select count(*)::int from pg_temp.digests('me')), 1, 'at most one an hour');
select private.send_match_digests(pg_temp.t(1));
select is((select count(*)::int from pg_temp.digests('me')), 2, 'an hour later the next one goes out');
select is((select m ->> 'title' from pg_temp.digests('me') m offset 1), '1 new person shares your interests', 'singular title');
select is((select m ->> 'body' from pg_temp.digests('me') m offset 1), 'Dan Dee · Rust', 'only people since the last digest');
select private.send_match_digests(pg_temp.t(8));
select is((select count(*)::int from pg_temp.digests('me')), 2, 'no digest when no one is new');

-- Quiet hours (event time zone): 22:00 UTC is too late, 08:00 the next day is fine.
select pg_temp.mk('eve', 'Eve Evening', array['Go'], 9);
select private.send_match_digests(pg_temp.t(10));
select is((select count(*)::int from pg_temp.digests('me')), 2, 'nothing at night');
select private.send_match_digests(pg_temp.t(20));
select is((select m ->> 'body' from pg_temp.digests('me') m offset 2), 'Eve Evening · Go', 'sent the next morning');

-- ---------------------------------------------------------------- turning it off
update public.attendees set digest_sent_at = null where id = pg_temp.k('me');
set local role authenticated;
select set_config('request.jwt.claims', json_build_object('sub', pg_temp.k('u_me'), 'role', 'authenticated')::text, true);
select lives_ok($$update public.attendees set match_digest = false where id = pg_temp.k('me')$$, 'attendees can turn it off');
select throws_ok($$update public.attendees set digest_sent_at = null where id = pg_temp.k('me')$$, '42501', null,
                 'but cannot touch the send time');
reset role;
select private.send_match_digests(pg_temp.t(21));
select is((select count(*)::int from pg_temp.digests('me')), 3, 'off means no more digests');

-- ---------------------------------------------------------------- names and plumbing
select is(array[private.digest_names(array['A'], 1), private.digest_names(array['A', 'B'], 2),
                private.digest_names(array['A', 'B'], 5)],
          array['A', 'A and B', 'A, B and 3 more'], 'names: one, two, and more');
select is((select count(*)::int from cron.job where jobname = 'send-match-digests'), 1, 'scheduled every 15 minutes');
select ok(not has_function_privilege('authenticated', 'private.send_match_digests(timestamptz)', 'execute'),
          'only the scheduler sends digests');

select * from finish();
rollback;
