-- 508_money_still_owed.sql — night 2026-11-28, S4 (20261128030000_money_still_owed.sql): the database
-- knows what is still owed after card disputes and refunds, in any event order (Codex audit P4-01,
-- P4-05, P3-01, P1-04, P2-11, P2-07).
--   D  P4-01: a card dispute opened after the worker was paid blocks both parties' deletion until the
--      bank closes it; a dispute lost or won blocks nobody.
--   V  P4-05: a cancelled payment charged late blocks the customer until the refund lands.
--   L  P3-01, P4-05: a card dispute lost for part of a held charge leaves it held; a ban then asks the
--      whole refund, the owner's list shows the rest, and the customer waits for it.
--   H  P1-04: a refund made by hand, recorded before the late success of a cancelled payment, no longer
--      hides the full refund; the other order gives the same.
--   W  P2-11: a no-show claim withdrawn after a refund made by hand asks the whole refund.
--   N  P2-07: a new card dispute sends the owner one notice.
--   G  the Gemini review of S4 (S4b): claim n is Gn; each fails on the code before its repair, but for
--      those named a control.
--   X  Gemini claim 14: S4's own counting; each is red when its piece of 20261128030000 is taken out
--      (payment_refund_owed's lost term and third branch, the refund line's and refund_unconfirmed's
--      lost term, a dispute with no amount). The amount_differs and card dispute arms' copies of the
--      refund line's test have no reachable state that tells them apart, so no test reads them.
--   Z  the new helper is no client's door, and service_role reads the owner's list through it.
-- D to N read through existing functions, so they fail assertion by assertion on the schema before S4
-- too (G, X and Z need S4's helper); D2, D3, V2, H4 and W3 are controls that pass there as well.
-- Everything rolls back.
\set tests_included 1
\ir _helpers.sql

begin;
set local search_path = public, extensions, pg_temp;
select plan(45);

select tests.create_user('s4.customer@brazos.test', 'Sia Customer') as c1 \gset
select tests.create_user('s4.worker@brazos.test',   'Sol Worker')   as w1 \gset
select tests.create_user('s4.worker2@brazos.test',  'Sky Worker')   as w2 \gset
select tests.create_user('s4.admin@brazos.test',    'Ana Admin')    as a1 \gset
update public.profiles set is_admin = true where id = :'a1';

-- ---------------------------------------------------------------------------
-- Helpers (created inside the transaction, gone at rollback).
-- ---------------------------------------------------------------------------
-- A hired job at 5,000. p_yesterday: dated yesterday 9-12 (posted for tomorrow, then moved back, as
-- 426's rf_hire: post_window refuses a window already over). Returns the job id.
create or replace function tests.s4_hire(p_title text, p_customer uuid, p_worker uuid, p_yesterday boolean default false)
returns uuid language plpgsql as $$
declare
  v_job uuid;
  v_offer uuid;
begin
  perform tests.clear_auth();
  -- SURGERY (B10, as 370): the limit on posts an hour is not what this file tests.
  update public.rate_counters set hits = 0 where user_id in (p_customer, p_worker);
  perform tests.authenticate_as(p_customer);
  select (public.create_job(
    p_title := p_title, p_description := 'Money still owed probe, rolled back',
    p_category := 'other', p_location := 'Probe Area',
    p_budget_min_cents := 5000, p_budget_max_cents := 5000, p_address_line := '8 Owed Lane',
    p_scheduled_date := case when p_yesterday then (now() at time zone 'America/New_York')::date + 1 end,
    p_arrival_start_hour := case when p_yesterday then 9::smallint end,
    p_arrival_end_hour := case when p_yesterday then 12::smallint end)).id into v_job;
  perform tests.authenticate_as(p_worker);
  v_offer := public.create_offer(p_amount_cents := 5000, p_job_id := v_job, p_message := 'Owed bid');
  perform tests.authenticate_as(p_customer);
  perform public.accept_offer(v_offer);
  perform tests.clear_auth();
  if p_yesterday then
    update public.jobs set scheduled_date = (now() at time zone 'America/New_York')::date - 1 where id = v_job;   -- SURGERY (post_window)
  end if;
  return v_job;
end $$;

create or replace function tests.s4_pid(p_job uuid) returns uuid language sql as $$
  select id from public.payments where job_id = p_job and kind = 'job_payment' order by created_at desc limit 1
$$;

-- One stored provider event, applied (the webhook's two steps).
create or replace function tests.s4_event(p_id text, p_type text, p_object jsonb) returns jsonb language plpgsql as $$
begin
  insert into public.payment_events (id, type, payload)
  values (p_id, p_type, jsonb_build_object('id', p_id, 'type', p_type, 'data', jsonb_build_object('object', p_object)))
  on conflict (id) do nothing;
  return public.apply_payment_event(p_id);
end $$;

-- charge.refunded: the charge's running refunded total p_total.
create or replace function tests.s4_refunded(p_id text, p_pid uuid, p_total integer) returns jsonb language sql as $$
  select tests.s4_event(p_id, 'charge.refunded', jsonb_build_object(
    'id', 'ch_s4_' || left(md5(p_pid::text), 10), 'object', 'charge',
    'payment_intent', (select provider_ref from public.payments where id = p_pid),
    'amount_refunded', p_total,
    'refunds', jsonb_build_object('data', jsonb_build_array(jsonb_build_object('id', 're_' || p_id)))))
$$;

-- charge.dispute.*: dispute p_dispute in status p_status, for p_amount of the charge.
create or replace function tests.s4_dispute(p_id text, p_type text, p_pid uuid, p_dispute text, p_status text, p_amount integer) returns jsonb language sql as $$
  select tests.s4_event(p_id, p_type, jsonb_build_object(
    'id', p_dispute, 'object', 'dispute', 'status', p_status, 'amount', p_amount,
    'payment_intent', (select provider_ref from public.payments where id = p_pid)))
$$;

-- payment_intent.succeeded for the whole charge.
create or replace function tests.s4_succeeded(p_id text, p_pid uuid) returns jsonb language sql as $$
  select tests.s4_event(p_id, 'payment_intent.succeeded', (
    select jsonb_build_object('id', p.provider_ref, 'object', 'payment_intent', 'status', 'succeeded',
                              'amount_received', p.charge_amount_cents, 'metadata', jsonb_build_object('payment_id', p.id))
      from public.payments p where p.id = p_pid))
$$;

-- Funded, worked, approved and transferred (status released). Returns the payment id.
create or replace function tests.s4_paid(p_job uuid, p_worker uuid) returns uuid language plpgsql as $$
declare
  v_pid uuid := tests.test_fund_job(p_job);
begin
  perform tests.authenticate_as(p_worker);
  perform public.transition_job_status(p_job, 'in_progress');
  perform public.transition_job_status(p_job, 'completed', '["https://example.com/s4-done.jpg"]'::jsonb);
  perform tests.authenticate_as((select client_id from public.jobs where id = p_job));
  perform public.release_job_payment(p_job);
  perform tests.clear_auth();
  perform tests.s4_event('evt_s4_tc_' || v_pid, 'transfer.created', jsonb_build_object(
    'id', 'tr_s4_' || left(md5(v_pid::text), 12), 'object', 'transfer',
    'amount', (select transfer_cents from public.payments where id = v_pid),
    'metadata', jsonb_build_object('payment_id', v_pid)));
  return v_pid;
end $$;

-- Checkout begun on the stripe path, then the worker cancels before any money arrives: voided.
create or replace function tests.s4_voided(p_job uuid, p_customer uuid, p_worker uuid, p_pi text) returns uuid language plpgsql as $$
declare
  v_pid uuid;
begin
  perform tests.authenticate_as(p_customer);
  v_pid := (public.begin_job_payment(p_job)).id;
  perform tests.clear_auth();
  perform public.attach_provider_ref(v_pid, p_pi);
  perform tests.authenticate_as(p_worker);
  perform public.cancel_job(p_job, 'worker_cancelled');
  perform tests.clear_auth();
  return v_pid;
end $$;

-- What account_deletion_blockers() shows p_user about one job: kind|label|detail.
create or replace function tests.s4_blocks(p_user uuid, p_job uuid) returns text language plpgsql as $$
declare
  v text;
begin
  perform tests.authenticate_as(p_user);
  select coalesce(string_agg(b.kind || '|' || b.label || '|' || b.detail, ' ++ ' order by b.kind, b.label), '<none>') into v
    from public.account_deletion_blockers() b where b.ref_id = p_job;
  perform tests.clear_auth();
  return v;
end $$;

-- The owner's lines of one payment: code/cents.
create or replace function tests.s4_lines(p_pid uuid) returns text language sql as $$
  select coalesce(string_agg(a.code || '/' || coalesce(a.cents::text, '-'), ',' order by a.code), '<none>')
    from public.payment_attention a where a.payment_id = p_pid
$$;

-- status/refund_cents/refund_reason.
create or replace function tests.s4_state(p_pid uuid) returns text language sql as $$
  select status::text || '/' || coalesce(refund_cents::text, 'null') || '/' || coalesce(refund_reason, 'null')
    from public.payments where id = p_pid
$$;

-- ---------------------------------------------------------------------------
-- D. P4-01: a card dispute after the worker was paid.
-- ---------------------------------------------------------------------------
select tests.s4_hire('S4-D paid then disputed', :'c1', :'w1') as jd \gset
select tests.s4_paid(:'jd', :'w1') as pd \gset
select charge_amount_cents as cd from public.payments where id = :'pd' \gset
select tests.s4_dispute('evt_s4_d1', 'charge.dispute.created', :'pd', 'dp_s4_d', 'needs_response', :cd);
select is(tests.s4_blocks(:'c1', :'jd'),
  'payment_outgoing|Card dispute|A bank is reviewing a dispute about this payment. This account can be deleted after the bank decides.',
  'D1a: a card dispute opened after the payout: the customer cannot delete until the bank decides');
select is(tests.s4_blocks(:'w1', :'jd'),
  'payment_incoming|Card dispute|A bank is reviewing a dispute about this payment. This account can be deleted after the bank decides.',
  'D1b: … nor can the worker');
select tests.s4_dispute('evt_s4_d2', 'charge.dispute.closed', :'pd', 'dp_s4_d', 'lost', :cd);
select is(tests.s4_blocks(:'c1', :'jd') || ' / ' || tests.s4_blocks(:'w1', :'jd'), '<none> / <none>',
  'D2: the bank closed it (lost): it blocks nobody (a lost dispute never traps an account)');

select tests.s4_hire('S4-D3 won', :'c1', :'w1') as jw \gset
select tests.s4_paid(:'jw', :'w1') as pw \gset
select charge_amount_cents as cw from public.payments where id = :'pw' \gset
select tests.s4_dispute('evt_s4_d3a', 'charge.dispute.created', :'pw', 'dp_s4_w', 'needs_response', :cw);
select tests.s4_dispute('evt_s4_d3b', 'charge.dispute.closed', :'pw', 'dp_s4_w', 'won', :cw);
select is(tests.s4_blocks(:'c1', :'jw') || ' / ' || tests.s4_blocks(:'w1', :'jw'), '<none> / <none>',
  'D3: a dispute won blocks nobody');

-- ---------------------------------------------------------------------------
-- V. P4-05: a cancelled payment charged late.
-- ---------------------------------------------------------------------------
select tests.s4_hire('S4-V late charge', :'c1', :'w1') as jv \gset
select tests.s4_voided(:'jv', :'c1', :'w1', 'pi_s4_v') as pv \gset
select tests.s4_succeeded('evt_s4_v1', :'pv');
select is(tests.s4_blocks(:'c1', :'jv'),
  'payment_outgoing|Payment you sent|Your refund for this payment has not reached your card yet.',
  'V1: the late charge of a cancelled payment is owed back: the customer waits for the refund');
select tests.s4_refunded('evt_s4_v2', :'pv', (select charge_amount_cents from public.payments where id = :'pv'));
select is(tests.s4_blocks(:'c1', :'jv'), '<none>', 'V2: Stripe refunded it: nothing blocks');

-- ---------------------------------------------------------------------------
-- L. P3-01, P4-05: a card dispute lost for 1,000 of a held charge, then a ban.
-- ---------------------------------------------------------------------------
select tests.s4_hire('S4-L part dispute', :'c1', :'w2') as jl \gset
select tests.test_fund_job(:'jl') as pl \gset
select charge_amount_cents as cl from public.payments where id = :'pl' \gset
select tests.s4_dispute('evt_s4_l1', 'charge.dispute.created', :'pl', 'dp_s4_l', 'needs_response', 1000);
select tests.s4_dispute('evt_s4_l2', 'charge.dispute.closed', :'pl', 'dp_s4_l', 'lost', 1000);
select is(tests.s4_state(:'pl') || ' | ' || tests.s4_lines(:'pl'), 'held/null/null | card_dispute_lost/1000',
  'L1: the bank returned 1,000 of the charge: the rest stays held (was: refunded), and the owner''s list says the dispute was lost');
select tests.authenticate_as(:'a1');
select public.ban_user(:'w2');
select tests.clear_auth();
select is(tests.s4_state(:'pl'), 'held/' || :cl || '/account_suspended',
  'L2: the worker is suspended: the whole charge is asked back to the customer (Terms 12), as for any held payment');
select is(tests.s4_lines(:'pl') || ' | ' || (select public.payment_refund_owed(p)::text from public.payments p where p.id = :'pl'),
  'refund_after_dispute_lost/' || (:cl - 1000)::text || ' | true',
  'L3a: the owner''s list shows the rest (the charge less the 1,000 the bank returned), and it is owed');
select is(tests.s4_blocks(:'c1', :'jl'),
  'payment_outgoing|Payment you sent|This payment is being held for a job and has not been released.',
  'L3b: the customer waits for the rest');
select tests.s4_refunded('evt_s4_l3', :'pl', :cl - 1000);
select is(tests.s4_state(:'pl') || ' | ' || tests.s4_lines(:'pl') || ' | '
          || (select public.payment_refund_owed(p)::text from public.payments p where p.id = :'pl') || ' | ' || tests.s4_blocks(:'c1', :'jl'),
  'refunded/' || :cl || '/account_suspended | <none> | false | <none>',
  'L4: the rest refunded by hand: refunded, no line, not owed, nothing blocks');

-- ---------------------------------------------------------------------------
-- H. P1-04: a hand refund of 1,000 recorded before the late success of a cancelled payment.
-- ---------------------------------------------------------------------------
select tests.s4_hire('S4-H refund first', :'c1', :'w1') as jh \gset
select tests.s4_voided(:'jh', :'c1', :'w1', 'pi_s4_h') as ph \gset
select charge_amount_cents as ch from public.payments where id = :'ph' \gset
select tests.s4_refunded('evt_s4_h1', :'ph', 1000);
select tests.s4_succeeded('evt_s4_h2', :'ph');
select is(tests.s4_state(:'ph'), 'voided/' || :ch || '/funded_after_void',
  'H1: the late charge asks the whole charge back, though 1,000 came back by hand first (was: 1,000)');
select is(tests.s4_lines(:'ph') || ' | ' || (select public.payment_refund_owed(p)::text from public.payments p where p.id = :'ph'),
  'refund_partly_landed/' || (:ch - 1000)::text || ' | true',
  'H2: the owner''s list says finish the refund in Stripe, for the rest (S4b, Gemini claim 4: was the whole charge), and it is owed');
select is(tests.s4_blocks(:'c1', :'jh'),
  'payment_outgoing|Payment you sent|Your refund for this payment has not reached your card yet.',
  'H3: the customer waits for the rest');
select tests.s4_hire('S4-H4 success first', :'c1', :'w1') as jh4 \gset
select tests.s4_voided(:'jh4', :'c1', :'w1', 'pi_s4_h4') as ph4 \gset
select tests.s4_succeeded('evt_s4_h4a', :'ph4');
select tests.s4_refunded('evt_s4_h4b', :'ph4', 1000);
select is(tests.s4_state(:'ph4'), 'voided/' || (select charge_amount_cents from public.payments where id = :'ph4') || '/funded_after_void',
  'H4: the other order (success, then the hand refund) gives the same');

-- ---------------------------------------------------------------------------
-- W. P2-11: a no-show claim withdrawn after a refund of 1,000 made by hand.
-- ---------------------------------------------------------------------------
select tests.s4_hire('S4-W no-show part refund', :'c1', :'w1', true) as jn \gset
select tests.test_fund_job(:'jn') as pn \gset
select charge_amount_cents as cn from public.payments where id = :'pn' \gset
select tests.authenticate_as(:'w1');
select public.mark_worker_arrival(:'jn', 'arrived');
select public.cancel_job(:'jn', 'customer_no_show');
select tests.clear_auth();
select tests.s4_refunded('evt_s4_n1', :'pn', 1000);
select id as dn from public.job_disputes where job_id = :'jn' \gset
select tests.authenticate_as(:'w1');
select public.withdraw_job_dispute(:'dn');
select tests.clear_auth();
select is(tests.s4_state(:'pn'), 'partially_refunded/' || :cn || '/no_show_withdrawn',
  'W1: the claim is withdrawn: the whole charge is asked back, though 1,000 came back by hand (was: 1,000)');
select is(tests.s4_lines(:'pn'), 'refund_partly_landed/' || (:cn - 1000)::text,
  'W2: the owner''s list says finish the refund in Stripe (was: refund_outside_app, for the developer), for the rest (S4b, Gemini claim 4: was the whole charge)');
select tests.s4_hire('S4-W3 no-show', :'c1', :'w1', true) as jn3 \gset
select tests.test_fund_job(:'jn3') as pn3 \gset
select tests.authenticate_as(:'w1');
select public.mark_worker_arrival(:'jn3', 'arrived');
select public.cancel_job(:'jn3', 'customer_no_show');
select tests.clear_auth();
select id as dn3 from public.job_disputes where job_id = :'jn3' \gset
select tests.authenticate_as(:'w1');
select public.withdraw_job_dispute(:'dn3');
select tests.clear_auth();
select is(tests.s4_state(:'pn3'), 'held/' || (select charge_amount_cents from public.payments where id = :'pn3') || '/no_show_withdrawn',
  'W3: with no refund by hand, the same as before');

-- ---------------------------------------------------------------------------
-- N. P2-07: a new card dispute sends the owner one notice.
-- ---------------------------------------------------------------------------
select public.notify_attention_admins() as n0 \gset
select tests.s4_dispute('evt_s4_q1', 'charge.dispute.created', :'pw', 'dp_s4_q', 'needs_response', :cw);
select public.notify_attention_admins() as n1 \gset
select is((select count(*) || ' ' || min(o.title) || ' ' || min(o.category)
             from public.notification_outbox o
            where o.recipient_id = :'a1' and o.type = 'admin_attention'
              and o.body = 'A customer disputed a card charge with their bank. Answer the dispute in Stripe before the due date Stripe shows.'),
  '1 Brazos needs you jobs', 'N1: a new card dispute: the owner gets one notice that says to answer it in Stripe');
select public.notify_attention_admins() as n2 \gset
select is((select count(*) from public.notification_outbox o
            where o.recipient_id = :'a1' and o.type = 'admin_attention'
              and o.body = 'A customer disputed a card charge with their bank. Answer the dispute in Stripe before the due date Stripe shows.'),
  1::bigint, 'N2: the next run sends no second notice while the dispute stays open');

-- ---------------------------------------------------------------------------
-- G. The Gemini review of S4 (night 2026-11-28, claim n = Gn): each test fails on the code before its
--    repair, but for those named a control.
-- ---------------------------------------------------------------------------
-- The card disputes of one payment: status/lost/chargeback_cents/dispute rows/all closed.
create or replace function tests.s4_disp(p_pid uuid) returns text language sql as $$
  select p.status::text || '/' || public.payment_lost_dispute_cents(p) || '/' || coalesce(p.chargeback_cents::text, 'null')
         || '/' || (select count(*) from public.payment_disputes d where d.payment_id = p.id)
         || '/' || coalesce((select bool_and(d.closed_at is not null) from public.payment_disputes d where d.payment_id = p.id)::text, 'none')
    from public.payments p where p.id = p_pid
$$;

-- G11: a dispute whose created event already carries a final status (here lost, for the whole charge).
select tests.s4_hire('S4-G11 created lost', :'c1', :'w1') as jg11 \gset
select tests.s4_paid(:'jg11', :'w1') as pg11 \gset
select charge_amount_cents as cg11 from public.payments where id = :'pg11' \gset
select tests.s4_dispute('evt_s4_g11a', 'charge.dispute.created', :'pg11', 'dp_s4_g11', 'lost', :cg11);
select public.notify_attention_admins() as g11n \gset
select is(tests.s4_disp(:'pg11') || ' | ' || tests.s4_blocks(:'c1', :'jg11') || ' | ' || tests.s4_blocks(:'w1', :'jg11')
          || ' | ' || exists (select 1 from public.admin_attention_seen s where s.key = 'card_dispute_new:' || md5('dp_s4_g11'))::text,
  'refunded/' || :cg11 || '/' || :cg11 || '/1/true | <none> | <none> | false',
  'G11a: a dispute created already lost is closed by that event: refunded, nobody blocked, no dispute notice (was: still open, both blocked)');
select tests.s4_dispute('evt_s4_g11b', 'charge.dispute.closed', :'pg11', 'dp_s4_g11', 'lost', :cg11);
select is(tests.s4_disp(:'pg11'), 'refunded/' || :cg11 || '/' || :cg11 || '/1/true',
  'G11b (control): the closed event of the same dispute, delivered later, changes nothing a second time (counted once)');
select is(tests.s4_disp(:'pd'), 'refunded/' || :cd || '/' || :cd || '/1/true',
  'G11c (control): the usual order, created open then closed lost (D above), is unchanged');

-- G2: a transfer event finds its payment by the transfer recorded, before metadata.payment_id.
select tests.s4_hire('S4-G2 reversed, no label', :'c1', :'w1') as jg2 \gset
select tests.s4_paid(:'jg2', :'w1') as pg2 \gset
select tests.s4_event('evt_s4_g2', 'transfer.reversed', jsonb_build_object(
  'id', 'tr_s4_' || left(md5(:'pg2'), 12), 'object', 'transfer',
  'amount', (select transfer_cents from public.payments where id = :'pg2'),
  'amount_reversed', (select transfer_cents from public.payments where id = :'pg2'), 'reversed', true,
  'metadata', '{}'::jsonb));
select is((select coalesce(e.payment_id = :'pg2', false)::text from public.payment_events e where e.id = 'evt_s4_g2')
          || '/' || (select status::text || '/' || (transfer_reversed_at is not null)::text from public.payments where id = :'pg2'),
  'true/held/true',
  'G2a: a reversal whose metadata was emptied is applied to the payment its transfer is recorded on (was: dropped, the payment still released)');
select tests.s4_hire('S4-G2b reversed, other label', :'c1', :'w1') as jg2b \gset
select tests.s4_paid(:'jg2b', :'w1') as pg2b \gset
select tests.s4_event('evt_s4_g2b', 'transfer.reversed', jsonb_build_object(
  'id', 'tr_s4_' || left(md5(:'pg2b'), 12), 'object', 'transfer',
  'amount', (select transfer_cents from public.payments where id = :'pg2b'),
  'amount_reversed', (select transfer_cents from public.payments where id = :'pg2b'), 'reversed', true,
  'metadata', jsonb_build_object('payment_id', :'pw'))) ->> 'ok' as g2b_ok \gset
select is(:'g2b_ok' || '/' || (select status::text from public.payments where id = :'pg2b')
          || '/' || (select status::text from public.payments where id = :'pw'),
  'true/held/released',
  'G2b: a reversal whose metadata names another payment is applied to the payment its transfer is recorded on (was: refused on every retry)');

-- G10: a late success on a cancelled payment asks back what Stripe received, never more.
select tests.s4_hire('S4-G10 received less', :'c1', :'w1') as jg10 \gset
select tests.s4_voided(:'jg10', :'c1', :'w1', 'pi_s4_g10') as pg10 \gset
select tests.s4_event('evt_s4_g10a', 'payment_intent.succeeded', jsonb_build_object(
  'id', 'pi_s4_g10', 'object', 'payment_intent', 'status', 'succeeded', 'amount_received', 3000,
  'metadata', jsonb_build_object('payment_id', :'pg10')));
select is(tests.s4_state(:'pg10'), 'voided/3000/funded_after_void',
  'G10a: Stripe received 3,000: 3,000 is asked back (was: the whole charge)');
select tests.s4_refunded('evt_s4_g10b', :'pg10', 3000);
select is(tests.s4_blocks(:'c1', :'jg10'), '<none>',
  'G10b: the 3,000 refunded: nothing blocks the customer (was: blocked for good)');

-- G15 (4): refunds by hand that already cover the charge: the late success says no "refunding in full".
select tests.s4_hire('S4-G15 covered first', :'c1', :'w1') as jg15 \gset
select tests.s4_voided(:'jg15', :'c1', :'w1', 'pi_s4_g15') as pg15 \gset
select tests.s4_refunded('evt_s4_g15a', :'pg15', 1000);
select tests.s4_refunded('evt_s4_g15b', :'pg15', (select charge_amount_cents from public.payments where id = :'pg15'));
select tests.s4_succeeded('evt_s4_g15c', :'pg15');
select is((select coalesce(last_error, '<none>') from public.payments where id = :'pg15'), 'job cancelled before funding',
  'G15: the charge was already refunded in full: the cancel''s note stays, no "refunding in full" (was: written)');

-- G3: a dispute lost for 1,000 of a refund asked, then an inquiry still open: wait for the bank.
select tests.s4_hire('S4-G3 lost, then an inquiry', :'c1', :'w1') as jg3 \gset
select tests.test_fund_job(:'jg3') as pg3 \gset
select charge_amount_cents as cg3 from public.payments where id = :'pg3' \gset
select tests.authenticate_as(:'w1');
select public.cancel_job(:'jg3', 'worker_cancelled');
select tests.clear_auth();
select tests.s4_dispute('evt_s4_g3a', 'charge.dispute.created', :'pg3', 'dp_s4_g3a', 'needs_response', 1000);
select tests.s4_dispute('evt_s4_g3b', 'charge.dispute.closed', :'pg3', 'dp_s4_g3a', 'lost', 1000);
select tests.s4_dispute('evt_s4_g3c', 'charge.dispute.created', :'pg3', 'dp_s4_g3b', 'warning_needs_response', 1500);
select is(tests.s4_lines(:'pg3'), 'refund_after_dispute_pending/' || (:cg3 - 1000)::text,
  'G3: an open inquiry has no known result: do not refund by hand yet (was: refund the rest by hand)');
-- The same on a row the code before 20261128030000 marked refunded (payment_attention_more's arm).
select tests.s4_hire('S4-G3b old row, then an inquiry', :'c1', :'w1') as jg3b \gset
select tests.test_fund_job(:'jg3b') as pg3b \gset
select charge_amount_cents as cg3b from public.payments where id = :'pg3b' \gset
select tests.authenticate_as(:'w1');
select public.cancel_job(:'jg3b', 'worker_cancelled');
select tests.clear_auth();
select tests.s4_dispute('evt_s4_g3ba', 'charge.dispute.created', :'pg3b', 'dp_s4_g3ba', 'needs_response', 1000);
select tests.s4_dispute('evt_s4_g3bb', 'charge.dispute.closed', :'pg3b', 'dp_s4_g3ba', 'lost', 1000);
update public.payments set status = 'refunded' where id = :'pg3b';   -- SURGERY: as the code before S4 wrote it
select tests.s4_dispute('evt_s4_g3bc', 'charge.dispute.created', :'pg3b', 'dp_s4_g3bb', 'warning_needs_response', 1500);
select is(tests.s4_lines(:'pg3b'), 'refund_after_dispute_pending/' || (:cg3b - 1000)::text,
  'G3b: the same on a row marked refunded before S4 (was: refund the rest by hand)');

-- G4: a dispute lost for 1,000 of a held charge, then 1,000 refunded by hand: the rest is 2,000 less.
select tests.s4_hire('S4-G4 lost, then a hand refund', :'c1', :'w1') as jg4 \gset
select tests.test_fund_job(:'jg4') as pg4 \gset
select charge_amount_cents as cg4 from public.payments where id = :'pg4' \gset
select tests.s4_dispute('evt_s4_g4a', 'charge.dispute.created', :'pg4', 'dp_s4_g4', 'needs_response', 1000);
select tests.s4_dispute('evt_s4_g4b', 'charge.dispute.closed', :'pg4', 'dp_s4_g4', 'lost', 1000);
select tests.s4_refunded('evt_s4_g4c', :'pg4', 1000);
select is(tests.s4_lines(:'pg4'), 'card_dispute_lost/1000,refund_outside_app/' || (:cg4 - 2000)::text,
  'G4: the rest held after a lost dispute and a hand refund counts both (was: the charge less the hand refund only)');

-- G5: a dispute lost for 1,000 of a refund asked, then a hand refund failed: the failure's line.
select tests.s4_hire('S4-G5 lost, then a failed refund', :'c1', :'w1') as jg5 \gset
select tests.test_fund_job(:'jg5') as pg5 \gset
select charge_amount_cents as cg5 from public.payments where id = :'pg5' \gset
select tests.authenticate_as(:'w1');
select public.cancel_job(:'jg5', 'worker_cancelled');
select tests.clear_auth();
select tests.s4_dispute('evt_s4_g5a', 'charge.dispute.created', :'pg5', 'dp_s4_g5', 'needs_response', 1000);
select tests.s4_dispute('evt_s4_g5b', 'charge.dispute.closed', :'pg5', 'dp_s4_g5', 'lost', 1000);
select tests.s4_event('evt_s4_g5c', 'refund.failed', jsonb_build_object(
  'id', 're_s4_g5', 'object', 'refund', 'amount', 2000, 'status', 'failed', 'failure_reason', 'expired_or_canceled_card',
  'payment_intent', (select provider_ref from public.payments where id = :'pg5'), 'metadata', '{}'::jsonb));
select is(tests.s4_lines(:'pg5'), 'refund_failed_before/' || :cg5 || ',refund_failed_dispute_lost/2000',
  'G5: the dispute is known lost, and a refund failed: refund_failed_before (was: card_dispute_unclear, "cannot tell who kept the money")');

-- G7 (c): a dispute lost for 1,000 after the payout: the loss is money_short's, no card dispute line stays.
select tests.s4_hire('S4-G7c paid, then part lost', :'c1', :'w1') as jg7c \gset
select tests.s4_paid(:'jg7c', :'w1') as pg7c \gset
select tests.s4_dispute('evt_s4_g7ca', 'charge.dispute.created', :'pg7c', 'dp_s4_g7c', 'needs_response', 1000);
select tests.s4_dispute('evt_s4_g7cb', 'charge.dispute.closed', :'pg7c', 'dp_s4_g7c', 'lost', 1000);
select is(tests.s4_lines(:'pg7c'), 'money_short/' || (select m.short_cents from public.payment_money m where m.payment_id = :'pg7c'),
  'G7c: released, part lost: only money_short (was: also card_dispute_lost, for good)');

-- G6: the no-show claim withdrawn after a hand refund (W above) asks the whole charge back: the worker
--     is not held, and the customer reads that the rest of the refund is on its way.
select is(tests.s4_blocks(:'w1', :'jn') || ' / ' || tests.s4_blocks(:'c1', :'jn'),
  '<none> / payment_outgoing|Payment you sent|Part of your refund has not reached your card yet.',
  'G6: nothing is held for the worker, and the customer waits for the refund (was: both told the rest is held until support decides)');

-- G7 (a): a late cancel, then a card dispute lost for the refund asked, before the fee was sent.
select tests.s4_hire('S4-G7a late cancel, then lost', :'c1', :'w1') as jg7a \gset
select tests.test_fund_job(:'jg7a') as pg7a \gset
select tests.authenticate_as(:'w1');
select public.transition_job_status(:'jg7a', 'in_progress');
select tests.authenticate_as(:'c1');
select public.cancel_job(:'jg7a', 'customer_cancelled');
select tests.clear_auth();
select refund_cents as rg7a, transfer_cents as tg7a from public.payments where id = :'pg7a' \gset
select tests.s4_dispute('evt_s4_g7aa', 'charge.dispute.created', :'pg7a', 'dp_s4_g7a', 'needs_response', :rg7a);
select tests.s4_dispute('evt_s4_g7ab', 'charge.dispute.closed', :'pg7a', 'dp_s4_g7a', 'lost', :rg7a);
select is(tests.s4_blocks(:'c1', :'jg7a') || ' / ' || tests.s4_blocks(:'w1', :'jg7a') || ' / ' || tests.s4_lines(:'pg7a'),
  'payment_outgoing|Payment you sent|This payment is being held for a job and has not been released. / '
  || 'payment_incoming|Payment owed to you|This payment is being held for a job and has not been released. / card_dispute_lost/' || :tg7a,
  'G7a1 (control): the bank returned the refund asked; the fee is not sent: both wait, and the owner''s list says the owner decides');
select public.record_settlement_sent(:'pg7a', 'transfer', 'tr_s4_g7a_hand', :tg7a);
select is(tests.s4_blocks(:'c1', :'jg7a') || ' / ' || tests.s4_blocks(:'w1', :'jg7a'), '<none> / <none>',
  'G7a2: the owner paid the fee by hand and recorded it: nothing is left, both may delete (was: both blocked for good, the row stays held)');

-- G8: a cancelled payment charged late and disputed: the dispute holds the customer, not the worker.
select tests.s4_hire('S4-G8 late charge disputed', :'c1', :'w1') as jg8 \gset
select tests.s4_voided(:'jg8', :'c1', :'w1', 'pi_s4_g8') as pg8 \gset
select tests.s4_succeeded('evt_s4_g8a', :'pg8');
select tests.s4_dispute('evt_s4_g8b', 'charge.dispute.created', :'pg8', 'dp_s4_g8', 'needs_response',
  (select charge_amount_cents from public.payments where id = :'pg8'));
select is(tests.s4_blocks(:'w1', :'jg8') || ' / ' || tests.s4_blocks(:'c1', :'jg8'),
  '<none> / payment_outgoing|Card dispute|A bank is reviewing a dispute about this payment. This account can be deleted after the bank decides.',
  'G8: the worker was never paid from it and may delete (was: blocked until the bank decides); the customer waits for the bank');

-- G13: a refund by hand, recorded with record_settlement_sent while the no-show claim is open: the
--      withdrawal leaves it as the refund asked.
select tests.s4_hire('S4-G13 no-show, hand refund recorded', :'c1', :'w1', true) as jg13 \gset
select tests.test_fund_job(:'jg13') as pg13 \gset
select charge_amount_cents as cg13 from public.payments where id = :'pg13' \gset
select tests.authenticate_as(:'w1');
select public.mark_worker_arrival(:'jg13', 'arrived');
select public.cancel_job(:'jg13', 'customer_no_show');
select tests.clear_auth();
select tests.s4_refunded('evt_s4_g13a', :'pg13', 1000);
select public.record_settlement_sent(:'pg13', 'refund', 're_s4_g13', 1000);
select id as dg13 from public.job_disputes where job_id = :'jg13' \gset
select tests.authenticate_as(:'w1');
select public.withdraw_job_dispute(:'dg13');
select tests.clear_auth();
select is(tests.s4_state(:'pg13') || ' | ' || tests.s4_lines(:'pg13'),
  'partially_refunded/1000/null | refund_outside_app/' || (:cg13 - 1000)::text,
  'G13: the recorded hand refund stays the refund asked, and the rest is the developer''s line (was: the whole charge asked under that refund''s id, "A refund was sent")');

-- G12: five older lines owed in the same run (webhook events never applied, an hour old): the new card
--      dispute still gets its own notice, not a place in the summary.
insert into public.payment_events (id, type, payload, attempts, received_at)
select 'evt_s4_g12_' || g, 'charge.refunded', jsonb_build_object('id', 'evt_s4_g12_' || g), 1, now() - interval '1 hour'
  from generate_series(1, 5) g;
select tests.s4_dispute('evt_s4_g12d', 'charge.dispute.created', :'pg2b', 'dp_s4_g12', 'needs_response', 1000);
select public.notify_attention_admins() as g12n \gset
select is((select count(*) from public.notification_outbox o
            where o.recipient_id = :'a1' and o.type = 'admin_attention'
              and o.data ->> 'key' = 'card_dispute_new:' || md5('dp_s4_g12')
              and o.body = 'A customer disputed a card charge with their bank. Answer the dispute in Stripe before the due date Stripe shows.'),
  1::bigint, 'G12: the new card dispute is told first, in its own notice (was: counted into "N more items on your list need you.")');

-- ---------------------------------------------------------------------------
-- X. Gemini claim 14: S4's own counting, each test red when its piece of 20261128030000 is taken out.
-- ---------------------------------------------------------------------------
-- X1: a cancelled payment charged late, then a card dispute lost for all of it: the bank gave it back.
select tests.s4_hire('S4-X1 late charge, all lost', :'c1', :'w1') as jx1 \gset
select tests.s4_voided(:'jx1', :'c1', :'w1', 'pi_s4_x1') as px1 \gset
select tests.s4_succeeded('evt_s4_x1a', :'px1');
select charge_amount_cents as cx1 from public.payments where id = :'px1' \gset
select tests.s4_dispute('evt_s4_x1b', 'charge.dispute.created', :'px1', 'dp_s4_x1', 'needs_response', :cx1);
select tests.s4_dispute('evt_s4_x1c', 'charge.dispute.closed', :'px1', 'dp_s4_x1', 'lost', :cx1);
select is((select public.payment_refund_owed(p)::text from public.payments p where p.id = :'px1') || ' | ' || tests.s4_lines(:'px1')
          || ' | ' || tests.s4_blocks(:'c1', :'jx1') || ' | ' || tests.s4_blocks(:'w1', :'jx1'),
  'false | <none> | <none> | <none>',
  'X1: not owed, no line, nobody blocked (payment_refund_owed and the refund line count the lost dispute)');
-- X2: the same, with the refund recorded as sent before the loss.
select tests.s4_hire('S4-X2 late charge, refund sent, all lost', :'c1', :'w1') as jx2 \gset
select tests.s4_voided(:'jx2', :'c1', :'w1', 'pi_s4_x2') as px2 \gset
select tests.s4_succeeded('evt_s4_x2a', :'px2');
select charge_amount_cents as cx2 from public.payments where id = :'px2' \gset
select public.record_settlement_sent(:'px2', 'refund', 're_s4_x2', :cx2);
select tests.s4_dispute('evt_s4_x2b', 'charge.dispute.created', :'px2', 'dp_s4_x2', 'needs_response', :cx2);
select tests.s4_dispute('evt_s4_x2c', 'charge.dispute.closed', :'px2', 'dp_s4_x2', 'lost', :cx2);
select is((select public.payment_refund_owed(p)::text from public.payments p where p.id = :'px2') || ' | ' || tests.s4_lines(:'px2'),
  'false | <none>',
  'X2: a refund recorded as sent, then all of it lost: not owed, no refund_unconfirmed line (both count the lost dispute)');
-- X3: a row the code before 20261128030000 marked refunded after a dispute lost for 1,000 of a refund asked.
select tests.s4_hire('S4-X3 old row', :'c1', :'w1') as jx3 \gset
select tests.test_fund_job(:'jx3') as px3 \gset
select charge_amount_cents as cx3 from public.payments where id = :'px3' \gset
select tests.authenticate_as(:'w1');
select public.cancel_job(:'jx3', 'worker_cancelled');
select tests.clear_auth();
select tests.s4_dispute('evt_s4_x3a', 'charge.dispute.created', :'px3', 'dp_s4_x3', 'needs_response', 1000);
select tests.s4_dispute('evt_s4_x3b', 'charge.dispute.closed', :'px3', 'dp_s4_x3', 'lost', 1000);
update public.payments set status = 'refunded' where id = :'px3';   -- SURGERY: as the code before S4 wrote it
select is((select public.payment_refund_owed(p)::text from public.payments p where p.id = :'px3') || ' | ' || tests.s4_lines(:'px3')
          || ' | ' || tests.s4_blocks(:'c1', :'jx3'),
  'true | refund_after_dispute_lost/' || (:cx3 - 1000)::text || ' | payment_outgoing|Payment you sent|Your refund for this payment has not reached your card yet.',
  'X3: such a row is owed while its line lists the rest, and the customer waits (payment_refund_owed''s third branch)');
-- X4: a card dispute with no amount counts as the whole charge.
select tests.s4_hire('S4-X4 no amount', :'c1', :'w1') as jx4 \gset
select tests.s4_paid(:'jx4', :'w1') as px4 \gset
select tests.s4_dispute('evt_s4_x4a', 'charge.dispute.created', :'px4', 'dp_s4_x4', 'needs_response', null);
select tests.s4_dispute('evt_s4_x4b', 'charge.dispute.closed', :'px4', 'dp_s4_x4', 'lost', null);
select is(tests.s4_disp(:'px4'), 'refunded/' || (select charge_amount_cents from public.payments where id = :'px4') || '/'
          || (select charge_amount_cents from public.payments where id = :'px4') || '/1/true',
  'X4: lost with no amount: the whole charge came back, the payment is refunded (payment_lost_dispute_cents)');

-- ---------------------------------------------------------------------------
-- Z. The helper.
-- ---------------------------------------------------------------------------
select is(coalesce((select p.prosecdef::text || '/' || p.provolatile::text
                      || '/' || has_function_privilege('authenticated', p.oid, 'execute')::text
                      || '/' || has_function_privilege('anon', p.oid, 'execute')::text
                      || '/' || has_function_privilege('service_role', p.oid, 'execute')::text
                      from pg_proc p where p.oid = to_regprocedure('public.payment_lost_dispute_cents(public.payments)')), '<missing>'),
  'false/s/false/false/true', 'Z1: payment_lost_dispute_cents: not security definer, stable, no client grant; service_role may run it (payment_attention, which it reads, calls it)');
set local role service_role;
select lives_ok($$ select count(*) from public.payment_attention $$,
  'Z2: service_role (the owner''s tools, the timers) reads payment_attention, which calls payment_lost_dispute_cents');
reset role;

select * from finish();
rollback;
