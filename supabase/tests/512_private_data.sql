-- 512_private_data.sql — 20261128080000_private_data.sql: a person sees another person's private data
-- only when a job gives the right.
--
-- THE CAST: Olive (the customer), Wade (her hired worker), Bea (bid on Olive's job and lost), Stu (a
-- stranger). The runner (the connection's own role, RLS bypassed) writes the fixture rows and reads
-- the ground truth. Everything rolls back.
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(54);

create temp table fx (k text primary key, v uuid);
grant select, insert on fx to anon, authenticated, service_role;
-- The message create_review raises for the caller, or 'none'.
create function pg_temp.review_error(p_job uuid, p_reviewee uuid) returns text language plpgsql as $f$
begin
  perform public.create_review(p_job, p_reviewee, 3, 'PD probe');
  return 'none';
exception when others then
  return sqlerrm;
end
$f$;

select tests.create_user('pd.olive@brazos.test', 'Olive Owner')    as olive \gset
select tests.create_user('pd.wade@brazos.test',  'Wade Worker')    as wade  \gset
select tests.create_user('pd.bea@brazos.test',   'Bea Bidder')     as bea   \gset
select tests.create_user('pd.stu@brazos.test',   'Stu Stranger')   as stu   \gset
select tests.create_user('pd.dee@brazos.test',   'Dee Deleter')    as dee   \gset
select tests.create_user('pd.ola@brazos.test',   'Ola Older')      as ola   \gset
insert into public.jobs (client_id, title, status, assigned_worker_id) values (:'olive', 'PD running', 'in_progress', :'wade')
  returning id as j_run \gset
insert into public.jobs (client_id, title, status, assigned_worker_id) values (:'olive', 'PD assigned', 'assigned', :'wade')
  returning id as j_asg \gset
insert into public.jobs (client_id, title, status, assigned_worker_id, completed_at) values (:'olive', 'PD finished', 'completed', :'wade', now())
  returning id as j_fin \gset
-- Dee hired Wade once, long ago: after she deletes her account, only Wade still reads her record (section 4).
insert into public.jobs (client_id, title, status, assigned_worker_id, completed_at) values (:'dee', 'PD dee hired wade', 'completed', :'wade', now() - interval '9 days');
insert into fx values ('olive', :'olive'), ('wade', :'wade'), ('bea', :'bea'), ('stu', :'stu'), ('dee', :'dee'),
  ('j_run', :'j_run'), ('j_asg', :'j_asg'), ('j_fin', :'j_fin');
-- Bea's losing bid keeps the job row readable to her (jobs_select_offer_party).
insert into public.job_offers (id, job_id, offer_type, root_offer_id, customer_id, worker_id, author_id, amount_cents)
select o.id, :'j_run', 'marketplace_bid', o.id, :'olive', :'bea', :'bea', 5000 from (select gen_random_uuid() as id) o;

-- ---------------------------------------------------------------------------
-- 1. R1: the proof of a finished job lives in the private bucket job-proof, readable (and so
--    signable) only by the job's customer and its hired worker.
-- ---------------------------------------------------------------------------
select is(
  (select public::text from storage.buckets where id = 'job-proof'),
  'false',
  '1a: the bucket job-proof exists and is private'
);
select tests.authenticate_as(:'wade');
select lives_ok($$ insert into storage.objects (bucket_id, name) values ('job-proof', (select v from fx where k = 'j_run') || '/pd-proof.jpg')
  returning name $$,
  '1b: the hired worker uploads proof while the job is in progress (the app''s upload, read back on insert)');
select throws_ok($$ insert into storage.objects (bucket_id, name) values ('job-proof', (select v from fx where k = 'j_asg') || '/pd-early.jpg') $$,
  '42501', 'new row violates row-level security policy for table "objects"',
  '1c: the hired worker cannot add proof before the job has started');
select tests.authenticate_as(:'olive');
select is((select count(*) from storage.objects where bucket_id = 'job-proof' and name = :'j_run' || '/pd-proof.jpg'), 1::bigint,
  '1d: the customer reads the proof, so she can sign a link to it');
select tests.authenticate_as(:'bea');
select is((select count(*) from storage.objects where bucket_id = 'job-proof'), 0::bigint,
  '1e: the losing bidder reads no proof (guard)');
select tests.authenticate_as(:'stu');
select is((select count(*) from storage.objects where bucket_id = 'job-proof'), 0::bigint,
  '1f: a stranger reads no proof (guard)');
select tests.authenticate_anon();
select is((select count(*) from storage.objects where bucket_id = 'job-proof'), 0::bigint,
  '1g: no session reads no proof (guard)');
-- Old installed builds still upload proof to the public path until the store build is on the phones.
select tests.authenticate_as(:'wade');
select lives_ok($$ insert into storage.objects (bucket_id, name) values ('job-photos', (select v from fx where k = 'j_run') || '/pd-old-build.jpg')
  returning name $$,
  '1h: the old public path stays open for old builds (guard)');
-- Deletion goes through the Storage API, which sets storage.allow_delete_query for its own DELETE.
select set_config('storage.allow_delete_query', 'true', true);
with d as (delete from storage.objects where bucket_id = 'job-proof' and name = (select v from fx where k = 'j_run') || '/pd-proof.jpg' returning 1)
select is((select count(*) from d), 1::bigint,
  '1i: the hired worker removes his proof while the job is in progress (a photo taken back before "Mark Complete")');
-- Who else may add or remove proof: nobody but the hired worker, and he only while the job runs.
select tests.authenticate_as(:'olive');
select throws_ok($$ insert into storage.objects (bucket_id, name) values ('job-proof', (select v from fx where k = 'j_run') || '/pd-by-customer.jpg') $$,
  '42501', 'new row violates row-level security policy for table "objects"',
  '1j: the customer cannot add proof to her own job');
select tests.authenticate_as(:'stu');
select throws_ok($$ insert into storage.objects (bucket_id, name) values ('job-proof', (select v from fx where k = 'j_run') || '/pd-by-stranger.jpg') $$,
  '42501', 'new row violates row-level security policy for table "objects"',
  '1k: a stranger cannot add proof');
select tests.clear_auth();
insert into storage.objects (bucket_id, name) values ('job-proof', :'j_fin' || '/pd-final.jpg'), ('job-proof', :'j_run' || '/pd-kept.jpg');
select tests.authenticate_as(:'olive');
with d as (delete from storage.objects where bucket_id = 'job-proof' and name = (select v from fx where k = 'j_run') || '/pd-kept.jpg' returning 1)
select is((select count(*) from d), 0::bigint, '1l: the customer cannot remove the worker''s proof');
select tests.authenticate_as(:'wade');
with d as (delete from storage.objects where bucket_id = 'job-proof' and name = (select v from fx where k = 'j_fin') || '/pd-final.jpg' returning 1)
select is((select count(*) from d), 0::bigint, '1m: the worker cannot remove proof once the job is completed');
select set_config('storage.allow_delete_query', 'false', true);
select tests.clear_auth();

-- ---------------------------------------------------------------------------
-- 2. R2: a person can remove their own profile photo, and a deleted account's photos are removed by
--    the settlements timer (the files step of account_cleanups; the Storage API call itself is
--    tests/accountCleanup.test.mjs). The photo files are fixture rows placed by the runner.
-- ---------------------------------------------------------------------------
insert into storage.objects (bucket_id, name) values ('avatars', :'olive' || '/avatar.jpg'), ('avatars', :'dee' || '/avatar.jpg');
select set_config('storage.allow_delete_query', 'true', true);
select tests.authenticate_as(:'stu');
with d as (delete from storage.objects where bucket_id = 'avatars' and name = (select v from fx where k = 'olive') || '/avatar.jpg' returning 1)
select is((select count(*) from d), 0::bigint, '2a: a stranger cannot remove another person''s profile photo (guard)');
select tests.authenticate_as(:'olive');
with d as (delete from storage.objects where bucket_id = 'avatars' and name = (select v from fx where k = 'olive') || '/avatar.jpg' returning 1)
select is((select count(*) from d), 1::bigint, '2b: a person removes her own profile photo ("Remove Photo")');
select set_config('storage.allow_delete_query', 'false', true);

select tests.authenticate_as(:'dee');
select lives_ok($$ select public.delete_my_account() $$, '2c: Dee, with a profile photo and no card, deletes her account (guard)');
select tests.clear_auth();
select id as dee_row from public.account_cleanups where user_id = :'dee' \gset
select is(
  (select row(c.user_id, c.customer_done, c.files_done) from public.claim_account_cleanups(10) c where c.id = :'dee_row'),
  row(:'dee'::uuid, true, false),
  '2d: the claim hands the timer her row: the account, no card to remove, her files not yet removed'
);
select public.record_account_cleanup(:'dee_row', true, 'files: no answer');
select is(
  (select row(c.files_done, c.attempts, c.last_error, c.next_attempt_at > now()) from public.account_cleanups c where c.id = :'dee_row'),
  row(false, 1, 'files: no answer'::text, true),
  '2e: while her files are not removed the row stays open: one more try, the reason kept'
);
select public.record_account_files(:'dee_row');
select public.record_account_cleanup(:'dee_row', true, null);
select is(
  (select row(c.files_done, c.finished_at is not null, c.last_error) from public.account_cleanups c where c.id = :'dee_row'),
  row(true, true, null::text),
  '2f: her files removed and recorded: the row is finished'
);
-- Her row is due again (as the runner): only its finished files step keeps it from being claimed.
update public.account_cleanups set next_attempt_at = now() - interval '1 minute' where id = :'dee_row';
select is(
  (select count(*) from public.claim_account_cleanups(10) c where c.id = :'dee_row'),
  0::bigint,
  '2g: a finished row with its files removed is never claimed again, even when it is due'
);
select is(
  (select string_agg(r, ',' order by r) from unnest(array['public', 'anon', 'authenticated', 'service_role']) r
    where has_function_privilege(r, 'public.record_account_files(uuid)', 'EXECUTE')),
  'service_role',
  '2h: only the service role may record the files step'
);
-- A files step that stays open is the owner's to see: Ola's row (written by the runner) finished its
-- card step 2 hours ago, but her photo folder is still not emptied.
insert into public.account_cleanups (user_id, stripe_customer_id, customer_done, finished_at, created_at, step_opened_at, last_error)
values (:'ola', null, true, now() - interval '2 hours', now() - interval '2 hours', now() - interval '2 hours', 'files: 1 left')
returning id as ola_row \gset
select is(
  (select row(a.code, a.finish, a.reason, a.detail) from public.account_cleanup_attention a where a.id = :'ola_row'),
  row('cleanup_files_open'::text, 'developer'::text,
      'A deleted account''s profile photo is not removed from storage yet. The app tries again by itself. If this line stays, ask your developer.'::text,
      'Profile photo folder; last try: files: 1 left'::text),
  '2i: an open files step older than an hour is on the owner''s list, in its own words'
);
select is((select count(*) from public.admin_attention_lines() l where l.key = 'cleanup_files_open:' || :'ola_row'), 1::bigint,
  '2j: so it reaches the owner''s Needs Attention list and its notice');
select public.record_account_files(:'ola_row');
select is(
  (select row(c.last_error, (select count(*) from public.account_cleanup_attention a where a.id = c.id)) from public.account_cleanups c where c.id = :'ola_row'),
  row(null::text, 0::bigint),
  '2k: once the files step is recorded on a finished row, its old reason is cleared and the line goes'
);
-- A finished row whose files step stays open must not starve a fresh deletion (written by the runner):
-- Fio's row, due for 3 days, and Una's unfinished row, due now; the timer claims one row per run.
select tests.create_user('pd.fio@brazos.test', 'Fio Folder')     as fio \gset
select tests.create_user('pd.una@brazos.test', 'Una Unfinished') as una \gset
insert into public.account_cleanups (user_id, customer_done, finished_at, created_at, step_opened_at, next_attempt_at)
values (:'fio', true, now() - interval '3 days', now() - interval '3 days', now() - interval '3 days', now() - interval '3 days');
insert into public.account_cleanups (user_id, next_attempt_at) values (:'una', now()) returning id as una_row \gset
select is((select array_agg(c.id) from public.claim_account_cleanups(1) c), array[:'una_row'::uuid],
  '2l: an unfinished row is claimed before a finished row whose files step is open, even an older one');
-- A profile photo lives one level deep (<id>/avatar.<ext>, the app's only path since its first build):
-- the timer empties only that level, so a deeper file is refused, on insert and on update.
select tests.authenticate_as(:'olive');
select throws_ok($$ insert into storage.objects (bucket_id, name) values ('avatars', (select v from fx where k = 'olive') || '/deep/avatar.jpg') $$,
  '42501', 'new row violates row-level security policy for table "objects"',
  '2m: a profile photo in a folder below one''s own is refused');
select lives_ok($$ insert into storage.objects (bucket_id, name) values ('avatars', (select v from fx where k = 'olive') || '/avatar.jpg') $$,
  '2n: the app''s own path still uploads (guard)');
select lives_ok($$ insert into storage.objects (bucket_id, name) values ('avatars', (select v from fx where k = 'olive') || '/avatar.jpg')
  on conflict (name, bucket_id) do update set metadata = '{}'::jsonb $$,
  '2o: a new photo over the old one (the app''s upsert) still passes (guard)');
select throws_ok($$ update storage.objects set name = (select v from fx where k = 'olive') || '/lower/avatar.jpg'
  where bucket_id = 'avatars' and name = (select v from fx where k = 'olive') || '/avatar.jpg' $$,
  '42501', 'new row violates row-level security policy for table "objects"',
  '2p: nor can a photo be moved one level down');
select tests.clear_auth();

-- ---------------------------------------------------------------------------
-- 3. R4a: a phone's push registration counts only while the session that sent it is still signed in,
--    so a late registration of the person who signed out cannot take back a phone the next person
--    has registered. A token whose claims name no session (this file's own identities) is unchanged.
-- ---------------------------------------------------------------------------
create temp table sx (k text primary key, v uuid);
grant select on sx to authenticated;
insert into sx values ('bea_old', gen_random_uuid()), ('stu_now', gen_random_uuid());
insert into auth.sessions (id, user_id, created_at, updated_at)
select v, case k when 'bea_old' then :'bea'::uuid else :'stu'::uuid end, now(), now() from sx;
create function pg_temp.as_session(p_user uuid, p_session text) returns void language plpgsql as $f$
begin
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_user, 'role', 'authenticated', 'session_id', (select v from sx where k = p_session))::text, true);
  perform set_config('role', 'authenticated', true);
end
$f$;
select pg_temp.as_session(:'bea', 'bea_old');
select lives_ok($$ select public.register_push_token('ExponentPushToken[pd-shared]', 'ios') $$,
  '3a: Bea, signed in, registers the shared phone (guard)');
select tests.clear_auth();
-- Bea signs out: her session row goes. Stu signs in on the same phone and registers it.
delete from auth.sessions where id = (select v from sx where k = 'bea_old');
select pg_temp.as_session(:'stu', 'stu_now');
select lives_ok($$ select public.register_push_token('ExponentPushToken[pd-shared]', 'ios') $$,
  '3b: Stu, signed in now, registers the same phone (guard)');
-- Bea's registration that was still on its way lands last.
select pg_temp.as_session(:'bea', 'bea_old');
select throws_ok($$ select public.register_push_token('ExponentPushToken[pd-shared]', 'ios') $$,
  'P0001', 'Not signed in',
  '3c: a late registration from a session that has signed out is refused');
select tests.clear_auth();
select is((select user_id from public.push_tokens where token = 'ExponentPushToken[pd-shared]'), :'stu'::uuid,
  '3d: the phone stays Stu''s, so Bea''s message previews never reach it');

-- ---------------------------------------------------------------------------
-- 4. R3: reputation facts follow the profile rule. The raw totals on profiles (rating_count,
--    rating_avg) counted every review, a hidden or blind-period one included; they now stay 0 (the app
--    shows only the revealed summaries). The job statistics of a suspended account answer a stranger
--    exactly as an unknown id does; a former hire still sees them.
--    THE CAST of this part: Ada (admin), Carl (a customer who is suspended), Vic (a worker who is
--    suspended), Fay (hired Vic once). Stu is the stranger; Wade worked for Carl.
-- ---------------------------------------------------------------------------
select tests.create_user('pd.ada@brazos.test',  'Ada Admin')     as ada  \gset
select tests.create_user('pd.carl@brazos.test', 'Carl Customer') as carl \gset
select tests.create_user('pd.vic@brazos.test',  'Vic Worker')    as vic  \gset
select tests.create_user('pd.fay@brazos.test',  'Fay Former')    as fay  \gset
update public.profiles set is_admin = true where id = :'ada';
update public.profiles set on_time_pct = 90 where id = :'vic';
insert into fx values ('ada', :'ada'), ('carl', :'carl'), ('vic', :'vic'), ('fay', :'fay');
insert into public.jobs (client_id, title, status, assigned_worker_id, completed_at) values (:'fay', 'PD fay hired vic', 'completed', :'vic', now())
  returning id as j_fv \gset
insert into public.jobs (client_id, title, status, assigned_worker_id, completed_at) values (:'carl', 'PD carl hired wade', 'completed', :'wade', now())
  returning id as j_cw \gset
insert into public.reviews (job_id, reviewer_id, reviewee_id, rating, comment) values (:'j_fv', :'fay', :'vic', 2, 'PD a review still in its blind period');
select is((select row(rating_count, rating_avg) from public.profiles where id = :'vic'), row(0, 0::numeric(3,2)),
  '4a: a new review leaves the raw totals at 0, so they never tell its hidden score');
-- A second job of Fay's with a review old enough to be revealed (7 days), so Vic has a public rating.
insert into public.jobs (client_id, title, status, assigned_worker_id, completed_at) values (:'fay', 'PD fay hired vic again', 'completed', :'vic', now() - interval '10 days')
  returning id as j_fv2 \gset
insert into public.reviews (job_id, reviewer_id, reviewee_id, rating, comment, created_at)
values (:'j_fv2', :'fay', :'vic', 5, 'PD a revealed review', now() - interval '8 days');
-- Wade's revealed review of Carl ("would work for him again"), so 4d reaches those counts too.
insert into public.reviews (job_id, reviewer_id, reviewee_id, rating, comment, would_again, created_at)
values (:'j_cw', :'wade', :'carl', 4, 'PD a revealed review of Carl', true, now() - interval '8 days');
select tests.authenticate_as(:'ada');
select lives_ok($$ select public.ban_user((select v from fx where k = 'carl')) $$, '4b: the admin suspends Carl (guard)');
select lives_ok($$ select public.ban_user((select v from fx where k = 'vic')) $$, '4c: the admin suspends Vic (guard)');
select tests.authenticate_as(:'stu');
select is((select to_jsonb(s) from public.client_job_stats(:'carl') s), (select to_jsonb(s) from public.client_job_stats(gen_random_uuid()) s),
  '4d: a stranger reads a suspended customer''s job statistics exactly as an unknown id''s');
select is((select count(*) from public.worker_job_stats(:'vic')), 0::bigint,
  '4e: a stranger reads no completed-job counts of a suspended worker, as for an unknown id');
select is((select row(s.completed_jobs, s.on_time_pct) from public.profile_review_summaries(array[:'vic']::uuid[]) s),
          (select row(s.completed_jobs, s.on_time_pct) from public.profile_review_summaries(array[gen_random_uuid()]) s),
  '4f: a stranger reads a suspended worker''s completed count and on-time record as an unknown id''s');
select tests.authenticate_as(:'fay');
select is((select row(s.completed_jobs, s.on_time_pct) from public.profile_review_summaries(array[:'vic']::uuid[]) s), row(2, 90::numeric),
  '4g: the customer who hired him (twice) still reads them (guard)');
select tests.authenticate_as(:'wade');
select is((select completed from public.client_job_stats(:'carl')), 1::bigint,
  '4h: the worker she hired still reads the customer''s statistics (guard)');
-- Reviews and rating numbers of a suspended or deleted person: only that person's past job partners.
select tests.authenticate_as(:'stu');
select is((select to_jsonb(s) - 'user_id' from public.profile_review_summaries(array[:'vic']::uuid[]) s),
          (select to_jsonb(s) - 'user_id' from public.profile_review_summaries(array[gen_random_uuid()]) s),
  '4i: a stranger reads a suspended worker''s whole rating row in a list exactly as an unknown id''s');
select is((select to_jsonb(s) from public.profile_review_summary(:'vic') s),
          (select to_jsonb(s) from public.profile_review_summary(gen_random_uuid()) s),
  '4j: and his rating header exactly as an unknown id''s');
select is((select count(*) from public.profile_reviews(:'vic')), 0::bigint,
  '4k: and none of the reviews about him');
select is((select to_jsonb(s) from public.client_job_stats(:'dee') s), (select to_jsonb(s) from public.client_job_stats(gen_random_uuid()) s),
  '4l: a stranger reads a deleted customer''s job statistics exactly as an unknown id''s');
select tests.authenticate_as(:'fay');
select is((select row(s.total, (select count(*) from public.profile_reviews(:'vic'))) from public.profile_review_summary(:'vic') s), row(1, 1::bigint),
  '4m: the customer who hired him still reads his revealed review and its number (guard)');
select is((select total from public.profile_review_summaries(array[:'vic']::uuid[])), 1,
  '4n: in a list too (guard)');
select tests.authenticate_as(:'wade');
select is((select completed from public.client_job_stats(:'dee')), 1::bigint,
  '4o: the worker she hired still reads the deleted customer''s statistics (guard)');
select tests.clear_auth();

-- ---------------------------------------------------------------------------
-- 5. R4b: right before a push leaves, send-push asks again which of its phones are still the
--    recipient's and on (the phone may have changed hands, or the account been deleted, since the
--    claim). The runner writes the tokens.
-- ---------------------------------------------------------------------------
insert into public.push_tokens (user_id, token, active) values
  (:'olive', 'ExponentPushToken[pd-olive]', true),
  (:'bea',   'ExponentPushToken[pd-moved]', true),
  (:'olive', 'ExponentPushToken[pd-off]',   false);
select is(
  (select string_agg(c.recipient_id::text || ' ' || c.token, ', ' order by c.token)
     from public.push_targets_current(jsonb_build_array(
       jsonb_build_object('recipient_id', :'olive', 'token', 'ExponentPushToken[pd-olive]'),
       jsonb_build_object('recipient_id', :'olive', 'token', 'ExponentPushToken[pd-moved]'),
       jsonb_build_object('recipient_id', :'olive', 'token', 'ExponentPushToken[pd-off]'),
       jsonb_build_object('recipient_id', :'dee',   'token', 'ExponentPushToken[pd-gone]'))) c),
  :'olive' || ' ExponentPushToken[pd-olive]',
  '5a: only the phone still the recipient''s and on is sent to: not one that moved to another account, one turned off, or a deleted account''s'
);
select is(
  (select string_agg(r, ',' order by r) from unnest(array['public', 'anon', 'authenticated', 'service_role']) r
    where has_function_privilege(r, 'public.push_targets_current(jsonb)', 'EXECUTE')),
  'service_role',
  '5b: only the service role (send-push) may ask'
);

-- ---------------------------------------------------------------------------
-- 6. R5: create_review checks that the caller is a party of the job before it says anything about the
--    job, so an outsider gets one answer whatever state the job is in.
-- ---------------------------------------------------------------------------
insert into public.jobs (client_id, title, status) values (:'olive', 'PD open', 'open') returning id as j_open \gset
insert into public.jobs (client_id, title, status, assigned_worker_id, completed_at) values (:'olive', 'PD done', 'completed', :'wade', now())
  returning id as j_done \gset
insert into public.jobs (client_id, title, status, assigned_worker_id, completed_at) values (:'olive', 'PD done long ago', 'completed', :'wade', now() - interval '40 days')
  returning id as j_old \gset
insert into fx values ('j_open', :'j_open'), ('j_done', :'j_done'), ('j_old', :'j_old');
select tests.authenticate_as(:'stu');
select is(
  (select string_agg(m, ' | ' order by k) from (
     select k, (select pg_temp.review_error(v, :'wade')) as m from fx where k in ('j_open', 'j_done', 'j_old')) x),
  'Completed job not found | Completed job not found | Completed job not found',
  '6a: a stranger gets the same answer for an open job, a completed one and one past its review window'
);
select tests.authenticate_as(:'bea');
select throws_ok($$ select public.create_review((select v from fx where k = 'j_done'), (select v from fx where k = 'wade'), 1, 'PD sour grapes') $$,
  'P0001', 'Completed job not found', '6b: the bidder who lost gets that answer too');
select tests.authenticate_as(:'olive');
select throws_ok($$ select public.create_review((select v from fx where k = 'j_old'), (select v from fx where k = 'wade'), 5, 'PD late') $$,
  'P0001', 'Review window has closed', '6c: the customer still learns her window has closed (guard)');
select throws_ok($$ select public.create_review((select v from fx where k = 'j_done'), (select v from fx where k = 'bea'), 5, 'PD wrong person') $$,
  'P0001', 'Review parties are invalid', '6d: a party who names the wrong person still gets that answer (guard)');
select tests.clear_auth();

select * from finish();
rollback;
