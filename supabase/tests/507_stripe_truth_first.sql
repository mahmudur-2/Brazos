-- 507_stripe_truth_first.sql — night run 2026-11-28, S1 (Codex P1-03, P1-05 = P8-01; R1). Proves
-- 20261128020000_stripe_truth_first.sql: begin_job_payment and begin_tip_payment never void a row whose
-- PaymentIntent may still take money and make no new row while one lives; they refuse with
-- 'earlier_payment_open' and that row's id, so create-payment asks Stripe first (its own proof:
-- tests/createPaymentResume.test.mjs). R1: the expiry task leaves a row with an intent to the cancel
-- queue, which voids it only on a proven cancel.
--
--   B1  an expired unfunded job row with an intent: refused, the row stays unfunded, no row added
--   B2  the agreed amount changed after the intent exists: the same; B2c (S1b): before any intent
--       exists, the row is voided and a new row made at the new amount, never rewritten in place
--   B3  a tip row with an intent, another amount, or its time ended: the same
--   B4  a voided row whose intent's cancel is not proven (intents_to_cancel), job and tip: the same
--   B5  after the proven cancel (payment_intent.canceled, then record_intent_cancel): a new row;
--       a proven success holds the row instead
--   B6  S1b: a live row inside its window is not resumed either while such a voided row is queued
--   C   controls: no intent (void and a new row, as before); same amount inside the window (resumed)
--   R1  the sweeper skips a row with an intent; intents_to_cancel offers it; an unproven answer moves
--       it to the back, and 1 day unproven lists it (cancel_unconfirmed); a proven cancel voids it
--   R0  the pins of what the file wrote besides the two begin functions (those are pinned in 475): the
--       migration scan stops a DO block, so the order rule lives here; a later file that restates one
--       re-derives from 20261128020000 and changes its pin on purpose
--
-- THE CAST: a customer, a worker, the runner (RLS bypassed; the stand-in for create-payment's and the
-- drain's service calls). FIXTURE SURGERY, DECLARED: funding_due_at moved into the past (the 24-hour
-- window cannot be waited out), jobs.final_amount_cents changed (B2, B2c), in B4 two rows voided by hand
-- (a row voided before this file, or by close-unpaid-hires, which voids without a read), in B6 the final
-- stamp taken back from two cancelled rows (a row voided unread before this file), and in R1e2 the first
-- unproven answer moved a day back (payment_intent_checks). Everything rolls back.
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(34);

create temp table fx (k text primary key, v uuid);
grant select, insert on fx to anon, authenticated;

select tests.create_user('st.customer@brazos.test', 'Stella Customer') as customer \gset
select tests.create_user('st.worker@brazos.test',   'Stan Worker')     as worker   \gset
insert into fx values ('customer', :'customer'), ('worker', :'worker');

-- A provider fact as the webhook (or the drain's re-read) stores it, applied by the runner.
create or replace function tests.st_event(p_id text, p_type text, p_object jsonb) returns jsonb language plpgsql as $$
begin
  insert into public.payment_events (id, type, payload)
  values (p_id, p_type, jsonb_build_object('id', p_id, 'type', p_type, 'data', jsonb_build_object('object', p_object)));
  return public.apply_payment_event(p_id);
end $$;

-- Hire at $50; nothing paid yet. Returns the job id.
create or replace function tests.st_hire(p_title text) returns uuid language plpgsql as $$
declare
  v_customer uuid := (select v from fx where k = 'customer');
  v_worker   uuid := (select v from fx where k = 'worker');
  v_job uuid;
  v_offer uuid;
begin
  perform tests.clear_auth();
  update public.rate_counters set hits = 0 where user_id in (v_customer, v_worker);
  perform tests.authenticate_as(v_customer);
  select (public.create_job(
    p_title := p_title, p_description := 'Stripe truth probe row, rolled back',
    p_category := 'other', p_location := 'Probe Area',
    p_budget_min_cents := 5000, p_budget_max_cents := 5000, p_address_line := '5 Proof Way'
  )).id into v_job;
  perform tests.authenticate_as(v_worker);
  v_offer := public.create_offer(p_amount_cents := 5000, p_job_id := v_job, p_message := 'Stripe truth bid');
  perform tests.authenticate_as(v_customer);
  perform public.accept_offer(v_offer);
  perform tests.clear_auth();
  return v_job;
end $$;

-- The customer begins (a job payment, or a tip of p_tip cents): 'row <id>', or the refusal as
-- 'refused <hint> <detail>: <message>'.
create or replace function tests.st_begin(p_job uuid, p_tip integer default null) returns text language plpgsql as $$
declare
  v_customer uuid := (select v from fx where k = 'customer');
  v_id uuid;
  v_msg text;
  v_hint text;
  v_detail text;
begin
  perform tests.authenticate_as(v_customer);
  if p_tip is null then
    v_id := (public.begin_job_payment(p_job)).id;
  else
    v_id := (public.begin_tip_payment(p_job, p_tip)).id;
  end if;
  perform tests.clear_auth();
  return 'row ' || v_id;
exception when others then
  get stacked diagnostics v_msg = message_text, v_hint = pg_exception_hint, v_detail = pg_exception_detail;
  perform tests.clear_auth();
  return 'refused ' || coalesce(v_hint, '') || ' ' || coalesce(v_detail, '') || ': ' || v_msg;
end $$;

-- The customer begins and create-payment attaches the intent it made. Returns the row id.
create or replace function tests.st_checkout(p_job uuid, p_tip integer default null) returns uuid language plpgsql as $$
declare v_pid uuid;
begin
  v_pid := substr(tests.st_begin(p_job, p_tip), 5)::uuid;
  perform public.attach_provider_ref(v_pid, 'pi_st_' || left(md5(v_pid::text), 12));
  return v_pid;
end $$;

create or replace function tests.st_refused(p_pid uuid) returns text language sql as $$
  select 'refused earlier_payment_open ' || p_pid::text || ': An earlier payment on this job is still open. Try again in a moment.'
$$;

create or replace function tests.st_queued(p_pid uuid) returns boolean language sql as $$
  select exists (select 1 from public.intents_to_cancel q where q.id = p_pid)
$$;

-- The proven cancel, as create-payment or the drain records it: the fact, then the final stamp.
create or replace function tests.st_cancelled(p_pid uuid) returns boolean language plpgsql as $$
declare v_ref text := (select provider_ref from public.payments where id = p_pid);
begin
  perform tests.st_event('process-settlements:reread:' || v_ref || ':canceled:0', 'payment_intent.canceled',
    jsonb_build_object('id', v_ref, 'object', 'payment_intent', 'status', 'canceled', 'amount_received', 0));
  return public.record_intent_cancel(p_pid, true);
end $$;

create or replace function tests.st_rows(p_job uuid, p_kind text) returns bigint language sql as $$
  select count(*) from public.payments where job_id = p_job and kind::text = p_kind
$$;

-- ---------------------------------------------------------------------------
-- R0. The definitions this file proves (function_fingerprint(), ban_switch 0b; the view by its text).
-- ---------------------------------------------------------------------------
select is(
  public.function_fingerprint('public.expire_unfunded_payments()'::regprocedure) || ' '
    || public.function_fingerprint('public.record_intent_cancel(uuid,boolean)'::regprocedure) || ' '
    || md5(pg_get_viewdef('public.intents_to_cancel'::regclass)),
  '04715f75956269db021ff814b16fc371 2a34580da6df6cd4b9b5eda846062cf4 593d1f5cfbe3adf1feaa279acd5a256c',
  'R0: expire_unfunded_payments, record_intent_cancel and intents_to_cancel are the definitions stripe_truth_first wrote');

-- ---------------------------------------------------------------------------
-- B1. The window closed on a row with an intent (begin_job_payment, before the sweeper).
-- ---------------------------------------------------------------------------
select tests.st_hire('ST expired') as j1 \gset
select tests.st_checkout(:'j1') as p1 \gset
update public.payments set funding_due_at = now() - interval '1 minute' where id = :'p1';   -- SURGERY
select is(tests.st_begin(:'j1'), tests.st_refused(:'p1'),
  'B1a: an expired row with an intent is refused with earlier_payment_open and its id, never voided unread');
select is((select status::text from public.payments where id = :'p1') || '/' || tests.st_rows(:'j1', 'job_payment'), 'unfunded/1',
  'B1b: the row stays unfunded and no row is added');

-- ---------------------------------------------------------------------------
-- B2. The agreed amount changed after the intent exists.
-- ---------------------------------------------------------------------------
select tests.st_hire('ST amount changed') as j2 \gset
select tests.st_checkout(:'j2') as p2 \gset
update public.jobs set final_amount_cents = 6000 where id = :'j2';   -- SURGERY
select is(tests.st_begin(:'j2'), tests.st_refused(:'p2'),
  'B2a: a stale amount with an intent is refused the same way');
select is((select status::text || '/' || amount_cents from public.payments where id = :'p2') || '/' || tests.st_rows(:'j2', 'job_payment'),
  'unfunded/5000/1', 'B2b: the row keeps its amount and status; no row is added');

-- B2c. S1b (Gemini 1): before any intent exists, as a tip's (B1): never rewritten under the same intent key.
select tests.st_hire('ST amount changed, no intent') as j9 \gset
select substr(tests.st_begin(:'j9'), 5) as p9 \gset
update public.jobs set final_amount_cents = 6000 where id = :'j9';   -- SURGERY
select tests.st_begin(:'j9') as r9 \gset
select is((select status::text || '/' || coalesce(last_error, 'no reason') from public.payments where id = :'p9'::uuid)
            || '/' || (:'r9' <> 'row ' || :'p9')::text
            || '/' || coalesce((select amount_cents from public.payments where id = substr(:'r9', 5)::uuid), 0),
  'voided/agreed amount changed before funding/true/6000',
  'B2c: another agreed amount before any intent: the row is voided and a new row is made at the new amount');

-- ---------------------------------------------------------------------------
-- B3. A tip with an intent: another amount, or its time ended.
-- ---------------------------------------------------------------------------
select tests.st_hire('ST tip') as j3 \gset
select tests.test_fund_job(:'j3') as p3 \gset
select tests.authenticate_as(:'worker');
select public.transition_job_status(:'j3', 'in_progress');
select public.transition_job_status(:'j3', 'completed', '["https://example.com/st-done.jpg"]'::jsonb);
select tests.authenticate_as(:'customer');
select public.release_job_payment(:'j3');
select tests.clear_auth();
select tests.st_event('evt_st_p3_transfer', 'transfer.created', jsonb_build_object(
  'id', 'tr_st_p3', 'amount', (select transfer_cents from public.payments where id = :'p3'),
  'metadata', jsonb_build_object('payment_id', :'p3')));
select is((select status::text from public.payments where id = :'p3'), 'released', 'B3 (fixture): the job payment released');
select tests.st_checkout(:'j3', 1000) as t1 \gset
select is(tests.st_begin(:'j3', 1500), tests.st_refused(:'t1'),
  'B3a: another tip amount while the first tip''s intent lives: refused with that row''s id');
update public.payments set funding_due_at = now() - interval '1 minute' where id = :'t1';   -- SURGERY
select is(tests.st_begin(:'j3', 1000), tests.st_refused(:'t1'),
  'B3b: the same amount after its time ended: refused too');
select is((select status::text from public.payments where id = :'t1') || '/' || tests.st_rows(:'j3', 'tip'), 'unfunded/1',
  'B3c: the tip row stays unfunded and no tip row is added');

-- ---------------------------------------------------------------------------
-- B4. A voided row whose intent's cancel is not proven (intents_to_cancel).
-- ---------------------------------------------------------------------------
select tests.st_hire('ST voided unread') as j4 \gset
select tests.st_checkout(:'j4') as p4 \gset
update public.payments set status = 'voided', last_error = 'job closed: not paid in time' where id = :'p4';   -- SURGERY
select ok(tests.st_queued(:'p4'), 'B4 (fixture): the voided row waits in intents_to_cancel');
select is(tests.st_begin(:'j4'), tests.st_refused(:'p4'),
  'B4a: no new job row while a voided row''s intent may still take money');
update public.payments set status = 'voided', last_error = 'tip amount changed before funding' where id = :'t1';   -- SURGERY
select is(tests.st_begin(:'j3', 1500), tests.st_refused(:'t1'),
  'B4b: no new tip row while a voided tip row''s intent may still take money');

-- ---------------------------------------------------------------------------
-- B5. The proven cancel lets a new row in; a proven success holds the row.
-- ---------------------------------------------------------------------------
select tests.st_event('process-settlements:reread:' || (select provider_ref from public.payments where id = :'p1') || ':canceled:0',
  'payment_intent.canceled', jsonb_build_object('id', (select provider_ref from public.payments where id = :'p1'),
    'object', 'payment_intent', 'status', 'canceled', 'amount_received', 0));
select is((select status::text from public.payments where id = :'p1'), 'voided', 'B5a: the proven cancel voids the row (apply_payment_event)');
select is(tests.st_begin(:'j1'), tests.st_refused(:'p1'),
  'B5b: until its cancel is stamped, the voided row still holds the new row back (intents_to_cancel)');
select is(public.record_intent_cancel(:'p1', true), true, 'B5c: the final stamp');
select tests.st_begin(:'j1') as r1 \gset
select is((select status::text || '/' || (id <> :'p1'::uuid)::text || '/' || amount_cents from public.payments where id = substr(:'r1', 5)::uuid),
  'unfunded/true/5000', 'B5d: then a new unfunded row');

select is(tests.st_cancelled(:'t1'), true, 'B5e (fixture): the tip''s proven cancel and its stamp');
select tests.st_begin(:'j3', 1500) as rt \gset
select is((select status::text || '/' || amount_cents from public.payments where id = substr(:'rt', 5)::uuid), 'unfunded/1500',
  'B5f: then a new tip row for the new amount');

select is(tests.st_cancelled(:'p4'), true, 'B5g (fixture): the voided row''s proven cancel and its stamp');
select ok(tests.st_begin(:'j4') like 'row %', 'B5h: then the job gets a new row');

select tests.st_event('process-settlements:reread:' || (select provider_ref from public.payments where id = :'p2') || ':succeeded:'
    || (select charge_amount_cents from public.payments where id = :'p2'),
  'payment_intent.succeeded', jsonb_build_object('id', (select provider_ref from public.payments where id = :'p2'),
    'object', 'payment_intent', 'status', 'succeeded', 'amount_received', (select charge_amount_cents from public.payments where id = :'p2')));
select is((select status::text || '/' || coalesce(refund_cents, 0) from public.payments where id = :'p2'), 'held/0',
  'B5i: a proven success holds the row the database would not replace: one charge, nothing to refund');

-- ---------------------------------------------------------------------------
-- B6. S1b (Gemini 2): a live row is not resumed while an earlier row's cancel is unproven.
-- ---------------------------------------------------------------------------
update public.payments set intent_cancel_at = null where id in (:'p1', :'t1');   -- SURGERY
select is(tests.st_begin(:'j1'), tests.st_refused(:'p1'),
  'B6a: the same amount inside the window: the live job row is not resumed while the voided row is queued');
select is(tests.st_begin(:'j3', 1500), tests.st_refused(:'t1'),
  'B6b: the same for a tip: refused with the voided tip row''s id');

-- ---------------------------------------------------------------------------
-- C. Controls: what has no intent, or is resumed, is as before.
-- ---------------------------------------------------------------------------
select tests.st_hire('ST no intent') as j5 \gset
select substr(tests.st_begin(:'j5'), 5) as p5 \gset
update public.payments set funding_due_at = now() - interval '1 minute' where id = :'p5'::uuid;   -- SURGERY
select tests.st_begin(:'j5') as r5 \gset
select is((select status::text || '/' || last_error from public.payments where id = :'p5'::uuid) || '/' || (:'r5' <> 'row ' || :'p5')::text,
  'voided/funding window expired/true', 'C1 (control): an expired row with no intent is voided and a new row is born (A2)');

select tests.st_hire('ST resume') as j6 \gset
select tests.st_checkout(:'j6') as p6 \gset
select is(tests.st_begin(:'j6'), 'row ' || :'p6', 'C2 (control): the same amount inside the window resumes the same row');

-- ---------------------------------------------------------------------------
-- R1. The expiry task never voids a row with an intent unread.
-- ---------------------------------------------------------------------------
select tests.st_hire('ST sweeper') as j7 \gset
select tests.st_checkout(:'j7') as p7 \gset
select tests.st_hire('ST sweeper no intent') as j8 \gset
select substr(tests.st_begin(:'j8'), 5) as p8 \gset
update public.payments set funding_due_at = now() - interval '1 minute' where id in (:'p7', :'p8'::uuid);   -- SURGERY
select is((select string_agg(e.id::text, ',') from public.expire_unfunded_payments() e where e.id in (:'p7', :'p8'::uuid)), :'p8',
  'R1a: the sweeper voids the expired row with no intent, never the one with an intent');
select is((select status::text from public.payments where id = :'p7'), 'unfunded', 'R1b: the row with an intent stays unfunded');
select ok(tests.st_queued(:'p7') and not tests.st_queued(:'p6'),
  'R1c: intents_to_cancel offers the expired unfunded row with an intent, never one inside its window');
select is(public.record_intent_check(:'p7', 'cancel 503') || '/' || public.record_intent_cancel(:'p7', true)::text, 'true/false',
  'R1d: an unproven answer moves it to the back (record_intent_check); the final stamp needs a void');
select ok(tests.st_queued(:'p7') and (select intent_cancel_tried_at is not null and intent_cancel_at is null from public.payments where id = :'p7'),
  'R1e: still queued, its try stamped, never stamped final');
update public.payment_intent_checks set first_tried_at = now() - interval '25 hours' where payment_id = :'p7';   -- SURGERY
select ok(exists (select 1 from public.payment_attention_more() a where a.payment_id = :'p7' and a.code = 'cancel_unconfirmed'),
  'R1e2: S1b (Gemini 9): unproven 1 day, the unfunded row is listed (cancel_unconfirmed)');
select is(tests.st_cancelled(:'p7'), true, 'R1f: the drain''s proven cancel voids it (payment_intent.canceled), then the final stamp');
select is((select status::text from public.payments where id = :'p7') || '/' || tests.st_queued(:'p7')::text, 'voided/false',
  'R1g: voided by Stripe''s answer, and out of the queue');

select * from finish();
rollback;
