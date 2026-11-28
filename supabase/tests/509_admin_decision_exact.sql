-- 509_admin_decision_exact.sql — night 2026-11-28, S5 (20261128040000_admin_decision_exact.sql): an
-- admin decision acts on the exact thing the admin read (Codex audit 2026-11-28: P2-01, P2-02, P2-03,
-- P2-08, P2-09, P3-03).
--   §1 P2-01: a tip's line offers no decision (its job's report line decides the job payment).
--   §2 P2-03: the decision names the card it was read from (its key); a changed card is refused, and
--      the old call without a key refuses everything.
--   §3 P2-08: a job whose issue Brazos decided is not reported again.
--   §4 P2-09: a worker side only when the payout queue would send it; with nothing left, only a close.
--   §5 P3-03: a report names the author of what it quotes.
--   §6 P2-02: an admin never suspends a person he has a hired or started job with.
--
-- THE CAST: Ada and Abe (active admins), Cal (customer), Wes (worker), Ria (worker, the reporter in
-- §5), Zed (nobody has a job with him), and the runner (RLS bypassed): fixtures, the line keys and
-- the ground truth. Everything rolls back.
--
-- FIXTURE SURGERY, DECLARED (each line carries -- SURGERY): the jobs, payments, issue reports, the tip,
-- the message and the review are raw rows by the runner in the shapes the product reaches (503 and 030
-- prove those writers); the money facts (a tip payout waiting, a full and a part refund, no payment
-- row) are set by hand. §3's first decision is resolve_job_dispute run by the runner (the
-- developer's path).
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(35);

create temp table fx (k text primary key, v uuid);
grant select, insert on fx to anon, authenticated, service_role;

select tests.create_user('s5.ada@brazos.test', 'Ada Admin')    as ada \gset
select tests.create_user('s5.abe@brazos.test', 'Abe Admin')    as abe \gset
select tests.create_user('s5.cal@brazos.test', 'Cal Client')   as cal \gset
select tests.create_user('s5.wes@brazos.test', 'Wes Worker')   as wes \gset
select tests.create_user('s5.ria@brazos.test', 'Ria Reporter') as ria \gset
select tests.create_user('s5.zed@brazos.test', 'Zed Nobody')   as zed \gset
update public.profiles set is_admin = true where id in (:'ada', :'abe');

-- A job, its held card payment ($80 + $6 customer fee) and, when asked, an open issue report by the customer.
create or replace function tests.s5_job(p_name text, p_client uuid, p_worker uuid, p_status text, p_issue boolean)
returns uuid language plpgsql as $$
declare
  v_job uuid;
  v_pay uuid;
  v_dispute uuid;
begin
  insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at, arrived_at)        -- SURGERY
  values (p_client, 'S5 ' || p_name, p_worker, p_status::public.job_status,
          case when p_status = 'completed' then now() - interval '1 day' end,
          case when p_status in ('completed', 'in_progress') then now() - interval '26 hours' end)
  returning id into v_job;
  insert into public.payments (job_id, payer_id, payee_id, amount_cents, platform_fee_cents, customer_fee_cents,
                               provider, provider_ref, status)                                           -- SURGERY
  values (v_job, p_client, p_worker, 8000, 800, 600, 'stripe', 'pi_s5_' || lower(p_name), 'held')
  returning id into v_pay;
  if p_issue then
    insert into public.job_disputes (job_id, payment_id, opened_by, reason, details)                     -- SURGERY
    values (v_job, v_pay, p_client, 'not_as_described', 'The shelf in ' || p_name || ' is crooked')
    returning id into v_dispute;
    insert into fx values ('d_' || lower(p_name), v_dispute);
  end if;
  insert into fx values ('j_' || lower(p_name), v_job), ('p_' || lower(p_name), v_pay);
  return v_job;
end $$;

-- The key of a line, read by the runner (admin_attention_lines is no client's door).
create or replace function tests.s5_key(p_job uuid, p_code text) returns text language sql as $$
  select l.key from public.admin_attention_lines() l where l.job_id = p_job and l.code = p_code
$$;

-- ---------------------------------------------------------------------------
-- §1. P2-01: a tip's line offers no decision.
-- ---------------------------------------------------------------------------
select tests.s5_job('T', :'cal', :'wes', 'completed', true) as jt \gset
insert into public.payments (job_id, payer_id, payee_id, kind, amount_cents, platform_fee_cents, customer_fee_cents,
                             provider, provider_ref, status, held_at, release_requested_at, transfer_cents)   -- SURGERY
values (:'jt', :'cal', :'wes', 'tip', 1500, 0, 0, 'stripe', 'pi_s5_tip', 'held', now(), now(), 1500)
returning id as tip \gset
select l.key as ktip from public.admin_attention_lines() l where l.payment_id = :'tip' and l.code = 'transfer_issue_open' \gset

select tests.authenticate_as(:'ada');
select is((select a.cents || ' ' || a.decisions::text || ' ' || coalesce(a.decision_note, '-')
             from public.admin_attention() a where a.payment_id = :'tip' and a.code = 'transfer_issue_open'),
  '1500 {} Decide this on the card of the issue report.',
  '1a: P2-01: the tip''s line (the tip''s amount) offers no decision and says where to decide');
select is((select a.decisions::text from public.admin_attention() a where a.job_id = :'jt' and a.code = 'issue_open'),
  '{customer,worker}', '1b: the job''s report line still decides the job payment');
select throws_ok(format($$ select public.admin_decide_line(%L, %L, 'customer') $$, :'jt', :'ktip'), 'P0001',
  'This card changed since you read it. Read it again before you decide.',
  '1c: a decision sent with the tip line''s key is refused');
select tests.clear_auth();
select is((select coalesce(p.refund_cents, 0) || ' ' || d.status::text
             from public.payments p join public.job_disputes d on d.job_id = p.job_id
            where p.job_id = :'jt' and p.kind = 'job_payment'),
  '0 open', '1d: nothing was refunded and the report stays open');

-- ---------------------------------------------------------------------------
-- §2. P2-03: the decision names the card it was read from.
-- ---------------------------------------------------------------------------
select tests.s5_job('R', :'cal', :'wes', 'completed', true) as jr \gset
select tests.s5_key(:'jr', 'issue_open') as kr1 \gset
-- The customer withdraws the report the admin read and files another one.
select tests.authenticate_as(:'cal');
select public.withdraw_job_dispute((select v from fx where k = 'd_r'));
select id as dr2 from public.open_job_dispute(:'jr', 'damage', 'A window is broken.') \gset
select tests.clear_auth();
select tests.s5_key(:'jr', 'issue_open') as kr2 \gset

select tests.authenticate_as(:'ada');
select throws_ok(format($$ select public.admin_decide_line(%L, %L, 'worker') $$, :'jr', :'kr1'), 'P0001',
  'This card changed since you read it. Read it again before you decide.',
  '2a: P2-03: Pay Worker with the key of the report Ada read is refused after the customer replaced it');
select throws_ok(format($$ select public.admin_decide_issue(%L, 'worker') $$, :'jr'), 'P0001',
  'Update the app to decide this.',
  '2b: the old call (job and side only) decides nothing');
select tests.clear_auth();
select is((select d.status::text || ' ' || (p.release_requested_at is null)::text || ' '
                  || (select count(*) from public.admin_decisions x where x.job_id = :'jr')
             from public.job_disputes d join public.payments p on p.job_id = d.job_id
            where d.id = :'dr2'),
  'open true 0', '2c: the new report stays open, no payout was asked, no decision was recorded');
select tests.authenticate_as(:'ada');
select lives_ok(format($$ select public.admin_decide_line(%L, %L, 'worker') $$, :'jr', :'kr2'),
  '2d: the card read now decides');
select tests.clear_auth();
select is((select (x.report_id = :'dr2')::text || ' ' || x.side || ' ' || x.closed_only::text || ' ' || (x.payment_id = p.id)::text
             from public.admin_decisions x join public.payments p on p.job_id = x.job_id and p.kind = 'job_payment'
            where x.job_id = :'jr'),
  'true worker false true', '2e: the record names the report and the payment that were decided');

-- ---------------------------------------------------------------------------
-- §3. P2-08: a decided job is not reported again.
-- ---------------------------------------------------------------------------
select tests.s5_job('Q', :'cal', :'wes', 'completed', true) as jq \gset
select (public.resolve_job_dispute(:'jq', 'worker', 'Decided by the developer.')).id as q_paid \gset
select tests.authenticate_as(:'cal');
select throws_ok(format($$ select public.open_job_dispute(%L, 'damage', 'The door still sticks.') $$, :'jq'), 'P0001',
  'Brazos already decided an issue on this job, so it cannot be reported again.',
  '3a: P2-08: the customer cannot file again after the decision');
select tests.clear_auth();
select is((select (select count(*) from public.job_disputes d where d.job_id = :'jq' and d.status = 'open') || ' '
                  || exists (select 1 from public.transfers_due t where t.job_id = :'jq')::text),
  '0 true', '3b: no report is open and the awarded payout is still in the payout queue');

-- ---------------------------------------------------------------------------
-- §4. P2-09: only a decision the payout queue can carry out.
-- ---------------------------------------------------------------------------
-- N: refunded in full (outside the app), then reported. O: no payment row. P: a part refund that
-- leaves less than the worker's payout.
select tests.s5_job('N', :'cal', :'wes', 'completed', true) as jn \gset
update public.payments set status = 'refunded', refunded_cents = 8600 where job_id = :'jn';     -- SURGERY
insert into public.jobs (client_id, title, assigned_worker_id, status, completed_at)            -- SURGERY
values (:'cal', 'S5 O', :'wes', 'completed', now() - interval '1 day') returning id as jo \gset
insert into public.job_disputes (job_id, payment_id, opened_by, reason, details)                -- SURGERY
values (:'jo', null, :'cal', 'incomplete', 'Half done') returning id as do_ \gset
select tests.s5_job('P', :'cal', :'wes', 'completed', true) as jp \gset
update public.payments set status = 'partially_refunded', refunded_cents = 2000 where job_id = :'jp'; -- SURGERY
insert into fx values ('j_o', :'jo');
select tests.s5_key(:'jn', 'issue_open') as kn \gset
select tests.s5_key(:'jo', 'issue_open') as ko \gset
select to_jsonb(p) as n_before from public.payments p where p.job_id = :'jn' \gset

select tests.authenticate_as(:'ada');
select is((select string_agg(f.k || ' ' || a.decisions::text || ' ' || coalesce(a.decision_note, '-'), ' | ' order by f.k)
             from public.admin_attention() a join fx f on f.v = a.job_id
            where f.k in ('j_n', 'j_o', 'j_p') and a.code = 'issue_open'),
  'j_n {close} Nothing is left to pay or refund, so the report can only be closed. | '
  'j_o {close} Nothing is left to pay or refund, so the report can only be closed. | '
  'j_p {customer} Part of this payment was already refunded, so the worker cannot be paid in the app.',
  '4a: P2-09: a full refund or no payment offers only a close; a part refund that leaves less than the payout drops the worker');
select throws_ok(format($$ select public.admin_decide_line(%L, %L, 'worker') $$, :'jn', :'kn'), 'P0001',
  'This decision is not open for this job now. Reload the list.',
  '4b: Pay Worker on a payment refunded in full is refused');
select throws_ok(format($$ select public.admin_decide_line(%L, %L, 'customer') $$, :'jn', :'kn'), 'P0001',
  'This decision is not open for this job now. Reload the list.',
  '4c: … so is Refund Customer: the money is back already');
select lives_ok(format($$ select public.admin_decide_line(%L, %L, 'close') $$, :'jn', :'kn'),
  '4d: the close is accepted');
select lives_ok(format($$ select public.admin_decide_line(%L, %L, 'close') $$, :'jo', :'ko'),
  '4e: … also with no payment row');
select tests.clear_auth();
select is((select (to_jsonb(p) = :'n_before'::jsonb)::text from public.payments p where p.job_id = :'jn'),
  'true', '4f: the close touched no payment row');
select is((select string_agg(f.k || ' ' || d.status::text || ' ' || d.resolution_note || ' ' || x.side || ' ' || x.closed_only::text
                             || ' ' || (x.report_id = d.id)::text || ' '
                             || coalesce((x.payment_id = (select v from fx where k = 'p_n'))::text, 'none'), ' | ' order by f.k)
             from fx f join public.job_disputes d on d.job_id = f.v join public.admin_decisions x on x.job_id = f.v
            where f.k in ('j_n', 'j_o')),
  'j_n resolved Closed in the app by a Brazos admin. No money moved. customer true true true | '
  'j_o resolved Closed in the app by a Brazos admin. No money moved. customer true true none',
  '4g: the report is closed with a note that says no money moved, and the record marks it a close (closed_only)');

-- ---------------------------------------------------------------------------
-- §5. P3-03: a report names the author of what it quotes.
-- ---------------------------------------------------------------------------
select tests.s5_job('C', :'cal', :'ria', 'in_progress', false) as jc \gset
insert into public.messages (job_id, sender_id, content) values (:'jc', :'cal', 'Please come at nine.')  -- SURGERY
returning id as msg \gset
insert into public.reviews (job_id, reviewer_id, reviewee_id, rating, comment)                    -- SURGERY
values (:'jq', :'cal', :'wes', 2, 'Late and messy.') returning id as rev \gset
insert into public.jobs (client_id, title, status) values (:'cal', 'S5 L', 'open')                  -- SURGERY
returning id as jl \gset

select tests.authenticate_as(:'ria');
select throws_ok(format($$ insert into public.reports (reporter_id, reported_id, job_id, reason, subject_kind, subject_id)
                           values (%L, %L, %L, 'harassment', 'message', %L) $$, :'ria', :'wes', :'jc', :'msg'), 'P0001',
  'This could not be reported. Reload and try again.',
  '5a: P3-03: a report that pairs Cal''s message with Wes is refused');
select lives_ok(format($$ insert into public.reports (reporter_id, reported_id, job_id, reason, subject_kind, subject_id)
                          values (%L, %L, %L, 'harassment', 'message', %L) $$, :'ria', :'cal', :'jc', :'msg'),
  '5b: the same message reported with its author is accepted');
select throws_ok(format($$ insert into public.reports (reporter_id, reported_id, reason, subject_kind, subject_id)
                           values (%L, %L, 'inappropriate', 'review', %L) $$, :'ria', :'wes', :'rev'), 'P0001',
  'This could not be reported. Reload and try again.',
  '5c: a review reported with the person it is about, not its writer, is refused');
select lives_ok(format($$ insert into public.reports (reporter_id, reported_id, reason, subject_kind, subject_id)
                          values (%L, %L, 'inappropriate', 'review', %L) $$, :'ria', :'cal', :'rev'),
  '5d: a review reported with its writer is accepted, though Ria cannot read the review row (as ProfileReviewsScreen sends it)');
select throws_ok(format($$ insert into public.reports (reporter_id, reported_id, job_id, reason, subject_kind, subject_id)
                           values (%L, %L, %L, 'scam', 'job', %L) $$, :'ria', :'wes', :'jl', :'jl'), 'P0001',
  'This could not be reported. Reload and try again.',
  '5e: a job reported with someone other than its customer is refused');
select lives_ok(format($$ insert into public.reports (reporter_id, reported_id, job_id, reason, subject_kind, subject_id)
                          values (%L, %L, %L, 'scam', 'job', %L) $$, :'ria', :'cal', :'jl', :'jl'),
  '5f: a job reported with its customer is accepted (as JobDetailScreen sends it)');
select lives_ok(format($$ insert into public.reports (reporter_id, reported_id, reason, subject_kind, subject_id)
                          values (%L, %L, 'other', 'profile', %L) $$, :'ria', :'wes', :'wes'),
  '5g: a profile reported with its own person is accepted; a report about a person alone is unchanged');
select throws_ok(format($$ insert into public.reports (reporter_id, reported_id, reason, subject_kind, subject_id)
                           values (%L, %L, 'other', 'profile', %L) $$, :'ria', :'cal', :'wes'), 'P0001',
  'This could not be reported. Reload and try again.',
  '5g2: a profile reported with another person is refused');
select lives_ok(format($$ insert into public.reports (reporter_id, reported_id, reason) values (%L, %L, 'other') $$, :'ria', :'wes'),
  '5g3: a report about a person alone (no subject) is accepted');
-- S6b (Gemini review): the job a report names is the job of what it quotes.
select throws_ok(format($$ insert into public.reports (reporter_id, reported_id, job_id, reason, subject_kind, subject_id)
                           values (%L, %L, %L, 'harassment', 'message', %L) $$, :'ria', :'cal', :'jl', :'msg'), 'P0001',
  'This could not be reported. Reload and try again.',
  '5i: a message reported under another job is refused');
select throws_ok(format($$ insert into public.reports (reporter_id, reported_id, job_id, reason, subject_kind, subject_id)
                           values (%L, %L, %L, 'scam', 'job', %L) $$, :'ria', :'cal', :'jc', :'jl'), 'P0001',
  'This could not be reported. Reload and try again.',
  '5j: a job reported under another job is refused');
select throws_ok(format($$ insert into public.reports (reporter_id, reported_id, job_id, reason, subject_kind, subject_id)
                           values (%L, %L, %L, 'other', 'review', %L) $$, :'ria', :'cal', :'jc', :'rev'), 'P0001',
  'This could not be reported. Reload and try again.',
  '5k: a review reported under another job is refused');
select tests.clear_auth();
select is((select count(*) from public.reports r where r.reporter_id = :'ria'), 5::bigint,
  '5h: the refused reports wrote nothing');

-- ---------------------------------------------------------------------------
-- §6. P2-02: an admin never suspends a person he has a hired or started job with.
-- ---------------------------------------------------------------------------
select tests.s5_job('K', :'ada', :'wes', 'in_progress', false) as jk \gset
select tests.s5_job('M', :'cal', :'abe', 'assigned', false) as jm \gset
select tests.authenticate_as(:'ada');
select throws_ok(format($$ select public.ban_user(%L) $$, :'wes'), 'P0001',
  'You have an unfinished job with this person, so you cannot suspend them. Cancel your job with them first.',
  '6a: P2-02: Ada, the customer of Wes''s started job, cannot suspend Wes');
select tests.authenticate_as(:'abe');
select throws_ok(format($$ select public.ban_user(%L) $$, :'cal'), 'P0001',
  'You have an unfinished job with this person, so you cannot suspend them. Cancel your job with them first.',
  '6b: Abe, the hired worker on Cal''s job, cannot suspend Cal');
select tests.clear_auth();
select is((select string_agg(f.k || ' ' || j.status::text || ' ' || coalesce(p.refund_cents, 0) || ' '
                             || (select coalesce(pr.banned, false) from public.profiles pr
                                  where pr.id = case f.k when 'j_k' then :'wes'::uuid else :'cal'::uuid end)::text,
                             ' | ' order by f.k)
             from fx f join public.jobs j on j.id = f.v join public.payments p on p.job_id = j.id
            where f.k in ('j_k', 'j_m')),
  'j_k in_progress 0 false | j_m assigned 0 false',
  '6c: nothing was cancelled, refunded or suspended');
select tests.authenticate_as(:'ada');
select lives_ok(format($$ select public.ban_user(%L) $$, :'zed'),
  '6d: Ada still suspends a person she has no job with');
select tests.clear_auth();

select * from finish();
rollback;
