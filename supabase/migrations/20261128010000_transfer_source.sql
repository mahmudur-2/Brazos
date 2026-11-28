-- 20261128010000_transfer_source.sql — night 2026-11-28, S2: each transfer is tied to its charge
-- (Codex audit 2026-11-28, P1-01, P1-07; P2-06 is closed in process-settlements, below).
--
-- WHAT WAS WRONG.
--   P1-01: process-settlements sent a worker's transfer with no link to the customer's charge, so
--          Stripe paid it from the platform's available balance: money other customers paid, before
--          this customer's money was there. No column held the charge id.
--   P1-07: a transfer.created found its payment by metadata.payment_id alone and credited it with no
--          check of where the money went or how much: a transfer made by hand with another job's
--          label marked that other job paid.
--
-- WHAT CHANGES.
-- 1. payments.charge_ref: the charge that paid the row (the intent's latest_charge), written once by
--    apply_payment_event on payment_intent.succeeded. No client grant (the payments grants are per
--    column, 20261112010800). process-settlements sends it as the transfer's source_transaction:
--    Stripe then funds the transfer from that charge, and the worker's money becomes available only
--    when that charge's money is (docs.stripe.com/connect/separate-charges-and-transfers, "Transfer
--    availability"). A row with no charge_ref is never sent: the drain holds it, and after 1 hour it
--    is the owner's line transfer_not_started. NO BACKFILL: an UPDATE of old rows is a statement
--    scripts/migration-scan.mjs flags, which would stop the staging pipeline for a click; a row funded
--    before this file waits and is listed.
-- 2. transfers_due and transfers_ready, restated word for word (from
--    20261115000200_work_start_money_rule.sql and 20261116300400_ready_wait.sql) only so that their
--    p.* / t.* take the new column: a view keeps the columns it was made with, and the drain reads
--    charge_ref from transfers_ready. No clause, order or grant changes; their comments stay.
-- 3. apply_payment_event(text), replaced whole from 20261115000600_refund_failed_and_event_order.sql.
--    Same signature, security attributes and ACL (restated). Two changes, marked S2:
--    a. payment_intent.succeeded records charge_ref, once (a later success never overwrites it).
--    b. transfer.created, for a transfer id not recorded yet: the transfer must have gone to the
--       payee's payout account (payment_accounts.stripe_account_id), from this payment's charge
--       (source_transaction = charge_ref), for its transfer_cents, in usd. Each is compared when the
--       transfer carries the key, and a Stripe Transfer always carries all four
--       (docs.stripe.com/api/transfers/object). Otherwise the event raises: it is not applied, the
--       row stays as it was, and event_failed lists it for the owner. A transfer id already recorded
--       for this payment (the drain's own write-back, also one sent before this file without a
--       source) applies as before.
-- 4. payment_for_party, replaced from 20261115000700_intent_cancel.sql with one line more (S2b,
--    Gemini claim 3): it empties charge_ref, so no party RPC returns the charge id. S2b's changes to
--    apply_payment_event (Gemini claims 1, 7, 10) are in 20261128030000's body, the one in force.
-- S2b (Gemini claim 8): lock_timeout 5s, so the ALTER of payments never waits in the lock queue
-- in front of the app's own reads and writes; on a timeout the file fails whole and is run again.
--
-- WHAT THIS DOES NOT DO. A card dispute lost, or a refund made, after the transfer still costs the
-- platform: Stripe debits disputes from the platform (docs.stripe.com/connect/disputes) and a refund
-- has no effect on the transfer (separate-charges-and-transfers, "Issue refunds"). Only a transfer
-- reversal recovers it; money_short lists the shortfall (supabase/tests/370_money_conservation.sql K8-K10).
--
-- Additive under scripts/migration-scan.mjs. Proof: supabase/tests/506_transfer_source.sql;
-- tests/settlementRun.test.mjs, tests/moneySafety.test.mjs and tests/intentCancel.test.mjs (S2).

begin;
set local lock_timeout = '5s';

-- ---------------------------------------------------------------------------
-- 1. The charge that paid the row.
-- ---------------------------------------------------------------------------
alter table public.payments add column if not exists charge_ref text;
comment on column public.payments.charge_ref is
  'S2: the Stripe charge that paid this row (the PaymentIntent''s latest_charge), written once by apply_payment_event on payment_intent.succeeded. process-settlements sends it as the transfer''s source_transaction and reads the charge''s disputes before a transfer; a row without it is never transferred. A transfer.created not recorded yet must name it. No client grant.';

-- ---------------------------------------------------------------------------
-- 2. The two transfer queues, restated so that they carry charge_ref. Word for word from
--    20261115000200_work_start_money_rule.sql (transfers_due) and 20261116300400_ready_wait.sql
--    (transfers_ready); their comments stay.
-- ---------------------------------------------------------------------------
create or replace view public.transfers_due as
  select p.*
    from public.payments p
   where p.provider = 'stripe'
     and p.release_requested_at is not null
     and p.transfer_ref is null
     and p.transfer_reversed_at is null
     and coalesce(p.transfer_cents, 0) > 0
     -- DIVERGENCE (safety, beyond D11's predicate): an open in-app dispute
     -- freezes the transfer as it freezes the release.
     and not exists (select 1 from public.job_disputes d where d.job_id = p.job_id and d.status = 'open')
     -- B18: the charge is still there: held, or partly refunded by a late cancellation.
     and p.status in ('held', 'partially_refunded')
     -- B13, B17 (A6): no card dispute holds the money, and the charge collected what the row says.
     and public.payment_money_clear(p)
     -- B18: never more than is left after refunds, asked for or landed.
     and p.transfer_cents <= p.charge_amount_cents - public.payment_refund_reserved_cents(p)
     -- B16: no live transfer is recorded for this payment.
     and not exists (select 1 from public.payment_transfers t
                      where t.payment_id = p.id and t.reversed_cents < t.amount_cents)
     -- B16: the current attempt is neither stopped nor past its 23 hours.
     and not public.settlement_attempt_closed(p.transfer_attempts, p.transfer_sent_attempt, p.transfer_sent_at, p.transfer_stopped_at)
   order by p.release_requested_at;
revoke all on table public.transfers_due from public, anon, authenticated;
grant select on table public.transfers_due to service_role;

create or replace view public.transfers_ready as
  select t.*
    from public.transfers_due t
   where exists (
           select 1
             from public.payment_accounts a
            where a.user_id = t.payee_id
              and a.payouts_enabled
              and a.stripe_account_id is not null
         )
   order by t.updated_at;
revoke all on table public.transfers_ready from public, anon, authenticated;
grant select on table public.transfers_ready to service_role;

-- ---------------------------------------------------------------------------
-- 3. apply_payment_event(text), replaced whole from 20261115000600_refund_failed_and_event_order.sql.
--    Same signature, security attributes and ACL (restated). The changes are marked S2.
-- ---------------------------------------------------------------------------
create or replace function public.apply_payment_event(p_event_id text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_ev       public.payment_events;
  v_obj      jsonb;
  v_type     text;
  v_payment  public.payments;
  v_pid      uuid;
  v_refunded integer;
  v_tip_charged boolean := false;  -- B1: this event is the charge of an unfunded tip
  v_received    bigint;            -- B1 (e), B17: the amount the provider says it received
  v_queue_tip   boolean := false;  -- B1 (c, e): queue the tip for transfer in this update
  v_dispute     text;              -- B13: the dispute's status
  v_fail_new    boolean := false;  -- F2: a refund.failed for a refund id not recorded before
begin
  select * into v_ev from public.payment_events where id = p_event_id for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'unknown event'); end if;
  if v_ev.processed_at is not null then
    return jsonb_build_object('ok', true, 'already', true, 'payment_id', v_ev.payment_id);
  end if;
  v_type := v_ev.type;

  begin
    v_obj := v_ev.payload -> 'data' -> 'object';

    -- Resolve the ledger row. R7-A1: by Stripe's own link to the intent whenever the object has one
    -- (a PaymentIntent's id; the payment_intent of a Charge, a Dispute or a Refund), which no hand
    -- edit changes; a row names its intent (attach_provider_ref) before the intent can be paid.
    -- metadata.payment_id, which can be edited by hand in Stripe, resolves only a Transfer, which
    -- has no such link. Matching by (job, kind) would break once a job has two money objects.
    if v_type like 'payment_intent.%' then
      select * into v_payment from public.payments
       where provider = 'stripe' and provider_ref = v_obj ->> 'id' for update;
    elsif v_type like 'charge.%' or v_type like 'refund.%' then
      select * into v_payment from public.payments
       where provider = 'stripe' and provider_ref = v_obj ->> 'payment_intent' for update;
    else
      v_pid := nullif(v_obj -> 'metadata' ->> 'payment_id', '')::uuid;
      if v_pid is not null then
        select * into v_payment from public.payments where id = v_pid for update;
      end if;
    end if;

    if v_payment.id is not null and v_type = 'transfer.created' then
      -- S2 (Codex P1-07): a transfer id not recorded yet is this payment's only when it went to its
      -- payee's payout account, from its charge, for its transfer_cents, in usd; each compared when
      -- the transfer carries the key (a Stripe Transfer carries all four). Otherwise nothing is
      -- credited: the event is not applied and event_failed lists it.
      if not exists (select 1 from public.payment_transfers t where t.transfer_ref = v_obj ->> 'id')
         and ((v_obj ? 'destination' and v_obj ->> 'destination' is distinct from
                 (select a.stripe_account_id from public.payment_accounts a where a.user_id = v_payment.payee_id))
              or (v_obj ? 'source_transaction' and v_obj ->> 'source_transaction' is distinct from v_payment.charge_ref)
              or (v_obj ? 'amount' and nullif(v_obj ->> 'amount', '')::integer is distinct from v_payment.transfer_cents)
              or (v_obj ? 'currency' and v_obj ->> 'currency' is distinct from 'usd')) then
        raise exception 'Transfer % does not match payment %: destination, charge, amount or currency', v_obj ->> 'id', v_payment.id;
      end if;
      -- B16: one writer for a transfer, shared with the drain's write-back.
      perform public.payment_record_transfer(v_payment.id, v_obj ->> 'id',
                                             nullif(v_obj ->> 'amount', '')::integer);
    elsif v_payment.id is not null and v_type = 'transfer.reversed' then
      -- B16: amount_reversed is the transfer's running total; reversed = true means all of it.
      perform public.payment_record_reversal(v_payment.id, v_obj ->> 'id',
        nullif(v_obj ->> 'amount', '')::integer,
        case when coalesce((v_obj ->> 'reversed')::boolean, false) then null
             else nullif(v_obj ->> 'amount_reversed', '')::integer end);
    elsif v_payment.id is not null then
      v_refunded := nullif(v_obj ->> 'amount_refunded', '')::integer;
      v_dispute := v_obj ->> 'status';

      -- F2: one row per failed refund id, whatever the number of events naming it (the 90-day
      -- prune empties payloads, never this row). Only a refund id not recorded before raises
      -- refund_failed_at.
      if v_type = 'refund.failed' then
        insert into public.payment_refund_failures (refund_ref, payment_id, amount_cents, failure_reason)
        values (v_obj ->> 'id', v_payment.id, nullif(v_obj ->> 'amount', '')::integer,
                nullif(v_obj ->> 'failure_reason', ''))
        on conflict (refund_ref) do nothing;
        v_fail_new := found;
      end if;

      -- A5: one row per dispute id. A created event adds it once and never reopens it; a closed
      -- event records its status, the last one delivered wins, except that a dispute recorded as
      -- lost stays lost (R4-A2: a later close of the same id changes nothing; a person decides).
      if v_type = 'charge.dispute.created' then
        insert into public.payment_disputes (dispute_ref, payment_id, amount_cents, status)
        values (v_obj ->> 'id', v_payment.id, nullif(v_obj ->> 'amount', '')::integer, coalesce(v_dispute, 'unknown'))
        on conflict (dispute_ref) do nothing;
      elsif v_type = 'charge.dispute.closed' then
        insert into public.payment_disputes as d (dispute_ref, payment_id, amount_cents, status, closed_at)
        values (v_obj ->> 'id', v_payment.id, nullif(v_obj ->> 'amount', '')::integer, coalesce(v_dispute, 'unknown'), now())
        on conflict (dispute_ref) do update
          set status       = case when d.status = 'lost' then d.status else excluded.status end,
              closed_at    = coalesce(d.closed_at, excluded.closed_at),
              amount_cents = coalesce(excluded.amount_cents, d.amount_cents);
      end if;

      -- B17: amount_received is read on every payment_intent.succeeded. A payload without it
      -- (the field is always present on a real payment_intent) is taken as matching.
      if v_type = 'payment_intent.succeeded' then
        v_received := nullif(v_obj ->> 'amount_received', '')::bigint;
      end if;

      -- B1 (e): a tip is queued only for the charge its row was minted for.
      v_tip_charged := v_type = 'payment_intent.succeeded' and v_payment.kind = 'tip'
                       and v_payment.status = 'unfunded';
      if v_tip_charged then
        v_queue_tip := v_received is null or v_received = v_payment.charge_amount_cents;
      end if;

      update public.payments set
        status = case
          -- B1 (a): an unfunded tip is held, like a job payment; it no longer
          -- goes straight to released. transfer.created releases it.
          when v_type = 'payment_intent.succeeded' then
            (case when status = 'unfunded' then 'held'
                  else status end)
          -- B22: payment_intent.payment_failed has no arm: the intent stays open for another card.
          when v_type = 'payment_intent.canceled' then
            (case when status = 'unfunded' then 'voided' else status end)
          when v_type = 'charge.refunded' then
            -- Against the CHARGED amount, not the job price. A payload with no
            -- amount_refunded leaves the status alone (fail safe).
            -- R5b (E-6): a voided or failed row keeps its status — it is no
            -- longer the job's live row, and refunded would collide with the
            -- live one on payments_one_active_per_job_kind.
            -- A5: the greatest refunded total recorded, never this event's alone.
            -- R4-A2: refunded stays refunded (a lost dispute writes it with no refunded total).
            (case when v_refunded is null then status
                  when status in ('voided', 'failed', 'refunded') then status
                  when greatest(coalesce(refunded_cents, 0), v_refunded) >= charge_amount_cents then 'refunded'
                  else 'partially_refunded' end)
          -- F2: refund.failed has no arm: a person arranges the refund (payment_refund_failures).
          when v_type = 'charge.dispute.closed' and v_dispute = 'lost' then
            (case when status in ('voided', 'failed') then status else 'refunded' end)
          else status end::public.payment_status,

        -- R5b (E-6): stamped only on the transition out of unfunded. A late
        -- payment on a voided or failed row was never held.
        -- B1 (b): a tip is held too, so it is stamped like a job_payment.
        held_at      = case when v_type = 'payment_intent.succeeded' and v_payment.kind in ('job_payment', 'tip')
                             and v_payment.status = 'unfunded'
                            then coalesce(held_at, now()) else held_at end,
        -- B17: what the charge collected, recorded once.
        received_cents = case when v_type = 'payment_intent.succeeded'
                              then coalesce(received_cents, v_received::integer) else received_cents end,
        -- S2 (Codex P1-01): the charge that paid, recorded once; the transfer names it (source_transaction).
        charge_ref = case when v_type = 'payment_intent.succeeded'
                          then coalesce(charge_ref, nullif(v_obj ->> 'latest_charge', '')) else charge_ref end,
        -- B1 (c), (e): a charged tip is queued for transfer in this same update, only for the
        -- charge it was minted for (v_queue_tip). See 20261111000000_tip_settlement.sql.
        release_requested_at = case when v_queue_tip then now() else release_requested_at end,
        transfer_cents = case when v_queue_tip then amount_cents - platform_fee_cents else transfer_cents end,
        last_error   = case when v_type = 'payment_intent.succeeded' and v_payment.status in ('voided', 'failed')
                             and coalesce(v_payment.refund_cents, 0) = 0
                            then 'funded after the row was voided; refunding in full'
                            -- B1 (e): the charge was not for this row's amount.
                            when v_tip_charged and not v_queue_tip
                            then 'tip charged for a different amount than its row; transfer not queued'
                            -- B17: the same for a job payment; the queues send nothing for it.
                            when v_type = 'payment_intent.succeeded' and v_payment.status = 'unfunded'
                             and v_received is not null and v_received <> v_payment.charge_amount_cents
                            then 'charged a different amount than this payment; nothing is sent until a person decides'
                            -- B13: a dispute closed in a state that does not prove the money stayed.
                            when v_type = 'charge.dispute.closed'
                             and coalesce(v_dispute, '') not in ('won', 'warning_closed', 'lost')
                            then left('card dispute closed as ' || coalesce(v_dispute, 'an unknown status') || '; a person must decide', 500)
                            else last_error end,
        -- R5b (E-6): money captured on a row that is no longer live goes back
        -- in full — the whole charge, fee and tax included — through
        -- refunds_due, which process-settlements drains. Once only: a refund
        -- already queued or recorded is never re-queued.
        refund_cents = case when v_type = 'charge.refunded' then coalesce(refund_cents, v_refunded)
                            when v_type = 'payment_intent.succeeded' and v_payment.status in ('voided', 'failed')
                             and coalesce(v_payment.refund_cents, 0) = 0
                            then charge_amount_cents
                            else refund_cents end,
        refund_reason = case when v_type = 'payment_intent.succeeded' and v_payment.status in ('voided', 'failed')
                              and coalesce(v_payment.refund_cents, 0) = 0
                             then 'funded_after_void'
                             else refund_reason end,
        -- R5-A3: charge.refunded never writes it (refunds.data[0] is the newest refund, a hand one too).
        refund_ref   = case
                            -- F2: a failed refund with no recorded ref must not pass the reopen checks,
                            -- R5-A3, R6-A1: only for the app's own refund of the current attempt: that
                            -- attempt began, and the refund carries this payment's metadata.payment_id
                            -- (the drain's label, read as text: never a cast that can fail). Any other failure (a hand
                            -- refund, an older attempt) leaves it empty, so the refund owed is listed for a person.
                            when v_type = 'refund.failed' and v_payment.refund_sent_attempt = v_payment.refund_attempts
                             and v_obj -> 'metadata' ->> 'payment_id' = v_payment.id::text
                            then coalesce(refund_ref, v_obj ->> 'id')
                            else refund_ref end,
        -- B16: the charge's running refunded total, never lowered by an older event.
        refunded_cents = case when v_type = 'charge.refunded' and v_refunded is not null
                              then greatest(coalesce(refunded_cents, 0), v_refunded) else refunded_cents end,
        -- F2: raised by a failed refund id not recorded before; cleared only by resolve_refund_failure.
        refund_failed_at = case when v_fail_new then coalesce(refund_failed_at, now()) else refund_failed_at end,
        -- A5, B13: drawn from payment_disputes. The money stays blocked while any dispute of the payment
        -- is neither won nor warning_closed; chargeback_ref names the newest such dispute, else this
        -- event's; chargeback_cents adds up the disputes that are neither inquiries nor won.
        chargeback_ref = case when v_type in ('charge.dispute.created', 'charge.dispute.closed')
                              then coalesce((select d.dispute_ref from public.payment_disputes d
                                              where d.payment_id = v_payment.id and d.status not in ('won', 'warning_closed')
                                              order by d.opened_at desc, d.dispute_ref desc limit 1),
                                            v_obj ->> 'id')
                              else chargeback_ref end,
        chargeback_at  = case when v_type in ('charge.dispute.created', 'charge.dispute.closed')
                              then (case when exists (select 1 from public.payment_disputes d
                                                       where d.payment_id = v_payment.id and d.status not in ('won', 'warning_closed'))
                                         then coalesce(chargeback_at, now()) end)
                              else chargeback_at end,
        chargeback_cents = case when v_type in ('charge.dispute.created', 'charge.dispute.closed')
                                then (select sum(coalesce(d.amount_cents, v_payment.charge_amount_cents))::integer
                                        from public.payment_disputes d
                                       where d.payment_id = v_payment.id and d.status not like 'warning\_%' and d.status <> 'won')
                                else chargeback_cents end,
        updated_at = now()
      where id = v_payment.id;
    end if;

    -- payout.paid is DELIBERATELY not handled (§5.2 note 9).

    update public.payment_events set processed_at = now(), payment_id = v_payment.id where id = p_event_id;
    return jsonb_build_object('ok', true, 'payment_id', v_payment.id);

  exception when others then
    -- The block's savepoint rolls the ledger write back; this UPDATE then
    -- commits with the function because we do NOT re-raise. The caller turns
    -- ok:false into a 5xx so the provider retries.
    update public.payment_events
       set error = left(sqlerrm, 500), attempts = attempts + 1
     where id = p_event_id;
    return jsonb_build_object('ok', false, 'error', 'apply failed');
  end;
end $$;
revoke all on function public.apply_payment_event(text) from public, anon, authenticated;
grant execute on function public.apply_payment_event(text) to service_role;
comment on function public.apply_payment_event(text) is
  'service_role only: applies one stored provider event to its payments row, idempotently. R5b (E-6): a payment_intent.succeeded on a voided or failed row queues a full refund (refund_reason funded_after_void). B1: a payment_intent.succeeded on an unfunded tip holds it and queues the whole tip for transfer when amount_received equals charge_amount_cents. 20261112010200: received_cents, refunded_cents and chargeback_cents record the provider''s facts; a job payment charged a different amount stays held with last_error; transfers are recorded once in payment_transfers (payment_record_transfer / payment_record_reversal); a card dispute clears its block only when won or when an inquiry closes (warning_closed), lost refunds the row, any other closing status keeps the block for a person; payment_intent.payment_failed changes nothing. 20261115000600: every rule reads only this event and durable rows, never another event''s payload; an intent, charge, dispute or refund event finds its row by the intent id (provider_ref), a transfer event by metadata.payment_id (R7-A1); the refund status follows the greatest refunded total and refunded stays refunded; payment_disputes keeps one row per dispute id (created adds it once, closed records its status, the last delivered wins, but lost stays lost) and the money stays blocked while any dispute of the payment is neither won nor warning_closed; refund.failed records the failed refund once per refund id in payment_refund_failures, raises refund_failed_at for a new one, keeps the failed refund in refund_ref when none was recorded, only for the app''s own refund of the current attempt: that attempt began and the refund carries this payment''s metadata.payment_id (R5-A3, R6-A1), and changes no status and no refunded total; charge.refunded never writes refund_ref (R5-A3). 20261128010000 (S2): payment_intent.succeeded records charge_ref (the intent''s latest_charge) once; a transfer.created whose id is not recorded yet raises unless it went to the payee''s payout account, from charge_ref, for transfer_cents, in usd (each compared when the transfer carries the key), so nothing is credited and event_failed lists it.';

-- ---------------------------------------------------------------------------
-- 4. payment_for_party, replaced from 20261115000700_intent_cancel.sql. One line more, marked S2b.
-- ---------------------------------------------------------------------------
create or replace function public.payment_for_party(p public.payments)
returns public.payments
language plpgsql immutable
set search_path = public, pg_temp
as $fn$
declare
  v public.payments := p;
begin
  v.stripe_payment_intent_id := null;
  v.customer_fee_bps := null;
  v.worker_fee_bps := null;
  v.transfer_ref := null;
  v.refund_ref := null;
  v.chargeback_ref := null;
  v.chargeback_at := null;
  v.last_error := null;
  v.transfer_reversed_at := null;
  v.transfer_attempts := null;
  v.refund_attempts := null;
  v.received_cents := null;
  v.refunded_cents := null;
  v.chargeback_cents := null;
  v.transfer_sent_attempt := null;
  v.transfer_sent_at := null;
  v.transfer_stopped_at := null;
  v.refund_sent_attempt := null;
  v.refund_sent_at := null;
  v.refund_stopped_at := null;
  v.intent_cancel_at := null;
  v.intent_cancel_tried_at := null;
  -- S2b (Gemini claim 3): the charge id is the server's.
  v.charge_ref := null;
  return v;
end $fn$;
revoke all on function public.payment_for_party(public.payments) from public, anon, authenticated, service_role;
comment on function public.payment_for_party(public.payments) is
  'B17, A4: the payments row with the 23 columns a party may not read set to null (S2b: charge_ref, 20261128010000); the 28 the parties read (the 26 of 20261112010800''s column grant, and refund_failed_at and refund_arranged_at, 20261115000600) are untouched. Every payer RPC that returns a payments row returns it through this function. No client grant.';

commit;
