-- 511_start_finish_release.sql — night 2026-11-28, S6 (20261128050000_start_finish_release.sql): a job's
-- start, its completion and the release of its money are real facts, each recorded once by the person
-- who has the right, and each party's screen says exactly that fact.
--   §A root A: a customer suspended before approving: no automatic release, a line on the owner's
--      list that an admin decides in the app (pay the worker or refund the customer); a notice
--      skipped for a suspended customer is not "told".
--
-- THE CAST: Ada (active admin), Cal and Cid (customers; Cal is suspended), Wes (worker), and the
-- runner (RLS bypassed): fixtures and the ground truth. Everything rolls back.
--
-- FIXTURE SURGERY, DECLARED (each line carries -- SURGERY): the jobs, payments and notices are raw rows
-- by the runner in the shapes the product reaches (490, 503 and 509 prove those writers); the
-- suspension is profiles.banned set by hand (ban_user leaves a completed job alone: 472 proves it).
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(10);

select tests.create_user('s6.ada@brazos.test', 'Ada Admin')  as ada \gset
select tests.create_user('s6.cal@brazos.test', 'Cal Client') as cal \gset
select tests.create_user('s6.cid@brazos.test', 'Cid Client') as cid \gset
select tests.create_user('s6.wes@brazos.test', 'Wes Worker') as wes \gset
update public.profiles set is_admin = true where id = :'ada';

-- A completed job (completed p_hours ago, its customer told 73 hours ago) and its held card payment.
create or replace function tests.s6_done(p_name text, p_client uuid, p_worker uuid, p_hours integer)
returns uuid language plpgsql as $$
declare
  v_job uuid;
begin
  insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at, arrived_at, completion_told_at)   -- SURGERY
  values (p_client, 'S6 ' || p_name, p_worker, 'completed', now() - make_interval(hours => p_hours),
          now() - make_interval(hours => p_hours + 2), now() - interval '73 hours')
  returning id into v_job;
  insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents,
                               provider, provider_ref, status, held_at)                                  -- SURGERY
  values (v_job, p_client, p_worker, 8000, 800, 600, 'stripe', 'pi_s6_' || lower(p_name), 'held', now() - interval '5 days');
  return v_job;
end $$;

-- ---------------------------------------------------------------------------
-- §A. A customer suspended before approving.
-- ---------------------------------------------------------------------------
select tests.s6_done('A pay', :'cal', :'wes', 80)  as ja \gset
select tests.s6_done('A refund', :'cal', :'wes', 200) as jb \gset
select tests.s6_done('A control', :'cid', :'wes', 80) as jc \gset
update public.profiles set banned = true where id = :'cal';   -- SURGERY: Cal is suspended

select is(public.auto_approval_deadline(:'ja'), null::timestamptz,
  'A1: a suspended customer''s completed, held payment has no automatic deadline');
select isnt(public.auto_approval_deadline(:'jc'), null::timestamptz,
  'A2: control: an active customer''s does');
select public.auto_release_due_payments() as released \gset
select is((select coalesce(release_reason, 'none') from public.payments where job_id = :'ja'), 'none',
  'A3: the sweep asks for nothing on it');
select is((select string_agg(code || ':' || finish, ',' order by code) from public.payment_attention
            where job_id in (:'ja', :'jb')),
  'customer_suspended_held:app,customer_suspended_held:app',
  'A4: each is one line on the owner''s list, decided in the app (not payout_not_automatic after 7 days)');

select tests.authenticate_as(:'ada');
select is((select decisions from public.admin_attention() where job_id = :'ja' and code = 'customer_suspended_held'),
  array['customer', 'worker'],
  'A5: the admin may pay the worker or refund the customer');
select tests.clear_auth();
select l.key as ka from public.admin_attention_lines() l where l.job_id = :'ja' and l.code = 'customer_suspended_held' \gset
select l.key as kb from public.admin_attention_lines() l where l.job_id = :'jb' and l.code = 'customer_suspended_held' \gset
select tests.authenticate_as(:'ada');
select lives_ok(format($$ select public.admin_decide_line(%L, %L, 'worker') $$, :'ja', :'ka'),
  'A6: the admin pays the worker');
select lives_ok(format($$ select public.admin_decide_line(%L, %L, 'customer') $$, :'jb', :'kb'),
  'A7: the admin refunds the customer');
select tests.clear_auth();
select is((select release_reason || ':' || transfer_cents::text from public.payments where job_id = :'ja'),
  'dispute_resolved:7200', 'A8: the worker''s payout is asked for (the agreed price less the worker fee)');
select is((select (refund_cents = charge_amount_cents)::text || ':' || refund_reason from public.payments where job_id = :'jb'),
  'true:dispute_refund', 'A9: the whole charge is refunded to the customer');

-- A notice skipped because the customer is suspended tells nobody.
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)                    -- SURGERY
values (:'cal', 'S6 A notice', :'wes', 'completed', now()) returning id as jn \gset
insert into public.notification_outbox (recipient_id, category, type, title, body, data, status)          -- SURGERY
values (:'cal', 'jobs', 'job_completed', 'probe', 'probe', jsonb_build_object('jobId', :'jn'), 'skipped');
select is((select completion_told_at from public.jobs where id = :'jn'), null::timestamptz,
  'A10: a completion notice skipped for a suspended customer is not "told"');

select * from finish();
rollback;
