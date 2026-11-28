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
select plan(21);

create temp table fx (k text primary key, v uuid);
grant select, insert on fx to anon, authenticated, service_role;

select tests.create_user('pd.olive@brazos.test', 'Olive Owner')    as olive \gset
select tests.create_user('pd.wade@brazos.test',  'Wade Worker')    as wade  \gset
select tests.create_user('pd.bea@brazos.test',   'Bea Bidder')     as bea   \gset
select tests.create_user('pd.stu@brazos.test',   'Stu Stranger')   as stu   \gset
select tests.create_user('pd.dee@brazos.test',   'Dee Deleter')    as dee   \gset
insert into public.jobs (client_id, title, status, assigned_worker_id) values (:'olive', 'PD running', 'in_progress', :'wade')
  returning id as j_run \gset
insert into public.jobs (client_id, title, status, assigned_worker_id) values (:'olive', 'PD assigned', 'assigned', :'wade')
  returning id as j_asg \gset
insert into fx values ('olive', :'olive'), ('wade', :'wade'), ('bea', :'bea'), ('stu', :'stu'), ('dee', :'dee'),
  ('j_run', :'j_run'), ('j_asg', :'j_asg');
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
select is(
  (select count(*) from public.claim_account_cleanups(10) c where c.id = :'dee_row'),
  0::bigint,
  '2g: a finished row with its files removed is never claimed again'
);
select is(
  (select string_agg(r, ',' order by r) from unnest(array['public', 'anon', 'authenticated', 'service_role']) r
    where has_function_privilege(r, 'public.record_account_files(uuid)', 'EXECUTE')),
  'service_role',
  '2h: only the service role may record the files step'
);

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

select * from finish();
rollback;
