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
select plan(9);

create temp table fx (k text primary key, v uuid);
grant select, insert on fx to anon, authenticated, service_role;

select tests.create_user('pd.olive@brazos.test', 'Olive Owner')    as olive \gset
select tests.create_user('pd.wade@brazos.test',  'Wade Worker')    as wade  \gset
select tests.create_user('pd.bea@brazos.test',   'Bea Bidder')     as bea   \gset
select tests.create_user('pd.stu@brazos.test',   'Stu Stranger')   as stu   \gset
insert into public.jobs (client_id, title, status, assigned_worker_id) values (:'olive', 'PD running', 'in_progress', :'wade')
  returning id as j_run \gset
insert into public.jobs (client_id, title, status, assigned_worker_id) values (:'olive', 'PD assigned', 'assigned', :'wade')
  returning id as j_asg \gset
insert into fx values ('olive', :'olive'), ('wade', :'wade'), ('bea', :'bea'), ('stu', :'stu'),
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

select * from finish();
rollback;
