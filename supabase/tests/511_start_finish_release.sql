-- 511_start_finish_release.sql — night 2026-11-28, S6 (20261128050000_start_finish_release.sql): a job's
-- start, its completion and the release of its money are real facts, each recorded once by the person
-- who has the right, and each party's screen says exactly that fact.
--   §A root A: a customer suspended before approving: no automatic release, a line on the owner's
--      list that an admin decides in the app (pay the worker or refund the customer); a notice
--      skipped for a suspended customer is not "told".
--   §C root C: the cancel keeps the fee the confirm showed; no approval while payments are paused; the
--      facts beside the payment row (an issue can still be reported, a card dispute, the net payout),
--      each as the server holds it.
--   §B root B: a completion photo is never an empty entry.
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
select plan(54);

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
select is((select coalesce(release_reason, 'none') from public.payments where job_id = :'jc'), 'auto_approved',
  'A3b: control: the same sweep approved the active customer''s job');
select is((select string_agg(code || ':' || finish, ',' order by code) from public.payment_attention
            where job_id in (:'ja', :'jb')),
  'customer_suspended_held:app,customer_suspended_held:app',
  'A4: each is one line on the owner''s list, decided in the app (not payout_not_automatic after 7 days)');

select tests.authenticate_as(:'ada');
select is((select decisions from public.admin_attention() where job_id = :'ja' and code = 'customer_suspended_held'),
  array['customer', 'worker'],
  'A5: the admin may pay the worker or refund the customer');
select tests.authenticate_as(:'wes');
select is((public.job_payment_facts(:'ja')) ->> 'review_hold', 'true',
  'A5b: the worker reads that the payment waits for a Brazos review (not why)');
select is((public.job_payment_facts(:'jc')) ->> 'review_hold', 'false', 'A5c: control: an active customer''s job');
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

-- A refund of the charge failed before: the payout queue never sends the worker's payout, so no Pay Worker.
select tests.s6_done('A failed refund', :'cal', :'wes', 10) as jf \gset
insert into public.payment_refund_failures (refund_ref, payment_id, amount_cents, failure_reason)           -- SURGERY
values ('re_s6_af', (select id from public.payments where job_id = :'jf'), 8600, 'expired_or_canceled_card');
select tests.authenticate_as(:'ada');
select is((select decisions from public.admin_attention() where job_id = :'jf' and code = 'customer_suspended_held'),
  array['customer'], 'A9b: a recorded refund failure: the admin may refund the customer, not pay the worker');
select is((select decision_note from public.admin_attention() where job_id = :'jf' and code = 'customer_suspended_held'),
  'The app will not send this payout by itself, because refunds on this payment, or a refund that failed, may leave less than the payout. The app cannot tell the exact amount left. Ask your developer.',
  'A9c: … and the note says why');
select tests.clear_auth();

-- A notice skipped because the customer is suspended tells nobody.
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)                    -- SURGERY
values (:'cal', 'S6 A notice', :'wes', 'completed', now()) returning id as jn \gset
insert into public.notification_outbox (recipient_id, category, type, title, body, data, status)          -- SURGERY
values (:'cal', 'jobs', 'job_completed', 'probe', 'probe', jsonb_build_object('jobId', :'jn'), 'skipped');
select is((select completion_told_at from public.jobs where id = :'jn'), null::timestamptz,
  'A10: a completion notice skipped for a suspended customer is not "told"');

-- A decision with no report row settles the payment too; a payment refunded in full holds nothing.
update public.profiles set banned = false where id = :'cal';                    -- SURGERY: Cal is unsuspended
delete from public.banned_phones where banned_profile_id = :'cal';              -- SURGERY: as unban_user does
select tests.s6_done('A refunded', :'cid', :'wes', 10) as jr \gset
update public.payments set status = 'refunded', refunded_cents = charge_amount_cents where job_id = :'jr';    -- SURGERY
select tests.s6_done('A part', :'cid', :'wes', 10) as jp \gset
update public.payments set status = 'partially_refunded', refunded_cents = 2000 where job_id = :'jp';         -- SURGERY
select tests.authenticate_as(:'cal');
select is((public.job_payment_facts(:'ja')) ->> 'issue_reportable', 'false',
  'A11: Brazos paid the worker with no report on the job: the customer cannot report it afterwards');
select throws_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'ja'),
  'P0001', 'Brazos already decided an issue on this job, so it cannot be reported again.',
  'A12: … as open_job_dispute says');
select throws_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'jb'),
  'P0001', 'Brazos already decided an issue on this job, so it cannot be reported again.',
  'A13: nor the job Brazos refunded with no report');
select tests.authenticate_as(:'cid');
select throws_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'jr'),
  'P0001', 'This payment was already refunded, so an issue can no longer be reported.',
  'A14: a payment refunded in full: no report');
select is((public.job_payment_facts(:'jp')) ->> 'issue_reportable', 'true',
  'A15: control: a part refund leaves the rest reportable');
select tests.clear_auth();

-- ---------------------------------------------------------------------------
-- §C. The server keeps what the screen showed; the screen reads the server's fact.
-- ---------------------------------------------------------------------------
-- A hired job with no date and its held card payment, in the status asked.
create or replace function tests.s6_hired(p_name text, p_client uuid, p_worker uuid, p_status text)
returns uuid language plpgsql as $$
declare
  v_job uuid;
begin
  insert into public.jobs (client_id, title, assigned_worker_id, status)                               -- SURGERY
  values (p_client, 'S6 ' || p_name, p_worker, p_status::public.job_status)
  returning id into v_job;
  insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents,
                               provider, provider_ref, status, held_at)                                  -- SURGERY
  values (v_job, p_client, p_worker, 8000, 800, 600, 'stripe', 'pi_s6_' || replace(lower(p_name), ' ', '_'), 'held', now());
  return v_job;
end $$;

-- The worker started while the customer's confirm said "free" (an undated job is free until it starts).
select tests.s6_hired('C started', :'cid', :'wes', 'in_progress') as jc1 \gset
select tests.s6_hired('C limit', :'cid', :'wes', 'in_progress') as jc2 \gset
select tests.s6_hired('C nolimit', :'cid', :'wes', 'in_progress') as jc3 \gset
select tests.s6_hired('C free', :'cid', :'wes', 'assigned') as jc4 \gset
select public.cancellation_fee_cents(:'jc2', 8000) as fee \gset
select tests.authenticate_as(:'cid');
select throws_ok(format($$ select public.cancel_job_within_fee(%L, 0) $$, :'jc1'),
  'P0001', 'The cancellation fee changed since you opened this. Check the new amount and confirm again.',
  'C1: a fee above the one the confirm showed is refused');
select lives_ok(format($$ select public.cancel_job_within_fee(%L, %s) $$, :'jc2', :'fee'),
  'C2: the fee the confirm showed is accepted');
select lives_ok(format($$ select public.cancel_job_within_fee(%L, null) $$, :'jc3'),
  'C3: a confirm that named no figure sends no limit');
select lives_ok(format($$ select public.cancel_job_within_fee(%L, 0) $$, :'jc4'),
  'C4: a free cancel with limit 0');
select tests.clear_auth();
select is((select j.status::text || ':' || coalesce(p.refund_cents, 0)::text || ':' || coalesce(p.release_reason, 'none')
             from public.jobs j join public.payments p on p.job_id = j.id where j.id = :'jc1'),
  'in_progress:0:none', 'C5: the refused cancel left the job and its payment as they were');
select is((select string_agg(j.title || ':' || j.status::text || ':' || coalesce(p.transfer_cents, 0)::text, ',' order by j.title)
             from public.jobs j join public.payments p on p.job_id = j.id where j.id in (:'jc2', :'jc3', :'jc4')),
  format('S6 C free:cancelled:0,S6 C limit:cancelled:%s,S6 C nolimit:cancelled:%s', :'fee', :'fee'),
  'C6: the accepted cancels took the fee the server decides (none on the free one)');

-- No approval while payments are paused.
select tests.s6_done('C paused', :'cid', :'wes', 10) as jc5 \gset
update public.app_config set value = 'false'::jsonb where key = 'paymentsEnabled';   -- SURGERY: the owner pauses payments
select tests.authenticate_as(:'cid');
select throws_ok(format($$ select public.release_job_payment(%L) $$, :'jc5'),
  'P0001', 'Payments are paused right now. Please try again shortly.',
  'C7: the customer cannot approve while payments are paused');
select tests.clear_auth();
select is((select release_requested_at from public.payments where job_id = :'jc5'), null::timestamptz,
  'C8: … and nothing was asked');
update public.app_config set value = 'true'::jsonb where key = 'paymentsEnabled';   -- SURGERY: resumed
select tests.authenticate_as(:'cid');
select lives_ok(format($$ select public.release_job_payment(%L) $$, :'jc5'), 'C9: resumed, the approval goes through');
select tests.clear_auth();
update public.app_config set value = 'false'::jsonb where key = 'paymentsEnabled';   -- SURGERY: paused again
select tests.authenticate_as(:'cid');
select lives_ok(format($$ select public.release_job_payment(%L) $$, :'jc5'), 'C10: paused, a repeat still returns the row');
select tests.clear_auth();
update public.app_config set value = 'true'::jsonb where key = 'paymentsEnabled';    -- SURGERY: resumed

-- The customer's own approval settles it: no report after it.
select tests.authenticate_as(:'cid');
select is((public.job_payment_facts(:'jc5')) ->> 'issue_reportable', 'false',
  'C10b: the customer approved: no report is offered');
select throws_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'jc5'),
  'P0001', 'You approved this work, so an issue can no longer be reported.',
  'C10c: … as open_job_dispute says');
select tests.clear_auth();

-- An issue can still be reported after an automatic approval, until the transfer starts.
select tests.s6_done('C auto', :'cid', :'wes', 10) as jc6 \gset
update public.payments set release_requested_at = now(), release_reason = 'auto_approved', transfer_cents = 7200
 where job_id = :'jc6';   -- SURGERY: the automatic approval asked for the payout
select tests.authenticate_as(:'cid');
select is((public.job_payment_facts(:'jc6')) ->> 'issue_reportable', 'true',
  'C11: approved automatically, no transfer begun: the customer can still report an issue');
select tests.authenticate_as(:'wes');
select is((public.job_payment_facts(:'jc6')) ->> 'issue_reportable', 'false', 'C12: the worker cannot report one');
select tests.clear_auth();
update public.payments set transfer_sent_attempt = transfer_attempts where job_id = :'jc6';   -- SURGERY: the drain began the send
select tests.authenticate_as(:'cid');
select is((public.job_payment_facts(:'jc6')) ->> 'issue_reportable', 'false', 'C13: a transfer begun: no longer');
select throws_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'jc6'),
  'P0001', 'This payment is already on its way to the worker and can no longer be held',
  'C14: … as open_job_dispute says');
select tests.clear_auth();

-- A job whose issue Brazos decided.
select tests.s6_done('C decided', :'cid', :'wes', 10) as jc7 \gset
insert into public.job_disputes (job_id, payment_id, opened_by, reason, status, resolved_at)                 -- SURGERY
values (:'jc7', (select id from public.payments where job_id = :'jc7'), :'cid', 'other', 'resolved', now());
select tests.authenticate_as(:'cid');
select is((public.job_payment_facts(:'jc7')) ->> 'issue_reportable', 'false', 'C15: an issue Brazos decided: none again');
select throws_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'jc7'),
  'P0001', 'Brazos already decided an issue on this job, so it cannot be reported again.',
  'C16: … as open_job_dispute says');
select tests.clear_auth();

-- A withdrawal after the review window is final; inside it, a new report is accepted.
-- C window was told 73 hours ago (s6_done): its window has ended.
select tests.s6_done('C window', :'cid', :'wes', 10) as jc9 \gset
select tests.s6_done('C open window', :'cid', :'wes', 10) as jc10 \gset
update public.jobs set completion_told_at = now() where id = :'jc10';      -- SURGERY: told just now
select tests.authenticate_as(:'cid');
select (public.open_job_dispute(:'jc9', 'other')).id as d9 \gset
select (public.withdraw_job_dispute(:'d9')).status as w9 \gset
select throws_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'jc9'),
  'P0001', 'The time to report an issue on this job has ended.',
  'C16b: withdrawn after the window: no new report');
select is((public.job_payment_facts(:'jc9')) ->> 'issue_reportable', 'false', 'C16c: … and none is offered');
select (public.open_job_dispute(:'jc10', 'other')).id as d10 \gset
select (public.withdraw_job_dispute(:'d10')).status as w10 \gset
select lives_ok(format($$ select public.open_job_dispute(%L, 'other') $$, :'jc10'),
  'C16d: control: withdrawn inside the window, a new report is accepted');
select tests.clear_auth();

-- A card dispute, open then lost; the payout after a part reversal.
select tests.s6_done('C card', :'cid', :'wes', 10) as jc8 \gset
insert into public.payment_disputes (dispute_ref, payment_id, amount_cents, status)                          -- SURGERY
values ('dp_s6_c8', (select id from public.payments where job_id = :'jc8'), 3000, 'needs_response');
select tests.authenticate_as(:'cid');
select is((public.job_payment_facts(:'jc8')) ->> 'card_dispute', 'open', 'C17: a card dispute the bank has not closed');
select tests.clear_auth();
update public.payment_disputes set status = 'lost', closed_at = now() where dispute_ref = 'dp_s6_c8';        -- SURGERY
select tests.authenticate_as(:'wes');
select is((public.job_payment_facts(:'jc8')) ->> 'card_dispute', 'lost', 'C18: lost, for either party');
select is((public.job_payment_facts(:'jc8')) ->> 'net_transferred_cents', null, 'C19: no transfer yet: no net');
select tests.clear_auth();
insert into public.payment_transfers (transfer_ref, payment_id, amount_cents, reversed_cents)                -- SURGERY
values ('tr_s6_c8', (select id from public.payments where job_id = :'jc8'), 7200, 2000);
select tests.authenticate_as(:'wes');
select is((public.job_payment_facts(:'jc8')) ->> 'net_transferred_cents', '5200', 'C20: the payout less what was taken back');
select tests.authenticate_as(:'ada');
select throws_ok(format($$ select public.job_payment_facts(%L) $$, :'jc8'), 'P0001', 'Job not found',
  'C21: nobody else reads them');
select tests.authenticate_anon();
select throws_ok(format($$ select public.job_payment_facts(%L) $$, :'jc8'), '42501', 'permission denied for function job_payment_facts',
  'C22: not without signing in');
select tests.clear_auth();

-- A worker's no-show claim under an open card dispute: no decision pays the worker (as the other worker branches).
insert into public.jobs (client_id, title, assigned_worker_id, status, cancel_reason, cancelled_at)          -- SURGERY
values (:'cid', 'S6 C no-show card', :'wes', 'cancelled', 'customer_no_show', now()) returning id as jn2 \gset
insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents,
                             provider, provider_ref, status, held_at, chargeback_at)                          -- SURGERY
values (:'jn2', :'cid', :'wes', 8000, 800, 600, 'stripe', 'pi_s6_c_ns_card', 'held', now(), now());
insert into public.job_disputes (job_id, payment_id, opened_by, reason)                                        -- SURGERY
values (:'jn2', (select id from public.payments where job_id = :'jn2'), :'wes', 'no_show');
select throws_ok(format($$ select public.resolve_job_dispute(%L, 'worker') $$, :'jn2'),
  'P0001', 'This payment is under review by the card issuer and cannot be released',
  'C23: a no-show claim is not decided for the worker while a card dispute is open');
select is((select status::text from public.job_disputes where job_id = :'jn2'), 'open', 'C24: … and the claim stays open');

-- ---------------------------------------------------------------------------
-- §B. The fact is real: a completion photo is never an empty entry.
-- ---------------------------------------------------------------------------
select tests.s6_hired('B empty', :'cid', :'wes', 'in_progress') as jb1 \gset
select tests.authenticate_as(:'wes');
select throws_ok(format($$ select public.transition_job_status(%L, 'completed', '[""]'::jsonb) $$, :'jb1'),
  'P0001', 'A completion photo cannot be empty', 'B1: an empty photo entry does not complete the job');
select throws_ok(format($$ select public.transition_job_status(%L, 'completed', '["https://example.com/s6-b.jpg", "   "]'::jsonb) $$, :'jb1'),
  'P0001', 'A completion photo cannot be empty', 'B2: nor does a blank one beside a real one');
select throws_ok(format($$ select public.transition_job_status(%L, 'completed', '["\t"]'::jsonb) $$, :'jb1'),
  'P0001', 'A completion photo cannot be empty', 'B2b: nor a tab');
select throws_ok(format($$ select public.transition_job_status(%L, 'completed', '[" \n"]'::jsonb) $$, :'jb1'),
  'P0001', 'A completion photo cannot be empty', 'B2c: nor a no-break space and a new line');
select is((public.transition_job_status(:'jb1', 'completed', '["https://example.com/s6-b.jpg"]'::jsonb)).status::text, 'completed',
  'B3: control: a photo reference completes it');
select tests.clear_auth();

select * from finish();
rollback;
