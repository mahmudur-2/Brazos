-- stripe_truth_first — night run 2026-11-28, S1 (Codex audit P1-03, P1-05 = P8-01, P1-12, P1-10; R1).
-- Proof: supabase/tests/507_stripe_truth_first.sql; tests/createPaymentResume.test.mjs (create-payment).
--
-- WHAT WAS WRONG. A payment row whose PaymentIntent could still take money was voided without asking
-- Stripe, and a new row (with a new intent) could follow at once: begin_job_payment when the time to pay
-- ended or the agreed amount changed, begin_tip_payment when the tip amount changed or its time ended,
-- and the expiry task expire_unfunded_payments. The only cancel was process-settlements' later pass over
-- intents_to_cancel, so for a while two intents could be paid: a customer whose first payment settled
-- late could pay twice, and the first came back as a full refund (funded_after_void).
--
-- WHAT CHANGES. The database refuses instead of voiding; the one who can ask Stripe asks first, and only
-- what Stripe proves is recorded, through payment_events and apply_payment_event.
-- 0. Written from the live definitions (function_fingerprint(), ban_switch 0b, on the database after
--    admin_attention): begin_job_payment bae39f75a789b2a545dae111cebbe961, begin_tip_payment
--    7f91c1297c67364dcafd183a61f2496b, expire_unfunded_payments ea2766450cdb82d9ea82d63787e09db0,
--    record_intent_cancel a6f8c1b9c1a09f7d8e5b55dad95a01c8. No DO block checks them here (the migration
--    scan stops a file that runs code at once); the pins are in the tests: 475_active_account_catalog.sql
--    (the two begin functions) and 507_stripe_truth_first.sql R0 (the other two and the view). A later
--    file that restates any of them re-derives from this one and changes those pins on purpose.
-- 1. begin_job_payment(uuid), restated from 20261116400500_active_account_rule.sql. An unfunded row with an
--    intent is never voided here (past its time to pay, or at a stale amount); a row without one is voided
--    as before, and (S1b) at another agreed amount voided too, never rewritten in place. While such a row
--    lives, or while a row of this job's payment waits in intents_to_cancel (its intent's cancel not
--    proven), no new row is made and (S1b) no row is resumed: it refuses with
--      'An earlier payment on this job is still open. Try again in a moment.'
--      (P0001, hint 'earlier_payment_open', detail: that row's id).
--    create-payment then cancels and reads that intent at Stripe (process-settlements' own chain and its
--    intentReading) and records only a proven answer: canceled voids the row (payment_intent.canceled) and
--    stamps it (record_intent_cancel); succeeded holds an unfunded row, or queues the refund of a voided
--    one (the existing rule). Then it asks once more.
-- 2. begin_tip_payment(uuid,integer), restated from the same file: the same rule for a tip row.
-- 3. R1. expire_unfunded_payments(), restated from 20261116290000_money_timers.sql: voids only an expired
--    row with no intent. An expired row with an intent goes to process-settlements' cancel pass instead (4).
-- 4. R1. intents_to_cancel, restated from 20261115000700_intent_cancel.sql: also an unfunded row with an
--    intent whose time to pay has ended. The drain cancels and reads it as any row it offers: canceled
--    voids it (payment_intent.canceled), then the final stamp; succeeded holds it; anything else moves it
--    to the back (record_intent_check), and after 1 day unproven it is listed (cancel_unconfirmed).
-- 5. R1. record_intent_cancel(uuid, boolean), restated from 20261115000700_intent_cancel.sql (its comment
--    from 20261116300000_intent_reread.sql): an unproven answer (p_final false) also stamps the try of such
--    an unfunded row, so it goes to the back of the queue; the final stamp stays for a voided row only.
--
-- S1b (the Gemini review of S1): items 1 and 2 above; the rest is create-payment's.
-- DEPLOY ORDER: this file before create-payment. Both pipelines keep it: staging.yml's deploy job needs
-- migrate; production.yml applies the migrations, then deploys the functions. The create-payment of
-- before S1 passes this file's refusal through as it is.
--
-- Additive under scripts/staging-scan.sh.

begin;

-- 1. public.begin_job_payment(uuid): S1, an unfunded row with an intent is never voided here, and no new
-- row is made while an earlier row's intent may still take money ('earlier_payment_open').
CREATE OR REPLACE FUNCTION public.begin_job_payment(p_job_id uuid)
 RETURNS public.payments
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor    uuid := auth.uid();
  v_job      public.jobs;
  v_payment  public.payments;
  v_amount   integer;
  v_t        record;
  v_reuse    boolean := false;
  v_open     uuid;
begin
  perform public.require_active_caller();
  if v_actor is null or not public.is_active_user() then raise exception 'Active authentication required'; end if;

  -- DIVERGENCE (D12): the kill switch is the paymentsEnabled key. Absent =
  -- enabled; only the jsonb boolean true enables — anything else pauses.
  if not coalesce((select c.value = 'true'::jsonb from public.app_config c where c.key = 'paymentsEnabled'), true) then
    raise exception 'Payments are paused right now. Please try again shortly.';
  end if;

  select * into v_job from public.jobs where id = p_job_id for update;
  if not found or v_job.client_id <> v_actor then raise exception 'Job not found'; end if;

  -- Only 'assigned'. Accepting in_progress or completed here would say the
  -- protection is optional; D8 makes 'held' the gate to in_progress.
  if v_job.assigned_worker_id is null or v_job.status <> 'assigned' then
    raise exception 'Accept an offer before protecting a payment';
  end if;
  -- A8-02 (A11-02): read after the job lock, which a ban and a deletion take too.
  if not public.is_profile_active(v_job.assigned_worker_id) then
    raise exception 'Worker is not available';
  end if;

  v_amount := coalesce(v_job.final_amount_cents, v_job.budget_cents);
  if v_amount is null or v_amount <= 0 then raise exception 'This job has no agreed amount'; end if;
  -- The terms the customer was quoted at acceptance, when a snapshot exists.
  select * into v_t from public.job_terms(p_job_id, v_amount);

  -- S1b: a row of this job's payment whose intent's cancel is not proven yet (intents_to_cancel) is asked
  -- about first, before any row is resumed or made.
  v_open := (select q.id from public.intents_to_cancel q
               join public.payments p on p.id = q.id
              where p.job_id = p_job_id and p.kind = 'job_payment'
              limit 1);

  select * into v_payment from public.payments
   where job_id = p_job_id and kind = 'job_payment' and status not in ('failed', 'voided')
   for update;

  if found then
    if v_payment.status <> 'unfunded' then raise exception 'This job already has a protected payment'; end if;

    if v_payment.provider_ref is not null
       and (v_payment.amount_cents <> v_amount or coalesce(v_payment.funding_due_at < now(), false)) then
      -- S1: a PaymentIntent exists that could still take money (a stale amount, or the window closed
      -- before the sweeper ran). Never voided here: Stripe is asked first (create-payment), below.
      v_open := v_payment.id;
    elsif v_payment.funding_due_at is not null and v_payment.funding_due_at < now() then
      -- A2: the window closed before the sweeper ran. Never resumed: void it, then fall through.
      update public.payments
        set status = 'voided', last_error = 'funding window expired', updated_at = now()
      where id = v_payment.id;
    elsif v_payment.amount_cents = v_amount then
      v_reuse := true;                       -- plain resume: same money, same intent
    else
      -- S1b: never rewritten in place (as a tip, B1): a request still making this row's intent under
      -- its key would attach it to a row of another amount. Void it, then a new row below.
      update public.payments
        set status = 'voided', last_error = 'agreed amount changed before funding', updated_at = now()
      where id = v_payment.id;
    end if;

    if v_reuse and v_open is null then
      if v_payment.funding_due_at is null then
        update public.payments set funding_due_at = now() + interval '24 hours', updated_at = now()
        where id = v_payment.id returning * into v_payment;
      end if;
      return public.payment_for_party(v_payment);
    end if;
  end if;

  -- S1: no new row while an earlier one may still take money: the one above, or a voided row whose
  -- intent's cancel is not proven yet (intents_to_cancel). The raise undoes a void made above.
  if v_open is not null then
    raise exception using
      errcode = 'P0001',
      message = 'An earlier payment on this job is still open. Try again in a moment.',
      hint = 'earlier_payment_open',
      detail = v_open::text;
  end if;

  insert into public.payments (job_id, offer_id, payer_id, payee_id, kind, amount_cents,
                               customer_fee_cents, platform_fee_cents, tax_cents,
                               customer_fee_bps, worker_fee_bps, provider, status, funding_due_at)
  values (p_job_id, v_job.accepted_offer_id, v_actor, v_job.assigned_worker_id, 'job_payment', v_amount,
          v_t.customer_fee_cents, v_t.worker_fee_cents, v_t.tax_cents,
          v_t.customer_fee_bps, v_t.worker_fee_bps, 'stripe', 'unfunded', now() + interval '24 hours')
  returning * into v_payment;
  return public.payment_for_party(v_payment);
end $function$;

revoke all on function public.begin_job_payment(uuid) from public, anon, authenticated, service_role;
grant execute on function public.begin_job_payment(uuid) to authenticated;

comment on function public.begin_job_payment(uuid) is
  'The customer starts protecting an assigned job''s payment: the stripe ledger row is born unfunded with BOTH fee sides and tax frozen from the agreement snapshot (or current_fee()). Idempotent on an existing unfunded row inside its funding window; past funding_due_at a row with no PaymentIntent is voided (funding window expired) and a new one is born (A2). Returns the row through payment_for_party (A4). A8-02 (A11-02): a hired worker who is no longer active is refused, after the job lock, with ''Worker is not available''. S1 (stripe_truth_first): an unfunded row with a PaymentIntent is never voided here (past its window, or at a stale amount), and no new row is made while it lives or while a row of this job''s payment is in intents_to_cancel: P0001 ''An earlier payment on this job is still open. Try again in a moment.'', hint earlier_payment_open, detail that row''s id; create-payment asks Stripe first. S1b: a row with no PaymentIntent at another agreed amount is voided (agreed amount changed before funding), never rewritten in place, and no row is resumed while a row of this job''s payment is in intents_to_cancel.';

-- 2. public.begin_tip_payment(uuid,integer): S1, the same rule for a tip row.
CREATE OR REPLACE FUNCTION public.begin_tip_payment(p_job_id uuid, p_amount_cents integer)
 RETURNS public.payments
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_actor uuid := auth.uid();
  v_job public.jobs;
  v_main public.payments;
  v_tip public.payments;
  v_fee record;
  v_cfee integer;
  v_tax integer;
  v_open uuid;
begin
  perform public.require_active_caller();
  if v_actor is null or not public.is_active_user() then raise exception 'Active authentication required'; end if;
  if p_amount_cents is null or p_amount_cents <= 0 then raise exception 'Enter a tip amount greater than zero'; end if;
  if not coalesce((select c.value = 'true'::jsonb from public.app_config c where c.key = 'paymentsEnabled'), true) then
    raise exception 'Payments are paused right now. Please try again shortly.';
  end if;

  select * into v_job from public.jobs where id = p_job_id for update;
  if not found or v_job.client_id <> v_actor then raise exception 'Job not found'; end if;
  if v_job.status <> 'completed' or v_job.assigned_worker_id is null then raise exception 'Tips are for completed jobs'; end if;
  -- A8-02 (decision 1): read after the job lock, which a ban takes too.
  if exists (select 1 from public.profiles p
              where p.id = v_job.assigned_worker_id and coalesce(p.banned, false) and p.deleted_at is null) then
    raise exception 'This worker can no longer receive tips.';
  end if;

  select * into v_main from public.payments
   where job_id = p_job_id and kind = 'job_payment' and status not in ('failed', 'voided') for update;
  if not found or v_main.status not in ('released', 'paid_out') then
    raise exception 'The job payment releases first — then a tip can be added';
  end if;

  select * into v_fee from public.current_fee();
  -- B5: numeric products, so an amount far over the ceiling reaches the ceiling's sentence.
  v_cfee := round(p_amount_cents::numeric * v_fee.tip_customer_bps / 10000)::integer;
  v_tax := round((p_amount_cents::numeric + v_cfee) * v_fee.tax_bps / 10000)::integer;

  -- S1b: a tip row of this job whose intent's cancel is not proven yet (intents_to_cancel) is asked about
  -- first, before any tip row is resumed or made.
  v_open := (select q.id from public.intents_to_cancel q
               join public.payments p on p.id = q.id
              where p.job_id = p_job_id and p.kind = 'tip'
              limit 1);

  select * into v_tip from public.payments
   where job_id = p_job_id and kind = 'tip' and status not in ('failed', 'voided') for update;
  if found then
    if v_tip.status <> 'unfunded' then raise exception 'A tip was already added to this job'; end if;
    if v_open is null and v_tip.amount_cents = p_amount_cents and not coalesce(v_tip.funding_due_at < now(), false) then return public.payment_for_party(v_tip); end if;
    -- B1: no in-place rewrite of the amount, with or without an intent
    -- attached. The row keeps the amount it was minted with; a different
    -- amount gets a new row through the insert below (and its ceiling).
    -- S1: a row with a PaymentIntent is never voided here: Stripe is asked first (create-payment), below.
    if v_tip.provider_ref is not null then
      v_open := v_tip.id;
    else
      update public.payments
         set status = 'voided', last_error = case when v_tip.funding_due_at < now() then 'funding window expired' else 'tip amount changed before funding' end, updated_at = now()
       where id = v_tip.id;
    end if;
  end if;

  -- S1: no new tip row while an earlier one may still take money: the one above, or a voided tip row
  -- whose intent's cancel is not proven yet (intents_to_cancel). The raise undoes a void made above.
  if v_open is not null then
    raise exception using
      errcode = 'P0001',
      message = 'An earlier payment on this job is still open. Try again in a moment.',
      hint = 'earlier_payment_open',
      detail = v_open::text;
  end if;

  insert into public.payments (job_id, offer_id, payer_id, payee_id, kind, amount_cents,
                               platform_fee_cents, customer_fee_cents, customer_fee_bps, tax_cents,
                               provider, status, funding_due_at)
  values (v_job.id, v_job.accepted_offer_id, v_actor, v_job.assigned_worker_id, 'tip', p_amount_cents,
          0, v_cfee, v_fee.tip_customer_bps, v_tax,
          'stripe', 'unfunded', now() + interval '24 hours')
  returning * into v_tip;
  return public.payment_for_party(v_tip);
end $function$;

revoke all on function public.begin_tip_payment(uuid,integer) from public, anon, authenticated, service_role;
grant execute on function public.begin_tip_payment(uuid,integer) to authenticated;

comment on function public.begin_tip_payment(uuid,integer) is
  'The customer starts a stripe tip on a completed job whose payment released: row born unfunded, customer fee only (platform_fee_cents = 0), capped by the tip trigger. A tip row''s amount is never rewritten: asking for a different amount voids the unfunded row and inserts a new one, through the same trigger. payment_intent.succeeded holds the tip and queues the whole tip for transfer to the worker (release_requested_at, transfer_cents); transfer.created releases it (20261111000000_tip_settlement.sql). B5 (20261112010000): fee products in numeric. A8-02: a suspended worker (banned, not deleted) is refused, after the job lock, with ''This worker can no longer receive tips.''; a deleted worker''s tip is unchanged. S1 (stripe_truth_first): an unfunded tip row with a PaymentIntent is never voided here (another amount, or past its window), and no new tip row is made while it lives or while a tip row of this job is in intents_to_cancel: P0001 ''An earlier payment on this job is still open. Try again in a moment.'', hint earlier_payment_open, detail that row''s id; create-payment asks Stripe first. S1b: no tip row is resumed either while a tip row of this job is in intents_to_cancel.';

-- 3. R1: the expiry task voids only a row with no intent.
create or replace function public.expire_unfunded_payments() returns setof public.payments
language sql security definer set search_path = public, pg_temp as $$
  -- M2-1, A9-07: this run is reported (report_timer_run: an ordinary error of the report never undoes
  -- the run; a statement timeout or a cancel during the report still does); a run that fails rolls
  -- back with the report.
  select public.report_timer_run('expire-unfunded-payments', interval '1 hour');
  -- S1 (R1): a row with a PaymentIntent is never voided unread: intents_to_cancel offers it to
  -- process-settlements, which voids it only when Stripe says the intent is cancelled.
  update public.payments
     set status = 'voided', last_error = 'funding window expired', updated_at = now()
   where provider = 'stripe' and status = 'unfunded' and funding_due_at is not null and funding_due_at < now()
     and provider_ref is null
  returning *;
$$;
revoke all on function public.expire_unfunded_payments() from public, anon, authenticated;
grant execute on function public.expire_unfunded_payments() to service_role;

-- 4. R1: the cancel queue also offers an unfunded row whose time to pay has ended.
create or replace view public.intents_to_cancel as
  select p.id, p.provider_ref
    from public.payments p
   where p.provider = 'stripe'
     -- S1 (R1): a voided row, or an unfunded one past its time to pay (expire_unfunded_payments leaves it).
     and (p.status = 'voided' or (p.status = 'unfunded' and p.funding_due_at < now()))
     and p.provider_ref is not null
     -- Never held, nothing received, nothing to refund: the intent never took money.
     and p.held_at is null
     and p.received_cents is null
     and coalesce(p.refund_cents, 0) = 0
     and p.intent_cancel_at is null
   -- R3-A6: never tried first, then the oldest try: a row that keeps failing goes to the back.
   order by p.intent_cancel_tried_at nulls first, p.created_at;
revoke all on table public.intents_to_cancel from public, anon, authenticated;
grant select on table public.intents_to_cancel to service_role;
comment on view public.intents_to_cancel is
  'stripe rows with a PaymentIntent that was never held, received nothing and has nothing to refund, whose cancel has no final answer yet: voided rows, and (S1, stripe_truth_first) unfunded rows past funding_due_at, which expire_unfunded_payments no longer voids; the rows never tried first, then the oldest try (intent_cancel_tried_at), then the oldest row. process-settlements cancels each intent (POST /v1/payment_intents/<id>/cancel) and records every answer through record_intent_cancel and record_intent_check; a proven cancel voids an unfunded row through payment_intent.canceled. begin_job_payment and begin_tip_payment make no new row while a row of the same job and kind is here. service_role only.';

-- 5. R1: an unproven answer moves such an unfunded row to the back of the queue too.
create or replace function public.record_intent_cancel(p_payment_id uuid, p_final boolean default true)
returns boolean
language plpgsql security definer set search_path = public, pg_temp as $fn$
begin
  update public.payments
     set intent_cancel_at       = case when p_final then now() else intent_cancel_at end,
         intent_cancel_tried_at = now()
   where id = p_payment_id and provider = 'stripe' and intent_cancel_at is null
     -- S1 (R1): the final stamp for a voided row only; the try also for an unfunded row intents_to_cancel offers.
     and (status = 'voided' or (status = 'unfunded' and not p_final));
  return found;
end $fn$;
revoke all on function public.record_intent_cancel(uuid, boolean) from public, anon, authenticated;
grant execute on function public.record_intent_cancel(uuid, boolean) to service_role;
comment on function public.record_intent_cancel(uuid, boolean) is
  'service_role only: process-settlements (or create-payment, S1) answered its cancel of this row''s PaymentIntent. Every call stamps intent_cancel_tried_at (the row goes to the back of intents_to_cancel); p_final true also stamps intent_cancel_at, once. From intent_reread the drain passes p_final true only after the intent read back as canceled was applied as a payment_intent.canceled fact, and records an unproven answer through record_intent_check, which calls this with p_final false. The final stamp needs a voided row; the try (p_final false) also stamps an unfunded row (S1, stripe_truth_first: intents_to_cancel offers one past its time to pay). True when the row was stamped, false otherwise. Moves no money.';

commit;
