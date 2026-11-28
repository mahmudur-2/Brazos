-- 506_transfer_source.sql — night 2026-11-28, S2 (20261128010000_transfer_source.sql): each transfer
-- is tied to its charge (Codex audit P1-01, P1-07).
--   T3  apply_payment_event records the charge that paid a row (payments.charge_ref, the intent's
--       latest_charge) on payment_intent.succeeded, once; a success recorded from a read-back
--       (process-settlements:reread:...) records it too; a tip records its own charge. The transfer
--       queue carries it (the drain sends it as source_transaction).
--   T4  a transfer.created whose id is not recorded yet credits the payment its label names only when
--       it went to that payment's payee, from that payment's charge, for its transfer_cents, in usd.
--       Otherwise the event is not applied (ok false), nothing is credited, and event_failed lists it.
--       A transfer the drain already recorded applies as before, also one sent with no source.
-- charge_ref is read through to_jsonb, so this file runs, and fails assertion by assertion, on the
-- schema before S2 too. Everything rolls back.
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(17);

create temp table fx (k text primary key, v uuid);
grant select, insert on fx to anon, authenticated;

select tests.create_user('s2.customer@brazos.test', 'Sue Customer') as customer \gset
select tests.create_user('s2.worker@brazos.test',   'Sam Worker')   as worker   \gset
insert into fx values ('customer', :'customer'), ('worker', :'worker');

-- ---------------------------------------------------------------------------
-- Helpers (created inside the transaction, gone at rollback).
-- ---------------------------------------------------------------------------
-- A hired job, no date (as 370's mc_hire).
create or replace function tests.s2_hire(p_title text) returns uuid language plpgsql as $$
declare
  v_job   uuid;
  v_offer uuid;
begin
  perform tests.authenticate_as((select v from fx where k = 'customer'));
  select (public.create_job(
    p_title := p_title, p_description := 'Transfer source probe, rolled back',
    p_category := 'other', p_location := 'Probe Area',
    p_budget_min_cents := 5000, p_budget_max_cents := 5000, p_address_line := '6 Proof Way')).id into v_job;
  perform tests.authenticate_as((select v from fx where k = 'worker'));
  v_offer := public.create_offer(p_amount_cents := 5000, p_job_id := v_job, p_message := 'Source bid');
  perform tests.authenticate_as((select v from fx where k = 'customer'));
  perform public.accept_offer(v_offer);
  perform tests.clear_auth();
  return v_job;
end $$;

-- A provider event, stored and applied (the webhook's two steps).
create or replace function tests.s2_event(p_id text, p_type text, p_object jsonb) returns jsonb language plpgsql as $$
begin
  insert into public.payment_events (id, type, payload)
  values (p_id, p_type, jsonb_build_object('id', p_id, 'type', p_type, 'data', jsonb_build_object('object', p_object)))
  on conflict (id) do nothing;
  return public.apply_payment_event(p_id);
end $$;

-- A payment_intent.succeeded as Stripe renders it: the intent, what it received, its latest_charge.
create or replace function tests.s2_succeeded(p_event text, p_pid uuid, p_charge text) returns jsonb language plpgsql as $$
begin
  return tests.s2_event(p_event, 'payment_intent.succeeded', (
    select jsonb_build_object('id', p.provider_ref, 'object', 'payment_intent', 'status', 'succeeded',
                              'amount', p.charge_amount_cents, 'amount_received', p.charge_amount_cents,
                              'currency', 'usd', 'latest_charge', p_charge)
      from public.payments p where p.id = p_pid));
end $$;

-- Checkout on the stripe path: begin_job_payment as the customer, the intent attached. Returns the payment id.
create or replace function tests.s2_begin(p_job uuid, p_pi text) returns uuid language plpgsql as $$
declare
  v_pid uuid;
begin
  perform tests.authenticate_as((select v from fx where k = 'customer'));
  v_pid := (public.begin_job_payment(p_job)).id;
  perform tests.clear_auth();
  perform public.attach_provider_ref(v_pid, p_pi);
  return v_pid;
end $$;

-- The work done and approved: the transfer is asked for.
create or replace function tests.s2_release(p_job uuid) returns void language plpgsql as $$
begin
  perform tests.authenticate_as((select v from fx where k = 'worker'));
  perform public.transition_job_status(p_job, 'in_progress');
  perform public.transition_job_status(p_job, 'completed', '["https://example.com/s2-done.jpg"]'::jsonb);
  perform tests.authenticate_as((select v from fx where k = 'customer'));
  perform public.release_job_payment(p_job);
  perform tests.clear_auth();
end $$;

-- A Stripe Transfer labelled for p_pid, as the drain sends it: to the payee's payout account, from
-- p_charge, for transfer_cents, in usd; p_changes overrides any key.
create or replace function tests.s2_transfer(p_pid uuid, p_ref text, p_charge text, p_changes jsonb default '{}'::jsonb)
returns jsonb language sql as $$
  select jsonb_build_object('id', p_ref, 'object', 'transfer', 'amount', p.transfer_cents, 'currency', 'usd',
                            'destination', (select a.stripe_account_id from public.payment_accounts a where a.user_id = p.payee_id),
                            'source_transaction', p_charge,
                            'metadata', jsonb_build_object('payment_id', p.id)) || p_changes
    from public.payments p where p.id = p_pid
$$;

create or replace function tests.s2_charge(p_pid uuid) returns text language sql as $$
  select to_jsonb(p) ->> 'charge_ref' from public.payments p where p.id = p_pid
$$;

-- ---------------------------------------------------------------------------
-- T3. The charge that paid the row.
-- ---------------------------------------------------------------------------
select tests.s2_hire('S2 job one') as j1 \gset
select tests.s2_begin(:'j1', 'pi_s2_j1') as p1 \gset
select tests.s2_succeeded('evt_s2_j1_paid', :'p1', 'ch_s2_job');
select is(tests.s2_charge(:'p1'), 'ch_s2_job', 'T3a: payment_intent.succeeded records the charge that paid (latest_charge)');
select tests.s2_succeeded('evt_s2_j1_again', :'p1', 'ch_s2_later');
select is(tests.s2_charge(:'p1'), 'ch_s2_job', 'T3b: a later success of the same intent never overwrites it');

select tests.s2_hire('S2 job two') as j2 \gset
select tests.s2_begin(:'j2', 'pi_s2_j2') as p2 \gset
select tests.s2_succeeded('process-settlements:reread:pi_s2_j2:succeeded:'
                          || (select charge_amount_cents from public.payments where id = :'p2'), :'p2', 'ch_s2_j2');
select is(tests.s2_charge(:'p2'), 'ch_s2_j2', 'T3c: a success recorded from a read-back of the intent records its charge too');

select tests.s2_release(:'j1');
select is((select to_jsonb(r) ->> 'charge_ref' from public.transfers_ready r where r.id = :'p1'), 'ch_s2_job',
  'T3d: the transfer queue carries the charge (the drain sends it as source_transaction)');

-- ---------------------------------------------------------------------------
-- T4. A transfer not recorded yet credits its labelled payment only when it is that payment's.
-- ---------------------------------------------------------------------------
select is(tests.s2_event('evt_s2_tc_dest', 'transfer.created',
            tests.s2_transfer(:'p1', 'tr_s2_dest', 'ch_s2_job', '{"destination": "acct_someone_else"}')) ->> 'ok', 'false',
  'T4a: a transfer to another account is not credited to this payment');
select is(tests.s2_event('evt_s2_tc_charge', 'transfer.created',
            tests.s2_transfer(:'p1', 'tr_s2_charge', 'ch_s2_other')) ->> 'ok', 'false',
  'T4b: a transfer from another charge is not credited to this payment');
select is(tests.s2_event('evt_s2_tc_amount', 'transfer.created',
            tests.s2_transfer(:'p1', 'tr_s2_amount', 'ch_s2_job',
              jsonb_build_object('amount', (select transfer_cents - 1 from public.payments where id = :'p1')))) ->> 'ok', 'false',
  'T4c: a transfer of another amount is not credited to this payment');
select is(tests.s2_event('evt_s2_tc_currency', 'transfer.created',
            tests.s2_transfer(:'p1', 'tr_s2_currency', 'ch_s2_job', '{"currency": "eur"}')) ->> 'ok', 'false',
  'T4d: a transfer in another currency is not credited to this payment');
select is((select status::text || '/' || coalesce(transfer_ref, 'null') || '/' || (released_at is null)::text
                  || '/' || (select count(*) from public.payment_transfers t where t.payment_id = :'p1')
                  || '/' || (select count(*) from public.transfers_due d where d.id = :'p1')
             from public.payments where id = :'p1'),
  'held/null/true/0/1', 'T4e: nothing was credited: the payment is still held, unpaid and in the queue');
select is((select count(*) from public.payment_attention a
            where a.code = 'event_failed'
              and (a.detail like '%evt_s2_tc_dest%' or a.detail like '%evt_s2_tc_charge%'
                   or a.detail like '%evt_s2_tc_amount%' or a.detail like '%evt_s2_tc_currency%')), 4::bigint,
  'T4f: each refused transfer is on the owner''s list (event_failed)');
select ok((select error like 'Transfer tr_s2_dest does not match payment ' || :'p1' || ': destination, charge, amount or currency'
             from public.payment_events where id = 'evt_s2_tc_dest'),
  'T4g: the stored error says why, for the developer');
select is(tests.s2_event('evt_s2_tc_ok', 'transfer.created', tests.s2_transfer(:'p1', 'tr_s2_ok', 'ch_s2_job')) ->> 'ok', 'true',
  'T4h: the payment''s own transfer applies');
select is((select status::text || '/' || transfer_ref from public.payments where id = :'p1'), 'released/tr_s2_ok',
  'T4h: and releases the row, under its own transfer id');

-- A tip has its own charge, and its transfer names that charge.
select tests.authenticate_as(:'customer');
select (public.begin_tip_payment(:'j1', 500)).id as t1 \gset
select tests.clear_auth();
select public.attach_provider_ref(:'t1', 'pi_s2_tip');
select tests.s2_succeeded('evt_s2_tip_paid', :'t1', 'ch_s2_tip');
select is(tests.s2_charge(:'t1') || '/' || tests.s2_charge(:'p1'), 'ch_s2_tip/ch_s2_job',
  'T3e: a tip records its own charge, the job payment keeps its own');
select is(tests.s2_event('evt_s2_tip_tc_job', 'transfer.created', tests.s2_transfer(:'t1', 'tr_s2_tip_job', 'ch_s2_job')) ->> 'ok', 'false',
  'T4i: a tip''s transfer from the job''s charge is not credited to the tip');
select tests.s2_event('evt_s2_tip_tc', 'transfer.created', tests.s2_transfer(:'t1', 'tr_s2_tip', 'ch_s2_tip'));
select is((select status::text || '/' || transfer_ref from public.payments where id = :'t1'), 'released/tr_s2_tip',
  'T4j: the tip''s transfer from its own charge releases the tip');

-- A transfer the drain already recorded (its own write-back) applies as before, also one with no source.
select tests.s2_release(:'j2');
select public.settlement_send_begin(:'p2', 'transfer', 0, (select transfer_cents from public.payments where id = :'p2'));
select public.record_settlement_sent(:'p2', 'transfer', 'tr_s2_legacy', (select transfer_cents from public.payments where id = :'p2'));
select is((tests.s2_event('evt_s2_legacy', 'transfer.created', tests.s2_transfer(:'p2', 'tr_s2_legacy', null)) ->> 'ok')
          || '/' || (select count(*) from public.payment_transfers t where t.payment_id = :'p2'),
  'true/1', 'T4k: a transfer the drain recorded applies as before, even with no source (sent before S2)');

select * from finish();
rollback;
